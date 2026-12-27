open Takibi

let version =
  match Build_info.V1.version () with
  | Some v -> Build_info.V1.Version.to_string v
  | None -> "unknown (not installed via dune)"

let report_error pos msg =
  (* A call place_borrow inserted carries a negative offset; report it at
     the place_borrow it came from. *)
  let pos = Takibi.Generic_variant.place_borrow_source_loc pos in
  let line = pos.Lexing.pos_lnum in
  let col = pos.Lexing.pos_cnum - pos.Lexing.pos_bol + 1 in
  let file = pos.Lexing.pos_fname in
  Printf.eprintf "File \"%s\", line %d, character %d: %s\n" file line col
    (Binding_name.source_text msg)

let parse_file filename =
  let chan = open_in filename in
  let lexbuf = Lexing.from_channel chan in
  Lexing.set_filename lexbuf filename;
  let result =
    match Parser.program Lexer.read lexbuf with
    | prog -> prog
    | exception Parser.Error ->
        let pos = Lexing.lexeme_start_p lexbuf in
        let lexeme = Lexing.lexeme lexbuf in
        let message =
          if Language_words.is_hard_keyword lexeme then
            Printf.sprintf "Unexpected hard keyword '%s'" lexeme
          else if Language_words.is_contextual_keyword lexeme then
            Printf.sprintf "Unexpected contextual keyword '%s' in this position" lexeme
          else "Syntax error"
        in
        close_in chan;
        report_error pos message;
        exit 1
  in
  close_in chan;
  result

(* GitHub issue #1027 step 2: every file `--facts DIR` writes, under a
   fixed name, with what it holds. CLI.md lists this table, so adding a
   fact is a visible diff of a tracked document; [fact] refuses a name
   that is not here. *)
let fact_files = [
  ("deps.d", "Make depfile: the use closure, then the policy files the compile read");
  ("rawderef.tsv", "every raw-pointer dereference (#639)");
  ("rawsites.tsv", "raw-authority site count per file (#739)");
  ("externcalls.tsv", "marked extern call count per file (#2137)");
  ("unsafecalls.tsv", "marked `unsafe fn` call count per file (#2137)");
  ("unsafereach.tsv", "each function that contains unsafe code or reaches it, and how (#2137)");
  ("callgraph.tsv", "the resolved call graph (docs/CALL_GRAPH.md)");
  ("symbols.tsv", "each compiled definition by its symbol, with its direct callees (docs/CALL_GRAPH.md)");
  ("useclosure.tsv", "each file's use edges, then names used from outside its use closure (#1860)");
  ("generated-switches.tsv", "generated exception stack handoff edges (docs/CALL_GRAPH.md)");
  ("source-signatures.tsv", "source function return signatures, including unused generic templates (docs/CALL_GRAPH.md)");
  ("ir-coverage.tsv", "each function and whether the common IR has it, then the MD5 of each source; only with --require-ir (docs/COMMON_IR.md)");
  ("globals.tsv", "each mutable global's protection, then every use (docs/GLOBAL_PROTECTION.md)");
  ("fields.tsv", "each struct field, with reads and writes of that field name (docs/GLOBAL_PROTECTION.md)");
  ("heldguards.tsv", "the guards held at each call");
  ("irqmask.tsv", "at each call whether interrupts may be masked, and the entries from outside (#2737)");
  ("percpu.tsv", "each access to a plain per-CPU field, and whether an interrupt or an nmi function can meet it (#2182, #2562)");
  ("mints.tsv", "each type that is an authority to access memory, with the reason, then every literal of a linear or affine type (#2137)");
  ("overflow.tsv", "each checked arithmetic site and its operand facts");
  ("skeleton.tsv", "each function's blocks, writes and calls, for the model state check (docs/MODEL_STATE_CHECK.md)");
  ("rangeobl", "SMT-LIB obligations and size-omissions.tsv (docs/RANGE_OBLIGATIONS.md)");
  ("structs.tsv", "every struct's LLVM field offsets, then its .size and .members");
  ("frame-offsets.inc", "each exception frame's offsets as GAS .equ constants");
  ("debug-metadata.json", "debugger metadata: discriminant names and variant layout");
  ("srcloc.tsv", "the file index -> path table a SrcLoc names (#1024; scripts/decode_srcloc.py)");
  ("allocwords", "the OCaml words this compile allocated, written at exit (#923)");
]

let rec mkdir_p dir =
  if not (Sys.file_exists dir) then begin
    mkdir_p (Filename.dirname dir);
    (try Sys.mkdir dir 0o755 with Sys_error _ when Sys.file_exists dir -> ())
  end

let () =
  (* #1596: refuse before any LLVM work when the stub's header major and the
     linked LLVM major differ. *)
  Takibi.Llvm_ext.check_linked_major ();
  (* Issue #916: a full kernel compile allocates about 53 GB of short-lived
     words; the default 256K-word minor heap and space_overhead 120 spent a
     third of the run in the GC.  A 4M-word (32 MiB) minor heap and
     space_overhead 200 cut that without changing any output.
     OCAMLRUNPARAM still applies first, so set these only when it is unset. *)
  if Sys.getenv_opt "OCAMLRUNPARAM" = None then
    Gc.set { (Gc.get ()) with Gc.minor_heap_size = 4 * 1024 * 1024; space_overhead = 200 };
  (* GitHub issue #1027 step 1: every flag is one row of [flags] -- name,
     group, argument, one-line help, handler -- and nothing else parses
     argv. `--generate cli` prints the table as CLI.md, which
     cli-flags-control (make langcheck) keeps fresh, so adding a flag is a
     visible diff of a tracked document. An argument that starts with '-'
     and names no row is an error, never an input file (DECISIONS
     2026-10-16: ignored input is an error). *)
  let input_files  = ref [] in
  let output_file = ref "" in
  let target_triple = ref "" in
  let kernel_pan_frame = ref false in
  let check_pointer_bits : int option ref = ref None in
  let no_object = ref false in
  let report_phase = ref false in
  let ir_dir = ref "" in
  let require_ir = ref false in
  let ir_run = ref "" in
  let ir_borrows = ref "" in
  let ir_ownership = ref "" in
  let ir_guards = ref "" in
  let ir_run_limit = ref 100_000_000 in
  let target_cpu = ref "" in
  let target_features = ref "" in
  let debug_info = ref false in
  let forbid_trap = ref true in
  let forbid_unsafe = ref false in
  let confine_raw_authority = ref false in
  let raw_mint_files = ref [] in
  let extern_call_files = ref [] and unsafe_call_files = ref [] and authority_mint_files = ref [] in
  let execution_model_file = ref "" in
  let diagnostic_event_file = ref "" in
  let device_semantics_files = ref [] in
  let regions = ref false in
  let reject_unused_functions = ref true in
  let external_entries = ref [] in
  let check_unused_files = ref [] in
  let frame_pointers = ref true in
  let function_sections = ref true in
  let show_version = ref false in
  let facts_dir = ref "" in
  let kernel_caller_rules = ref "" in
  let dma_fixed_module = ref "" in
  let dma_rx_caller_rules = ref "" in
  let check_ext2_release_log = ref false in
  let generate = ref None in
  let tla_omit = ref None in
  let arch_dir = ref None in
  let set r = Cli_flags.Arg (fun v -> r := v) in
  let add r = Cli_flags.Arg (fun v -> r := v :: !r) in
  let on r = Cli_flags.No_arg (fun () -> r := true) in
  let off r = Cli_flags.No_arg (fun () -> r := false) in
  let path = ("<path>", "a path") in
  let dir = ("<dir>", "a directory") in
  let open Cli_flags in
  let flags = [
    flag "-o" Target_output ~arg:("<output.o>", "an argument") (set output_file)
      "object file to write";
    flag "--target" Target_output ~arg:("<triple>", "an argument") (set target_triple)
      "LLVM target triple (default: the host)";
    flag "--cpu" Target_output ~arg:("<cpu>", "an argument") (set target_cpu)
      "LLVM target CPU";
    (* GitHub issue #1553: Llvm_gen's riscv32 atomics already required
       "+a in --features", but no flag reached setup_target's ~features. *)
    flag "--features" Target_output ~arg:("<features>", "an argument")
      (set target_features)
      "LLVM target features, comma-separated (riscv32 atomics need +a)";
    flag "-g" Target_output (on debug_info) "emit DWARF debug information";
    flag "--version" Target_output (on show_version) "print the compiler version and exit";
    (* GitHub issue #1027 step 3: what the maintained kernel always
       passes is the default; each opt-out only loosens, and
       scripts/check_kernel_compile_flags.py refuses one in a kernel
       recipe. *)
    flag "--no-frame-pointers" Codegen (off frame_pointers)
      "drop the frame-pointer chains kept by default (the kernel debugger walks them)";
    flag "--no-function-sections" Codegen (off function_sections)
      "one text section instead of one per function and global (the default, for --gc-sections)";
    flag "--allow-trap" Policy (off forbid_trap)
      "accept compiler-inserted trap sites (rejected by default; bring-up only)";
    flag "--forbid-unsafe" Policy (on forbid_unsafe)
      "reject a program in which a function reaches unsafe code";
    flag "--confine-raw-authority" Policy (on confine_raw_authority)
      "only the --raw-mint-file files may mint raw authority";
    flag "--raw-mint-file" Policy ~arg:path (add raw_mint_files)
      "a file, or a module name (its root and every listed member), allowed to mint raw authority (repeatable)";
    flag "--extern-call-file" Policy ~arg:path (add extern_call_files)
      "a file whose `unsafe` may only call extern functions under --confine-raw-authority (repeatable)";
    flag "--unsafe-call-file" Policy ~arg:path (add unsafe_call_files)
      "a file whose `unsafe` may only call an `unsafe fn`, or a built-in that counts as one, under --confine-raw-authority (repeatable)";
    flag "--authority-mint-file" Policy ~arg:path (add authority_mint_files)
      "a file whose `unsafe` may only make an authority (a literal of its type) under --confine-raw-authority (repeatable)";
    flag "--require-execution-model" Policy ~arg:path (set execution_model_file)
      "check the execution-model declarations in this file";
    flag "--check-diagnostic-event-ids" Policy ~arg:path (set diagnostic_event_file)
      "check resolved diagnostic event IDs declared in this file";
    flag "--check-ext2-release-log" Policy (on check_ext2_release_log)
      "check that ext2 release and create write through the undo log";
    flag "--kernel-allowed-callers" Policy ~arg:path (set kernel_caller_rules)
      "enforce the kernel caller policy compiled from this TSV in the repository root";
    flag "--dma-fixed-module" Policy ~arg:("<name>", "a module name") (set dma_fixed_module)
      "every dma_fixed record is declared in a member of this module, and every member declares one";
    flag "--dma-rx-allowed-callers" Policy ~arg:path (set dma_rx_caller_rules)
      "enforce the RX extent mint rows of the kernel caller policy";
    (* GitHub issue #1561: what a `use` path's reserved `@` segment names. *)
    flag "--arch-dir" Target_output ~arg:dir (Arg (fun v -> arch_dir := Some v))
      "the architecture directory a `use` path's `@` segment names (e.g. kernel/arch/arm64)";
    flag "--device-semantics-file" Policy ~arg:path (add device_semantics_files)
      "a file, or a module name (its root and every listed member), allowed to declare device semantics (repeatable)";
    flag "--regions" Policy (on regions) "enable the region built-ins";
    flag "--external-entry" Policy ~arg:("<function>", "a function name") (add external_entries)
      "a function called from outside Takibi (repeatable)";
    flag "--check-unused-file" Policy ~arg:("<path>", "a source path") (add check_unused_files)
      "restrict the unused-function check to this file (repeatable)";
    (* GitHub issue #1027 step 2: one flag for every fact a build check
       reads; [fact_files] below names the files. *)
    flag "--facts" Facts ~arg:dir (set facts_dir)
      "write every fact file (listed below) into this directory";
    flag "--generate" Generated
      (Choice ([("effects", None); ("words", None); ("declarations", None);
                ("cli", None);
                ("tla", Some "<dir>"); ("protocol-source", Some "<dir>")],
               fun kind dir -> generate := Some (kind, dir)))
      "print EFFECTS.md, WORDS.md, DECLARATIONS.md or CLI.md, or write each protocol's TLA+ model or generated source into <dir>, and exit";
    (* GitHub issue #778: a model-check fault control only. *)
    flag "--internal-tla-omit-cache" Development
      ~arg:("publish|finish|refresh|store", "'publish', 'finish', 'refresh' or 'store'")
      (Arg (fun v ->
         match Protocol_decl.omit_of_string v with
         | Some o -> tla_omit := Some o
         | None ->
             Printf.eprintf "Error: --internal-tla-omit-cache requires 'publish', 'finish', 'refresh' or 'store'\n";
             exit 1))
      "with --generate tla, leave one cache step out (fault control)";
    (* GitHub issue #976 (docs/VERIFICATION_DESIGN.md). *)
    flag "--internal-trace-init-flow" Development ~arg:("<function>", "a function name")
      (Arg (fun f -> Takibi.Init_flow.trace_func := Some f))
      "print a function's init state after each statement";
    (* GitHub issue #709: a permanent region table's last generation,
       lowered so a native test reaches the boundary; never used in a real
       build. *)
    flag "--internal-region-table-last-generation" Development
      ~arg:("<n>", "a generation")
      (Arg (fun n -> Takibi.Region_builtin.table_last_generation := Some (int_of_string n)))
      "retire a region table slot freed at generation n";
    (* GitHub issue #952: plants the unsound rules the z3 check must catch;
       never used in a real build. *)
    flag "--internal-range-obligation-fault-control" Development
      (No_arg (fun () ->
         Takibi.Range_obligation.fault_unsigned_negative_lo := true;
         Takibi.Range_obligation.fault_min_max_placeholder := true;
         Takibi.Range_obligation.fault_native_fold := true;
         Takibi.Range_obligation.fault_native_leaf := true;
         Takibi.Range_obligation.fault_native_init_leaf := true;
         Takibi.Range_obligation.fault_init_nowrap := true;
         Takibi.Range_obligation.fault_init_padding := true;
         Takibi.Range_obligation.fault_index := true;
         Takibi.Range_obligation.fault_static_constants := true;
         Takibi.Range_obligation.fault_overlay_short := true;
         Takibi.Range_obligation.fault_type_size := true;
         Takibi.Range_obligation.fault_lowered_offset := true;
         Takibi.Range_obligation.fault_pointer_width := true;
         Takibi.Range_obligation.fault_layout_shapes := true;
         Takibi.Range_obligation.fault_more_layouts := true))
      "plant known-unsound range rules (z3 check's failing control)";
    flag "--internal-kernel-pan-frame" Development (on kernel_pan_frame)
      "use the PAN leaf frame, requiring the maintained linked-body validation";
    (* GitHub issue #1550 (decision D5): type-check an image with a usize
       narrower than its target's, so the riscv32 lane can pin the 64-bit
       assumptions of a kernel that does not compile for riscv32 yet. The
       object keeps the real target's layout and is not for linking. *)
    flag "--internal-check-pointer-bits" Development ~arg:("<bits>", "32 or 64")
      (Arg (fun v ->
         match v with
         | "32" -> check_pointer_bits := Some 32
         | "64" -> check_pointer_bits := Some 64
         | _ ->
             Printf.eprintf "Error: --internal-check-pointer-bits requires 32 or 64\n";
             exit 1))
      "type-check usize/isize at this width instead of the target's (riscv32 lane; object not for linking)";
    (* GitHub issue #1583: the riscv32 lane's ptr32 compiles want only the
       diagnostics. Every check, including code generation's own, still
       runs; only LLVM's object emission (most of the time) is skipped. *)
    flag "--internal-no-object" Development (on no_object)
      "run every check and generate the module, but write no object or IR (ptr32 lane)";
    (* GitHub issue #1588: the riscv32 lane reports how far a failing
       ptr32 compile got, read from the compiler rather than guessed from
       message text. *)
    flag "--internal-report-phase" Development (on report_phase)
      "at exit, print the last compile phase reached to stderr as 'takibi-phase: <phase>' (riscv32 lane)";
    (* GitHub issue #2133: the common IR is for analysis only. Nothing below
       code generation sees it, and without the flag it is not built. *)
    flag "--internal-ir" Development ~arg:("<dir>", "a directory")
      (Arg (fun v -> ir_dir := v))
      "lower the program to the common IR and write <dir>/ir.txt and <dir>/ir-coverage.tsv; a construct with no lowering is an error (docs/COMMON_IR.md)";
    flag "--require-ir" Development (on require_ir)
      "with --facts, reject a function or global that the common IR cannot express, and write ir-coverage.tsv (docs/COMMON_IR.md)";
    flag "--internal-ir-run" Development ~arg:("<function>", "a function name")
      (Arg (fun v -> ir_run := v))
      "run this function in the reference interpreter of the common IR instead of generating code; exits with the program's status, or 124 after a violation, 125 after a trap and 126 for what it cannot run (docs/IR_INTERPRETER.md)";
    flag "--internal-ir-run-limit" Development ~arg:("<n>", "a number")
      (Arg (fun v -> match int_of_string_opt v with
         | Some n when n > 0 -> ir_run_limit := n
         | _ -> Printf.eprintf "Error: --internal-ir-run-limit needs a positive number\n"; exit 1))
      "stop --internal-ir-run with status 126 after this many instructions (default 100000000)";
    flag "--internal-ir-borrows" Development ~arg:("<file>", "a file")
      (Arg (fun v -> ir_borrows := v))
      "write the places that break a rule for borrows (docs/BORROW_LIST.md, #2135)";
    flag "--internal-ir-ownership" Development ~arg:("<file>", "a file")
      (Arg (fun v -> ir_ownership := v))
      "write the values that are used after they are given away, or lost, as the common IR shows them; each is an error, too (docs/OWNERSHIP_LIST.md, #2136)";
    flag "--internal-ir-guards" Development ~arg:("<file>", "a file")
      (Arg (fun v -> ir_guards := v))
      "write what runs while a guard is held and may not, as the common IR shows it; each is an error, too (docs/GUARD_LIST.md, #2136)";
    flag "--internal-ir-fault" Development ~arg:("<function>", "a function name")
      (Arg (fun v -> Ir_lower.fault := v))
      "with --require-ir or --internal-ir, treat this function as one with no lowering (fault control)";
    flag "--internal-allow-unused" Development (off reject_unused_functions)
      "accept a function nothing reachable uses (rejected by default)";
  ] in
  (match Cli_flags.parse flags (Array.to_list Sys.argv |> List.tl) with
   | Ok files -> input_files := files
   | Error message -> Printf.eprintf "Error: %s\n" message; exit 1);
  let input_files = !input_files in
  let facts_on = !facts_dir <> "" in
  let fact name =
    if not (List.mem_assoc name fact_files) then
      invalid_arg ("fact file not in fact_files: " ^ name);
    Filename.concat !facts_dir name
  in
  (* DECISIONS 2026-10-16: a flag that would be ignored is an error. *)
  if !tla_omit <> None
     && (match !generate with Some ("tla", _) -> false | _ -> true) then (
    Printf.eprintf "Error: --internal-tla-omit-cache requires --generate tla\n";
    exit 1);

  if !show_version then (
    Printf.printf "takibi %s\n" version;
    exit 0
  );

  (match !generate with
   | Some ("effects", _) -> print_string (Effect_rules.markdown ()); exit 0
   | Some ("words", _) -> print_string (Words_doc.markdown ()); exit 0
   | Some ("declarations", _) ->
       print_string (Declaration_rules.markdown ()); exit 0
   | Some ("cli", _) ->
       print_string (Cli_flags.markdown ~facts:fact_files flags); exit 0
   | _ -> ());

  (* Every fact is collected under --facts; the two whose collection costs
     a compile without it are switched on here, and the two written at
     exit are registered (allocwords first, so it runs last and counts the
     obligation files too, as the old flag order did). *)
  if !require_ir && not facts_on then begin
    Printf.eprintf "Error: --require-ir requires --facts\n"; exit 1
  end;
  if !Ir_lower.fault <> "" && not !require_ir && !ir_dir = "" && !ir_run = "" then begin
    Printf.eprintf "Error: --internal-ir-fault requires --require-ir or --internal-ir\n";
    exit 1
  end;
  (* GitHub issue #2133: a compile that stops early, or no longer asks for
     the table, must not leave the table of an older one. *)
  List.iter (fun dir ->
    if dir <> "" then
      let table = Filename.concat dir Ir_lower.table_file in
      if Sys.file_exists table then Sys.remove table) [!ir_dir; !facts_dir];
  if facts_on then begin
    mkdir_p !facts_dir;
    Def_extent.enabled := true;
    Takibi.Range_obligation.enabled := true;
    at_exit (fun () ->
      let words = Gc.allocated_bytes () /. float_of_int (Sys.word_size / 8) in
      let out = open_out (fact "allocwords") in
      Printf.fprintf out "%.0f\n" words;
      close_out out);
    at_exit (fun () -> Takibi.Range_obligation.write_dir (fact "rangeobl"))
  end;

  (* GitHub issue #1588: the phase is set as each one starts, so at exit it
     names the phase that failed, or "done" after the last. *)
  let phase = ref "parse" in
  let enter name = phase := name in
  if !report_phase then
    at_exit (fun () -> Printf.eprintf "takibi-phase: %s\n%!" !phase);

  if input_files = [] then (
    Printf.eprintf "Usage: %s %s\n" Sys.argv.(0) (Cli_flags.usage flags);
    exit 1
  );

  let machine =
    try
      Llvm_gen.setup_target ~triple:!target_triple ~cpu:!target_cpu
        ~features:!target_features ()
    with Llvm_gen.Error msg ->
      Printf.eprintf "Error: %s\n" msg;
      exit 1
  in
  if !kernel_pan_frame && !target_triple <> "aarch64-none-elf" then begin
    Printf.eprintf "Error: --internal-kernel-pan-frame requires aarch64-none-elf\n";
    exit 1
  end;
  Target_info.checked_kernel_pan_frame := !kernel_pan_frame;
  (match !check_pointer_bits with
   | Some bits -> Target_info.pointer_bits := bits
   | None -> ());
  if !debug_info then Llvm_gen.enable_debug_info (List.hd input_files);
  Llvm_gen.set_frame_pointers !frame_pointers;
  Llvm_gen.set_function_sections !function_sections;

  let prescan_file filename =
    let chan = open_in filename in
    let lexbuf = Lexing.from_channel chan in
    Lexing.set_filename lexbuf filename;
    let result = Use_resolver.prescan_uses lexbuf in
    close_in chan;
    result
  in

  (* The parser records definition ends only for the call-graph table,
     which --facts switched on above. *)
  (try
    Compilation_state.reset ();
    (* GitHub issue #55: every file named on the command line is an entry
       point into Use_resolver's `use "path";` closure -- if none of them
       (or anything they transitively `use`) has a single `use`
       declaration, this resolves to exactly `input_files` in the given
       order, so every existing Makefile invocation keeps working
       byte-for-byte unchanged. See Use_resolver's own header comment for
       the full design (ordering, cycle handling, why this doesn't touch
       type_inf.ml/llvm_gen.ml at all). *)
    let resolved =
      try Use_resolver.resolve ?arch_dir:!arch_dir ~parse_file ~prescan:prescan_file input_files
      with Use_resolver.Use_error msg ->
        Printf.eprintf "Error: %s\n" msg;
        exit 1
    in
    (* GitHub issue #306: Use_resolver.resolve already computed the exact,
       correctly-ordered `use` closure above -- the only thing missing for
       Make's own staleness tracking to be as accurate as the compiler's is
       surfacing that closure to a file. Written before any later stage can
       fail, so a compile error still leaves a depfile behind reflecting
       what was actually read -- Make should still treat a target as
       depending on a file that caused a real compile error the next time
       that file changes. *)
    if facts_on then
      Use_resolver.write_depfile
        ~policy:(Use_resolver.policy_inputs ~closure:(List.map fst resolved)
                   ~policy_files:(List.filter (fun e -> not (Module_scope.is_module_entry e))
                                    (List.rev !device_semantics_files
                                     @ List.rev !raw_mint_files
                                     @ List.rev !extern_call_files @ List.rev !unsafe_call_files @ List.rev !authority_mint_files)
                                  @ (if !kernel_caller_rules <> "" then [!kernel_caller_rules]
                                     else if !dma_rx_caller_rules <> "" then [!dma_rx_caller_rules]
                                     else [])
                                  @ (if !execution_model_file = "" then []
                                     else [!execution_model_file])))
        (fact "deps.d") !output_file (List.map fst resolved);

    let compiled_files = List.map fst resolved in
    (* GitHub issue #1973: TAKIBI_SOURCE_RECORD names a directory. A compile
       that passed every check, or a --generate run that accepted its
       protocol declarations (their only consumer, modelcheck), writes its
       use closure there as absolute paths, one file per process. allcheck
       sets it so scripts/buildcheck_kernel_source_coverage.py can name a
       kernel source that no gate lane compiled (fb.tkb, #1972). *)
    let record_sources () =
      match Sys.getenv_opt "TAKIBI_SOURCE_RECORD" with
      | Some dir when dir <> "" ->
          mkdir_p dir;
          let path = Filename.temp_file ~temp_dir:dir "compile-" ".srcs" in
          let out = open_out path in
          List.iter (fun f ->
            let abs = if Filename.is_relative f
              then Filename.concat (Sys.getcwd ()) f else f in
            output_string out abs; output_char out '\n') compiled_files;
          close_out out
      | _ -> () in
    (* GitHub issue #1024: a SrcLoc's file index is the file's position in
       the `use` closure. *)
    List.iter Takibi.Src_loc.register compiled_files;
    if facts_on then
      at_exit (fun () -> Takibi.Src_loc.write_table (fact "srcloc.tsv"));
    let prog = List.concat_map snd resolved in
    (* GitHub issue #720: protocol declarations are validated once here and
       removed before every later pass; --generate tla writes each one's
       model (<dir>/<Name>.tla and .cfg) and stops. *)
    (* GitHub issue #758: --generate protocol-source writes each protocol's
       generated source as <dir>/<Name>.tkb and stops. *)
    (match !generate with
     | Some ("protocol-source", Some dir) ->
         List.iter (fun (name, src) ->
           let out = open_out (Filename.concat dir (name ^ ".tkb")) in
           output_string out src; close_out out) (Protocol_decl.generated_sources prog);
         record_sources ();
         exit 0
     | Some ("tla", Some dir) ->
         let _, protocols = Protocol_decl.extract prog in
         List.iter (fun p ->
           let write ext text =
             let out = open_out (Filename.concat dir
                                   (Protocol_decl.module_name ?omit:!tla_omit p
                                    ^ ext)) in
             output_string out text; close_out out in
           write ".tla" (Protocol_decl.to_tla ?omit:!tla_omit p);
           write ".cfg" (Protocol_decl.to_cfg p)) protocols;
         record_sources ();
         exit 0
     | _ -> ());
    (* Otherwise each protocol becomes its generated sealed types and
       wrappers, after its actions' lowerings are checked. *)
    (* GitHub issue #1660: a list entry may name a module (its root and
       every listed member); a file entry is kept as written. *)
    let expand list_name entries =
      try Module_scope.expand_policy_entries ~list_name ~compiled_files entries
      with Module_scope.Policy_entry message ->
        Printf.eprintf "Error: %s\n" message; exit 1 in
    let file_entries = List.filter (fun e -> not (Module_scope.is_module_entry e)) in
    Protocol_decl.device_semantics_files :=
      expand "device-semantics list" !device_semantics_files;
    let prog = Protocol_decl.lower prog in
    (* GitHub issue #1860: the use closure is not enforced yet; the
       references that leave it are a fact a build check ratchets down.
       Written after protocol lowering so generated items are attributed. *)
    if facts_on then
      Out_channel.with_open_bin (fact "useclosure.tsv") (fun out ->
        Use_closure.write out ?arch_dir:!arch_dir
          (Use_closure.attach_generated resolved prog)
          ~interfaces:!Interface_decl.declared
          ~const_refs:!Module_scope.const_refs);
    (* GitHub issue #796: the device-semantics list is a ratchet too. *)
    let stale = Raw_authority_policy.stale_list_entries
        ~entry_kind:"device semantics: file" ~list_name:"device-semantics list"
        ~no_grant:"declares no device protocol" ~compiled_files
        ~granted_files:!Protocol_decl.declared_device_files
        (file_entries !device_semantics_files)
      @ List.map (fun m -> ("", m)) (Module_scope.stale_module_entries
          ~list_name:"device-semantics list" ~no_grant:"declares a device protocol"
          ~granted_files:!Protocol_decl.declared_device_files !device_semantics_files) in
    List.iter (fun (_, message) -> Printf.eprintf "Error: %s\n" message) stale;
    if stale <> [] then exit 1;
    (* GitHub issue #672: under --regions, the built-in definitions are
       planned from this first parse, then parsed before the program's own
       files, which are parsed again (Region_builtin.plan). *)
    (* The region built-ins are expanded only under --regions. Without it a
       program naming IoHandle, RegionBytes or region_bytes_assume used to
       pass type checking and stop in code generation with "Unknown named
       type: IoHandle__T", which names neither the flag nor the source. *)
    if not !regions then
      Option.iter (fun loc ->
        report_error loc "this program uses region built-ins (region, places, \
          slots, RegionPool, IoHandle, RegionBytes, region_of, ...); compile \
          with --regions";
        exit 1) (Region_builtin.mentions_builtins prog);
    let prog =
      if not !regions then prog
      else begin
        let sources = Region_builtin.plan prog in
        Compilation_state.reset ();
        let defs = Region_builtin.parse_planned sources in
        let again =
          try Use_resolver.resolve ?arch_dir:!arch_dir ~parse_file ~prescan:prescan_file input_files
          with Use_resolver.Use_error msg ->
            Printf.eprintf "Error: %s\n" msg;
            exit 1
        in
        defs @ Protocol_decl.lower (List.concat_map snd again)
      end
    in

    if !Ast.precedence_error_sites <> [] then begin
      let sites = List.rev !Ast.precedence_error_sites in
      List.iter (fun (loc, what) -> report_error loc what) sites;
      Printf.eprintf
        "Error: %d ambiguous bitwise/comparison expression(s) require explicit parentheses\n"
        (List.length sites);
      exit 1
    end;

    (* GitHub issue #207: compile-time generics. Expands every
       `generic struct` template actually instantiated into an ordinary,
       fully concrete StructDef under a mangled name, before type
       inference/codegen ever run -- so everything downstream keeps seeing
       only plain, already-monomorphic code, exactly like today. A no-op
       (returns prog unchanged) for any program with no generic struct
       templates at all. *)
    (* GitHub issue #299: validate every `struct publish` declaration and
       synthesise the linear write token that gates its payload stores.
       Before monomorphization so that everything downstream sees only
       ordinary StructDef/OpaqueStructDef declarations. *)
    let source_prog = prog in
    (* GitHub issue #2209: each implementation states the interface that a
       declaration without a body states for it. *)
    Interface_decl.check source_prog;
    (* GitHub issue #988: every file with a mutable global states its
       execution model (Execution_model_policy). Parsed source only, so it
       runs before type checking and fails fast. *)
    if !execution_model_file <> "" then begin
      let errors = Execution_model_policy.check ~policy_file:!execution_model_file
          ~compiled_files source_prog in
      List.iter (function
        | Some loc, message -> report_error loc message
        | None, message -> Printf.eprintf "Error: %s\n" message) errors;
      if errors <> [] then exit 1
    end;
    (* GitHub issue #1669 (D59): lint unreleased_pool needs the whole
       program, so it runs here, on every compilation. *)
    (let errors = Expect_lint.check_program source_prog in
     List.iter (fun (loc, message) -> report_error loc message) errors;
     if errors <> [] then exit 1);
    enter "lower";
    let prog = Publish_record.run prog in
    let prog = Dma_fixed_record.run prog in

    let prog = Monomorphize.run prog in
    (* After monomorphization: lowering region_of and friends walks every
       function, and a generic template's symbolic sizes are only resolved
       here (#672). *)
    let prog = if !regions then Region_builtin.lower prog else prog in

    (* GitHub issue #358: the parser cannot disambiguate `Name[args]`
       between an indexed struct, view, and variant. Resolve that spelling
       once from the complete declaration set before either downstream
       phase sees it. *)
    let prog = Declared_type_resolver.run prog in

    (* HM type inference -- catches type errors and produces resolved types *)
    enter "type-check";
    Expr_types.enabled := true;
    let prog_types = Typechecker.infer_program prog in
    if !dma_fixed_module <> "" then
      Module_scope.check_record_module ~name:!dma_fixed_module
        ~record_files:(Hashtbl.fold (fun r f acc -> (r, f) :: acc)
                         Dma_fixed_registry.decl_files []);

    List.iter (function
      | Ast.FuncDef f when List.mem f.name !external_entries ->
          if Initializer_function.is f then raise (Types.TypeError (f.def_loc, Printf.sprintf
            "--external-entry '%s' has no run-time code: its body is a struct literal, which only a global's initializer may ask for" f.name));
          let key = Call_graph.definition_key prog_types f in
          if Types.StringMap.mem key prog_types.Types.projected_init_requirements then
            raise (Types.TypeError (f.def_loc, Printf.sprintf
              "--external-entry '%s' would erase projected initialization requirements" f.name));
          Option.iter (fun lost -> raise (Types.TypeError (f.def_loc, Printf.sprintf
            "--external-entry '%s' would leave %s unchecked: its caller is outside Takibi; export a wrapper that checks it"
            f.name lost))) (Hashtbl.find_opt Type_inf.unexportable key);
          (match Types.StringMap.find_opt key prog_types.Types.separation_conditions with
           | Some cs when not (Init_separation_domain.Conditions.is_empty cs) ->
               raise (Types.TypeError (f.def_loc, Printf.sprintf
                 "--external-entry '%s' would erase inferred separation: %s; export a checked wrapper that discharges the condition"
                 f.name (Init_separation_domain.show (Init_separation_domain.Conditions.min_elt cs))))
           | _ -> ())
      | _ -> ()) prog;

    enter "policy";
    (* GitHub issue #2138: every mutable global states what protects it. No
       flag turns this off. It also accepts the `unsafe` around a global of
       that kind as necessary. The in-process compiler tests apply it in
       test/test_takibi.ml (hold_to_global_rule). *)
    (let errors = Global_protection.errors source_prog in
     if errors <> [] then begin
       List.iter (fun (loc, message) -> report_error loc message) errors;
       exit 1
     end);
    List.iter (fun (flag, files) ->
      if files <> [] && not !confine_raw_authority then begin
        Printf.eprintf "Error: %s requires --confine-raw-authority\n" flag;
        exit 1
      end) ["--raw-mint-file", !raw_mint_files; "--extern-call-file", !extern_call_files;
            "--unsafe-call-file", !unsafe_call_files;
            "--authority-mint-file", !authority_mint_files];
    if !confine_raw_authority then begin
      let narrow = Raw_authority_policy.[extern_calls, !extern_call_files;
                                         unsafe_calls, !unsafe_call_files;
                                         authority_mints, !authority_mint_files] in
      let errors = Raw_authority_policy.check ~source_program:source_prog
          ~mint_files:(expand "mint list" !raw_mint_files)
          ~narrow () in
      List.iter (fun (loc, message) -> report_error loc message) errors;
      (* GitHub issue #739: the mint list is a ratchet; an entry that no
         longer exists or holds no raw site is rejected. *)
      let stale = Raw_authority_policy.stale_entries ~source_program:source_prog
          ~compiled_files ~mint_files:(file_entries !raw_mint_files) ()
        @ List.concat_map (fun (kind, files) ->
            Raw_authority_policy.stale_narrow_entries kind ~source_program:source_prog
              ~compiled_files ~mint_files:(expand "mint list" !raw_mint_files) files) narrow
        @ List.map (fun m -> ("", m)) (Module_scope.stale_module_entries
            ~list_name:"mint list" ~no_grant:"holds a raw site"
            ~granted_files:(List.map fst (Raw_authority_policy.site_counts
                                            ~source_program:source_prog ()))
            !raw_mint_files) in
      List.iter (fun (_, message) -> Printf.eprintf "Error: %s\n" message) stale;
      if errors <> [] || stale <> [] then exit 1
    end;
    (* GitHub issue #739: per-file raw-site counts, declared or not, for
       choosing the next file to leave the mint list. *)
    if facts_on then begin
      let out = open_out (fact "rawsites.tsv") in
      List.iter (fun (file, n) -> Printf.fprintf out "%d\t%s\n" n file)
        (Raw_authority_policy.site_counts ~source_program:source_prog ());
      close_out out;
      List.iter (fun (table, kind) ->
        let out = open_out (fact table) in
        List.iter (fun (file, n) -> Printf.fprintf out "%d\t%s\n" n file)
          (Raw_authority_policy.narrow_counts kind source_prog);
        close_out out)
        Raw_authority_policy.["externcalls.tsv", extern_calls;
                              "unsafecalls.tsv", unsafe_calls]
    end;

    if facts_on then begin
      let out = open_out (fact "globals.tsv") in
      Global_protection.write_table out source_prog;
      Global_protection.write_uses out source_prog;
      close_out out;
      let out = open_out (fact "fields.tsv") in
      Global_protection.write_fields out source_prog;
      close_out out
    end;

    if facts_on then
      Out_channel.with_open_bin (fact "generated-switches.tsv") (fun out ->
        Call_graph.write_generated_switches out prog);

    let rx_mints = !Type_inf.certified_dma_rx_mints in
    List.iter (fun name ->
      if Kernel_caller_policy.Names.mem name rx_mints then begin
        Printf.eprintf "Error: certified DMA RX mint %s cannot be an external entry\n" name;
        exit 1
      end) !external_entries;
    let caller_rules, rx_mints_only =
      if !kernel_caller_rules <> "" then !kernel_caller_rules, false
      else if Kernel_caller_policy.Names.is_empty rx_mints then "", false
      else !dma_rx_caller_rules, true in
    if rx_mints_only && caller_rules = "" then begin
      Printf.eprintf "Error: a certified DMA RX extent requires a kernel caller policy for its device observation mint\n";
      exit 1
    end;
    if facts_on || caller_rules <> "" || !check_ext2_release_log then begin
      let graph = Call_graph.collect prog prog_types in
      if caller_rules <> "" then begin
        match Kernel_caller_policy.check ~required_rx_mints:rx_mints ~rx_mints_only caller_rules graph with
        | Ok (rules, callers) ->
            (* With --internal-ir-run, stdout is the program's. *)
            Printf.fprintf (if !ir_run = "" then stdout else stderr) "PASS allowed-callers: %d guarded functions and %d reviewed callers; per rule, planted calls, function values and missing callers are checked\n%!"
              rules callers
        | Error problems ->
            List.iter (Printf.eprintf "Error: %s\n") problems;
            exit 1
      end;
      if !check_ext2_release_log then begin
        match Ext2_release_log_policy.check graph with
        | Ok (reached, roots, writers) ->
            Printf.printf "PASS ext2-release-log: %d function(s) reached from %d release root(s) write only through %d named writer(s), and a planted direct write or nested log is refused\n%!"
              reached roots writers
        | Error problems ->
            List.iter (Printf.eprintf "Error: ext2-release-log: %s\n") problems;
            exit 1
      end;
      if facts_on then begin
        Out_channel.with_open_bin (fact "symbols.tsv") (fun out ->
          Call_graph.write_symbols out graph prog_types);
        Out_channel.with_open_bin (fact "callgraph.tsv") (fun out ->
          Out_channel.with_open_bin (fact "source-signatures.tsv") (fun signatures ->
            Call_graph.write_table ~source_signatures:(signatures, source_prog)
              out graph prog_types))
      end
    end;

    enter "unused-check";
    (match Unused_functions.flag_error ~reject:!reject_unused_functions
             ~check_files:!check_unused_files with
     | Some message -> Printf.eprintf "Error: %s\n" message; exit 1
     | None -> ());
    if !reject_unused_functions then begin
      let errors = Unused_functions.check
        ~external_entries:(List.rev !external_entries)
        ~check_files:(List.rev !check_unused_files) prog prog_types in
      List.iter (function
        | Unused_functions.Unknown_entry name ->
            Printf.eprintf "Error: --external-entry names unknown Takibi function '%s'\n" name
        | Unused_functions.Missing_check_file file ->
            Printf.eprintf "Error: --check-unused-file names a file that does not exist: '%s'\n" file
        | Unused_functions.Unknown_check_file file ->
            Printf.eprintf "Error: --check-unused-file contains no Takibi functions: '%s'\n" file
        | Unused_functions.Unused f ->
            report_error f.Ast.def_loc (Printf.sprintf
              "unused function '%s': no reachable caller or declared entry point"
              f.Ast.name)
        | Unused_functions.Test_only_reached f ->
            report_error f.Ast.def_loc (Printf.sprintf
              "#[test_only] function '%s' is reached from a program whose main is not #[test_only]; production code must not call test machinery (#1638)"
              f.Ast.name)) errors;
      if errors <> [] then exit 1
    end;

    begin
      enter "ir";
      if !ir_dir <> "" then mkdir_p !ir_dir;
      let program, missing = Ir_lower.write
          ?text:(if !ir_dir = "" then None
                 else Some (Filename.concat !ir_dir "ir.txt"))
          ~tables:((if !ir_dir = "" then []
                    else [Filename.concat !ir_dir Ir_lower.table_file])
                   @ if !require_ir then [fact Ir_lower.table_file] else [])
          ~sources:compiled_files ~entries:(List.rev !external_entries)
          prog_types prog in
      let refuse errors =
        List.iter (fun (loc, message) -> report_error (Ast.source_loc loc) message) errors;
        if errors <> [] then exit 1 in
      refuse (Ir_check.missing_errors missing);
      if !ir_ownership <> "" then Ir_ownership.write !ir_ownership program;
      let guards = Ir_guards.check ~sites:facts_on program in
      if !ir_borrows <> "" then
        Ir_borrow.write ~changes:guards.changes !ir_borrows program;
      if !ir_guards <> "" then Ir_guards.write !ir_guards guards;
      let per_cpu = Ir_per_cpu.check program in
      if facts_on then Ir_per_cpu.write (fact "percpu.tsv") per_cpu;
      refuse (Ir_check.errors ~guards ~per_cpu program);
      if facts_on then Ir_mint.write (fact "mints.tsv") program;
      if facts_on then begin
        let out = open_out (fact "unsafereach.tsv") in
        Printf.fprintf out "file\tline\tfunction\thow\tthrough\n";
        List.iter (fun (name, loc, how, via) ->
          let (loc : Lexing.position) = Ast.source_loc loc in
          Printf.fprintf out "%s\t%d\t%s\t%s\t%s\n"
            loc.pos_fname loc.pos_lnum name how via
        ) (List.sort (fun (a, (la : Lexing.position), _, _) (b, lb, _, _) ->
             compare (la.pos_fname, la.pos_lnum, a) (lb.pos_fname, lb.pos_lnum, b))
             !Type_inf.unsafe_reach);
        close_out out
      end;
      if facts_on then Ir_guards.write_sites (fact "heldguards.tsv") guards;
      if facts_on then begin
        let sources = Hashtbl.create 1024 in
        List.iter (function
          | Ast.FuncDef f ->
              Hashtbl.replace sources (Call_graph.definition_key prog_types f)
                (f.name, Call_graph.function_file f)
          | _ -> ()) prog;
        Ir_skeleton.write (fact "skeleton.tsv") program
          ~source:(fun key ->
            Option.value (Hashtbl.find_opt sources key) ~default:(key, "-"));
        Ir_bare_mask.record_states program;
        Ir_irq_facts.write (fact "irqmask.tsv") program guards
      end;
      if !ir_run <> "" then begin
        let entry = match List.find_opt (function
            | Ast.FuncDef f -> f.name = !ir_run && f.params = []
            | _ -> false) prog with
          | Some (Ast.FuncDef f) -> Call_graph.definition_key prog_types f
          | _ ->
              Printf.eprintf "Error: --internal-ir-run names no function without parameters: '%s'\n" !ir_run;
              exit 1 in
        let output fd text =
          let channel = if fd = 2 then stderr else stdout in
          output_string channel text; flush channel in
        match Ir_interp.run ~output ~limit:!ir_run_limit program ~entry with
        | Finished status -> exit status
        | Stopped report ->
            prerr_string (Ir_interp.report_text report);
            exit (match report.kind with
              | Violation -> 124 | Trap -> 125 | Refused -> 126)
      end;
      Expr_types.reset ()
    end;

    enter "facts";
    if facts_on then begin
      let op_name = function
        | Ast.Add -> "add" | Ast.Sub -> "sub" | Ast.Mul -> "mul"
        | Ast.Div -> "div" | Ast.Mod -> "mod" | Ast.Shl -> "shl"
        | _ -> assert false
      in
      let describe expr ty facts =
        let rec runtime_base ty = match Types.repr ty with
          | Types.TRefinedInt (_, _, base) | Types.TSingleton (base, _) ->
              runtime_base base
          | base -> base
        in
        match facts with
        | Some facts ->
            let open Value_facts in
            let base = Types.to_string (runtime_base ty) in
            let fact = match facts.exact with
              | Some value -> Printf.sprintf "constant:%s" (to_string value)
              | None -> Printf.sprintf "interval-inclusive:%s..%s"
                  (to_string facts.interval.lo) (to_string facts.interval.hi)
            in
            let excluded = facts.excluded
              |> List.sort_uniq compare_integer
              |> List.map to_string
              |> function [] -> "-" | values -> String.concat "," values
            in
            base, fact, excluded
        | None -> match Types.repr ty with
        | Types.TRefinedInt (lo, hi, base) ->
            Types.to_string base, Printf.sprintf "range:%d..<%d" lo hi, "-"
        | Types.TSingleton (base, n) ->
            Types.to_string base,
            Printf.sprintf "singleton:%s" (Types.static_to_string n), "-"
        | base ->
            let fact = match Type_inf.fold_at_base base expr with
              | Some n -> Printf.sprintf "constant:%d" n
              | None -> "unknown"
            in
            Types.to_string base, fact, "-"
      in
      let sites = Type_inf.overflow_audit_sites () |> List.sort (fun a b ->
        let la = a.Type_inf.overflow_loc and lb = b.Type_inf.overflow_loc in
        compare (la.pos_fname, la.pos_lnum, la.pos_cnum, op_name a.overflow_op)
                (lb.pos_fname, lb.pos_lnum, lb.pos_cnum, op_name b.overflow_op))
      in
      let out = open_out (fact "overflow.tsv") in
      Printf.fprintf out
        "file\tline\tcolumn\toperator\tlhs_type\tlhs_fact\tlhs_excluded\trhs_type\trhs_fact\trhs_excluded\n";
      List.iter (fun site ->
        let loc = site.Type_inf.overflow_loc in
        let lhs_ty, lhs_fact, lhs_excluded =
          describe site.overflow_lhs site.overflow_lhs_ty
          site.overflow_lhs_facts in
        let rhs_ty, rhs_fact, rhs_excluded =
          describe site.overflow_rhs site.overflow_rhs_ty
          site.overflow_rhs_facts in
        Printf.fprintf out "%s\t%d\t%d\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n"
          loc.pos_fname loc.pos_lnum (loc.pos_cnum - loc.pos_bol + 1)
          (op_name site.overflow_op) lhs_ty lhs_fact lhs_excluded
          rhs_ty rhs_fact rhs_excluded
      ) sites;
      close_out out
    end;

    if facts_on then begin
      (* GitHub issue #639: one line per raw-pointer dereference the type
         checker recorded (Type_inf.raw_deref_site), sorted by position. *)
      let sites = Type_inf.raw_deref_sites () |> List.sort (fun a b ->
        let la = a.Type_inf.raw_loc and lb = b.Type_inf.raw_loc in
        compare (a.Type_inf.raw_file, la.pos_lnum, la.pos_cnum, a.raw_form)
                (b.Type_inf.raw_file, lb.pos_lnum, lb.pos_cnum, b.raw_form))
      in
      let out = open_out (fact "rawderef.tsv") in
      Printf.fprintf out "file\tline\tcolumn\tfunction\tform\tpointer\n";
      List.iter (fun site ->
        let loc = site.Type_inf.raw_loc in
        Printf.fprintf out "%s\t%d\t%d\t%s\t%s\t%s\n"
          site.raw_file loc.pos_lnum (loc.pos_cnum - loc.pos_bol + 1)
          site.raw_function site.raw_form site.raw_pointer
      ) sites;
      close_out out
    end;

    enter "forbid-unsafe";
    if !forbid_unsafe then begin
      let unsafe_functions = Types.StringMap.bindings prog_types.functions
        |> List.filter_map (fun (name, info) ->
          if List.mem "unsafe" info.Types.effects then Some name else None)
      in
      if unsafe_functions <> [] then begin
        List.iter (fun name ->
          let message = Printf.sprintf
            "--forbid-unsafe: function '%s' reaches unsafe code" name in
          match Type_inf.inferred_effect_location name with
          | Some loc -> report_error loc message
          | None -> Printf.eprintf "Error: %s\n" message) unsafe_functions;
        exit 1
      end
    end;

    (* GitHub issue #732: one ordinary variant per generic instance. *)
    (* GitHub issue #732: Llvm_gen adds the instances' definitions itself;
       their sizes are registered here, where Type_layout is reachable. *)
    List.iter (function
      | Ast.VariantDef (name, _, cases, _, _) ->
          Type_layout.register_variant name cases
      | _ -> ()) (Generic_variant.instance_defs prog
                    (Type_inf.generic_variant_site_instances ()));
    enter "codegen";
    Llvm_gen.set_external_entries !external_entries;
    let diagnostic_event_file =
      if !diagnostic_event_file = "" then None else Some !diagnostic_event_file in
    Llvm_gen.gen_program ~prog_types ?diagnostic_event_file prog;

    (* GitHub issue #362: the three layout implementations must still
       agree. llvm_gen already checks its own OCaml formula against the
       DataLayout at every sizeof; this checks the third one, which array
       sizes use at parse time and which nothing had been comparing. See
       Type_layout.check_against_codegen for what drifted and for how
       long. *)
    Type_layout.check_against_codegen ();

    (* GitHub issue #286 follow-up (2026-08-13), #1027 step 2: each
       exception frame's field offsets as GAS `.equ` constants, so the
       hand-written assembly (kernel/arch/arm64/kernel/exception_context.inc
       `.include`s exception_context_offsets.inc, a copy of this file) reads
       offsets computed by the same function exception_entry/
       exception_restore codegen calls, never a second reimplementation of
       the packed layout. gen_program has run, so the frames are the real,
       type-checked structs. The frames are the ones an exception_entry or
       exception_restore names; the constants carry no struct prefix, which
       holds while a program has one frame. *)
    if facts_on then begin
      let frames = List.sort_uniq compare (List.filter_map (function
        | Ast.ExceptionEntryDef (_, fields, _) | Ast.ExceptionRestoreDef (_, fields, _) ->
            List.assoc_opt "frame" fields
        | _ -> None) prog) in
      let oc = open_out (fact "frame-offsets.inc") in
      List.iter (fun struct_name ->
        let fields = Hashtbl.find Llvm_gen.struct_fields struct_name in
        let (off, total) =
          Llvm_gen.exception_frame_offsets "cli" "--facts" struct_name in
        Printf.fprintf oc
          "/* GENERATED by takibi --facts (frame-offsets.inc) from the\n";
        Printf.fprintf oc
          " * '%s' struct's own declared field order and type_inf.ml-validated\n"
          struct_name;
        output_string oc
          " * layout -- the same computation exception_entry/exception_restore\n";
        output_string oc
          " * codegen uses internally. Do not edit by hand.\n */\n";
        Printf.fprintf oc "    .equ EXC_CONTEXT_SIZE,          0x%x\n" total;
        List.iter (fun (fname, _fty) ->
          Printf.fprintf oc "    .equ EXC_CONTEXT_%s,          0x%03x\n"
            (String.uppercase_ascii fname) (off fname)
        ) fields) frames;
      close_out oc;

      (* Every struct's layout from LLVM's own target-aware query, so a
         debugger helper (scripts/struct_layout_gdb.py turns rows into GDB
         convenience variables) never keeps a second offset table. One row
         per field, then `.size` and `.members` rows; a leading dot cannot
         be a field name. *)
      let oc = open_out (fact "structs.tsv") in
      output_string oc "struct\tfield\tvalue\n";
      let names = Hashtbl.fold (fun name _ acc -> name :: acc) Llvm_gen.struct_fields []
                  |> List.sort_uniq compare in
      List.iter (fun name ->
        match Llvm_gen.struct_layout name with
        | exception Llvm_gen.Error _ -> ()
        | (offsets, total) ->
            List.iter (fun (field, offset) ->
              Printf.fprintf oc "%s\t%s\t%Ld\n" name field offset) offsets;
            Printf.fprintf oc "%s\t.size\t%Ld\n" name total;
            Printf.fprintf oc "%s\t.members\t%d\n" name
              (Llvm_gen.struct_member_count name)) names;
      close_out oc;

      let oc = open_out (fact "debug-metadata.json") in
      output_string oc (Llvm_gen.debug_type_metadata ());
      close_out oc
    end;

    (* GitHub issue #315/#328 follow-up: an unnecessary unsafe scope is a
       compile error. Both codegen and type inference contribute evidence
       that the scope was genuinely needed (see Llvm_gen.unsafe_use_marker),
       so this is no longer the incomplete codegen-only heuristic whose
       historical false positives required warning-only treatment. Always
       on: unsafe marks an explicit trust decision, and a redundant trust
       boundary has a one-line local fix rather than a compatibility cost. *)
    if !Llvm_gen.unnecessary_unsafe_sites <> [] then begin
      let sites = List.rev !Llvm_gen.unnecessary_unsafe_sites in
      List.iter (fun (loc, what) -> report_error loc what) sites;
      Printf.eprintf "Error: %d unnecessary unsafe site(s)\n"
        (List.length sites);
      exit 1
    end;

    (* Trap sites are rejected by default (--allow-trap opts out): reject the program if any runtime trap check remains.
       The judgment is what the type system could prove at IR-generation
       time -- deliberately NOT whether LLVM's optimizer would fold a given
       check away later (see Llvm_gen.trap_sites' comment). Every unproven
       site is reported, not just the first. *)
    if !forbid_trap && !Llvm_gen.trap_sites <> [] then begin
      let sites = List.rev !Llvm_gen.trap_sites in
      let groups = Trap_diagnostics.group sites in
      List.iter (fun group ->
        report_error group.Trap_diagnostics.loc group.message;
        Option.iter (fun note -> Printf.eprintf "Note: %s\n" note)
          (Trap_diagnostics.instantiation_note group)
      ) groups;
      Printf.eprintf
        "Error: %d runtime trap site(s) remain (listed above); --allow-trap accepts them for bring-up\n"
        (List.length sites);
      exit 1
    end;

    enter "emit";
    if !no_object then ()
    else if !output_file <> "" then
      Llvm_gen.emit_object machine !output_file
    else
      Llvm.dump_module !Llvm_gen.the_module;
    enter "done";
    record_sources ()
  with
  | Typechecker.TypeError (loc, msg) ->
      report_error loc msg;
      exit 1
  | Llvm_gen.Error msg ->
      (* GitHub issue #344: static_assert reports through this exception
         (it is settled during codegen, after monomorphization -- see
         Llvm_gen.check_static_asserts_stmts). Catching it here makes that
         a normal compile-time diagnostic and a nonzero exit status,
         instead of an uncaught OCaml exception trace. Every other
         Llvm_gen.Error is an internal-consistency failure and reads
         better this way too. *)
      (match !Llvm_gen.error_loc with
       | Some loc -> report_error loc msg
       | None -> Printf.eprintf "Error: %s\n" (Binding_name.source_text msg));
      exit 1
  | Typechecker.MultiTypeError errors ->
      (* GitHub issue #327 Stage 1: Type_inf.infer_program's Pass 3 keeps
         checking every function body even after one fails, so this can
         carry more than one error -- report every one of them (mirroring
         the trap-site report's own "report every site, not just the first"
         pattern just below) instead of only the first. *)
      List.iter (fun (loc, msg) -> report_error loc msg) errors;
      Printf.eprintf "Error: %d function(s) failed to type-check (listed above)\n"
        (List.length errors);
      exit 1)
