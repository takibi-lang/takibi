(* Device protocols (GitHub issue #720 option a): a protocol whose retained
   region carries a direction, `retains region(T)[b, N] tx` or `rx`.

   Protocol_decl registers each one while generating its sealed code. The
   generated wrappers call four compiler builtins that only a generated
   protocol file (`<protocol Name>`) may call: the cache work on publishing
   and finishing edges, the device span, and the line-ownership check made
   once in P_init. Type checking and code generation look the protocol up
   here by that file name to learn the element type and the fixed count,
   which together give the region's byte extent. *)

(* TxRx (GitHub issue #740): a region the device both reads and writes in
   turn, such as a packet buffer used for receive and then for an in-place
   reply; each publishing edge names the direction of that publication. *)
type direction = Tx | Rx | TxRx

type entry = {
  elem : Ast.type_expr;
  count : int;
  direction : direction;
  loc : Ast.loc;
}

let table : (string, entry) Hashtbl.t = Hashtbl.create 4

(* The generated span functions; a span they return is tied to the borrowed
   owner in their first argument, as dma_device_span's is to its token. *)
let span_functions : (string, unit) Hashtbl.t = Hashtbl.create 8

(* GitHub issue #779: per protocol, every (backing global, element
   offset, call site) that reaches its P_init (Line_owner.solve). *)
let reaching : (string, string * int * Ast.loc) Hashtbl.t = Hashtbl.create 8

(* GitHub issue #1395: each protocol state field's setter, with the file
   that declared the protocol. The setter is generated into `<protocol P>`
   (so its body may write the private field) but is private to the
   DECLARING file: Type_inf records this file, not the def_loc's, for it.
   Any protocol, device or not. *)
(* The actual generated read projections and RX completion transitions.
   Their names alone are never sufficient evidence at a source call. *)
let byte_accessors : (string, string) Hashtbl.t = Hashtbl.create 8
let rx_completions : (string, string) Hashtbl.t = Hashtbl.create 8

let field_setters : (string, string) Hashtbl.t = Hashtbl.create 8
let private_file_of_setter name = Hashtbl.find_opt field_setters name

(* GitHub issue #2133: what each function that Protocol_decl generates means,
   by its name, for the common IR. Protocol_decl fills it in as it writes the
   function, for every protocol, device or not. *)
type hand_over = Stays | To_device | To_cpu

type operation =
  | Init                          (* consumes the region *)
  | Release                       (* gives it back *)
  | Field_read of string          (* data that a state's owner carries *)
  | Field_write of string
  | Element_read                  (* one element by value *)
  | Element_write
  | Element_bytes of { writable : bool }  (* a slice of one element *)
  | Span                          (* what the device is given; no access *)
  | Observe of { snapshot : bool }
      (* what the device did, from the program's action of that name. A
         snapshot also copies one element that the device still owns. *)
  | Snapshot_value
  | Snapshot_release
  | Witness_drop                  (* discards an outcome, with no effect *)
  | Transition of {
      from : string;
      targets : (string * hand_over) list;
      witness : string option;    (* the outcome it consumes *)
    }

let operations : (string, string * operation) Hashtbl.t = Hashtbl.create 8

let reset () =
  Hashtbl.reset operations;
  Hashtbl.reset field_setters;
  Hashtbl.reset byte_accessors;
  Hashtbl.reset rx_completions;
  Hashtbl.reset table;
  Hashtbl.reset span_functions;
  Hashtbl.reset reaching

let add_reaching proto r =
  if not (List.mem r (Hashtbl.find_all reaching proto)) then
    Hashtbl.add reaching proto r
let reaching_of proto = List.rev (Hashtbl.find_all reaching proto)

let register name entry = Hashtbl.replace table name entry
let register_span_function name = Hashtbl.replace span_functions name ()
let is_span_function name = Hashtbl.mem span_functions name
let any () = Hashtbl.length table > 0

let prefix = "<protocol "

(* The device protocol whose generated file a location is in, if any. *)
let of_loc (loc : Ast.loc) =
  let file = Ast.source_file_of_loc loc in
  let n = String.length prefix in
  if String.length file > n + 1 && String.sub file 0 n = prefix
     && file.[String.length file - 1] = '>' then
    Hashtbl.find_opt table (String.sub file n (String.length file - n - 1))
  else None

(* The device protocol's name, for a location in its generated file. *)
let name_of_loc (loc : Ast.loc) =
  let file = Ast.source_file_of_loc loc in
  let n = String.length prefix in
  if String.length file > n + 1 && String.sub file 0 n = prefix
     && file.[String.length file - 1] = '>' then
    Some (String.sub file n (String.length file - n - 1))
  else None

(* The builtins the generated wrappers call. *)
let clean = "__protocol_dma_clean"
let prepare_rx = "__protocol_dma_prepare_rx"
let finish_rx = "__protocol_dma_finish_rx"
let span = "__protocol_dma_span"
let own_lines = "__protocol_dma_own_lines"
(* GitHub issue #720 decision E1: invalidate one element's lines before a
   snapshot copies it. *)
let refresh_at = "__protocol_dma_refresh_at"
(* GitHub issue #2550: write one element's lines back after the CPU stored it
   in a table that the device is reading. *)
let clean_at = "__protocol_dma_clean_at"
let builtins = [ clean; prepare_rx; finish_rx; span; own_lines; refresh_at;
                 clean_at ]
let of_one_element = [ refresh_at; clean_at ]
