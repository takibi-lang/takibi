(* GitHub issue #2737: --facts irqmask.tsv, which
   scripts/buildcheck_irq_wait.py reads to list the places that wait for
   another CPU with interrupts masked.

   The mask is judged elsewhere, and this file only puts the answers beside the
   calls of the common IR: the checker's #809 walk (lib/type_inf.ml) says
   whether a function's own instructions may have masked interrupts at a call,
   and lib/ir_guards.ml which guards of the mask may be held there. Both are
   "may" answers. The state of a call is a subset of `masked` (masked here,
   however the function was entered) and `entry` (masked if it was entered
   so); `-` says neither. A function row says `masked` when the function,
   entered open, may return masked, and its guards are the lock guards that
   its result can hold, which is how the reader tells one lock from another
   of the same class. *)

open Ir

let state bits guards =
  let words =
    (if bits land Expr_types.irq_masked_here <> 0 || guards <> []
     then ["masked"] else [])
    @ (if bits land Expr_types.irq_masked_from_entry <> 0 then ["entry"] else []) in
  if words = [] then "-" else String.concat "," words

let write file (program : program) (guards : Ir_guards.result) =
  (* The guards of the mask that may be held, by caller, place and callee. *)
  let held = Hashtbl.create 4096 in
  List.iter (fun (site : Ir_guards.site) ->
    if site.masked_by <> [] then
      Hashtbl.add held (site.caller, site.at.pos_cnum, site.called)
        site.masked_by) guards.sites;
  Out_channel.with_open_bin file (fun out ->
    output_string out "kind\tfrom\tto\tstate\tguards\tfile\tline\teffects\n";
    (* No format interpreter: there is a row for every call of the program,
       and the kernel compile has an allocation ceiling. *)
    let cell text = output_string out text; output_char out '\t' in
    let row kind from to_ state guards (loc : Ast.loc option) effects =
      cell kind; cell from; cell to_; cell state; cell guards;
      (match loc with
       | Some loc ->
           cell (Ast.source_file_of_loc loc); cell (string_of_int loc.pos_lnum)
       | None -> cell "-"; cell "0");
      output_string out effects; output_char out '\n' in
    let words = function [] -> "-" | words -> String.concat "," words in
    List.iter (function
      | External_function { name; effects; _ } ->
          row "function" name name "-" "-" None (words effects)
      | External_symbol _ -> ()) program.externals;
    (* Where control comes in from outside. *)
    List.iter (function
      | Entry key -> row "entry" key "external" "-" "-" None "-"
      | Vector { target; _ } -> row "entry" target "vector" "-" "-" None "-"
      | Exception_entry { parts; _ } | Exception_restore { parts; _ } ->
          List.iter (fun (part, key) ->
            row "entry" key part "-" "-" None "-") parts) program.entries;
    List.iter (fun (node, targets) ->
      List.iter (fun target -> row "scoped" node target "-" "-" None "-") targets)
      (List.sort compare (Hashtbl.fold (fun node targets all ->
         (node, targets) :: all) Expr_types.scoped_targets []));
    let value from (i : instr) =
      List.iter (function
        | Const (Function key, _) -> row "value" from key "-" "-" (Some i.loc) "-"
        | _ [@catch_all "only a constant names a function"] -> ())
        (op_operands i.op) in
    let locks_in = Ir_guards.locks_in program in
    let no_locals = Hashtbl.create 1 and no_defs = Hashtbl.create 1 in
    List.iter (fun (f : func) ->
      row "function" f.key (Ir_ownership.source_name f.key)
        (if Hashtbl.mem Expr_types.irq_returns_masked f.def_loc then "masked"
         else "-")
        (words (locks_in f.ret)) (Some f.def_loc) (words f.effects);
      (* Only a call through a value needs the definitions. *)
      let definitions = lazy (Ir_guards.definitions f) in
      let walked = Hashtbl.mem Expr_types.irq_walked f.def_loc in
      List.iter (fun (b : block) -> List.iter (fun (i : instr) ->
        value f.key i;
        let node = match i.op with
          | Call { callee = Indirect _; _ } ->
              let locals, defs = Lazy.force definitions in
              Ir_guards.node f locals defs i
          | _ [@catch_all "only a call through a value reads the definitions"] ->
              Ir_guards.node f no_locals no_defs i in
        match node with
        | None -> ()
        | Some callee ->
            let masks = if Hashtbl.length held = 0 then [] else
              match Hashtbl.find_all held (f.key, i.loc.pos_cnum, callee) with
              | [] -> []
              | found -> List.sort_uniq compare (List.concat found) in
            let bits =
              if not walked then Expr_types.irq_masked_from_entry
              else Option.value ~default:0
                (Hashtbl.find_opt Expr_types.irq_states i.loc) in
            row "call" f.key callee (state bits masks) (words masks)
              (Some i.loc) "-") b.instrs) f.blocks) program.functions)
