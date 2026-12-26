(* GitHub issue #637 stage 3, step A: register blocks. `io struct Name
   { f: u32 at 0x18; ... }` is laid out at the declared offsets, with the
   gaps filled by reserved byte arrays, and every access to its fields is
   volatile. The parser records the names here. *)

let structs : (string, unit) Hashtbl.t = Hashtbl.create 8

(* GitHub issue #2494: a register may have the type of a plain struct whose
   only field is one private u32. The private field makes a value something
   that only the struct's own file can build, so a register that takes a DMA
   address refuses a number and another bus's address. *)
let words : (string, [ `Plain | `Word ]) Hashtbl.t = Hashtbl.create 4

(* `struct Name` without a modifier begins; its fields are not known yet. *)
let begin_plain name = Hashtbl.replace words name `Plain

let finish_struct name fields private_fields =
  match Hashtbl.find_opt words name, fields with
  | Some `Plain, [ (field, Ast.TypeU32) ]
    when private_fields = [ field ]
         && Guarded_registry.lock_of name field = None ->
      Hashtbl.replace words name `Word
  | _ -> Hashtbl.remove words name

let is_word name = Hashtbl.find_opt words name = Some `Word

let reset () = Hashtbl.reset structs; Hashtbl.reset words
let mark name = Hashtbl.replace structs name ()
let is_io name = Hashtbl.mem structs name

(* Size and alignment of a register field's type, known at parse time:
   fixed-width integers and arrays of them. *)
let rec integer_size_align (t : Ast.type_expr) =
  match t with
  | Ast.TypeU8 | Ast.TypeI8 -> Some (1, 1)
  | Ast.TypeU16 | Ast.TypeI16 -> Some (2, 2)
  | Ast.TypeU32 | Ast.TypeI32 -> Some (4, 4)
  | Ast.TypeU64 | Ast.TypeI64 | Ast.TypeUsize -> Some (8, 8)
  | Ast.TypeArray (elem, n) ->
      Option.map (fun (s, a) -> (s * n, a)) (integer_size_align elem)
  | _ -> None

let size_align (t : Ast.type_expr) =
  match t with
  | Ast.TypeNamed name when is_word name -> Some (4, 4)
  | _ -> integer_size_align t

(* Lay the fields out at their offsets: sorted, each naturally aligned, no
   overlap, gaps as `__io_gap<n>: [u8; k]`. Errors name the field. *)
let layout (fields : (string * Ast.type_expr * int) list) =
  let sorted = List.stable_sort (fun (_, _, a) (_, _, b) -> compare a b) fields in
  let gap = ref 0 in
  let rec go cursor acc = function
    | [] -> Ok (List.rev acc)
    | (name, ty, offset) :: rest ->
        (match size_align ty with
         | None -> Error (Printf.sprintf
             "io struct field '%s' must be a fixed-width integer or an array of them, \
              or a plain struct declared before it whose only field is one private u32"
             name)
         | Some (size, align) ->
             if offset mod align <> 0 then
               Error (Printf.sprintf
                 "io struct field '%s' at 0x%x is not %d-byte aligned" name offset align)
             else if offset < cursor then
               Error (Printf.sprintf
                 "io struct field '%s' at 0x%x overlaps the field before it (which ends at 0x%x)"
                 name offset cursor)
             else
               let acc =
                 if offset > cursor then begin
                   incr gap;
                   (Printf.sprintf "__io_gap%d" !gap,
                    Ast.TypeArray (Ast.TypeU8, offset - cursor)) :: acc
                 end else acc
               in
               go (offset + size) ((name, ty) :: acc) rest)
  in
  go 0 [] sorted
