(* Source-visible target contracts shared by parsing, type checking, and
   lowering.  This module deliberately has no LLVM dependency. *)

type dma_cache_contract =
  | Cache_line of int
  | Coherent
  | Unsupported

(* GitHub issue #227 item 2: how many hardware exception vector slots a
   `vector_table { N => target; ... }` declaration must list, exhaustively,
   for the selected target -- an architecture fact (AArch64's VBAR_ELn
   covers exactly 16: 4 exception classes x 4 sources), not a language one.
   `Unsupported` targets reject `vector_table` at type-check time, same
   shape as `dma_cache_contract`'s `Unsupported` case just below -- neither
   AMD64 nor RISC-V has this declared yet (issue #227's own Non-goal: other
   ports are free to declare their own when they need one). *)
type vector_table_contract =
  | Fixed_slots of int
  | Unsupported

(* Inference-only unit tests do not construct an LLVM target and retain the
   historical Cortex-M contract.  The CLI always calls [configure] first. *)
let dma_cache = ref (Cache_line 32)
let vector_table = ref Unsupported
let pointer_bits = ref 32
(* GitHub issue #1552: the data layout's own pointer width. [pointer_bits]
   is what the type checker reasons with, and --internal-check-pointer-bits
   overrides it; this one is never overridden, so a fact about the emitted
   object (a codegen-decided offsetof) is recounted at the width the object
   was laid out with. Equal to [pointer_bits] without the override. *)
let layout_pointer_bits = ref 32
let checked_kernel_pan_frame = ref false
(* GitHub issue #1548: the configured triple, so the type checker can reject
   an instruction or atomic builtin the target has no lowering for.  None
   (inference-only tests, before [configure]) keeps the historical
   target-agnostic acceptance; codegen still rejects there. *)
let configured : string option ref = ref None

let reset () =
  checked_kernel_pan_frame := false;
  dma_cache := Cache_line 32;
  vector_table := Unsupported;
  pointer_bits := 32;
  layout_pointer_bits := 32;
  configured := None

let starts_with s prefix =
  let n = String.length prefix in
  String.length s >= n && String.sub s 0 n = prefix

(* GitHub issue #1547: [pointer_bits] is the target data layout's pointer
   width (Llvm_gen.setup_target reads it from the configured TargetMachine),
   so usize/isize and their range obligations match the backend on every
   triple; a prefix list typed riscv64's usize as 32 bits.  Callers without
   an LLVM target (inference-only tests) state the width explicitly. *)
let configure ~pointer_bits:bits triple =
  if bits <> 32 && bits <> 64 then
    invalid_arg (Printf.sprintf
      "Target_info.configure: unsupported pointer width %d for %s" bits triple);
  pointer_bits := bits;
  layout_pointer_bits := bits;
  configured := Some triple;
  dma_cache :=
    if starts_with triple "aarch64" then Cache_line 64
    else if starts_with triple "arm" || starts_with triple "thumb" then
      Cache_line 32
    (* GitHub issue #1867, maintainer decision 2026-12-19 (A'): RV32 DMA is
       non-coherent with Zicbom cache maintenance (cbo.clean/flush/inval),
       the model of market RISC-V SoCs and of Linux's riscv,cbom-block-size.
       The block size is fixed at 32 for the riscv32 targets (QEMU run with
       cbom_blocksize=32, the takibi-hardware core). riscv64 stays
       Unsupported: real RV64 SoCs use 64-byte blocks, so it is not the
       same contract. Codegen requires +zicbom in --features. *)
    else if starts_with triple "riscv32" then Cache_line 32
    else if starts_with triple "x86_64" || starts_with triple "i386"
         || starts_with triple "i486" || starts_with triple "i586"
         || starts_with triple "i686" then Coherent
    else Unsupported;
  vector_table :=
    if starts_with triple "aarch64" then Fixed_slots 16
    else Unsupported

let dma_cache_contract () = !dma_cache

(* GitHub issue #2669: an AMD64 triple that does not name Linux is a
   kernel's. There an interrupt uses the interrupted stack, so no data may
   lie below rsp (no red zone); the vector and x87 registers belong to user
   code and no entry saves them; and the kernel runs in the top 2 GiB. The
   test is "not Linux", not "names none": x86_64-elf is freestanding too,
   and code that keeps a red zone there fails without any message. *)
let amd64_kernel_codegen triple =
  (starts_with triple "x86_64" || starts_with triple "amd64")
  && not (Text_search.contains triple "linux")

(* Appended after the request's own features, so that they hold against a
   --cpu that has more. Disabling sse also disables all that needs it. *)
let amd64_kernel_disabled_features = "-mmx,-sse,-x87,+soft-float"

(* The request for what kernel code generation turns off: it is refused,
   not dropped. *)
let amd64_kernel_refused_features features =
  List.filter (fun feature ->
    feature = "-soft-float"
    || List.exists (fun name -> starts_with feature ("+" ^ name))
         ["mmx"; "sse"; "ssse"; "avx"; "x87"; "fma"; "3dnow"])
    (String.split_on_char ',' features)

(* GitHub issue #1557: interrupt_wait/interrupt_notify lower to a retained
   event (wfe/sev) only on ARM.  One function decides it for both the type
   checker (which rejects the builtin on a configured target without one)
   and codegen, so the two stages cannot disagree.  WFI is deliberately not
   a substitute: it does not retain a notification (#85).  On riscv32 and on
   an AMD64 kernel target (#2700) the pair are two functions of the program
   instead, and Event_call has turned the calls into theirs before the type
   checker asks here; a builtin that is left is in a program without the
   function. *)
let interrupt_event_file triple =
  if starts_with triple "riscv32" then
    Some "kernel/arch/riscv/kernel/event_wait.tkb"
  else if amd64_kernel_codegen triple then
    Some "kernel/arch/amd64/kernel/event_wait.tkb"
  else None

(* On AMD64 the wait halts by `sti; hlt`, so it sets IF whatever it found:
   its function has to refuse a masked caller. *)
let interrupt_wait_sets_irq () =
  match !configured with
  | Some triple -> amd64_kernel_codegen triple
  | None -> false

let interrupt_event_function builtin =
  match Option.bind !configured interrupt_event_file, builtin with
  | Some _, "interrupt_wait" -> Some "arch_event_wait"
  | Some _, "interrupt_notify" -> Some "arch_event_notify"
  | _ -> None

let interrupt_event_asm ~notify triple =
  let builtin = if notify then "interrupt_notify" else "interrupt_wait" in
  if starts_with triple "aarch64" || starts_with triple "arm"
     || starts_with triple "thumb" then
    Ok (if notify then "sev" else "wfe")
  else match interrupt_event_file triple with
    | Some file ->
        Error (Printf.sprintf
          "%s has no lowering for target '%s' in this program: it is a call \
           of %s there, which the program does not define; arch_event_wait \
           and arch_event_notify are in %s"
          builtin triple
          (if notify then "arch_event_notify" else "arch_event_wait") file)
    | None ->
        Error (Printf.sprintf
          "%s has no lowering for target '%s': interrupt event wait/notify \
           needs a retained event (ARM wfe/sev), and WFI is not a substitute"
          builtin triple)
(* GitHub issue #1578: exception_entry / exception_restore emit a
   target-specific save/restore sequence, so only a triple with a frame
   kind has a lowering.  Like [interrupt_event_asm], one function decides
   it for the type checker (which rejects the declaration on a configured
   target without one) and for codegen.  GitHub issue #1671 adds riscv32:
   x1-x31 and sepc/sstatus/scause/stval, ending in sret, with the frame,
   dispatch, after_switch and stack_guard keys (Riscv32_frame).  GitHub
   issue #2698 adds an AMD64 kernel: the general registers, the vector
   number, the error code and the CPU's own five words, ending in iretq,
   with the frame, dispatch and after_switch keys (Amd64_frame).  A hosted
   x86-64 target has no lowering. *)
type exception_frame_kind = Aarch64_frame | Riscv32_frame | Amd64_frame

let exception_frame_kind ~what triple =
  if starts_with triple "aarch64" then Ok Aarch64_frame
  else if starts_with triple "riscv32" then Ok Riscv32_frame
  else if amd64_kernel_codegen triple then Ok Amd64_frame
  else
    Error (Printf.sprintf
      "%s has no lowering for target '%s': its generated entry saves and \
       restores an AArch64, riscv32 or AMD64 kernel exception frame"
      what triple)

(* GitHub issue #2710: the keys that make an AMD64 `exception_entry` the
   entry of the `syscall` instruction. *)
let exception_frame_syscall_keys = ["syscall_cpu"; "user_cs"; "user_ss"]

(* Which declaration keys a frame kind lowers. The type checker refuses
   the others; codegen asserts the same decision. *)
let exception_frame_key_lowered kind key =
  match kind with
  | Aarch64_frame -> not (List.mem key exception_frame_syscall_keys)
  | Riscv32_frame ->
      List.mem key ["frame"; "dispatch"; "after_switch"; "stack_guard_shift";
                    "stack_guard_stack"; "stack_guard_handler"]
  | Amd64_frame ->
      List.mem key ["frame"; "dispatch"; "after_switch"]
      || List.mem key exception_frame_syscall_keys

(* The refusal of a key that [exception_frame_key_lowered] does not take. *)
let exception_frame_keys_taken = function
  | Aarch64_frame ->
      "AArch64 takes every key but syscall_cpu, user_cs and user_ss"
  | Riscv32_frame ->
      "riscv32 takes only frame, dispatch, after_switch and the stack_guard \
       keys"
  | Amd64_frame ->
      "AMD64 takes only frame, dispatch, after_switch, syscall_cpu, user_cs \
       and user_ss"

let exception_frame_arch_name = function
  | Aarch64_frame -> "AArch64"
  | Riscv32_frame -> "riscv32"
  | Amd64_frame -> "AMD64"

(* Every kernel stack holds a word, so its size is at least one bit position
   below the address's width. *)
let exception_frame_address_bits = function
  | Aarch64_frame | Amd64_frame -> 64
  | Riscv32_frame -> 32

let exception_frame_lowering ~what triple =
  Result.map (fun _ -> ()) (exception_frame_kind ~what triple)

(* The type checker's view: the configured target's frame kind, AArch64
   before [configure] (inference-only tests keep their historical
   acceptance). *)
let configured_exception_frame_kind () =
  match !configured with
  | None -> Aarch64_frame
  | Some triple ->
      (match exception_frame_kind ~what:"exception frame" triple with
       | Ok kind -> kind
       | Error _ -> Aarch64_frame)

(* GitHub issue #1578: the other two surfaces the riscv32 sweep found that
   the type checker accepted and codegen refused.  Publication records
   lower their acquire/release pair to AArch64 ldar/stlr, x86-64 mov/xchg or
   (GitHub issue #1866) the RV32 fence mapping the atomics use;
   io_readv/io_writev need the AArch64 syscall ABI or native Linux/AMD64. *)
let publication_lowering ~what triple =
  if starts_with triple "aarch64" || starts_with triple "x86_64"
     || starts_with triple "riscv32" then Ok ()
  else
    Error (Printf.sprintf
      "%s has no lowering for target '%s': publication records are \
       implemented for AArch64, x86-64 and riscv32 only"
      what triple)

let io_vector_lowering ~what triple =
  if starts_with triple "aarch64"
     || (starts_with triple "x86_64" && Text_search.contains triple "linux")
  then Ok ()
  else
    Error (Printf.sprintf
      "%s has no lowering for target '%s': it requires the AArch64 syscall \
       ABI or native Linux/AMD64"
      what triple)

(* GitHub issue #1578: dma_publish/dma_consume (and the barriers inside the
   DMA cache builtins) lower to a fence on ARM, x86 and RISC-V only. *)
let device_barrier_lowering ~what triple =
  if starts_with triple "aarch64" || starts_with triple "arm"
     || starts_with triple "thumb" || starts_with triple "x86_64"
     || starts_with triple "i386" || starts_with triple "i486"
     || starts_with triple "i586" || starts_with triple "i686"
     || starts_with triple "riscv32" || starts_with triple "riscv64"
  then Ok ()
  else
    Error (Printf.sprintf
      "%s has no lowering for target '%s': DMA/device barriers are \
       implemented for ARM, x86 and RISC-V only"
      what triple)

(* The type-check side of every lowering decision above: [None]
   (inference-only tests, before [configure]) keeps the historical
   target-agnostic acceptance. *)
let check_configured lowering =
  match !configured with
  | None -> Ok ()
  | Some triple -> lowering triple
let vector_table_contract () = !vector_table
let pointer_bit_width () = !pointer_bits
let layout_pointer_bit_width () = !layout_pointer_bits
let configured_triple () = !configured

let dma_cache_line () =
  match !dma_cache with
  | Cache_line n -> Some n
  | Coherent -> Some 1
  | Unsupported -> None
