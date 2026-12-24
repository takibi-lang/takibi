(* GitHub issue #131 slice 3 / #686: a field declared
   `private f: T guarded_by(L);` is serialized by the lock L. The parser
   records the declaration here; the checker asks for it at each access and
   requires the guard's index to be the address of L. Field level, like
   Clang's GUARDED_BY: the declaration claims only the field it is written on.

   L is a global, or a field of the same struct (GitHub issue #2135): a lock
   that lies beside the data it protects. *)

type lock =
  | Global of string
  | Own_field of string   (* of the struct that has the guarded field *)

let fields : (string * string, lock) Hashtbl.t = Hashtbl.create 4
let pending : (string * string) list ref = ref []

let reset () =
  Hashtbl.reset fields;
  pending := []

let note field lock = pending := (field, lock) :: !pending

(* A plain struct's declaration completes: its pending fields are its own. *)
let finish name all_fields =
  List.iter (fun (field, lock) ->
    Hashtbl.replace fields (name, field)
      (if List.mem lock all_fields then Own_field lock else Global lock))
    !pending;
  pending := []

(* Any other struct form: the modifier is not accepted there. *)
let take_pending () =
  let p = !pending in
  pending := [];
  p

(* An instance of a generic struct has the declarations of its template. *)
let instantiate ~template name all_fields =
  List.iter (fun field ->
    Option.iter (Hashtbl.replace fields (name, field))
      (Hashtbl.find_opt fields (template, field))) all_fields

let lock_of name field = Hashtbl.find_opt fields (name, field)

let lock_name = function Global l | Own_field l -> l
