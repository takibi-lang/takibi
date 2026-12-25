(* Integers of the compiler that never wrap: a sign and an unsigned 64-bit
   magnitude. They hold every value of every integer type, -2^63 to 2^64 - 1,
   which OCaml's int (63 bits) and a signed Int64 do not. An operation whose
   result has a larger magnitude gives None, so a caller cannot take a
   wrapped result for the mathematical one (GitHub issue #2439). *)

type sign = Negative | Zero | Positive [@@deriving show]
type integer = { sign : sign; magnitude : int64 } [@@deriving show]

let compare_magnitude = Int64.unsigned_compare

let compare_integer a b =
  match a.sign, b.sign with
  | Negative, Negative -> compare_magnitude b.magnitude a.magnitude
  | Negative, _ -> -1
  | _, Negative -> 1
  | Zero, Zero -> 0
  | Zero, Positive -> -1
  | Positive, Zero -> 1
  | Positive, Positive -> compare_magnitude a.magnitude b.magnitude

let equal_integer a b = compare_integer a b = 0

let zero = { sign = Zero; magnitude = 0L }

let positive magnitude =
  if magnitude = 0L then zero else { sign = Positive; magnitude }

let negative magnitude =
  if magnitude = 0L then zero else { sign = Negative; magnitude }

let of_signed_int64 value =
  if value >= 0L then positive value else negative (Int64.neg value)

let of_unsigned_int64 = positive

let of_int value = of_signed_int64 (Int64.of_int value)

let to_string value =
  match value.sign with
  | Zero -> "0"
  | Positive -> Printf.sprintf "%Lu" value.magnitude
  | Negative -> Printf.sprintf "-%Lu" value.magnitude

(* The low 64 bits, as a machine word holds them. *)
let pattern value =
  if value.sign = Negative then Int64.neg value.magnitude else value.magnitude

(* The native int of the same value, when there is one. *)
let to_int value =
  if compare_magnitude value.magnitude (Int64.of_int max_int) > 0 then
    (if value = negative (Int64.neg (Int64.of_int min_int)) then Some min_int
     else None)
  else
    let n = Int64.to_int value.magnitude in
    Some (if value.sign = Negative then - n else n)

let neg value = match value.sign with
  | Negative -> positive value.magnitude
  | Zero -> zero
  | Positive -> negative value.magnitude

let add a b =
  let larger, smaller =
    if compare_magnitude a.magnitude b.magnitude >= 0 then a, b else b, a in
  let signed magnitude =
    if larger.sign = Negative then negative magnitude else positive magnitude in
  if larger.sign = smaller.sign then
    let sum = Int64.add a.magnitude b.magnitude in
    if compare_magnitude sum a.magnitude < 0 then None else Some (signed sum)
  else Some (signed (Int64.sub larger.magnitude smaller.magnitude))

let sub a b = add a (neg b)

let mul a b =
  if a.sign = Zero || b.sign = Zero then Some zero
  else if compare_magnitude a.magnitude
            (Int64.unsigned_div Int64.minus_one b.magnitude) > 0 then None
  else
    let product = Int64.mul a.magnitude b.magnitude in
    Some (if a.sign = b.sign then positive product else negative product)

(* Toward zero, as the machine divides; the remainder has the sign of [a]. *)
let div a b =
  if b.sign = Zero then None
  else
    let q = Int64.unsigned_div a.magnitude b.magnitude in
    Some (if a.sign = Zero || a.sign = b.sign then positive q else negative q)

let rem a b =
  if b.sign = Zero then None
  else
    let r = Int64.unsigned_rem a.magnitude b.magnitude in
    Some (if a.sign = Negative then negative r else positive r)

(* The least and the greatest value of an integer type of 8 to 64 bits. *)
let limits ~signed bits =
  let ones n = Int64.shift_right_logical Int64.minus_one (64 - n) in
  if signed then
    negative (Int64.shift_left 1L (bits - 1)), positive (ones (bits - 1))
  else zero, positive (ones bits)

let within (lo, hi) value =
  compare_integer lo value <= 0 && compare_integer value hi <= 0

(* The value that an unsigned word of [bits] bits holds after [value] wrapped
   once below zero: 0 - 4 is 2^bits - 4. *)
let wrap_negative bits value =
  if value.sign <> Negative then value
  else
    let word = Int64.neg value.magnitude in
    positive (Int64.logand word (Int64.shift_right_logical Int64.minus_one (64 - bits)))
