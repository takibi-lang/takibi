(* GitHub issue #1669 (D57): `#[expect(<lint>, reason = "...")]`.

   A lint is a static rule the compiler checks on every program. A site the
   rule would reject is accepted only inside the span of an `expect` naming
   that lint: the statement it precedes (nested blocks included), the
   function it precedes, or, for `#![expect(...)]` before a file's first
   item, the whole file. An `expect` whose span holds no such site is itself
   an error, so a reason cannot outlive the code it explained.

   The registry of lint names is closed: an unknown name, a key other than
   `reason`, or a blank reason is a parse error. The check runs once per
   file when the parser reaches its end (finish_file), on the parsed items,
   before any later pass rewrites them.

   Lints:
   - fd_number: a descriptor name (`fd`, or a variable or field whose name
     ends in `_fd`) compared with `==`/`!=` to 0, 1 or 2. The terminal is
     recognised by the object a descriptor names, never by its number, so a
     dup of it behaves as it does (GitHub issues #902, #1222).
   - unbounded_poll: a `while` whose condition or body names
     WORKLOAD_PROGRESS_SYSCALL (an EL0 fixture asking the kernel for a
     verdict or a turn) and does not count: no `n = n + 1` (or `n += 1`)
     in its body with `n < BOUND` or `n >= BOUND` in its condition or
     body, BOUND an UPPER_CASE name. A lost report then stalls the boot
     with no line naming the fixture (GitHub issues #841, #843, #844).
   - silent_poll_end: such a counted loop whose exhaustion names no
     failure: neither an `if (n >= BOUND)` in the body nor an `if` right
     after the loop has, in its then-block, a call with a bs"..." literal
     argument (GitHub issue #904).
   - peer_window_clock: `let mut w = peer_tick_window_policy(peer, ...)`
     whose statements up to `peer_tick_window_end(w)` load an atomic word
     (atomic_word_load, other than an `armed` stop flag) that is not that
     peer's own (`x[peer]`), outside a `for peer: usize in N..<KERNEL_MAX_CORES`
     loop. A window is bounded by ONE core's ticks; an all-peers count
     waited on one peer's clock times out for a later, still masked peer
     (GitHub issues #756, #860, #899).
   - wall_clock_hold: a `while` whose condition reads the wall clock
     (counter_read, counter_read_ordered, read_cntpct, wall_hold_open),
     or whose body leaves it (return, break) from an `if` whose condition
     reads it (GitHub issue #1877).
     A rendezvous between cores waits on a PeerTickWindow, bounded by the
     peer's own ticks; a wall-clock bound is right only for a deliberate
     hold or a device timeout, and says so (GitHub issues #756, #848, #859).
   - peer_window_bound: a `return` in peer_tick_window_open whose value
     lacks `kernel_tick_count_of(window.peer) - window.ticks_start.value <
     window.tick_budget.ticks`, the bound every PeerTickWindow wait relies
     on. A race-window overlay that weakens it on purpose says so.
   - fixed_core (whole program): a core identity -- a value of a
     KERNEL_MAX_CORES-bounded refinement type -- compared with `==`/`!=` to an
     integer literal. Every core's role should be as equal as possible;
     where one core stays special the reason is recorded, and kernel/
     CONCURRENCY.md "Core roles" is its inventory (GitHub issue #775). The
     identity is recognised by type (#1682, D72).
   - unreleased_pool (whole program, checked by the driver after every
     file is parsed, D59): a global `let mut p: RegionPool(T);` that no
     function calling region_free or region_retire names, neither as `&p`
     nor through T in RegionPoolGuard/RegionSlot/RegionPin/RegionPinned/
     RegionTake/RegionRetire/RegionReleaseSlot(T). Every record such a pool
     hands out is kept for the life of the kernel (GitHub issue #414). *)

open Ast

let registry =
  [ "fd_number"; "unbounded_poll"; "silent_poll_end"; "peer_window_clock";
    "wall_clock_hold"; "peer_window_bound"; "fixed_core"; "unreleased_pool" ]

(* Lints that need the whole program rather than one file; finish_file
   keeps their spans for check_program. *)
let program_lints = [ "unreleased_pool"; "fixed_core" ]

type attribute = { lint : string; reason : string; at : loc }

type span = {
  attr : attribute;
  file : string;
  first : int;  (* pos_cnum, inclusive *)
  last : int;   (* pos_cnum, inclusive; max_int for a whole file *)
}

(* The spans recorded while the current file is parsed. *)
let pending : span list ref = ref []

(* Spans of program_lints from every file parsed so far. *)
let program_spans : span list ref = ref []

let reset () = pending := []; program_spans := []

let attribute at keyword lint key reason =
  let fail message = raise (Types.TypeError (at, message)) in
  if keyword <> "expect" then
    fail (Printf.sprintf "unknown attribute '%s'; the only attribute is expect(<lint>, reason = \"...\")" keyword);
  if not (List.mem lint registry) then
    fail (Printf.sprintf "unknown lint '%s' in #[expect]; known lints: %s"
            lint (String.concat ", " registry));
  if key <> "reason" then
    fail (Printf.sprintf "#[expect(%s, ...)] takes `reason = \"...\"`, not '%s'" lint key);
  if String.trim reason = "" then
    fail (Printf.sprintf "#[expect(%s, ...)] needs a non-empty reason: an exemption is a reviewed claim" lint);
  { lint; reason; at }

let record attr (first : loc) (last : loc) =
  pending := { attr; file = Ast.source_file_of_loc first;
               first = first.Lexing.pos_cnum; last = last.Lexing.pos_cnum } :: !pending

let record_file attr (_ : loc) =
  pending := { attr; file = Ast.source_file_of_loc attr.at; first = 0; last = max_int } :: !pending

(* --- fd_number --- *)

let descriptor_name name = name = "fd" || (String.length name > 3 && String.ends_with ~suffix:"_fd" name)

let is_descriptor (e : expr) = match e.desc with
  | Var n | FieldGet (_, n) -> descriptor_name n
  | _ -> false

let is_standard (e : expr) = match e.desc with
  | IntLit (0L | 1L | 2L) -> true
  | _ -> false

let fd_number_sites (items : toplevel list) : expr list =
  let found = ref [] in
  let visit (e : expr) = match e.desc with
    | BinOp ((Eq | Ne), a, b)
      when (is_descriptor a && is_standard b) || (is_standard a && is_descriptor b) ->
        found := e :: !found
    | _ -> () in
  List.iter (function
    | FuncDef f -> List.iter (Cas_load_rule.iter_stmt visit) f.body
    | ConstDef (_, _, e, _) -> Cas_load_rule.iter_expr visit e
    | LetDef (_, _, Some e, _, _, _, _) -> Cas_load_rule.iter_expr visit e
    | _ -> ()) items;
  List.rev !found

(* --- fixed_core --- *)

(* GitHub issue #1682 (D72): a core identity is a value whose type is a
   refinement bounded by the KERNEL_MAX_CORES constant -- `{0..<
   KERNEL_MAX_CORES as usize}`, the type cpu_id() returns. The parser keeps
   the bound's constant name (TypeRefined's fourth field), so an integer
   that merely equals the core count today is not a core. D66 matched names
   (cpu, core, raw_cpu, current_cpu) until every core id carried the type;
   the names are retired, so a variable is a core by its type alone. *)
let core_bound = "KERNEL_MAX_CORES"

let is_core_type (t : type_expr) = match strip_singleton t with
  | TypeRefined (_, _, _, Some n) -> n = core_bound
  | _ -> false


(* What the whole program says about core identities: the functions
   returning one and the struct fields holding one. Fields are matched by
   name, as the lint sees no receiver types. *)
type core_env = { core_fns : string list; core_fields : string list }

let core_env (items : toplevel list) =
  List.fold_left (fun env -> function
    | FuncDef f when Option.fold ~none:false ~some:is_core_type f.ret_type ->
        { env with core_fns = f.name :: env.core_fns }
    | StructDef (_, fields, _, _, _, _) ->
        { env with core_fields =
            List.filter_map (fun (n, t) -> if is_core_type t then Some n else None) fields
            @ env.core_fields }
    | _ -> env) { core_fns = [ "cpu_id" ]; core_fields = [] } items

(* [locals] are the function's variables of a core type. *)
let core_identity env locals (e : expr) = match e.desc with
  | Call (f, _) -> List.mem f env.core_fns
  | Var v -> List.mem v locals
  | FieldGet (_, f) -> List.mem f env.core_fields
  | Cast (t, _) -> is_core_type t
  | _ -> false

(* The variables of [f] holding a core identity: parameters and lets
   annotated with a core type, and un-annotated lets initialised from a
   core identity, to a fixed point. *)
let core_locals env (f : func) =
  let lets = ref [] in
  let rec stmt (s : stmt) = match s.desc with
    | Let (_, n, t, init, _) -> lets := (n, t, init) :: !lets
    | Block b | UnsafeBlock b | While (_, b) | For (_, _, _, _, b) | ForEach (_, _, b) ->
        List.iter stmt b
    | If (_, t, el) -> List.iter stmt t; List.iter stmt el
    | Match (_, arms) | LetMatch (_, _, _, _, arms) ->
        List.iter (fun a -> List.iter stmt (Cas_load_rule.arm_body a)) arms
    | _ -> () in
  List.iter stmt f.body;
  let typed = List.filter_map (fun (n, t) ->
    match t with Some t when is_core_type t -> Some n | _ -> None) f.params
    @ List.filter_map (fun (n, t, _) ->
        match t with Some t when is_core_type t -> Some n | _ -> None) !lets in
  let rec grow locals =
    let more = List.filter_map (fun (n, t, init) -> match t, init with
      | None, Some e when not (List.mem n locals) && core_identity env locals e -> Some n
      | _ -> None) !lets in
    if more = [] then locals else grow (more @ locals) in
  grow typed

let is_int_lit (e : expr) = match e.desc with IntLit _ -> true | _ -> false

let fixed_core_sites (items : toplevel list) : loc list =
  let env = core_env items in
  let found = ref [] in
  let visit locals (e : expr) = match e.desc with
    | BinOp ((Eq | Ne), a, b)
      when (core_identity env locals a && is_int_lit b)
        || (is_int_lit a && core_identity env locals b) ->
        found := e.loc :: !found
    | _ -> () in
  List.iter (function
    | FuncDef f ->
        let locals = core_locals env f in
        List.iter (Cas_load_rule.iter_stmt (visit locals)) f.body
    | ConstDef (_, _, e, _) -> Cas_load_rule.iter_expr (visit []) e
    | LetDef (_, _, Some e, _, _, _, _) -> Cas_load_rule.iter_expr (visit []) e
    | _ -> ()) items;
  List.rev !found

(* --- unbounded_poll / silent_poll_end --- *)

let progress_syscall = "WORKLOAD_PROGRESS_SYSCALL"

let bound_name n =
  n <> "" && (match n.[0] with 'A' .. 'Z' -> true | _ -> false)
  && String.for_all (function 'A' .. 'Z' | '0' .. '9' | '_' -> true | _ -> false) n

let exprs_of_stmts stmts =
  let acc = ref [] in
  List.iter (Cas_load_rule.iter_stmt (fun e -> acc := e :: !acc)) stmts;
  !acc

let mentions_syscall cond body =
  List.exists (fun (e : expr) -> match e.desc with Var n -> n = progress_syscall | _ -> false)
    (exprs_of_stmts ({ desc = Expr cond; loc = cond.loc } :: body))

(* Counter names: `n = n + 1` (also spelled `n += 1`) in the body. *)
let counters body =
  List.filter_map (fun (e : expr) -> match e.desc with
    | Assign ({ desc = Var n; _ }, { desc = BinOp (Add, { desc = Var m; _ }, { desc = IntLit 1L; _ }); _ })
      when n = m -> Some n
    | _ -> None) (exprs_of_stmts body)

let bound_test ops n (e : expr) = match e.desc with
  | BinOp (op, { desc = Var a; _ }, { desc = Var b; _ }) -> List.mem op ops && a = n && bound_name b
  | _ -> false

let counted_by cond body =
  let all = exprs_of_stmts ({ desc = Expr cond; loc = cond.loc } :: body) in
  List.filter (fun n -> List.exists (bound_test [ Lt; Ge ] n) all) (counters body)

let says_bytes stmts =
  List.exists (fun (e : expr) -> match e.desc with
    | Call (_, args) -> List.exists (fun (a : expr) -> match a.desc with ByteSliceLit _ -> true | _ -> false) args
    | _ -> false) (exprs_of_stmts stmts)

let rec ifs_in stmts =
  List.concat_map (fun (s : stmt) -> match s.desc with
    | If (c, t, e) -> (c, t) :: ifs_in t @ ifs_in e
    | Block b | UnsafeBlock b | While (_, b) | For (_, _, _, _, b) | ForEach (_, _, b) -> ifs_in b
    | Match (_, arms) | LetMatch (_, _, _, _, arms) ->
        List.concat_map (fun a -> ifs_in (Cas_load_rule.arm_body a)) arms
    | _ -> []) stmts

let names_failure names body next =
  List.exists (fun (c, t) -> List.exists (fun n -> bound_test [ Ge ] n c) names && says_bytes t) (ifs_in body)
  || (match next with
      | Some { desc = If (_, t, _); _ } -> says_bytes t
      | _ -> false)

(* (lint, loc) for every poll loop either rule rejects. *)
let poll_sites (items : toplevel list) =
  let found = ref [] in
  let rec list stmts = match stmts with
    | [] -> ()
    | (s : stmt) :: rest ->
        (match s.desc with
         | While (c, b) when mentions_syscall c b ->
             (match counted_by c b with
              | [] -> found := ("unbounded_poll", s.loc) :: !found
              | names ->
                  let next = match rest with n :: _ -> Some n | [] -> None in
                  if not (names_failure names b next) then
                    found := ("silent_poll_end", s.loc) :: !found)
         | _ -> ());
        inner s; list rest
  and inner (s : stmt) = match s.desc with
    | Block b | UnsafeBlock b | While (_, b) | For (_, _, _, _, b) | ForEach (_, _, b) -> list b
    | If (_, t, e) -> list t; list e
    | Match (_, arms) | LetMatch (_, _, _, _, arms) ->
        List.iter (fun a -> list (Cas_load_rule.arm_body a)) arms
    | _ -> () in
  List.iter (function FuncDef f -> list f.body | _ -> ()) items;
  List.rev !found

(* --- peer_window_clock --- *)

let window_sites (items : toplevel list) : loc list =
  let found = ref [] in
  let shown (e : expr) = show_expr e in
  let calls_end w (s : stmt) =
    List.exists (fun (e : expr) -> match e.desc with
      | Call ("peer_tick_window_end", [ { desc = Var v; _ } ]) -> v = w
      | _ -> false) (exprs_of_stmts [ s ]) in
  let indexes_by peer (e : expr) =
    let key = shown peer in
    let hit = ref false in
    Cas_load_rule.iter_expr (fun (x : expr) -> match x.desc with
      | Index (_, i) when shown i = key -> hit := true
      | _ -> ()) e;
    !hit in
  let check_window peers peer w (rest : stmt list) =
    let rec upto acc = function
      | [] -> None
      | s :: tl -> if calls_end w s then Some (List.rev (s :: acc)) else upto (s :: acc) tl in
    match upto [] rest with
    | None -> true
    | Some region ->
        let loads = List.filter_map (fun (e : expr) -> match e.desc with
          | Call (("atomic_word_load" | "atomic_word_load_relaxed"), [ arg ]) when not (Text_search.contains (shown arg) "armed") -> Some arg
          | _ -> None) (exprs_of_stmts region) in
        loads = [] || List.for_all (indexes_by peer) loads
        || (match peer.desc with Var v -> List.mem v peers | _ -> false) in
  let rec list peers stmts = match stmts with
    | [] -> ()
    | (s : stmt) :: rest ->
        (match s.desc with
         | Let (true, w, _, Some { desc = Call ("peer_tick_window_policy", peer :: _); _ }, _) ->
             if not (check_window peers peer w rest) then found := s.loc :: !found
         | _ -> ());
        inner peers s; list peers rest
  and inner peers (s : stmt) = match s.desc with
    | For (v, _, _, { desc = Var "KERNEL_MAX_CORES"; _ }, b) -> list (v :: peers) b
    | Block b | UnsafeBlock b | While (_, b) | For (_, _, _, _, b) | ForEach (_, _, b) -> list peers b
    | If (_, t, e) -> list peers t; list peers e
    | Match (_, arms) | LetMatch (_, _, _, _, arms) ->
        List.iter (fun a -> list peers (Cas_load_rule.arm_body a)) arms
    | _ -> () in
  List.iter (function FuncDef f -> list [] f.body | _ -> ()) items;
  List.rev !found

(* --- wall_clock_hold --- *)

let clock_reads = [ "counter_read"; "counter_read_ordered"; "read_cntpct"; "wall_hold_open" ]

let reads_clock (c : expr) =
  let reads = ref false in
  Cas_load_rule.iter_expr (fun (e : expr) -> match e.desc with
    | Call (n, _) when List.mem n clock_reads -> reads := true
    | _ -> ()) c;
  !reads

(* GitHub issue #1877: `while (p) { if (counter_read() - s >= d) { return; } }`
   is the same wall-clock wait as a clock read in the condition. An `if`
   directly in the loop body whose condition reads the clock and whose
   then-block returns or breaks. *)
let exits_on_clock (body : stmt list) =
  let rec exits stmts = List.exists (fun (s : stmt) -> match s.desc with
    | Return _ | Break -> true
    | Block b | UnsafeBlock b -> exits b
    | _ -> false) stmts in
  List.exists (fun (s : stmt) -> match s.desc with
    | If (c, t, _) -> reads_clock c && exits t
    | _ -> false) body

let wall_sites (items : toplevel list) : loc list =
  let found = ref [] in
  let rec list stmts = List.iter (fun (s : stmt) ->
    (match s.desc with
     | While (c, body) ->
         if reads_clock c || exits_on_clock body then found := s.loc :: !found
     | _ -> ());
    match s.desc with
    | Block b | UnsafeBlock b | While (_, b) | For (_, _, _, _, b) | ForEach (_, _, b) -> list b
    | If (_, t, e) -> list t; list e
    | Match (_, arms) | LetMatch (_, _, _, _, arms) ->
        List.iter (fun a -> list (Cas_load_rule.arm_body a)) arms
    | _ -> ()) stmts in
  List.iter (function FuncDef f -> list f.body | _ -> ()) items;
  List.rev !found

(* Returns of peer_tick_window_open that lack its peer-tick bound. *)
let window_bound_sites (items : toplevel list) : loc list =
  let field base name (e : expr) = match e.desc with
    | FieldGet (b, n) -> n = name && base b
    | _ -> false in
  let window (e : expr) = match e.desc with Var "window" -> true | _ -> false in
  let bound (e : expr) = match e.desc with
    | BinOp (Lt, { desc = BinOp (Sub, { desc = Call ("kernel_tick_count_of", [ peer ]); _ }, start); _ }, budget) ->
        field window "peer" peer && field (field window "ticks_start") "value" start
        && field (field window "tick_budget") "ticks" budget
    | _ -> false in
  let found = ref [] in
  let rec list stmts = List.iter (fun (s : stmt) -> match s.desc with
    | Return (Some e) ->
        let has = ref false in
        Cas_load_rule.iter_expr (fun x -> if bound x then has := true) e;
        if not !has then found := s.loc :: !found
    | Block b | UnsafeBlock b | While (_, b) | For (_, _, _, _, b) | ForEach (_, _, b) -> list b
    | If (_, t, e) -> list t; list e
    | Match (_, arms) | LetMatch (_, _, _, _, arms) ->
        List.iter (fun a -> list (Cas_load_rule.arm_body a)) arms
    | _ -> ()) stmts in
  List.iter (function
    | FuncDef f when f.name = "peer_tick_window_open" -> list f.body
    | _ -> ()) items;
  List.rev !found

let message lint = match lint with
  | "fd_number" ->
      "compares a descriptor with a standard number (0, 1 or 2); ask what the \
       descriptor names (kernel_syscall_terminal_is_open(fd)) instead (#902, \
       #1222), or state why with #[expect(fd_number, reason = \"...\")]"
  | "unbounded_poll" ->
      "a loop polls WORKLOAD_PROGRESS_SYSCALL with no count bound: count it \
       (n = n + 1 with n < BOUND or n >= BOUND, BOUND an UPPER_CASE name) so a \
       lost report ends it (#844), or state what ends it with \
       #[expect(unbounded_poll, reason = \"...\")]"
  | "silent_poll_end" ->
      "a counted WORKLOAD_PROGRESS_SYSCALL poll ends silently at its bound: \
       name the failure with a bs\"...\" call in an `if (n >= BOUND)` branch \
       or in an `if` right after the loop (#904), or state why a quiet end is \
       right with #[expect(silent_poll_end, reason = \"...\")]"
  | "peer_window_clock" ->
      "this peer tick window waits on an atomic word that is not its peer's \
       own, outside a per-peer `for peer: usize in N..<KERNEL_MAX_CORES` loop: \
       one core's ticks then bound a wait on every peer (#756, #899); open one \
       window per peer, wait on the peer's own word, or state why this clock \
       bounds the wait with #[expect(peer_window_clock, reason = \"...\")]"
  | "wall_clock_hold" ->
      "a loop waits on the wall clock: a rendezvous between cores waits on a \
       PeerTickWindow (#756, #848); a deliberate hold or a device timeout \
       states why with #[expect(wall_clock_hold, reason = \"...\")]"
  | "peer_window_bound" ->
      "peer_tick_window_open lost its peer-tick bound: it must test \
       kernel_tick_count_of(window.peer) - window.ticks_start.value < \
       window.tick_budget.ticks, the bound every PeerTickWindow wait relies on"
  | "fixed_core" ->
      "names a fixed core: make the behaviour the same on every core, or state \
       why this core is special with #[expect(fixed_core, reason = \"...\")] \
       and add the site to \"Core roles\" in kernel/CONCURRENCY.md (#775)"
  | _ -> assert false

let sites lint items : loc list = match lint with
  | "fd_number" -> List.map (fun (e : expr) -> e.loc) (fd_number_sites items)
  | "peer_window_clock" -> window_sites items
  | "wall_clock_hold" -> wall_sites items
  | "peer_window_bound" -> window_bound_sites items
  | _ -> List.filter_map (fun (l, loc) -> if l = lint then Some loc else None) (poll_sites items)

let covers span (loc : loc) =
  let c = loc.Lexing.pos_cnum in
  span.first <= c && c <= span.last

let finish_file (items : toplevel list) =
  let spans = !pending in
  pending := [];
  program_spans := List.filter (fun s -> List.mem s.attr.lint program_lints) spans @ !program_spans;
  List.iter (fun lint ->
    let mine = List.filter (fun s -> s.attr.lint = lint) spans in
    let found = sites lint items in
    List.iter (fun loc ->
      if not (List.exists (fun s -> covers s loc) mine) then
        raise (Types.TypeError (loc, message lint))) found;
    List.iter (fun s ->
      if not (List.exists (covers s) found) then
        raise (Types.TypeError (s.attr.at, Printf.sprintf
          "#[expect(%s)] covers no site the lint would reject; delete it (reason was: %s)"
          lint s.attr.reason))) (List.rev mine))
    (List.filter (fun l -> not (List.mem l program_lints)) registry)

(* --- unreleased_pool --- *)

let release_types =
  [ "RegionPoolGuard__"; "RegionSlot__"; "RegionPin__"; "RegionPinned__";
    "RegionTake__"; "RegionRetire__"; "RegionReleaseSlot__" ]

let ident_char = function 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '_' -> true | _ -> false

(* Every T in text after one of [prefixes]: the element types a function's
   signature and body name through RegionPool types. *)
(* The identifier at [i] in [text], or None. *)
let ident_at text i =
  let n = String.length text in
  let j = ref i in
  while !j < n && ident_char text.[!j] do incr j done;
  if !j > i then Some (String.sub text i (!j - i)) else None

(* Every identifier right after an occurrence of [prefix] in [text] that
   does not continue an identifier; [after] maps an occurrence's end to
   where the identifier starts (None skips it). *)
let names_after ?(whole_word = true) ?(after = fun k -> Some k) prefix text =
  let rec go i acc =
    let k = Text_search.find_sub text i prefix in
    if k < 0 then acc
    else
      let fresh = not whole_word || k = 0 || not (ident_char text.[k - 1]) in
      let acc = match fresh, after (k + String.length prefix) with
        | true, Some start ->
            (match ident_at text start with Some id -> id :: acc | None -> acc)
        | _ -> acc in
      go (k + 1) acc in
  go 0 []

(* Every T in text after one of [prefixes]: the element types a function's
   signature and body name through RegionPool types. *)
let element_types prefixes text =
  List.concat_map (fun prefix -> names_after prefix text) prefixes

(* The element types named through the release types, in both spellings
   the parser produces: `RegionSlot(T)[b, k]` becomes the mangled
   TypeIndexed name RegionSlot__T, and a bare `RegionPoolGuard(T)` stays
   TypeGenericInst ("RegionPoolGuard", [TypeNamed "T"]). Read from the
   printed function so every type position (signature, let, cast) counts. *)
let release_elements text =
  let named = "TypeNamed \"" in
  let generic = List.concat_map (fun mangled ->
    let base = String.sub mangled 0 (String.length mangled - 2) in
    let opener = "\"" ^ base ^ "\", [" in
    names_after ~whole_word:false opener text ~after:(fun k ->
      let t = Text_search.find_sub text k named in
      if t >= 0 && t - k <= 20 then Some (t + String.length named) else None))
    release_types in
  generic @ element_types release_types text

let pool_element = function
  | TypeNamed n when String.starts_with ~prefix:"RegionPool__" n ->
      Some (String.sub n 12 (String.length n - 12))
  | _ -> None

let releases (f : func) =
  let calls = ref false and named = ref [] in
  List.iter (Cas_load_rule.iter_stmt (fun (e : expr) -> match e.desc with
    | Call (("region_free" | "region_retire"), _) -> calls := true
    | AddrOf { desc = Var n; _ } -> named := n :: !named
    | _ -> ())) f.body;
  if !calls then Some (release_elements (show_func f), !named) else None

(* Errors for lint fixed_core, over the parsed program: a core identity's
   type can come from another file (cpu_id is declared in a platform
   boot.tkb), so the lint runs once every file is parsed (#1682). *)
let check_fixed_core (prog : toplevel list) : (loc * string) list =
  let spans = List.filter (fun s -> s.attr.lint = "fixed_core") !program_spans in
  let in_span s loc = s.file = Ast.source_file_of_loc loc && covers s loc in
  let sites = fixed_core_sites prog in
  let uncovered = List.filter_map (fun loc ->
    if List.exists (fun s -> in_span s loc) spans then None
    else Some (loc, message "fixed_core")) sites in
  let stale = List.filter_map (fun s ->
    if List.exists (in_span s) sites then None
    else Some (s.attr.at, Printf.sprintf
      "#[expect(fixed_core)] covers no site the lint would reject; delete it (reason was: %s)"
      s.attr.reason)) spans in
  uncovered @ stale

(* Errors for lints unreleased_pool and fixed_core, over the parsed program. *)
let check_program (prog : toplevel list) : (loc * string) list =
  let user = List.filter (function
    | FuncDef f -> Ast.source_file_of_loc f.def_loc <> Ast.builtin_region_file
    | LetDef (_, _, _, _, _, _, loc) -> Ast.source_file_of_loc loc <> Ast.builtin_region_file
    | _ -> false) prog in
  let types, names = List.fold_left (fun (ts, ns) -> function
    | FuncDef f -> (match releases f with Some (t, n) -> (t @ ts, n @ ns) | None -> (ts, ns))
    | _ -> (ts, ns)) ([], []) user in
  let spans = List.filter (fun s -> s.attr.lint = "unreleased_pool") !program_spans in
  let covered loc = List.filter (fun s ->
    s.file = Ast.source_file_of_loc loc && covers s loc) spans in
  let sites = List.filter_map (function
    | LetDef (name, Some ty, _, _, true, _, loc) ->
        (match pool_element ty with
         | Some t when not (List.mem t types || List.mem name names) -> Some (name, t, loc)
         | _ -> None)
    | _ -> None) user in
  let uncovered = List.filter_map (fun (name, t, loc) ->
    if covered loc = [] then Some (loc, Printf.sprintf
      "pool '%s' (RegionPool(%s)) has no region_free or region_retire naming it or \
       its element type: every record it hands out is kept for the life of the \
       program (#414); give it a release path, or state why with \
       #[expect(unreleased_pool, reason = \"...\")]" name t)
    else None) sites in
  let stale = List.filter_map (fun s ->
    if List.exists (fun (_, _, loc) -> s.file = Ast.source_file_of_loc loc && covers s loc) sites
    then None
    else Some (s.attr.at, Printf.sprintf
      "#[expect(unreleased_pool)] covers no pool without a release path; delete it (reason was: %s)"
      s.attr.reason)) spans in
  uncovered @ stale @ check_fixed_core prog
