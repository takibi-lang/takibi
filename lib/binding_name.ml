(* The names Unique_names gives to a second binding of a name, `x%2`. No
   source can write one, and no text a person reads shows one. *)
let separator = '%'

(* The name as it was written, for every text a person reads. *)
let source_name name =
  match String.index_opt name separator with
  | Some i -> String.sub name 0 i
  | None -> name

(* A whole text, cut at its names: [name] is given each one with its number,
   [other] each other character. A name is a letter or `_`, name characters,
   `%`, digits; no other text has the form, since `%` between operands is
   printed with spaces. *)
let scan ~name ~other text =
  let n = String.length text in
  let digit c = c >= '0' && c <= '9' in
  let letter c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c = '_' in
  let rec digits i = if i < n && digit text.[i] then digits (i + 1) else i in
  let rec word i = if i < n && (letter text.[i] || digit text.[i]) then word (i + 1) else i in
  let rec go i =
    if i < n then
      if letter text.[i] then begin
        let stop = word i in
        let stop' = if stop + 1 < n && text.[stop] = separator && digit text.[stop + 1]
          then digits (stop + 1) else stop in
        name i (String.sub text i (stop - i)) (String.sub text i (stop' - i));
        go stop'
      end else (other text.[i]; go (i + 1)) in
  go 0

(* The same for a whole text. *)
let source_text text =
  let out = Buffer.create (String.length text) in
  scan text ~name:(fun _ written _ -> Buffer.add_string out written)
    ~other:(Buffer.add_char out);
  Buffer.contents out

(* The pairs of bindings in the text that have one written name. A word of
   the sentence, such as `a`, is no binding: a first binding, which has no
   number, counts only beside a bracket, a dot, a quote or `vs`. *)
let bound_twice text =
  let n = String.length text in
  let in_code i stop =
    let beside c = String.contains "[].&'*+-" c in
    (i > 0 && beside text.[i - 1]) || (stop < n && beside text.[stop])
    || (stop + 4 <= n && String.sub text stop 4 = " vs ")
    || (i >= 4 && String.sub text (i - 4) 4 = " vs ") in
  let first = Hashtbl.create 4 and pairs = ref [] in
  if String.contains text separator then
    scan text ~other:ignore ~name:(fun i written present ->
      if written <> present || in_code i (i + String.length present) then
        match Hashtbl.find_opt first written with
        | None -> Hashtbl.replace first written present
        | Some p when p = present || List.exists (fun (a, _) -> a = p) !pairs -> ()
        | Some p -> pairs := (p, present) :: !pairs);
  List.rev !pairs
