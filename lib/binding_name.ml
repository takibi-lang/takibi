(* The names Unique_names gives to a second binding of a name, `x%2`. No
   source can write one, and no text a person reads shows one. *)
let separator = '%'

(* The name as it was written, for every text a person reads. *)
let source_name name =
  match String.index_opt name separator with
  | Some i -> String.sub name 0 i
  | None -> name

(* The same for a whole text: a letter or `_`, name characters, `%`, digits.
   No other text has the form: `%` between operands is printed with spaces. *)
let source_text text =
  let n = String.length text in
  let digit c = c >= '0' && c <= '9' in
  let letter c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c = '_' in
  let out = Buffer.create n in
  let rec digits i = if i < n && digit text.[i] then digits (i + 1) else i in
  let rec word i = if i < n && (letter text.[i] || digit text.[i]) then word (i + 1) else i in
  let rec go i =
    if i < n then
      if letter text.[i] then begin
        let stop = word i in
        Buffer.add_string out (String.sub text i (stop - i));
        go (if stop + 1 < n && text.[stop] = separator && digit text.[stop + 1]
            then digits (stop + 1) else stop)
      end else (Buffer.add_char out text.[i]; go (i + 1)) in
  go 0;
  Buffer.contents out
