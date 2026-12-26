(* The second rule of SPEC.md, "Generated code rule" (GitHub issue #786): a
   small function that the compiler derives is `inline`.

   Its text said so function by function, and two of the most used did not
   (GitHub issue #2593): each record check of a pool called them several
   times. So the parsers of generated text ask here, and a new helper follows
   the rule without a word in its text.

   Small is a straight body of at most [limit] statements, as an address
   computation, an owner's literal or a forwarded call. A loop or a branch is
   not small, whatever its length: a generator that wants one inlined writes
   `inline` itself. *)

open Ast

let limit = 3

(* The statements of a straight body, or None. *)
let rec straight body =
  List.fold_left (fun total (s : stmt) ->
    match total, s.desc with
    | None, _ -> None
    | Some n, (Return _ | Expr _ | Let _ | LetTuple _) -> Some (n + 1)
    | Some n, (Block inner | UnsafeBlock inner) ->
        Option.map (( + ) n) (straight inner)
    | Some n, StaticAssert _ -> Some n
    | Some _, (Yield _ | If _ | While _ | For _ | ForEach _ | Break | Continue
              | Match _ | LetMatch _) -> None)
    (Some 0) body

let small (f : func) =
  match straight f.body with Some n -> n <= limit | None -> false

let mark = function
  | FuncDef f when small f && not f.is_noinline -> FuncDef { f with is_inline = true }
  | item [@catch_all "only a function has a body to inline"] -> item
