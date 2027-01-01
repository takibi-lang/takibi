"""Per-file source scans cached by content, for checks whose controls mutate
one file at a time.

GitHub issue #808 (after #789's b49c2043). A control set calls the check's
problems() once per planted defect, each over every kernel source with one
file changed. A scan that is not cached re-parses the whole tree per control;
a cache with a small bound (lru_cache(maxsize=8) over ~170 files) misses on
every file and is the same thing. Both pushed members toward the fast gate's
10 s bound under a loaded allcheck.

`per_file` is the one way a check caches such a scan: unbounded, keyed by the
arguments (the file's text, and its path when the result names it), and it
refuses a result that is not hashable. A cached list or dict handed to two
callers is shared state: a caller that appended to it would change the next
control's verdict, which is how a cache could make a control pass wrongly.

scripts/check_source_scan_cache.py requires every check that its controls
import in-process to use this module (or to be reviewed as scanning too
little to need it), and refuses a bounded lru_cache in scripts/.
"""

import functools
import os
import pathlib
import re


class FrozenMap(dict):
    """A dict a per_file scan may return: lookups work, mutation raises.
    Hashed by identity, which is sound because it cannot change."""

    def _refuse(self, *args, **kwargs):
        raise TypeError("FrozenMap is a cached per_file result; copy it to change it")

    __setitem__ = __delitem__ = _refuse
    clear = pop = popitem = setdefault = update = __ior__ = _refuse
    __hash__ = object.__hash__


def _frozen(value) -> bool:
    if isinstance(value, FrozenMap):
        return True
    try:
        hash(value)
    except TypeError:
        return False
    return True


def per_file(function):
    """Cache `function` by its arguments, without bound; its results must be
    hashable (tuples, frozensets, strings) or a FrozenMap, so no
    caller can mutate a value the next control reads."""
    def checked(*args):
        result = function(*args)
        if not _frozen(result):
            raise TypeError(f"{function.__qualname__}: per_file result must be "
                            f"hashable, got {type(result).__name__}")
        return result

    # Checked once per miss, so a hit costs a dict lookup and nothing more.
    cached = functools.lru_cache(maxsize=None)(checked)
    wrapper = functools.wraps(function)(lambda *args: cached(*args))
    wrapper.cache_info = cached.cache_info
    wrapper.cache_clear = cached.cache_clear
    return wrapper


# GitHub issue #1296: the one spelling of lib/parser.mly's function header,
# `private? (inline | noinline)? unsafe? fn NAME`. Six checks once spelled it without
# `inline`, so a stop in an inline function counted against the function above
# it. scripts/check_function_header_parser.py refuses a second spelling.
_HEADER_PRIVATE = r"(?:private\s+)?"
_HEADER_REST = r"(?:(?:inline|noinline)\s+)?(?:unsafe\s+)?fn\s+"
# GitHub issue #2209: `fn NAME(...) ...;` declares an interface and has no
# body, so a scan that goes on to the next `{` would read another function's.
# After the name: anything up to a `;` outside brackets, where a brace may
# only be an effect list or a refined bound. A body's brace is neither.
_NOT_A_DECLARATION = (
    r"(?!\w*(?:[^{}\[\];!]|!\s*\{[^{}]*\}|!(?!\s*\{)"
    r"|\{[^{};]*\.\.<[^{};]*\}"
    r"|\[(?:[^\[\]]|\[[^\[\]]*\])*\])*;)")


def function_header(name=r"\w+", suffix="", public_only=False):
    """The header as a compiled pattern, MULTILINE, with the name as group 1.

    `name` narrows the names matched, `suffix` continues the pattern after the
    name (its own groups number from 2), and `public_only` refuses a `private`
    header written on the same line as `fn`. `extern fn` and a declaration
    `fn NAME(...);` have no body and are not matched. Leading indentation is
    accepted: the grammar does not care, and a relayout must not change what a
    check sees.
    """
    prefix = "" if public_only else _HEADER_PRIVATE
    return re.compile(rf"^[ \t]*{prefix}{_HEADER_REST}({name})"
                      rf"{_NOT_A_DECLARATION}{suffix}", re.M)


def header_is_private(match) -> bool:
    return match.group(0).lstrip().startswith("private")


# GitHub issue #815: a check that claims a CODE property must not pass on a
# comment that names the code. One lexer-shaped pass, mirroring
# lib/lexer.mll: `//` to end of line and non-nesting `/* ... */` are
# comments; a "string" or a 'c' character literal is not, even when it
# holds `//` or `/*`.
_TKB_TOKEN = re.compile(
    r'"(?:\\.|[^"\\])*"'          # string literal
    r"|'(?:\\.|[^'\\\n])'"        # character literal, such as '"'
    r"|//[^\n]*"                  # line comment
    r"|/\*.*?(?:\*/|\Z)", re.S)   # block comment (unterminated runs to EOF)


def _blank(match):
    token = match.group(0)
    # Without a second regex for each comment (#2771): every check that reads
    # the kernel pays for this, and most comments are line comments.
    if token.startswith("//"):
        return " " * len(token)  # holds no newline
    if token.startswith("/*"):
        return "\n".join(" " * len(line) for line in token.split("\n"))
    return token


def code_only(text: str) -> str:
    """`text` with every Takibi comment blanked to spaces. Newlines and
    offsets are kept, so line numbers and match positions still point
    into the original; string and character literals are kept as written."""
    return _TKB_TOKEN.sub(_blank, text)


def code_skeleton(text: str) -> str:
    """`text` with every comment AND every string or character literal
    blanked to spaces (GitHub issue #818), offsets and newlines kept: for a
    scan that matches braces or parentheses, which a literal such as "{"
    or '(' would otherwise unbalance."""
    return _TKB_TOKEN.sub(lambda match: re.sub(r"[^\n]", " ", match.group(0)),
                          text)


# GitHub issue #2737: assembly has a third comment form, `#`, and one lexer
# has to see all three, or a `/*` inside a `#` comment would open a block
# comment that blanks real instructions. `#` starts a comment when a blank or
# the end of the line follows it (an AArch64 immediate is written `#1`), and
# at the start of a line unless it spells a preprocessor directive.
_ASM_TOKEN = re.compile(
    r'"(?:\\.|[^"\\\n])*"'          # string literal
    r"|'(?:\\.|[^'\\\n])'"            # character literal
    r"|//[^\n]*"                       # line comment
    r"|/\*.*?(?:\*/|\Z)"                # block comment
    r"|^[ \t]*#(?!(?:define|include|if|ifdef|ifndef|elif|else|endif|undef)\b)[^\n]*"
    r"|#(?=[ \t]|$)[^\n]*", re.S | re.M)


def asm_code_only(text: str) -> str:
    """Assembly text with every comment blanked to spaces, newlines kept;
    string and character literals are kept as written."""
    def blank(match):
        token = match.group(0)
        if token[0] in "\"'":
            return token
        return re.sub(r"[^\n]", " ", token)
    return _ASM_TOKEN.sub(blank, text)


def py_code_only(text: str) -> str:
    """Python source with every `#` comment blanked to spaces, offsets kept
    (GitHub issue #818). Python's own tokenizer decides what a comment is,
    so a `#` inside a string is kept."""
    import io
    import tokenize
    lines = text.splitlines(keepends=True)
    for token in tokenize.generate_tokens(io.StringIO(text).readline):
        if token.type == tokenize.COMMENT:
            row, start = token.start
            _, end = token.end
            line = lines[row - 1]
            lines[row - 1] = line[:start] + " " * (end - start) + line[end:]
    return "".join(lines)


_SH_HEREDOC = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z_0-9]*)\1")


def sh_code_only(text: str) -> str:
    """POSIX shell (or busybox inittab) text with every `#` comment blanked
    to spaces, offsets kept (GitHub issue #818). A `#` starts a comment only
    at the start of a word outside quotes, so `$#`, `${#x}` and "a#b" are
    kept; a here-document body is data and is kept as written."""
    out = list(text)
    index, quote, line_start = 0, None, True
    heredocs = []
    while index < len(text):
        char = text[index]
        if char == "\n":
            line_start = True
            index += 1
            if quote is None and heredocs:
                # Skip each pending here-document body, verbatim.
                for strip_tabs, word in heredocs:
                    while index < len(text):
                        end = text.find("\n", index)
                        end = len(text) if end < 0 else end
                        line = text[index:end]
                        index = end + 1
                        if (line.lstrip("\t") if strip_tabs else line) == word:
                            break
                heredocs = []
            continue
        if quote == "'":
            if char == "'":
                quote = None
        elif quote == '"':
            if char == "\\":
                index += 1
            elif char == '"':
                quote = None
        elif char == "\\":
            index += 1
        elif char in "'\"":
            quote = char
        elif char == "<" and text.startswith("<<", index):
            match = _SH_HEREDOC.match(text, index)
            if match:
                heredocs.append((match.group(0).startswith("<<-"), match.group(2)))
                index = match.end()
                line_start = False
                continue
        elif char == "#" and (line_start or text[index - 1] in " \t;&|()<>"):
            end = text.find("\n", index)
            end = len(text) if end < 0 else end
            out[index:end] = " " * (end - index)
            index = end
            continue
        line_start = False
        index += 1
    return "".join(out)


def compact(text: str) -> str:
    """`text` with comments and every whitespace character outside a
    literal removed, literals kept as written (GitHub issue #818): a
    layout-blind spelling of code, for hashing a function body."""
    out = []
    position = 0
    for match in _TKB_TOKEN.finditer(text):
        out.append(re.sub(r"\s+", "", text[position:match.start()]))
        token = match.group(0)
        if not (token.startswith("//") or token.startswith("/*")):
            out.append(token)
        position = match.end()
    out.append(re.sub(r"\s+", "", text[position:]))
    return "".join(out)


# GitHub issue #1686 (from #1628): every checker once walked kernel/ on its
# own, and one scanned a mutant a control had planted under kernel/build. This
# is the one recursive walk of the kernel tree, and it never yields build
# outputs. scripts/check_source_scan_cache.py refuses a kernel rglob elsewhere.
def kernel_tree(root=".", pattern="*.tkb") -> list:
    """Sorted paths under `root`/kernel matching `pattern` (recursively, as
    rglob), leaving out everything under `root`/kernel/build, which is not
    walked: a worktree's build output grows to hundreds of thousands of files."""
    kernel = pathlib.Path(root) / "kernel"
    build = kernel / "build"
    found = [path for path in kernel.glob(pattern)
             if path != build and build not in path.parents]
    for child in kernel.iterdir():
        if child != build and child.is_dir() and not child.is_symlink():
            found += child.rglob(pattern)
    return sorted(found)


# GitHub issue #1660: a module root, `module NAME { "a.tkb", "b.tkb" }`,
# its member paths relative to the root file (lib/module_scope.ml).
_MODULE_ROOT = re.compile(r'^\s*module\s+(\w+)\s*\{([^}]*)\}', re.M)


def module_files(root=".") -> dict:
    """module name -> [its root file, then each listed member], as paths
    relative to `root` (the checkout), for every module root in kernel/."""
    root = pathlib.Path(root).resolve()
    found = {}
    for path in kernel_tree(root):
        for match in _MODULE_ROOT.finditer(code_only(path.read_text())):
            found[match.group(1)] = [path.relative_to(root).as_posix()] + [
                pathlib.Path(os.path.normpath(path.parent / member)).relative_to(root).as_posix()
                for member in re.findall(r'"([^"]+)"', match.group(2))]
    return found


# The narrow kinds of entry in kernel/RAW_MINT_FILES (#2137): the `unsafe` of
# such a file may only call an extern function, only call an `unsafe fn` or a
# built-in that counts as one, or only make an authority.
EXTERN_ENTRY = "extern "
CALL_ENTRY = "call "
AUTHORITY_ENTRY = "authority "


def narrow_files(path, kind) -> list:
    """The files of the entries of one narrow kind."""
    return [line.strip().removeprefix(kind).strip()
            for line in pathlib.Path(path).read_text().splitlines()
            if line.startswith(kind)]


def policy_list(path, root=".") -> list:
    """The files a kernel policy list (kernel/RAW_MINT_FILES,
    kernel/DEVICE_SEMANTICS_FILES) grants, in order: a file entry as
    written, and a module-name entry (no '/', no .tkb suffix) as its root
    and listed members, as the compiler expands it (#1660). An
    entry of a narrow kind grants no raw access and is left out (#2137);
    narrow_files gives those."""
    modules = None
    files = []
    for line in pathlib.Path(path).read_text().splitlines():
        entry = line.strip()
        if not entry or entry.startswith(("#", EXTERN_ENTRY, CALL_ENTRY, AUTHORITY_ENTRY)):
            continue
        if "/" in entry or entry.endswith(".tkb"):
            files.append(entry)
            continue
        if modules is None:
            modules = module_files(root)
        if entry not in modules:
            raise ValueError(f"{path}: '{entry}' names no module root in kernel/")
        files.extend(modules[entry])
    return files
