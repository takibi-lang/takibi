(* Body-derived origins for views of named inline global arrays. This narrow
   domain preserves the backing object, not an index range or an ownership
   claim. Unknown returns and recursive/foreign calls never mint an origin. *)
module StringMap = Types.StringMap
module IntMap = Types.IntMap
module IntSet = Set.Make (Int)

type context = {
  info : Types.func_info;
  aliases : Ast.expr IntMap.t;
  unstable : IntSet.t;
  returns : Ast.expr option list;
}

let infer ~definition ~target ~global_type ~no_writes =
  let contexts = ref StringMap.empty and results = ref StringMap.empty in
  let context info (f : Ast.func) =
    let key = Types.loc_key f.def_loc ^ ":" ^ f.name in
    match StringMap.find_opt key !contexts with
    | Some ctx -> ctx
    | None ->
        let aliases = ref IntMap.empty and unstable = ref IntSet.empty and returns = ref [] in
        let binding e = Local_bindings.id_for_expr info.Types.bindings e in
        let destabilize e = Option.iter (fun id -> unstable := IntSet.add id !unstable) (binding e) in
        let rec expr (e : Ast.expr) = match e.desc with
          | Ast.Assign (({desc = Ast.Var _; _} as a), b) -> destabilize a; expr b
          | Ast.AddrOf ({desc = Ast.Var _; _} as a) -> destabilize a
          | Ast.Call (_, xs) | Ast.StructLit xs | Ast.TupleLit xs -> List.iter expr xs
          | Ast.VariantCtor (_, _, x) | Ast.Bnot x | Ast.Deref x | Ast.AddrOf x
          | Ast.Cast (_, x) | Ast.FieldGet (x, _) | Ast.Unsafe x -> expr x
          | Ast.BinOp (_, a, b) | Ast.Index (a, b) | Ast.Assign (a, b) -> expr a; expr b
          | Ast.SliceOf (a, b, c) -> expr a; expr b; expr c
          | _ -> ()
        and stmt (s : Ast.stmt) =
          let body = List.iter stmt in
          let arms xs = List.iter (fun arm -> body (Control_flow.arm_body arm)) xs in
          match s.desc with
          | Ast.Let (mutable_, _, _, init, _) ->
              (match Local_bindings.ids_for_stmt info.bindings s with
               | [id] -> if mutable_ then unstable := IntSet.add id !unstable
                   else Option.iter (fun e -> aliases := IntMap.add id e !aliases) init
               | _ -> ()); Option.iter expr init
          | Ast.Return value -> returns := value :: !returns; Option.iter expr value
          | Ast.Expr e | Ast.Yield e | Ast.LetTuple (_, e) | Ast.StaticAssert (e, _) -> expr e
          | Ast.Block ss | Ast.UnsafeBlock ss -> body ss
          | Ast.If (c, yes, no) -> expr c; body yes; body no
          | Ast.While (c, ss) | Ast.ForEach (_, c, ss) -> expr c; body ss
          | Ast.For (_, _, lo, hi, ss) -> expr lo; expr hi; body ss
          | Ast.Match (e, xs) | Ast.LetMatch (_, _, _, e, xs) -> expr e; arms xs
          | Ast.Break | Ast.Continue -> () in
        List.iter stmt f.body;
        let ctx = {info; aliases = !aliases; unstable = !unstable; returns = !returns} in
        contexts := StringMap.add key ctx !contexts;
        ctx in
  let rec origin seen ctx (e : Ast.expr) = match e.desc with
    | Ast.Var name -> (match Local_bindings.id_for_expr ctx.info.bindings e with
        | None -> (match Option.map Init_writes.strip (global_type name) with
            | Some (Ast.TypeArray _) -> Some name | _ -> None)
        | Some id when not (IntSet.mem id ctx.unstable) && not (List.mem id seen) ->
            (* An inline array copy has fresh storage; only a slice binding
               keeps the origin of the initializer's backing memory. *)
            (match Option.map Init_writes.strip (IntMap.find_opt id ctx.info.binding_types) with
             | Some (Ast.TypeSlice _) ->
                 Option.bind (IntMap.find_opt id ctx.aliases) (origin (id :: seen) ctx)
             | _ -> None)
        | _ -> None)
    | Ast.SliceOf (base, _, _) | Ast.Unsafe base -> origin seen ctx base
    | Ast.Call _ when no_writes e -> Option.bind (target e) returned
    | _ -> None
  and returned key = match StringMap.find_opt key !results with
    | Some result -> result
    | None ->
        results := StringMap.add key None !results;
        let result = Option.bind (definition key) (fun (f, info) ->
          match Init_writes.strip info.Types.ret_type with
          | Ast.TypeSlice _ ->
              let ctx = context info f in
              let origins = List.map (fun e -> Option.bind e (origin [] ctx)) ctx.returns in
              (match origins with Some name :: rest when List.for_all ((=) (Some name)) rest -> Some name
               | _ -> None)
          | _ -> None) in
        results := StringMap.add key result !results;
        result in
  fun info f e -> origin [] (context info f) e

(* An exact view of storage owned by one parameter. This describes geometry
   only: callers must independently establish the live allocation identity. *)
type owner_projection = {
  parameter : int;
  lo : int64;
  hi : int64;
}

let owner_projection ~checked_storage (info : Types.func_info) (f : Ast.func) =
  let find_owner (projection : Ast.expr) =
    match projection.desc with
    | Ast.Call (_, [
        {desc = Ast.FieldGet (({desc = Ast.Var _; _} as owner), _); _};
        {desc = Ast.IntLit element; _}]) when element >= 0L ->
        Some (owner, "region_at")
    | Ast.Call (_, [{desc = Ast.FieldGet (({desc = Ast.Var _; _} as owner), _); _}]) ->
        Some (owner, "region_slot_record")
    | _ -> None in
  match Init_writes.strip info.ret_type, f.body with
  | Ast.TypeSlice (Ast.TypeU8, _, Ast.SliceWritable),
    [{desc = Ast.Return (Some {desc = Ast.SliceOf
        ({desc = Ast.FieldGet (projection, payload_field); _},
         {desc = Ast.IntLit lo; _}, {desc = Ast.IntLit hi; _}); _}); _}]
    when lo >= 0L && hi >= lo ->
      Option.bind (find_owner projection) (fun (owner, primitive) ->
        if not (checked_storage primitive projection payload_field hi) then None else
        Option.bind (Local_bindings.id_for_expr info.bindings owner) (fun id ->
          List.find_map (fun (parameter, arg) ->
            if arg = id then Some {parameter; lo; hi}
            else None)
            (List.mapi (fun i arg -> (i, arg)) info.bindings.param_ids)))
  | _ -> None

(* The narrow source shapes for a retained DMA receive. The extent comes
   from the same enclosed packet as the source storage, never a parameter
   or sibling owner. The ordinary checker verifies the slice arithmetic. *)
type dma_clip = { buffer : string; extent : string; origin : int64; access : Ast.expr }

let same_binding info a b =
  match Local_bindings.id_for_expr info.Types.bindings a with
  | Some id -> Local_bindings.id_for_expr info.bindings b = Some id
  | None -> false

let is_parameter info index e =
  match Local_bindings.id_for_expr info.Types.bindings e with
  | Some id -> List.nth_opt info.bindings.param_ids index = Some id
  | None -> false

let is_local info statement e =
  match Local_bindings.ids_for_stmt info.Types.bindings statement with
  | [id] -> Local_bindings.id_for_expr info.bindings e = Some id
  | _ -> false

let rec dma_constant (e : Ast.expr) =
  match e.desc with
  | Ast.IntLit value -> Some value
  | Ast.Var name -> Option.map Int64.of_int (Const_env.find name)
  | Ast.Cast ((Ast.TypeI32 | Ast.TypeI64), inner) -> dma_constant inner
  | _ -> None

let readonly_dma_clip info (f : Ast.func) =
  let endpoint length lo (hi : Ast.expr) = match hi.desc with
    | Ast.Var _ -> lo = 0L && is_local info length hi
    | Ast.BinOp (Ast.Add, origin, value) ->
        dma_constant origin = Some lo && is_local info length value
    | _ -> false in
  match f.body with
  | [({ desc = Ast.Let (false, _, _, Some
       { desc = Ast.Cast (Ast.TypeUsize,
           { desc = Ast.FieldGet (extent_owner, extent); _ }); _ }, _); _ } as length);
     ({ desc = Ast.Let (false, _, _, Some
       ({ desc = Ast.Call (_, [{ desc = Ast.FieldGet (buffer_owner, buffer); _ };
                               { desc = Ast.IntLit 0L; _ }]); _ } as access), _); _ } as bytes);
     { desc = Ast.Return (Some { desc = Ast.Cast
       (Ast.TypeSlice (Ast.TypeU8, 0, Ast.SliceReadonly),
        { desc = Ast.SliceOf (source, origin, hi); _ }); _ }); _ }]
      when is_parameter info 0 extent_owner &&
           same_binding info extent_owner buffer_owner && is_local info bytes source ->
      (match dma_constant origin with
       | Some lo when lo >= 0L && endpoint length lo hi ->
           Some { buffer; extent; origin = lo; access }
       | _ -> None)
  | _ -> None

let readonly_dma_forward info (f : Ast.func) =
  match f.body with
  | [{ desc = Ast.Return (Some ({ desc = Ast.Call (_,
         [{ desc = Ast.FieldGet (owner, _); _ }]); _ } as call)); _ }]
      when is_parameter info 0 owner -> Some call
  | _ -> None

(* The only constructor of the sealed owner must pass both the Posted
   token and its matching completion witness through a generated receive
   transition. The extent input belongs to the device observation boundary. *)
let readonly_dma_mint info (f : Ast.func) ~fields ~buffer ~extent =
  let report_bound = match info.Types.param_types with
    | (_, Ast.TypeRefined (lo, hi, (Ast.TypeI32 | Ast.TypeI64), _)) :: _
      when lo >= 0 -> Some hi
    | _ -> None in
  let zero_origin (value : Ast.expr) =
    is_parameter info 0 value &&
    Option.fold ~none:false ~some:(fun hi -> hi <= 65536) report_bound in
  let clipped_origin (raw : Ast.expr) (clip : Ast.expr) (raw_stmt : Ast.stmt) =
    match raw.desc, clip.desc with
    | Ast.BinOp (Ast.Sub, { desc = Ast.Cast (Ast.TypeI32, reported); _ }, header),
      Ast.Call ("max",
        [{ desc = Ast.Call ("min", [subtracted; cap]); _ };
         { desc = Ast.IntLit 0L; _ }])
      when is_parameter info 0 reported && is_local info raw_stmt subtracted &&
           Option.fold ~none:false ~some:(fun hi -> hi <= 2147483648) report_bound ->
        (match dma_constant cap, dma_constant header with
         | Some cap, Some header
           when cap >= 0L && cap <= 65535L && header >= 0L && header <= 65535L ->
             Some header
         | _ -> None)
    | _ -> None in
  let length_binding (prefix : Ast.stmt list) =
    let cast (statement : Ast.stmt) = match statement.desc with
      | Ast.Let (false, _, _, Some { desc = Ast.Cast (Ast.TypeU16, observed); _ }, _) ->
          Some observed
      | _ -> None in
    match prefix with
    | [length] ->
        Option.bind (cast length) (fun observed ->
          if zero_origin observed then Some (length, 0L) else None)
    | [({ desc = Ast.Let (false, _, Some Ast.TypeI32, Some raw, _); _ } as raw_stmt);
       ({ desc = Ast.Let (false, _, _, Some clip, _); _ } as clipped); length] ->
        Option.bind (cast length) (fun value ->
          if is_local info clipped value then
            Option.map (fun origin -> length, origin) (clipped_origin raw clip raw_stmt)
          else None)
    | _ -> None in
  match f.body with
  | ({ desc = Ast.Let (false, _, _, Some
      ({ desc = Ast.Call (_, [posted; witness]); _ } as transition), _); _ } as pkt) :: rest
    when is_parameter info 2 posted && is_parameter info 3 witness ->
      (match List.rev rest with
       | { Ast.desc = Ast.Return (Some returned); _ } ::
         ({ desc = Ast.Let (_, _, _, Some
             ({ desc = Ast.StructLit values; _ } as literal), _); _ } as held) :: prefix
         when is_local info held returned && List.length fields = List.length values ->
           Option.bind (length_binding (List.rev prefix)) (fun (length, origin) ->
             let values = List.combine (List.map fst fields) values in
             match List.assoc_opt buffer values, List.assoc_opt extent values with
             | Some b, Some n when is_local info pkt b && is_local info length n ->
                 Some (literal.Ast.loc, transition, origin)
             | _ -> None)
       | _ -> None)
  | _ -> None
