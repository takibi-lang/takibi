(* What the takibi-hardware SoC's HDMI connector shows (GitHub issue #1628):
   its simulation, with the pins of the framebuffer's scan-out decoded.

     soc_screen.exe BOOT.bin SOC.dtb IMAGE --until TEXT --frame OUT.ppm
                    --max CYCLES --cache DIR [--prompt TEXT --input KEYS]

   The checkout's own simulator (designs/soc_i9/sim/main.ml) prints the UART
   alone, and its --fb gives all three clocks one rate, at which the TMDS lanes
   carry no symbols. This driver runs the same bench (Soc_harness, in lockstep
   with the golden model) and differs in this: the bit clock has half the
   system clock's rate and the pixel clock a fifth of that, so a frame is 4.2
   million cycles, and the four lanes' pins are sampled in each bit clock. Once
   the UART has shown TEXT, it waits for the next vertical sync and writes the
   whole frame that follows it. No signal inside the SoC is read.

   scripts/run_riscv32_core_qemutest.py builds it against the pinned checkout's
   libraries and leaves that checkout as it is. Exit status 0 when the frame is
   written and the bench saw no mismatch and no protocol error. *)
open! Base
open Stdio
module Top = Soc.Soc_top
module H = Soc_bench.Soc_harness
module Map = Soc_model.Soc_map
module Bits = Hardcaml.Bits
module Cyclesim = Hardcaml.Cyclesim
module V = Hardcaml_verilator.With_interface (Top.I) (Top.O)

let mode = Fb.Framebuffer.mode

(* A receiver of the four lanes: aligned on the clock lane, whose symbol has
   five ones and then five zeros, bit 0 first. [frame] is called with each
   whole frame, the pixels between two vertical syncs, or with what is wrong
   with it. *)
module Receiver = struct
  type t =
    { shift : int array
    ; mutable since : int (* bit clocks since the last symbol *)
    ; mutable in_vsync : bool
    ; mutable started : bool
    ; mutable run : int (* pixels of the current line *)
    ; pixels : Buffer.t
    ; mutable fault : string option
    ; frame : (string, string) Result.t -> unit
    }

  let create ~frame =
    { shift = Array.create ~len:4 0
    ; since = 0
    ; in_vsync = false
    ; started = false
    ; run = 0
    ; pixels = Buffer.create (3 * mode.h_active * mode.v_active)
    ; fault = None
    ; frame
    }
  ;;

  let wrong t what = if Option.is_none t.fault then t.fault <- Some what

  let end_line t =
    if t.run <> 0 && t.run <> mode.h_active
    then wrong t (Printf.sprintf "a line of %d pixels" t.run);
    t.run <- 0
  ;;

  let end_frame t =
    if t.started
    then (
      let lines = Buffer.length t.pixels / (3 * mode.h_active) in
      if lines <> mode.v_active then wrong t (Printf.sprintf "%d lines" lines);
      t.frame
        (match t.fault with
         | Some what -> Error what
         | None -> Ok (Buffer.contents t.pixels)));
    t.started <- true;
    t.fault <- None;
    Buffer.clear t.pixels
  ;;

  let symbols t =
    match Array.map [| 2; 1; 0 |] ~f:(fun lane -> Dvi_bench.Bench.decode t.shift.(lane)) with
    | [| Data red; Data green; Data blue |] ->
      t.run <- t.run + 1;
      List.iter [ red; green; blue ] ~f:(fun c -> Buffer.add_char t.pixels (Char.of_int_exn c))
    | [| Control _; Control _; Control { c1 = vsync; _ } |] ->
      end_line t;
      let active = Bool.equal vsync mode.vsync_positive in
      if active && not t.in_vsync then end_frame t;
      t.in_vsync <- active
    | _ -> wrong t "lanes that disagree on what is a pixel"
  ;;

  (* One bit clock: two bits a lane, [d0] first. *)
  let step t ~d0 ~d1 =
    for lane = 0 to 3 do
      let bit d = (d lsr lane) land 1 in
      t.shift.(lane) <- (t.shift.(lane) lsr 2) lor (bit d0 lsl 8) lor (bit d1 lsl 9)
    done;
    t.since <- t.since + 1;
    if t.shift.(3) = Dvi.Dvi_tx.clock_symbol
    then (
      if t.since <> 5 then wrong t "a symbol out of step";
      t.since <- 0;
      symbols t)
  ;;
end

let () =
  let until = ref ""
  and frame = ref ""
  and cache = ref ""
  and prompt = ref ""
  and input = ref ""
  and max = ref 0
  and files = ref [] in
  Stdlib.Arg.parse
    [ "--until", Set_string until, "TEXT the UART's text that the frame comes after"
    ; "--frame", Set_string frame, "FILE where the frame goes"
    ; "--cache", Set_string cache, "DIR where the compiled model is kept"
    ; "--prompt", Set_string prompt, "TEXT the UART's text that KEYS answer"
    ; "--input", Set_string input, "KEYS typed once"
    ; "--max", Set_int max, "CYCLES the bound"
    ]
    (fun f -> files := f :: !files)
    "soc_screen.exe BOOT.bin SOC.dtb IMAGE [options]";
  let boot, dtb, image =
    match List.rev !files with
    | [ b; d; i ] when not (String.is_empty !until || String.is_empty !frame) -> b, d, i
    | _ ->
      eprintf "soc_screen: three files, --until and --frame are needed\n";
      Stdlib.exit 2
  in
  let read = In_channel.read_all in
  let flash = Bytes.make Map.flash_bytes '\xff' in
  let put off s =
    Bytes.From_string.blit ~src:s ~src_pos:0 ~dst:flash ~dst_pos:off ~len:(String.length s)
  in
  put Map.flash_dtb_offset (read dtb);
  put Map.flash_kernel_offset (read image);
  let boot_rom = H.words_of_string (read boot) in
  let sim =
    V.create
      ~cache:(Hashed { cache_dir = !cache })
      ~verilator_config:Testlib.Verilator_config.config
      ~clock_names:[ "clock" ]
      (Top.create
         (H.config ~framebuffer:true ~boot_rom ())
         (Hardcaml.Scope.create ~flatten_design:true ()))
  in
  let i = Cyclesim.inputs sim
  and o = Cyclesim.outputs sim in
  let seen = ref false
  and captured = ref None
  and wanted = ref false
  and cycle = ref 0 in
  let receiver =
    Receiver.create ~frame:(fun got ->
      (* The first sync after the text starts the frame, the next ends it. *)
      if !wanted && Option.is_none !captured then captured := Some got;
      if !seen then wanted := true)
  in
  (* After each system clock: the pins, then the next cycle's bit and pixel
     clocks. The bench stops when the core halts, and is told so here. *)
  let after () =
    let phase = !cycle % 10 in
    if phase % 2 = 0
    then
      Receiver.step receiver ~d0:(Bits.to_int !(o.dvi_d0)) ~d1:(Bits.to_int !(o.dvi_d1));
    Int.incr cycle;
    let phase = !cycle % 10 in
    let reset = Bits.of_bool (!cycle < 100) in
    i.bit_clock := Bits.of_bool (phase % 2 = 0);
    i.pixel_clock := Bits.of_bool (phase < 5);
    i.pixel_clear := reset;
    i.bit_clear := reset;
    if Option.is_some !captured then o.core.halted := Bits.vdd
  in
  let sim = Cyclesim.Private.modify sim [ After, After_clock_edge, after ] in
  let r =
    H.run
      ~sim
      ~framebuffer:true
      ~boot_rom
      ~flash:(Bytes.to_string flash)
      ~input:!input
      ~prompt:!prompt
      ~until:(fun out ->
        if (not !seen) && String.is_substring out ~substring:!until then seen := true;
        false)
      ~max_cycles:!max
      ~on_output:(fun c ->
        Out_channel.output_char stdout c;
        Out_channel.flush stdout)
      ()
  in
  eprintf
    "\n[sim] %d cycles (%.2f s at 50 MHz), %d instructions in lockstep, %d interrupts\n"
    r.cycles
    (Float.of_int r.cycles /. 50e6)
    r.retired
    r.interrupts;
  let faults =
    Option.to_list (Option.map r.mismatch ~f:(( ^ ) "LOCKSTEP MISMATCH: "))
    @ List.map r.sdram_violations ~f:(( ^ ) "SDRAM: ")
    @ List.map r.flash_errors ~f:(( ^ ) "flash: ")
    @
    match !captured with
    | Some (Ok pixels) ->
      Out_channel.write_all
        !frame
        ~data:(Printf.sprintf "P6 %d %d 255\n%s" mode.h_active mode.v_active pixels);
      []
    | Some (Error what) -> [ "the frame has " ^ what ]
    | None -> [ (if !seen then "no whole frame" else "the text did not come") ]
  in
  List.iter faults ~f:(eprintf "[sim] %s\n");
  if List.is_empty faults
  then eprintf "[sim] OK\n"
  else (
    eprintf "[sim] FAIL\n";
    Stdlib.exit 1)
;;
