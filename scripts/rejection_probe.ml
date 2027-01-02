(* GitHub issue #2866: compiled into a COPY of lib/ by
   scripts/rejection_sites.py, never into the compiler itself. Each rejection
   site calls in here, so that a run records which sites it reached and one
   site can be switched off. *)

let log = Sys.getenv_opt "TAKIBI_SITE_LOG"

let off =
  match Sys.getenv_opt "TAKIBI_SITE_DISABLE" with
  | Some s -> int_of_string s
  | None -> -1

let seen : (int, unit) Hashtbl.t = Hashtbl.create 64

(* Written at once, so that a run that is killed keeps what it reached. *)
let hit n =
  match log with
  | Some path when not (Hashtbl.mem seen n) ->
      Hashtbl.add seen n ();
      let out = open_out_gen [ Open_append; Open_creat ] 0o644 path in
      Printf.fprintf out "%d\n" n;
      close_out out
  | _ -> ()

(* Where a value is needed and nothing else can give it, switching off means
   reporting something else: no handler of the compiler takes this one. *)
exception Disabled of int

let keep n = hit n; n <> off
let drop n = not (keep n)
let unit n f = if keep n then f ()
let any n f = hit n; if n = off then raise (Disabled n) else f ()

let dropped = "\000dropped"
let message n f = if keep n then f () else dropped
let live errors = List.filter (fun (_, message) -> message <> dropped) errors
