(* GitHub issue #1005: the one table of instruction builtins, in
   Atomic_spec's shape. Each row is a builtin that lowers to one named
   machine instruction at the call site (inline asm, never a call), and
   everything the compiler knows about it is written here: the name the
   language reserves (Language_words), the arguments and result its type
   rule checks (Type_inf), the inline asm and constraints its lowering
   emits (Llvm_gen), and the checker rules that read it by role rather
   than by a name spelled elsewhere (the IRQ flow rule, #809; the raw
   authority sites, Raw_authority_policy). Adding an instruction is one
   row.

   Every operand is a usize; a builtin never lets a runtime value choose
   which register or instruction it names (#226). *)

(* What the call looks like to the type rule and to the emitter. *)
type shape =
  | Read          (* f() -> usize: `mrs $0, <reg>`, result through "=r" *)
  | Bare          (* f() -> void *)
  | Write1        (* f(v) -> void: the value through one "r" input *)
  | Trap4         (* f(x0, x1, x2, x3) -> usize, fixed registers (SMCCC) *)
  | Trap6         (* f(nr, x0, ..., x4) -> usize, fixed registers (Linux) *)

(* The checker rules that recognize a row. *)
type role =
  | Plain
  | Irq_unmask    (* msr DAIFClr, csrsi sstatus.SIE (#2228): the IRQ flow
                     rule's restore (#351, #809) *)
  | Irq_mask      (* msr DAIFSet, csrci sstatus.SIE: its mask *)
  | Irq_save      (* mrs DAIF, csrr sstatus: the saved mask a restore puts
                     back *)
  | Irq_write     (* csrw sstatus, csrw sie: masks or unmasks, as the value
                     says (#2228) *)

(* GitHub issue #1548: the architectures a row can lower on. A triple
   outside these, or an architecture the row lists no asm for, rejects the
   call at type-check time (Type_inf, through Target_info) and again at
   codegen (Llvm_gen). *)
type arch = Aarch64 | X86_64 | Riscv32

let arch_description = function
  | Aarch64 -> "an AArch64"
  | X86_64 -> "an x86-64"
  | Riscv32 -> "a RISC-V"

let arch_of_triple triple =
  let starts prefix =
    String.length triple >= String.length prefix
    && String.sub triple 0 (String.length prefix) = prefix in
  if starts "aarch64" then Some Aarch64
  else if starts "x86_64" then Some X86_64
  else if starts "riscv32" then Some Riscv32
  else None

type t = {
  name : string;
  shape : shape;
  (* The asm per architecture; the first entry is the row's home ISA, the
     one a rejection names. GitHub issue #1035: x86-64 entries exist only
     for the rows a host-native build of kernel code needs (linux_user/
     ext2_host). The constraints are the same on every architecture. *)
  lowerings : (arch * string) list;
  constraints : string;
  role : role;
  (* Raw_authority_policy: the instruction can change what an address
     means (translation registers, TLB maintenance by VA or ASID). *)
  raw_site : bool;
  (* GitHub issue #2137: whether an operand can break a memory rule. An
     instruction without operands is safe: it can order, flush or mask, and
     each of these has a rule of its own or asks nothing. So is TLB
     maintenance: a flushed translation is only read again, and one that was
     not flushed is the fault of the change of the table, not of this call. *)
  safety : Builtin_safety.t;
}

let translation = Builtin_safety.Needs
  "the new translation keeps every live address mapped as its type says"
let trap_state = Builtin_safety.Needs
  "the next trap entry or return finds a valid address or stack there"
let firmware = Builtin_safety.Needs
  "the call that the firmware makes of these numbers touches no memory that \
   this program relies on, and starts a CPU only at an entry made for it"
let system_call = Builtin_safety.Needs
  "every address among the arguments is one that the kernel may read or write \
   for this call, and no mapping in use goes away"


let read name reg =
  { name; shape = Read; lowerings = [Aarch64, "mrs $0, " ^ reg];
    constraints = "=r,~{memory}"; role = Plain; raw_site = false;
    safety = Safe }
let bare name asm =
  { name; shape = Bare; lowerings = [Aarch64, asm];
    constraints = "~{memory}"; role = Plain; raw_site = false;
    safety = Safe }
(* The operand is why each of these rows states its safety. *)
let write1 name asm safety =
  { name; shape = Write1; lowerings = [Aarch64, asm];
    constraints = "r,~{memory}"; role = Plain; raw_site = false; safety }
let also arch asm spec = { spec with lowerings = spec.lowerings @ [arch, asm] }

(* GitHub issue #1548: RISC-V rows (RV32 with Zicsr and Zifencei), the
   instructions the port needs first. A CSR is named by the builtin, never
   by an operand (#226): one row per CSR and direction. *)
let rv_bare name asm = { (bare name asm) with lowerings = [Riscv32, asm] }
let rv_write1 name asm safety =
  { (write1 name "" safety) with lowerings = [Riscv32, asm] }
let rv_bare_read name asm =
  { (read name "") with lowerings = [Riscv32, asm] }
let csrr csr =
  { (read ("csrr_" ^ csr) csr) with lowerings = [Riscv32, "csrr $0, " ^ csr] }
let csrw csr safety =
  { (write1 ("csrw_" ^ csr) "" safety) with
    lowerings = [Riscv32, "csrw " ^ csr ^ ", $0"] }

let all = [
  (* GitHub issue #226/#227: system-register reads. *)
  read "mrs_cntfrq_el0" "cntfrq_el0";
  read "mrs_cntpct_el0" "cntpct_el0";
  read "mrs_sctlr_el1" "sctlr_el1";
  read "mrs_esr_el1" "esr_el1";
  read "mrs_far_el1" "far_el1";
  read "mrs_elr_el1" "elr_el1";
  read "mrs_spsr_el1" "spsr_el1";
  (* GitHub issue #402: ID_AA64MMFR0_EL1.ASIDBits, the ASID width this
     implementation has rather than the 8-bit floor. *)
  read "mrs_id_aa64mmfr0_el1" "id_aa64mmfr0_el1";
  (* GitHub issue #445: which core is asking. WHICH affinity field is
     per-platform and belongs in kernel/platform/*/init.tkb's cpu_id(). *)
  read "mrs_mpidr_el1" "mpidr_el1";
  (* GitHub issue #351: reading the mask is what lets a lock restore it. *)
  { (read "mrs_daif" "daif") with role = Irq_save };
  (* GitHub issue #226: system-register writes and TLB maintenance taking
     the one value the instruction's Xt operand carries. *)
  write1 "msr_cntp_tval_el0" "msr cntp_tval_el0, $0" Safe;
  write1 "msr_cntp_ctl_el0" "msr cntp_ctl_el0, $0" Safe;
  { (write1 "msr_sctlr_el1" "msr sctlr_el1, $0" translation) with raw_site = true };
  { (write1 "msr_mair_el1" "msr mair_el1, $0" translation) with raw_site = true };
  { (write1 "msr_tcr_el1" "msr tcr_el1, $0" translation) with raw_site = true };
  { (write1 "msr_ttbr0_el1" "msr ttbr0_el1, $0" translation) with raw_site = true };
  { (write1 "tlbi_vae1is" "tlbi vae1is, $0" Safe) with raw_site = true };
  { (write1 "tlbi_aside1is" "tlbi aside1is, $0" Safe) with raw_site = true };
  (* GitHub issue #226: zero-argument barriers, TLBI and DAIF immediates. *)
  { (bare "msr_daifclr_irq" "msr DAIFClr, #0x2") with role = Irq_unmask };
  { (bare "msr_daifset_irq" "msr DAIFSet, #0x2") with role = Irq_mask };
  bare "tlbi_vmalle1" "tlbi vmalle1";
  (* GitHub issue #446: the Inner Shareable sibling. *)
  bare "tlbi_vmalle1is" "tlbi vmalle1is";
  (* GitHub issue #1035: the data barriers also lower on x86-64, where
     kernel/fs/ext2/mutation_lock.tkb runs host-natively; `mfence` is the
     store-load ordering the lock's Dekker half needs. *)
  also X86_64 "mfence" (bare "dsb_ish" "dsb ish");
  also X86_64 "mfence" (bare "dsb_ishst" "dsb ishst");
  bare "isb" "isb";
  (* GitHub issue #447: NOT interrupt_wait()'s `wfe`. A core that only
     wants its own interrupt has to say so: every timer tick executes SEV. *)
  (* GitHub issue #1548: RISC-V's wfi is the same instruction with the same
     caveat: it is not interrupt_wait's retained event (#85). *)
  also Riscv32 "wfi" (bare "wfi" "wfi");
  (* GitHub issue #226 and #237: the raw SMCCC conduits, x0-x3 in and x0
     out. RPi5's firmware takes SMC; QEMU `virt` reports "hvc". *)
  { name = "smc4"; shape = Trap4; lowerings = [Aarch64, "smc #0"];
    constraints = "={x0},{x0},{x1},{x2},{x3},~{memory}"; role = Plain;
    raw_site = false; safety = firmware };
  { name = "hvc4"; shape = Trap4; lowerings = [Aarch64, "hvc #0"];
    constraints = "={x0},{x0},{x1},{x2},{x3},~{memory}"; role = Plain;
    raw_site = false; safety = firmware };
  (* GitHub issue #228: the Linux/AArch64 syscall trap, x8 = number, x0-x4
     arguments, x0 result (x0 named twice: the ABI reuses it). *)
  { name = "svc5"; shape = Trap6; lowerings = [Aarch64, "svc #0"];
    constraints = "={x0},{x8},{x0},{x1},{x2},{x3},{x4},~{memory}";
    role = Plain; raw_site = false; safety = system_call };
  (* GitHub issue #1548: RISC-V fences. `fence` is the full iorw,iorw
     barrier; `fence_i` orders instruction fetch after earlier stores
     (Zifencei); `sfence_vma` with no operand flushes every translation and,
     like tlbi_vmalle1, names no address and is not a counted raw site. *)
  rv_bare "fence" "fence";
  rv_bare "fence_i" "fence.i";
  rv_bare "sfence_vma" "sfence.vma";
  (* GitHub issue #1841 slice 5c: the operand forms, as tlbi_aside1is and
     tlbi_vae1is are on AArch64. `sfence_vma_asid(asid)` drops one address
     space's non-global translations, at every level; `sfence_vma_va(va)`
     drops every address space's translations of one page. An operand
     selecting an ASID or a VA is a counted raw site, like the tlbi rows. *)
  { (rv_write1 "sfence_vma_asid" "sfence.vma zero, $0" Safe) with raw_site = true };
  { (rv_write1 "sfence_vma_va" "sfence.vma $0, zero" Safe) with raw_site = true };
  (* GitHub issue #1548: the S-mode CSRs trap entry and the MMU need. A
     satp write changes what every address means: a raw site, like
     msr_ttbr0_el1. *)
  { (csrr "sstatus") with role = Irq_save };
  (* Also SPP, SPIE and SUM: what the next sret returns to, and whether the
     kernel reaches user pages. *)
  { (csrw "sstatus" trap_state) with role = Irq_write };
  csrr "sie"; { (csrw "sie" Safe) with role = Irq_write };
  (* GitHub issue #2228: SIE alone, as the DAIF immediates are on AArch64: the
     name says what is done to the mask, and no value can say otherwise. *)
  { (rv_bare "csrsi_sstatus_sie" "csrsi sstatus, 2") with role = Irq_unmask };
  { (rv_bare "csrci_sstatus_sie" "csrci sstatus, 2") with role = Irq_mask };
  (* GitHub issues #1675, #2511: which hart runs, as entry.S puts it in tp
     and the generated trap entry restores on a trap from U. LLVM never
     allocates tp, so it survives compiled code. *)
  rv_bare_read "read_tp" "mv $0, tp";
  (* GitHub issue #1671: clearing sip.SSIP after an ACLINT SSWI IPI. *)
  csrr "sip"; csrw "sip" Safe;
  csrr "stvec"; csrw "stvec" trap_state;
  csrr "sscratch"; csrw "sscratch" trap_state;
  csrr "sepc"; csrw "sepc" trap_state;
  csrr "scause";
  csrr "stval";
  csrr "satp";
  { (csrw "satp" translation) with raw_site = true };
  (* GitHub issue #1671: the S-mode timer (Sstc, maintainer decision D58):
     the time counter's two halves and stimecmp's two halves on RV32. *)
  csrr "time"; csrr "timeh";
  csrw "stimecmp" Safe; csrw "stimecmph" Safe;
]

module StringMap = Map.Make (String)

let by_name = List.fold_left (fun specs spec ->
  StringMap.add spec.name spec specs
) StringMap.empty all

let find name = StringMap.find_opt name by_name
(* Shared syscall lowering uses the same register contract as this row. *)
let syscall_trap = Option.get (find "svc5")

let is_instruction name = Option.is_some (find name)
let names = List.map (fun spec -> spec.name) all

let arity = function
  | Read | Bare -> 0
  | Write1 -> 1
  | Trap4 -> 4
  | Trap6 -> 6

let returns_value = function
  | Read | Trap4 | Trap6 -> true
  | Bare | Write1 -> false

(* The type rule's message for a call with the wrong number of arguments. *)
let arity_message spec =
  let f = spec.name in
  match spec.shape with
  | Read | Bare -> Printf.sprintf "%s expects no arguments: %s()" f f
  | Write1 -> Printf.sprintf "%s expects one argument: %s(v)" f f
  | Trap4 -> Printf.sprintf "%s expects four arguments: %s(x0, x1, x2, x3)" f f
  | Trap6 ->
      Printf.sprintf "%s expects six arguments: %s(nr, x0, x1, x2, x3, x4)" f f

(* The asm for a target triple, or the reason the row has none there. *)
let asm_for_triple spec triple =
  let lowered = match arch_of_triple triple with
    | Some arch -> List.assoc_opt arch spec.lowerings
    | None -> None in
  match lowered with
  | Some asm -> Ok asm
  | None ->
      let home, home_asm = List.hd spec.lowerings in
      Error (Printf.sprintf
        "%s is %s instruction (%s) with no lowering for target '%s'"
        spec.name (arch_description home) home_asm triple)

let names_with_role role =
  List.filter_map (fun spec ->
    if spec.role = role then Some spec.name else None) all

let raw_site_names =
  List.filter_map (fun spec ->
    if spec.raw_site then Some spec.name else None) all

(* The IRQ flow rules' names (#351, #809), read by role. The rules ask at
   every call of a program, so each list is made once. *)
let has_role role =
  let names = names_with_role role in
  fun name -> List.mem name names
let is_irq_unmask = has_role Irq_unmask
let is_irq_mask = has_role Irq_mask
let is_irq_save = has_role Irq_save

(* GitHub issue #2228: the instructions after which IRQs may be open. *)
let is_irq_write = has_role Irq_write
let unmasking = names_with_role Irq_unmask @ names_with_role Irq_write
let may_unmask name = List.mem name unmasking
let may_mask name = is_irq_mask name || is_irq_write name
