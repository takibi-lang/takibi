(* GitHub issue #2136: what refuses a program on its common IR, after type
   inference has accepted it. The compiler and the unit tests both come
   through here. *)

(* A function or a global without a lowering is an error and never a skip:
   nothing below would see it. *)
let missing_errors = List.map (fun (what, { Ir_lower.construct; at }) ->
  (at, Printf.sprintf "%s has no common IR: %s has no lowering yet" what construct))

(* [guards] and [per_cpu] are what the two checks found in the program. *)
let errors ~guards ~per_cpu program =
  List.sort_uniq compare (Ir_ownership.errors program @ Ir_borrow.errors ~changes:guards.Ir_guards.changes program
    @ Ir_guards.errors guards @ Ir_init.errors program @ Ir_per_cpu.borrow_errors program
    @ Ir_per_cpu.conflict_errors per_cpu @ Ir_raw_read.errors program
    @ Ir_mint.errors program @ Ir_bare_mask.errors program)

let reject = function
  | [] -> ()
  | [(loc, message)] -> raise (Types.TypeError (loc, message))
  | errors -> raise (Types.MultiTypeError errors)

(* Type inference and these rules, for a caller that needs no table. *)
let infer_program prog =
  let recording = !Expr_types.enabled in
  Expr_types.enabled := true;
  Fun.protect ~finally:(fun () ->
      Expr_types.enabled := recording;
      if not recording then Expr_types.reset ()) (fun () ->
    let types = Type_inf.infer_program prog in
    if not !Type_inf.fault_ownership then begin
      let program, missing =
        Ir_lower.write ~tables:[] ~sources:[] ~entries:[] types prog in
      reject (missing_errors missing);
      reject (errors ~guards:(Ir_guards.check program)
        ~per_cpu:(Ir_per_cpu.check program) program)
    end;
    types)
