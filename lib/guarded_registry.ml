(* GitHub issue #131 slice 3 / #686: a field declared
   `private f: T guarded_by(L);` is serialized by the lock L. The parser
   records the declaration here; the checker asks for it at each access and
   requires the guard's index to be the address of L. Field level, like
   Clang's GUARDED_BY: the declaration claims only the field it is written on.

   L is a global, or a field of the same struct (GitHub issue #2135): a lock
   that lies beside the data it protects.

   Or the clause names types of authorities,
   `guarded_by(ProcessCurrent[self, phase], ScheduledProcessOwner[self])`
   (GitHub issue #2135): no lock protects the field, one of these values
   does, the one whose index at `self` is the index of the reference that
   reaches the struct.

   A guard's type may say which lock its guards hold (GitHub issue #2509):
   `linear struct G[c: addr] guards(S.lock)`. The index of a G is then the
   address of the S, and not of its lock. *)

(* One type of the list: its name and the written indices, one of which is
   `self`. The others only bind. *)
type authority = { kind : string; args : string list; named_at : Ast.loc }

type lock =
  | Global of string
  | Own_field of string   (* of the struct that has the guarded field *)
  | Authorities of authority list

(* What the parser read between the parentheses. *)
type written_clause = Lock_name of string | Authority_types of authority list

let fields : (string * string, lock) Hashtbl.t = Hashtbl.create 4
let pending : (string * written_clause) list ref = ref []

(* Each plain struct and generic template that the parser completed: its
   fields, the private ones among them, and where it stands. *)
type record = { names : string list; hidden : string list; at : Ast.loc }
let records : (string, record) Hashtbl.t = Hashtbl.create 64
(* An instance of a generic struct -> its template. *)
let templates : (string, string) Hashtbl.t = Hashtbl.create 16

(* A guard's type -> the struct and the field of `guards(S.lock)`. *)
type clause = { of_struct : string; lock_field : string; written : Ast.loc }
let clauses : (string, clause) Hashtbl.t = Hashtbl.create 8

(* The owner and witness types whose declaration says `outlives_guard` (GitHub
   issue #2140): a value of one is good after the guard that it was made under.
   Without the word it ends with that hold of the lock. *)
let outlivers : (string, unit) Hashtbl.t = Hashtbl.create 32

let reset () =
  Hashtbl.reset outlivers;
  Hashtbl.reset fields;
  Hashtbl.reset records;
  Hashtbl.reset templates;
  Hashtbl.reset clauses;
  pending := []

let note field clause = pending := (field, clause) :: !pending

(* A plain struct's declaration completes: its pending fields are its own. *)
let finish ~at ~hidden name all_fields =
  Hashtbl.replace records name { names = all_fields; hidden; at };
  List.iter (fun (field, clause) ->
    Hashtbl.replace fields (name, field)
      (match clause with
       | Lock_name lock ->
           if List.mem lock all_fields then Own_field lock else Global lock
       | Authority_types authorities -> Authorities authorities))
    !pending;
  pending := []

(* Any other struct form: the modifier is not accepted there. *)
let take_pending () =
  let p = !pending in
  pending := [];
  p

(* An instance of a generic struct has the declarations of its template. *)
let instantiate ~template name all_fields =
  Hashtbl.replace templates name template;
  List.iter (fun field ->
    Option.iter (Hashtbl.replace fields (name, field))
      (Hashtbl.find_opt fields (template, field))) all_fields

let lock_of name field = Hashtbl.find_opt fields (name, field)

(* As a message names what protects a field. *)
let lock_name = function
  | Global l | Own_field l -> l
  | Authorities authorities ->
      String.concat ", " (List.map (fun a -> a.kind) authorities)

(* Where `self` stands in the written indices. *)
let self_position (a : authority) =
  let rec find n = function
    | [] -> None
    | "self" :: _ -> Some n
    | _ :: rest -> find (n + 1) rest in
  find 0 a.args

let record_of name = Hashtbl.find_opt records name
let clause_of guard = Hashtbl.find_opt clauses guard
let declare_guard name clause = Hashtbl.replace clauses name clause
let mark_outlives name = Hashtbl.replace outlivers name ()
let outlives_guard name = Hashtbl.mem outlivers name

(* The clause of guard type [guard], if it is about [sname] or about the
   template that [sname] is an instance of. *)
let clause_for ~guard sname =
  let declared = Option.value (Hashtbl.find_opt templates sname) ~default:sname in
  match Hashtbl.find_opt clauses guard with
  | Some c when c.of_struct = declared -> Some c
  | _ -> None
