{
open Parser

(* An integer literal's digits as a 64-bit pattern. Int64.of_string is not
   used, because it refuses decimal values from 2^63 on, which a u64 holds.
   A number of more than 64 bits fits no type and is an error: it used to be
   cut to its low 64 bits (GitHub issue #2439). *)
let int64_of_digits lexbuf ~(base : int) (s : string) : Int64.t =
  let digit_val c =
    if c >= '0' && c <= '9' then Char.code c - Char.code '0'
    else if c >= 'a' && c <= 'f' then Char.code c - Char.code 'a' + 10
    else Char.code c - Char.code 'A' + 10
  in
  let add_digit value c =
    Option.bind (Exact_int.mul value (Exact_int.of_int base)) (fun value ->
      Exact_int.add value (Exact_int.of_int (digit_val c))) in
  match String.fold_left (fun value c ->
      Option.bind value (fun value -> add_digit value c)) (Some Exact_int.zero) s with
  | Some value -> Exact_int.pattern value
  | None -> raise (Types.TypeError (Lexing.lexeme_start_p lexbuf,
      Printf.sprintf "integer literal %s does not fit in 64 bits (GitHub issue #2439)"
        (Lexing.lexeme lexbuf)))

(* GitHub issue #1756: a refusal names the place of the text it is about. *)
let refuse at message = raise (Types.TypeError (at, message))

(* Keep token construction local (so Language_words does not depend on the
   generated Parser module), but make the accepted key set authoritative: the
   identifier rule calls this only for Language_words.hard_keywords, and this
   match must handle every member or the keyword-inventory test fails. *)
let hard_keyword_token = function
  | "fn" -> FN | "inline" -> INLINE | "noinline" -> NOINLINE | "where" -> WHERE
  | "borrows" -> BORROWS
  | "requires" -> REQUIRES | "ensures" -> ENSURES
  | "return" -> RETURN | "const" -> CONST | "let" -> LET | "mut" -> MUT
  | "if" -> IF | "else" -> ELSE | "while" -> WHILE | "for" -> FOR
  | "in" -> IN | "break" -> BREAK | "continue" -> CONTINUE | "as" -> AS
  | "void" -> VOID_TYPE | "extern" -> EXTERN | "symbol" -> SYMBOL
  | "vector_table" -> VECTOR_TABLE | "exception_entry" -> EXCEPTION_ENTRY
  | "exception_restore" -> EXCEPTION_RESTORE | "embed_file" -> EMBED_FILE
  | "struct" -> STRUCT | "opaque" -> OPAQUE | "affine" -> AFFINE
  | "linear" -> LINEAR | "view" -> VIEW | "variant" -> VARIANT
  | "must_use" -> MUST_USE | "exists" -> EXISTS | "borrow" -> BORROW
  | "sink" -> SINK | "private" -> PRIVATE | "packed" -> PACKED | "be" -> BE
  | "publish" -> PUBLISH
  | "no_copy" -> NO_COPY
  | "dma_fixed" -> DMA_FIXED
  | "per_cpu" -> PER_CPU
  | "guarded_by" -> GUARDED_BY
  | "owned_by" -> OWNED_BY
  | "cpu_authority" -> CPU_AUTHORITY
  | "preempt_off" -> PREEMPT_OFF
  | "io" -> IO | "enum" -> ENUM | "match" -> MATCH | "align" -> ALIGN
  | "multiple" -> MULTIPLE
  | "sizeof" -> SIZEOF | "alignof" -> ALIGNOF
  | "contains_stable_owner" -> CONTAINS_STABLE_OWNER | "use" -> USE
  | "offsetof" -> OFFSETOF | "static_assert" -> STATIC_ASSERT | "type" -> TYPE
  | "generic" -> GENERIC | "bool" -> BOOL_TYPE | "unsafe" -> UNSAFE
  | "true" -> TRUE | "false" -> FALSE
  | "i8" -> I8_TYPE | "i16" -> I16_TYPE | "i32" -> I32_TYPE | "i64" -> I64_TYPE
  | "u8" -> U8_TYPE | "u16" -> U16_TYPE | "u32" -> U32_TYPE | "u64" -> U64_TYPE
  | "u16be" -> U16BE_TYPE | "u32be" -> U32BE_TYPE
  | "SrcLoc" -> SRCLOC_TYPE
  | "isize" -> ISIZE_TYPE | "usize" -> USIZE_TYPE
  | word -> failwith ("hard keyword has no lexer token: " ^ word)
}

rule read = parse
  (* GitHub issue #203: `borrow init T` / `borrow uninit T`. The qualifier
     words stay ordinary identifiers everywhere else (a protocol body uses
     `init`), so the pair is one token, recognised only with blanks after
     `borrow` and after the word. *)
  | "borrow" [' ' '\t']+ "init" [' ' '\t'] { BORROW_INIT }
  | "borrow" [' ' '\t']+ "uninit" [' ' '\t'] { BORROW_UNINIT }
  (* One match for a run of blanks: each match allocates two positions (#923). *)
  | [' ' '\t']+ { read lexbuf }
  | '\n'       { Lexing.new_line lexbuf; read lexbuf }
  | "//" [^ '\n']* { read lexbuf }   (* Line comment: newline is processed in the next iteration *)
  | "/*"           { read_block_comment (Lexing.lexeme_start_p lexbuf) lexbuf }

  (* GitHub issue #1669: `#[expect(...)]` and the file-level `#![...]`.
     `#` appears nowhere else in Takibi, so each opener is one token. *)
  | "#![" { HASH_BANG_LBRACKET }
  | "#[" { HASH_LBRACKET }
  | '{' { LBRACE }
  | '}' { RBRACE }
  | '(' { LPAREN }
  | ')' { RPAREN }
  | '[' { LBRACKET }
  | ']' { RBRACKET }
  | ',' { COMMA }
  | ';' { SEMI }
  | '=' { ASSIGN }
  | "&&" { DAMP }   (* Logical AND. Match before '&' *)
  | "&=" { AMP_EQ }
  | '&' { AMP }
  | '@' { AT }
  | "=>" { DARROW }    (* Match arm separator. Match before '=' *)
  | "::" { COLONCOLON }  (* Enum variant access. Match before ':' *)

  | "+=" { PLUS_EQ }
  | '+' { PLUS }
  | "->" { ARROW }
  | "-=" { MINUS_EQ }
  | '-' { MINUS }
  | '*' { TIMES }
  | '/' { DIV }
  | '%' { PERCENT }

  | "<<=" { SHL_EQ }
  | "<<" { SHL }
  | "<"  { LT }
  | ">>=" { SHR_EQ }
  | ">>" { SHR }
  | ">"  { GT }
  | "<=" { LE }
  | ">=" { GE }
  | "==" { EQ }
  | "!=" { NE }
  | '!'  { BANG }
  | "||" { OR }
  | "|=" { PIPE_EQ }
  | '|'  { PIPE }
  | "^=" { HAT_EQ }
  | '^'  { HAT }
  | '~'  { TILDE }

  | ':' { COLON }
  | "..<" { DOTDOTLT }   (* Range separator for {lo..<hi}. Match before '.' *)
  | ".."  { DOTDOT }     (* Open-ended range for slice min length: [u8; 54..].
                            ocamllex longest-match keeps "..<" winning when a '<' follows. *)
  | '.' { DOT }

  | "0x" (['0'-'9' 'a'-'f' 'A'-'F']+ as h) { INT (int64_of_digits lexbuf ~base:16 h) }
  | (['0'-'9']+ as i) { INT (int64_of_digits lexbuf ~base:10 i) }

  | '\'' '\\' 'n'  '\'' { INT 10L }
  | '\'' '\\' 'r'  '\'' { INT 13L }
  | '\'' '\\' 't'  '\'' { INT  9L }
  | '\'' '\\' '0'  '\'' { INT  0L }
  | '\'' '\\' '\\' '\'' { INT 92L }
  | '\'' ([^ '\'' '\\' '\n'] as c) '\'' { INT (Int64.of_int (Char.code c)) }

  | '_' { UNDERSCORE }  (* wildcard for match. Longest-match: _foo -> IDENT, _ alone -> UNDERSCORE *)
  | "bs\"" { read_string (Lexing.lexeme_start_p lexbuf) (fun s -> BS_STRING s) (Buffer.create 32) lexbuf }

  | ['a'-'z' 'A'-'Z' '_' ] ['a'-'z' 'A'-'Z' '0'-'9' '_' ]* as id
    { if Language_words.is_hard_keyword id then hard_keyword_token id
      else IDENT id }

  | '"' { read_string (Lexing.lexeme_start_p lexbuf) (fun s -> STRING s) (Buffer.create 32) lexbuf }

  | eof { EOF }
  | _ as c
    { refuse (Lexing.lexeme_start_p lexbuf) (match c with
        | '\r' -> "a carriage return; a source line ends in a line feed alone"
        | '\'' -> "not a character literal; it is one character or \\n, \\r, \\t, \\0 or \\\\ between single quotes"
        | ' ' .. '~' -> Printf.sprintf "the character '%c' starts no token" c
        | _ -> Printf.sprintf "the byte 0x%02X starts no token" (Char.code c)) }

and read_block_comment start = parse
  | "*/"   { read lexbuf }
  | '\n'   { Lexing.new_line lexbuf; read_block_comment start lexbuf }
  | _      { read_block_comment start lexbuf }
  | eof    { refuse start "this block comment has no end" }

and read_string start token buf = parse
  | '"'        { token (Buffer.contents buf) }
  | '\\' 'n'  { Buffer.add_char buf '\n'; read_string start token buf lexbuf }
  | '\\' 'r'  { Buffer.add_char buf '\r'; read_string start token buf lexbuf }
  | '\\' 't'  { Buffer.add_char buf '\t'; read_string start token buf lexbuf }
  | '\\' '0'  { Buffer.add_char buf '\000'; read_string start token buf lexbuf }
  | '\\' '\\' { Buffer.add_char buf '\\'; read_string start token buf lexbuf }
  | '\\' '"'  { Buffer.add_char buf '"';  read_string start token buf lexbuf }
  | '\n'       { Lexing.new_line lexbuf; Buffer.add_char buf '\n';
                 read_string start token buf lexbuf }
  | _ as c    { Buffer.add_char buf c;    read_string start token buf lexbuf }
  | eof       { refuse start "this string literal has no end" }
