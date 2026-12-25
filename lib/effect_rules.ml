type declaration = Inferred | Required | Local_required | Checked_noreturn
  | Kernel_stop

(* GitHub issue #2236: what becomes of an effect word when the function that
   declares it is used as a value and called through a function type. Every
   rule states it, so a new effect cannot be lost there without a decision.
   [Carried]: the function-pointer row holds it. [Body_only reason]: it
   restricts the function's own body and asks nothing of a caller. [Refused
   reason]: a caller must obey it and a function type cannot say so. *)
type as_value =
  | Carried
  | Body_only of string
  | Refused of string

type rule = {
  name : string;
  declaration : declaration;
  declaration_role : bool;
  as_value : as_value;
  propagates : bool;
  effect_free_forbidden : bool;
  excludes_declared : string list;
  excludes_reachable : string list;
  rejects_unknown_indirect : bool;
  forbids_reentry : bool;
}

type lock_annotation = {
  rank : int;
  label : string;
}

let parse_lock_annotation prefix name =
  let prefix_len = String.length prefix in
  if String.length name <= prefix_len
     || String.sub name 0 prefix_len <> prefix then None
  else
    let rest = String.sub name prefix_len (String.length name - prefix_len) in
    match String.index_opt rest '_' with
    | None -> None
    | Some separator ->
        let rank_text = String.sub rest 0 separator in
        let label = String.sub rest (separator + 1)
          (String.length rest - separator - 1) in
        (match int_of_string_opt rank_text with
         | Some rank when rank >= 0 && label <> "" -> Some { rank; label }
         | _ -> None)

let lock_acquire_annotation =
  parse_lock_annotation "acquires_lock_"

let lock_guard_annotation =
  parse_lock_annotation "lock_guard_"

(* Stands for every acquires_lock_<rank>_<name> word in a rule. *)
let any_lock_class = "acquires_lock_<rank>_<name>"

(* Stands for a call that may unmask interrupts (GitHub issue #2560): an
   instruction of Instr_spec.may_unmask. A declared `restores_saved_irq` states
   it too. *)
let may_unmask = "<unmasks interrupts>"

(* GitHub issue #528: the two checker-only words of the IRQ-restoration rule.
   `irq_masking_guard` marks a function returning a linear guard whose
   acquire saved and masked the interrupt state; `restores_saved_irq` marks
   a function that restores exactly a state its caller saved, which is the
   trusted boundary the rule stops at. Like the lock annotations, neither
   appears in a function-pointer row. *)
let irq_masking_guard_annotation = "irq_masking_guard"

(* GitHub issue #694: an acquisition function whose lock class has exactly
   one instance. Re-acquiring such a class while its guard is live is a
   self-deadlock, so the equal-rank exemption does not apply to it. *)
let single_instance_lock_annotation = "single_instance_lock"
let restores_saved_irq_annotation = "restores_saved_irq"

(* GitHub issue #920: the IRQ mask need not be DAIF.I. With a GICv2
   priority-mask pseudo-NMI the kernel masks ordinary interrupts by writing
   GICC_PMR, an MMIO store the #528/#809 checks cannot recognise as a mask.
   `masks_irq` marks the function that performs that store: every call to it
   is read as msr_daifset_irq is, and its body is trusted rather than
   summarised (it may clear DAIF.I as part of handing the mask to PMR, which
   is not an unmask). Checker-only, like the two words above. *)
let masks_irq_annotation = "masks_irq"

(* GitHub issue #920 (maintainer decision 2): the debug/crash stop escalates
   to the pseudo-NMI, so it can hold a core that owns any lock. The function
   that begins it declares `starts_debug_stop`; every caller of such a
   function must be a `debug_stopped` root (below). Checker-only. *)
let starts_debug_stop_annotation = "starts_debug_stop"

(* GitHub issue #493: the two checker-only words of effect-indexed
   invalidation. `invalidates_<Type>` marks a function after which a
   plain handle of struct type <Type> may name a destroyed object; the
   checker propagates it to every caller. `handle_of_witness` marks the
   trusted accessor that returns the handle of the object its one
   borrowed linear argument proves alive. *)
let invalidation_prefix = "invalidates_"

let invalidation_annotation name =
  let prefix_len = String.length invalidation_prefix in
  if String.length name > prefix_len
     && String.sub name 0 prefix_len = invalidation_prefix
  then Some (String.sub name prefix_len (String.length name - prefix_len))
  else None

let handle_of_witness_annotation = "handle_of_witness"

(* Checker-only destructive boundary, keyed by an indexed authority kind. *)
let record_mutation_annotation name =
  let prefix = "record_mutates_" in
  if String.starts_with ~prefix name && String.length name > String.length prefix
  then Some (String.sub name (String.length prefix)
      (String.length name - String.length prefix))
  else None

(* A logical-context replacement cannot overlap its linear witness kind. *)
let witness_change_annotation name =
  let prefix = "changes_witness_" in
  if String.starts_with ~prefix name && String.length name > String.length prefix
  then Some (String.sub name (String.length prefix)
      (String.length name - String.length prefix))
  else None

(* GitHub issue #1586 (maintainer D40 (2)): the one sleep primitive that
   reaches context-changing leaves but returns as the same logical context.
   Its callers inherit no change summary; its own body is still checked. *)
let witness_preserve_annotation name =
  let prefix = "preserves_witness_" in
  if String.starts_with ~prefix name && String.length name > String.length prefix
  then Some (String.sub name (String.length prefix)
      (String.length name - String.length prefix))
  else None

(* A private, checked source-loan to destination-authority return boundary. *)
let loan_transfer_annotation = "loan_transfer"

(* GitHub issue #850: the checker-only words, one row each. `dynamic_rule`
   accepts exactly the words this table matches, and `markdown` prints it
   into EFFECTS.md, so a new word changes that tracked contract document
   (DECISIONS.md 2026-10-24: no new such word). *)
type checker_word = {
  pattern : string;
  matches : string -> bool;
  marks : string;
  read_by : string;
  replaced_by : string;
}

let exact word name = String.equal name word
let some f name = f name <> None

let checker_words = [
  { pattern = any_lock_class;
    matches = some lock_acquire_annotation;
    marks = "a function that acquires the ranked lock class <name>";
    read_by = "lock rank order";
    replaced_by = "ranked lock token (#789)" };
  { pattern = "lock_guard_<rank>_<name>";
    matches = some lock_guard_annotation;
    marks = "a function returning the linear guard of lock class <name>";
    read_by = "lock rank order";
    replaced_by = "ranked lock token (#789)" };
  { pattern = "single_instance_lock";
    matches = exact single_instance_lock_annotation;
    marks = "an acquisition whose lock class has one instance";
    read_by = "lock rank order, equal-rank self-deadlock (#694)";
    replaced_by = "ranked lock token (#789)" };
  { pattern = "irq_masking_guard";
    matches = exact irq_masking_guard_annotation;
    marks = "a function returning a guard that saved and masked IRQs";
    read_by = "IRQ restoration (#528), release order (#2227)";
    replaced_by = "IrqState token (#638, #850)" };
  { pattern = "restores_saved_irq";
    matches = exact restores_saved_irq_annotation;
    marks = "the trusted restore of a state its caller saved";
    read_by = "IRQ restoration (#528)";
    replaced_by = "IrqState token (#638, #850)" };
  { pattern = "masks_irq";
    matches = exact masks_irq_annotation;
    marks = "a call read as msr_daifset_irq (GIC PMR mask); body trusted";
    read_by = "IRQ restoration and IRQ flow (#528, #809, #920)";
    replaced_by = "IrqState token (#638, #850)" };
  { pattern = "starts_debug_stop";
    matches = exact starts_debug_stop_annotation;
    marks = "the function that begins the debug/crash stop";
    read_by = "debug-stop callers must be debug_stopped roots (#920)";
    replaced_by = "IrqState token (#638, #850)" };
  { pattern = "invalidates_<Type>";
    matches = some invalidation_annotation;
    marks = "a call after which a plain <Type> handle may be destroyed";
    read_by = "effect-indexed invalidation (#493)";
    replaced_by = "witness and authority types (#850)" };
  { pattern = "handle_of_witness";
    matches = exact handle_of_witness_annotation;
    marks = "the trusted accessor from a live witness to its handle";
    read_by = "effect-indexed invalidation (#493)";
    replaced_by = "witness and authority types (#850)" };
  { pattern = "record_mutates_<Kind>";
    matches = some record_mutation_annotation;
    marks = "a destructive boundary keyed by an indexed authority kind";
    read_by = "record mutation";
    replaced_by = "witness and authority types (#850)" };
  { pattern = "changes_witness_<Kind>";
    matches = some witness_change_annotation;
    marks = "a logical-context replacement of linear witness kind <Kind>";
    read_by = "witness change";
    replaced_by = "witness and authority types (#850)" };
  { pattern = "preserves_witness_<Kind>";
    matches = some witness_preserve_annotation;
    marks = "a sleep that returns in the same logical context of <Kind> (#1586)";
    read_by = "witness change";
    replaced_by = "witness and authority types (#850)" };
  { pattern = "loan_transfer";
    matches = exact loan_transfer_annotation;
    marks = "a checked source-loan to destination-authority return";
    read_by = "loan transfer";
    replaced_by = "witness and authority types (#850)" };
]

(* Whether a declared word states [fact], a name in [excludes_reachable]. *)
let states fact word =
  word = fact || (fact = any_lock_class && lock_acquire_annotation word <> None)
  || (fact = may_unmask && word = restores_saved_irq_annotation)

let dynamic_rule name =
  let checker_only = List.exists (fun w -> w.matches name) checker_words in
  if not checker_only then None else Some {
      name; declaration = Required; declaration_role = false;
      as_value = Refused "only a direct call is checked against this word";
      propagates = false; effect_free_forbidden = false;
      excludes_declared = []; excludes_reachable = []; rejects_unknown_indirect = false;
      forbids_reentry = false;
    }

let rules = [
  { name = "may_block"; declaration = Inferred; declaration_role = false;
    as_value = Carried; propagates = true; effect_free_forbidden = true;
    excludes_declared = []; excludes_reachable = [];
    rejects_unknown_indirect = false; forbids_reentry = false };
  (* GitHub issue #1350: an unmasked lock whose holder holds the preempt count.
     It never waits for this core, so it is not may_block, but a handler on
     the holder's core would spin forever, so every root that excludes
     may_block excludes this too. #789 derives it from lock rank later. *)
  { name = "no_handler_lock"; declaration = Inferred; declaration_role = false;
    as_value = Carried; propagates = true; effect_free_forbidden = true;
    excludes_declared = []; excludes_reachable = [];
    rejects_unknown_indirect = false; forbids_reentry = false };
  { name = "allocates"; declaration = Inferred; declaration_role = false;
    as_value = Carried; propagates = true; effect_free_forbidden = true;
    excludes_declared = []; excludes_reachable = [];
    rejects_unknown_indirect = false; forbids_reentry = false };
  { name = "locks"; declaration = Inferred; declaration_role = false;
    as_value = Carried; propagates = true; effect_free_forbidden = true;
    excludes_declared = []; excludes_reachable = [];
    rejects_unknown_indirect = false; forbids_reentry = false };
  { name = "logs"; declaration = Inferred; declaration_role = false;
    as_value = Carried; propagates = true; effect_free_forbidden = true;
    excludes_declared = []; excludes_reachable = [];
    rejects_unknown_indirect = false; forbids_reentry = false };
  { name = "requires_mmu"; declaration = Inferred; declaration_role = false;
    as_value = Carried; propagates = true; effect_free_forbidden = false;
    excludes_declared = []; excludes_reachable = [];
    rejects_unknown_indirect = false; forbids_reentry = false };
  { name = "unsafe"; declaration = Local_required; declaration_role = false;
    as_value = Carried; propagates = true; effect_free_forbidden = false;
    excludes_declared = []; excludes_reachable = [];
    rejects_unknown_indirect = false; forbids_reentry = false };
  { name = "interrupt"; declaration = Required; declaration_role = true;
    as_value = Refused "it may run only while IRQs are masked"; propagates = false; effect_free_forbidden = false;
    excludes_declared = ["may_block"; "no_handler_lock"; "allocates"; "logs"; "exception"; "mmu_off"];
    excludes_reachable = ["may_block"; "no_handler_lock"; "allocates"; "logs"; "requires_irq_unmasked"];
    rejects_unknown_indirect = true; forbids_reentry = false };
  (* GitHub issue #920: the handler of the pseudo-NMI -- the world-stop SGI,
     raised above the GIC priority mask so it reaches a core whose ordinary
     IRQs are masked, including one hung inside an IRQ handler. It can
     interrupt a holder of any lock on its own core, so it may take none:
     besides what an `interrupt` root may not reach, an `nmi` root may not
     reach `locks`. Nor may it reach a ranked lock class, whose word does not
     imply `locks`, or anything that may mask interrupts: the save of every
     masking lock, and the RV32 writer of a 64-bit cell (GitHub issue #1937).
     Nor anything that may unmask them: an ordinary interrupt would then run on
     top of the section that this handler interrupted (GitHub issue #2560). *)
  { name = "nmi"; declaration = Required; declaration_role = true;
    as_value = Body_only "restricts what the handler reaches"; propagates = false; effect_free_forbidden = false;
    excludes_declared = ["may_block"; "no_handler_lock"; "allocates"; "logs"; "locks"; "interrupt";
                         "exception"; "mmu_off"];
    excludes_reachable = ["locks"; "may_block"; "no_handler_lock"; "allocates"; "logs";
                          "requires_irq_unmasked"; any_lock_class; masks_irq_annotation; may_unmask];
    rejects_unknown_indirect = true; forbids_reentry = false };
  (* GitHub issue #920 (maintainer decision 3): a function that begins the
     debug/crash stop. Once the machine is stopped that way a held core may
     own any lock, so the stopping side never waits on one: its reachable
     calls exclude `locks`, like an `nmi` root's -- Linux's lock-free panic
     path, made static. It combines with `interrupt` or `exception` (DDB and
     the crash path run in both). It may not return a linear value or a
     variant carrying one, so the stop token cannot leave the checked root. *)
  { name = "debug_stopped"; declaration = Required; declaration_role = true;
    as_value = Body_only "restricts what the stopping side reaches"; propagates = false; effect_free_forbidden = false;
    excludes_declared = ["may_block"; "no_handler_lock"; "allocates"; "locks"; "mmu_off"];
    excludes_reachable = ["locks"; "may_block"; "no_handler_lock"; "allocates";
                          "requires_irq_unmasked"];
    rejects_unknown_indirect = true; forbids_reentry = false };
  { name = "exception"; declaration = Required; declaration_role = true;
    as_value = Body_only "restricts what the handler reaches"; propagates = false; effect_free_forbidden = false;
    excludes_declared = ["may_block"; "no_handler_lock"; "allocates"; "logs"; "interrupt"; "mmu_off"];
    excludes_reachable = ["may_block"; "no_handler_lock"; "allocates"; "logs"; "requires_irq_unmasked"];
    rejects_unknown_indirect = true; forbids_reentry = true };
  { name = "mmu_off"; declaration = Required; declaration_role = true;
    as_value = Body_only "restricts what early boot code reaches"; propagates = false; effect_free_forbidden = false;
    excludes_declared = ["interrupt"; "exception"; "requires_mmu"];
    excludes_reachable = ["requires_mmu"; "requires_devices"];
    rejects_unknown_indirect = true; forbids_reentry = false };
  (* GitHub issue #637 step A: a register reached through an IoHandle needs
     the device map built; boot code that runs before it says so and
     cannot reach one. *)
  { name = "requires_devices"; declaration = Inferred; declaration_role = false;
    as_value = Carried; propagates = true; effect_free_forbidden = false;
    excludes_declared = []; excludes_reachable = [];
    rejects_unknown_indirect = false; forbids_reentry = false };
  { name = "devices_unmapped"; declaration = Required; declaration_role = true;
    as_value = Body_only "restricts what early boot code reaches"; propagates = false; effect_free_forbidden = false;
    excludes_declared = ["requires_devices"];
    excludes_reachable = ["requires_devices"];
    rejects_unknown_indirect = true; forbids_reentry = false };
  (* GitHub issue #809: a function that spins until another core takes an
     interrupt -- the world-stop back-off -- needs this core's IRQs
     unmasked, or two cores retrying with IRQs masked time each other out
     forever (WorldStopRetry.tla, variant maskedbackoff). Declared on the
     back-off itself and inferred for every caller. Rejected three ways:
     reachable from an `interrupt` or `exception` root (their
     excludes_reachable), called while an `irq_masking_guard` guard is live,
     and called after a bare msr_daifset_irq in the same flow (the last two
     in type_inf.ml). #850 reviews the effect set. *)
  { name = "requires_irq_unmasked"; declaration = Inferred;
    declaration_role = false; as_value = Carried; propagates = true;
    effect_free_forbidden = false; excludes_declared = [];
    excludes_reachable = []; rejects_unknown_indirect = false;
    forbids_reentry = false };
  { name = "noreturn"; declaration = Checked_noreturn; declaration_role = false;
    as_value = Body_only "a caller through a value assumes that it returns"; propagates = false; effect_free_forbidden = false;
    excludes_declared = []; excludes_reachable = [];
    rejects_unknown_indirect = false; forbids_reentry = false };
  (* GitHub issue #2136: a noreturn function after which nobody needs what its
     caller still holds. Never inferred: a function that ends in a stop is an
     ordinary noreturn function until it says so. *)
  { name = "kernel_stop"; declaration = Kernel_stop; declaration_role = false;
    as_value = Body_only "a caller through a value assumes that it returns"; propagates = false; effect_free_forbidden = false;
    excludes_declared = []; excludes_reachable = [];
    rejects_unknown_indirect = false; forbids_reentry = false };
]

let find name = match List.find_opt (fun rule -> rule.name = name) rules with
  | Some _ as rule -> rule
  | None -> dynamic_rule name
let in_function_type rule = match rule.as_value with
  | Carried -> true
  | Body_only _ | Refused _ -> false
let names = List.map (fun rule -> rule.name) rules
let propagating = List.filter_map (fun rule ->
  if rule.propagates then Some rule.name else None) rules
let effect_free_forbidden = List.filter_map (fun rule ->
  if rule.effect_free_forbidden then Some rule.name else None) rules

let yes_no = function true -> "yes" | false -> "no"
let declaration_text = function
  | Inferred -> "inferred"
  | Required -> "explicit"
  | Local_required -> "local explicit + inferred"
  | Checked_noreturn -> "checked body / trusted extern"
  | Kernel_stop -> "with `noreturn`; checked body / trusted extern"
let list_text = function [] -> "-" | xs -> String.concat ", " xs

let markdown () =
  let b = Buffer.create 4096 in
  Buffer.add_string b
    "<!-- GENERATED by takibi --generate effects. Do not edit. -->\n\n# Effect relations\n\n";
  Buffer.add_string b
    "| Effect | Declaration | Declaration role | Function pointer row | Propagates | Excludes when co-declared | Forbidden in reachable calls | Unknown indirect call | Re-entry |\n";
  Buffer.add_string b
    "| --- | --- | --- | --- | --- | --- | --- | --- | --- |\n";
  List.iter (fun rule ->
    Printf.bprintf b "| `%s` | %s | %s | %s | %s | %s | %s | %s | %s |\n"
      rule.name (declaration_text rule.declaration)
      (yes_no rule.declaration_role) (yes_no (in_function_type rule))
      (yes_no rule.propagates) (list_text rule.excludes_declared)
      (list_text rule.excludes_reachable)
      (if rule.rejects_unknown_indirect then "rejected" else "allowed")
      (if rule.forbids_reentry then "forbidden" else "allowed")) rules;
  Buffer.add_string b
    "\nA bare `!{}` contract forbids the transitive effects: ";
  Buffer.add_string b (String.concat ", " (List.map (Printf.sprintf "`%s`") effect_free_forbidden));
  Buffer.add_string b
    ". `locks` propagates and is forbidden by `!{}`, but is intentionally allowed from `interrupt` and `exception` roots; an `nmi` root forbids it.\n";
  Buffer.add_string b
    "\nA direct call to an `!{interrupt}` function requires the caller to declare `interrupt`, `exception`, or `nmi`, or to hold a live IRQ-masking guard at that call site. A borrowed parameter of a guard type returned by an `irq_masking_guard` function also counts. The checker rejects a direct call without one of these premises. The `interrupt` role cannot appear in a function-pointer effect row.\n";
  Buffer.add_string b
    "\nA function value with `no_handler_lock` may fill a `fn !{may_block}` slot (a subeffect only there, #1350); the reverse is an error, and every other rule checks each effect by itself.\n";
  Buffer.add_string b
    "\nA function used as a value loses the words that its function type cannot hold. For each word outside the row:\n\n";
  List.iter (fun rule -> match rule.as_value with
    | Carried -> ()
    | Body_only reason ->
        Printf.bprintf b "- `%s`: allowed as a value; %s.\n" rule.name reason
    | Refused reason ->
        Printf.bprintf b "- `%s`: refused as a value; %s.\n" rule.name reason) rules;
  Buffer.add_string b
    "- every checker-only word below: refused as a value; only a direct call is checked against it.\n";
  Buffer.add_string b
    "\n# Checker-only words\n\nAccepted in an explicit `!{...}` row only; never in a function-pointer row, never propagated. No new word is added (DECISIONS.md, 2026-10-24); each row migrates to the replacing type.\n\n| Word | Marks | Read by | Replaced by |\n| --- | --- | --- | --- |\n";
  List.iter (fun w ->
    Printf.bprintf b "| `%s` | %s | %s | %s |\n"
      w.pattern w.marks w.read_by w.replaced_by) checker_words;
  Buffer.contents b
