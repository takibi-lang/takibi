(* Boots an image, Linux or Takibi (#2591), on takibi-hardware's
   instruction-level model of the SoC, with the framebuffer that the model does
   not have (GitHub issue #2588).

     slides_model.exe BOOT.bin SOC.dtb IMAGE --keys K1,K2.. --out DIR --max N

   The checkout's own boot.exe has no framebuffer: a load at its addresses is an
   access fault there. Here the machine's I/O is that model's with two more
   regions, whose places, reset values and read-only registers come from the
   hardware's contract (ip/fb/src/fb_contract.ml), as the RTL's do.

   Each time the UART's text ends in the viewer's prompt, a line "> ", the
   device's memory goes to DIR/screen-<n>, n from 1: the 256 bytes of registers,
   then the whole pages of the pixels. Then the next group of keys is typed, one
   key per 20,000 instructions. After the last group's prompt the run ends with
   status 0. After each group it says how many instructions passed between its
   first key and the prompt that follows. A kernel panic, a trap that nothing
   handles and N instructions end it with status 1.

   What it does not show: caches, bus and pixel timing, the scan-out, and the
   real UART's rate. Nothing here is RTL.

   scripts/run_riscv32_linux_slides.py builds and runs it. *)
open! Base
open Stdio
module Soc = Soc_model.Soc
module Map = Soc_model.Soc_map
module Machine = Rv32_model.Machine
module Contract = Fb.Fb_contract

let page = 4096
let pixel_bytes = (Contract.size Contract.stage1 + page - 1) / page * page
(* As Linux ends its lines, and as Takibi does. *)
let prompts = [ "\n> \r\n"; "\n> \n" ]
let panic = "Kernel panic"

type framebuffer =
  { registers : Bytes.t
  ; pixels : Bytes.t
  }

let put_word b at v =
  for k = 0 to 3 do
    Bytes.set b (at + k) (Char.of_int_exn ((v lsr (8 * k)) land 0xff))
  done
;;

let framebuffer () =
  let registers = Bytes.make Contract.regs_bytes '\000' in
  List.iter Contract.registers ~f:(fun r ->
    Option.iter (Contract.reset Contract.stage1 r.name) ~f:(put_word registers r.offset));
  Array.iteri Contract.default_palette ~f:(fun k rgb ->
    put_word registers (Contract.offset "palette" + (4 * k)) rgb);
  (* Not black and not zero, so that a pixel nobody draws is seen. *)
  { registers; pixels = Bytes.make pixel_bytes '\xa5' }
;;

(* The bits of the word at [offset] that a store changes. *)
let writable offset =
  List.find_map Contract.registers ~f:(fun r ->
    match r.access with
    | Rw when offset >= r.offset && offset < r.offset + (4 * r.count) ->
      Some
        (List.fold r.fields ~init:0 ~f:(fun acc f ->
           acc lor (((1 lsl f.width) - 1) lsl f.lsb)))
    | Rw | Ro -> None)
  |> Option.value ~default:0
;;

let with_framebuffer (io : Machine.io) fb : Machine.io =
  let place addr =
    if addr >= Contract.regs_base && addr < Contract.regs_base + Contract.regs_bytes
    then Some (fb.registers, addr - Contract.regs_base)
    else if addr >= Contract.mem_base && addr < Contract.mem_base + pixel_bytes
    then Some (fb.pixels, addr - Contract.mem_base)
    else None
  in
  { is_io = (fun addr -> Option.is_some (place addr) || io.is_io addr)
  ; load =
      (fun ~addr ~bytes ->
        match place addr with
        | None -> io.load ~addr ~bytes
        | Some (b, at) ->
          List.fold (List.range 0 bytes) ~init:0 ~f:(fun acc k ->
            acc lor (Char.to_int (Bytes.get b (at + k)) lsl (8 * k))))
  ; store =
      (fun ~addr ~bytes ~value ->
        match place addr with
        | None -> io.store ~addr ~bytes ~value
        | Some (b, at) ->
          let keep k =
            if phys_equal b fb.registers
            then (writable (at land lnot 3) lsr (8 * ((at + k) land 3))) land 0xff
            else 0xff
          in
          for k = 0 to bytes - 1 do
            let old = Char.to_int (Bytes.get b (at + k)) in
            let v = (value lsr (8 * k)) land 0xff in
            Bytes.set
              b
              (at + k)
              (Char.of_int_exn (old land lnot (keep k) lor (v land keep k)))
          done)
  }
;;

let () =
  let keys = ref ""
  and out = ref ""
  and max = ref 0
  and files = ref [] in
  Stdlib.Arg.parse
    [ "--keys", Set_string keys, "K1,K2.. typed at the prompts"
    ; "--out", Set_string out, "DIR where the screens go"
    ; "--max", Set_int max, "N the bound, in instructions"
    ]
    (fun f -> files := f :: !files)
    "slides_model.exe BOOT.bin SOC.dtb IMAGE [options]";
  let boot, dtb, image =
    match List.rev !files with
    | [ b; d; i ] when not (String.is_empty !out) -> b, d, i
    | _ ->
      eprintf "slides_model: three files and --out are needed\n";
      Stdlib.exit 2
  in
  let read = In_channel.read_all in
  let flash = Bytes.make Map.flash_bytes '\xff' in
  let put off s =
    Bytes.From_string.blit ~src:s ~src_pos:0 ~dst:flash ~dst_pos:off ~len:(String.length s)
  in
  put Map.flash_dtb_offset (read dtb);
  put Map.flash_kernel_offset (read image);
  let made = Soc.create ~boot_rom:(read boot) ~flash:(Bytes.to_string flash) () in
  let fb = framebuffer () in
  let machine = { made.machine with io = with_framebuffer made.machine.io fb } in
  let soc = { made with machine; machines = [| machine |] } in
  let text = soc.uart.output in
  let ends_in s =
    let n = String.length s in
    Buffer.length text >= n
    && String.equal s (Buffer.To_string.sub text ~pos:(Buffer.length text - n) ~len:n)
  in
  let finish status why =
    eprintf "[model] %s after %d instructions\n" why soc.retired;
    Stdlib.exit status
  in
  let screens = ref 0
  and seen = ref 0
  and typed = ref []
  and next_key = ref 0
  and first_key = ref None
  and groups =
    ref (if String.is_empty !keys then [] else String.split !keys ~on:',')
  in
  let at_prompt () =
    Int.incr screens;
    Option.iter !first_key ~f:(fun first ->
      eprintf "[model] draw %d: %d instructions\n" !screens (soc.retired - first));
    first_key := None;
    Out_channel.write_all
      (Printf.sprintf "%s/screen-%d" !out !screens)
      ~data:(Bytes.to_string fb.registers ^ Bytes.to_string fb.pixels);
    match !groups with
    | [] -> finish 0 "the last prompt"
    | group :: rest ->
      groups := rest;
      typed := String.to_list group;
      next_key := soc.retired + 20_000
  in
  while true do
    if soc.retired >= !max then finish 1 "out of instructions";
    (match Soc.step soc with
     | Ok _ -> ()
     | Error trap ->
       finish 1 ("unhandled trap " ^ Sexp.to_string (Machine.sexp_of_trap trap)));
    (* The SoC's counters read [made]'s. *)
    made.retired <- soc.retired;
    (match !typed with
     | key :: rest when soc.retired >= !next_key ->
       Soc.receive soc (String.of_char key);
       if Option.is_none !first_key then first_key := Some soc.retired;
       typed := rest;
       next_key := soc.retired + 20_000
     | _ -> ());
    let length = Buffer.length text in
    if length > !seen
    then (
      Out_channel.output_string
        stdout
        (Buffer.To_string.sub text ~pos:!seen ~len:(length - !seen));
      Out_channel.flush stdout;
      seen := length;
      if ends_in panic then finish 1 "a kernel panic";
      if List.exists prompts ~f:ends_in then at_prompt ())
  done
;;
