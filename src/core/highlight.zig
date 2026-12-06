const std = @import("std");

/// Table-driven syntax tinting for fenced code blocks (issues #39, #333).
///
/// Zero-dependency, zero-heap: the caller passes a stack buffer; tokenize
/// returns segments (byte ranges + class) into it. Single left-to-right
/// pass, no backtracking. Only viewport-visible lines are tokenized by the
/// renderer, preserving virtualized rendering.
///
/// Minimal cut, documented limits:
/// - Top-20 families plus LaTeX (below) plus a few common aliases,
///   exact case-sensitive match on the first info-string token. Anything else
///   (including missing info string) returns null and renders exactly as
///   today (single mono run).
/// - Per-line tokenization: a `/*` (or `<!--`) opened but not closed on
///   the same line tints to end-of-line; the next line starts fresh.
/// - Lines containing tabs or non-ASCII bytes return null (mono advance
///   math is byte-exact only for ASCII without tabs), rendering as today.
/// - More than MAX_SEGMENTS tokens on one line returns null (plain run),
///   bounding draw-command growth.
/// - Family approximations, not grammars: SQL keywords ship in both
///   cases; Lua `--[[ ]]` long comments tint only to end-of-line; HTML
///   tag names tint as keywords with no attribute awareness.

pub const Lang = enum {
    none,
    zig,
    c,
    python,
    js,
    bash,
    diff,
    ts,
    rust,
    go,
    java,
    ruby,
    swift,
    kotlin,
    php,
    cpp,
    csharp,
    html,
    css,
    sql,
    lua,
    latex,
    json,
    yaml,
    toml,
};

pub const Class = enum {
    plain,
    keyword,
    string,
    comment,
    number,
};

pub const Segment = struct {
    start: u32,
    end: u32,
    class: Class,
};

pub const MAX_SEGMENTS: usize = 32;

/// First info-string token of a raw fence-start line (leading indent
/// tolerated): skip indent, skip the fence run, skip blanks, take up to
/// the next blank. Empty when the line carries no token. Shared by
/// langFromFenceLine and the plugin cache's fenceInfoToken (one scanner
/// in ship, not two). Scan lines never carry `\r` (stripped by
/// simd.scanLines) and never start with `\r`/`\n`, so space/tab-only
/// trims agree with wider trims on every real input; no test feeds `\r`.
pub fn fenceToken(line: []const u8) []const u8 {
    var s = line;
    while (s.len > 0 and (s[0] == ' ' or s[0] == '\t')) : (s = s[1..]) {}
    if (s.len < 3) return "";
    const fc = s[0];
    if (fc != '`' and fc != '~') return "";
    var p: usize = 0;
    while (p < s.len and s[p] == fc) : (p += 1) {}
    if (p < 3) return "";
    while (p < s.len and (s[p] == ' ' or s[p] == '\t')) : (p += 1) {}
    const start = p;
    while (p < s.len and s[p] != ' ' and s[p] != '\t') : (p += 1) {}
    return s[start..p];
}

/// Fence info-string registry: exact case-sensitive token match. One
/// table + one mem.eql codegen site instead of ~29 inline compares;
/// identical match set (tokens are distinct, so order is irrelevant).
const lang_names = [_]struct { name: []const u8, lang: Lang }{
    .{ .name = "zig", .lang = .zig },
    .{ .name = "c", .lang = .c },
    .{ .name = "python", .lang = .python },
    .{ .name = "py", .lang = .python },
    .{ .name = "js", .lang = .js },
    .{ .name = "javascript", .lang = .js },
    .{ .name = "jsx", .lang = .js },
    .{ .name = "bash", .lang = .bash },
    .{ .name = "sh", .lang = .bash },
    .{ .name = "shell", .lang = .bash },
    .{ .name = "diff", .lang = .diff },
    .{ .name = "ts", .lang = .ts },
    .{ .name = "typescript", .lang = .ts },
    .{ .name = "tsx", .lang = .ts },
    .{ .name = "rust", .lang = .rust },
    .{ .name = "rs", .lang = .rust },
    .{ .name = "go", .lang = .go },
    .{ .name = "java", .lang = .java },
    .{ .name = "ruby", .lang = .ruby },
    .{ .name = "rb", .lang = .ruby },
    .{ .name = "swift", .lang = .swift },
    .{ .name = "kotlin", .lang = .kotlin },
    .{ .name = "php", .lang = .php },
    .{ .name = "cpp", .lang = .cpp },
    .{ .name = "c++", .lang = .cpp },
    .{ .name = "csharp", .lang = .csharp },
    .{ .name = "c#", .lang = .csharp },
    .{ .name = "cs", .lang = .csharp },
    .{ .name = "html", .lang = .html },
    .{ .name = "css", .lang = .css },
    .{ .name = "sql", .lang = .sql },
    .{ .name = "lua", .lang = .lua },
    .{ .name = "latex", .lang = .latex },
    .{ .name = "tex", .lang = .latex },
    .{ .name = "katex", .lang = .latex },
    .{ .name = "json", .lang = .json },
    .{ .name = "yaml", .lang = .yaml },
    .{ .name = "yml", .lang = .yaml },
    .{ .name = "toml", .lang = .toml },
};

/// Language from a raw fence-start line: first info-string token via the
/// shared fenceToken scanner, ASCII case-insensitive match.
pub fn langFromFenceLine(line: []const u8) Lang {
    const token = fenceToken(line);
    if (token.len == 0) return .none;
    for (lang_names) |e| {
        if (std.ascii.eqlIgnoreCase(token, e.name)) return e.lang;
    }
    return .none;
}

const zig_keywords = "const var fn pub return if else while for switch break continue defer errdefer try catch orelse and or struct enum union test comptime inline noinline extern threadlocal usingnamespace asm volatile unreachable null true false undefined";

const c_keywords = "int char float double void long short signed unsigned const static extern volatile register auto return if else while for do switch case default break continue goto sizeof typedef struct union enum true false NULL";

const python_keywords = "def return if elif else while for in not and or is None True False class import from as pass break continue lambda with try except finally raise yield global assert del async await";

const js_keywords = "const let var function return if else while for do switch case default break continue new delete typeof instanceof in of try catch finally throw class extends import export from default async await this null true false undefined";

const bash_keywords = "if then else elif fi for while until do done case esac in function select time echo exit return local export true false";

/// TypeScript-only delta over the shared js blob (ts words ⊋ js words, so
/// .ts scans js_keywords then this; identical match set, ~0.2 KiB less
/// __cstring than a second full blob).
const ts_extra_keywords = "interface type enum namespace abstract implements readonly declare keyof infer satisfies";

const rust_keywords = "fn let mut pub return if else while for loop in match struct enum impl trait use mod const static ref move async await dyn crate self Self true false None Some Ok Err";

const go_keywords = "package import func return if else for range switch case default break continue struct interface map chan const var type go defer select fallthrough true false nil";

const java_keywords = "public private protected class interface enum extends implements static final void int long double boolean return if else while for new try catch finally throw throws import package this super null true false";

const ruby_keywords = "def end return if elsif else unless while until for in do class module require include yield self nil true false and or not";

const swift_keywords = "func return if else guard while for in switch case default break continue class struct enum protocol extension import let var self nil true false do try catch throw";

const kotlin_keywords = "fun return if else when while for in do class object interface data val var import package null true false this super try catch finally throw";

const php_keywords = "function return if else elseif while for foreach as class public private protected static new echo print require include namespace use true false null this";

/// C++-only delta over the shared c blob (every c word is also a cpp word,
/// so .cpp scans c_keywords then this; identical match set).
const cpp_extra_keywords = "bool class namespace template typename public private protected virtual override new delete try catch throw using nullptr";

const csharp_keywords = "using namespace public private protected class interface enum struct return if else while for foreach in new var string void int bool true false null this base try catch finally";

const html_keywords = "html head body title div span p a img ul ol li table tr td th form input button script style link meta header footer nav section article h1 h2 h3 h4 h5 h6";

const css_keywords = "color background margin padding border font display position width height flex grid align justify text decoration transition transform opacity cursor content top left right bottom";

const sql_keywords = "SELECT select FROM from WHERE where AND and OR or NOT not INSERT insert INTO into UPDATE update DELETE delete CREATE create TABLE table JOIN join ON on GROUP group BY by ORDER order LIMIT limit OFFSET offset AS as DISTINCT distinct NULL null TRUE true FALSE false";

const lua_keywords = "function end return if then else elseif while for in do local nil true false and or not break";

const json_keywords = "true false null";
const yaml_keywords = "true false null";
const toml_keywords = "true false";

fn blobFor(lang: Lang) []const u8 {
    return switch (lang) {
        .zig => zig_keywords,
        .c => c_keywords,
        .python => python_keywords,
        .js => js_keywords,
        .bash => bash_keywords,
        .ts => js_keywords,
        .rust => rust_keywords,
        .go => go_keywords,
        .java => java_keywords,
        .ruby => ruby_keywords,
        .swift => swift_keywords,
        .kotlin => kotlin_keywords,
        .php => php_keywords,
        .cpp => c_keywords,
        .csharp => csharp_keywords,
        .html => html_keywords,
        .css => css_keywords,
        .sql => sql_keywords,
        .lua => lua_keywords,
        .json => json_keywords,
        .yaml => yaml_keywords,
        .toml => toml_keywords,
        // LaTeX commands are structural (`\name`), not lexical: the
        // dedicated tokenizer below needs no keyword blob.
        .none, .diff, .latex => "",
    };
}

fn scanBlob(blob: []const u8, word: []const u8) bool {
    // Whole-token scan over a space-separated blob: identical match
    // semantics to the per-word tables, without per-word slice headers.
    var i: usize = 0;
    while (i < blob.len) {
        var j = i;
        while (j < blob.len and blob[j] != ' ') : (j += 1) {}
        // eql implies equal length; no separate length check needed.
        if (j > i and std.mem.eql(u8, word, blob[i..j])) return true;
        i = j + 1;
    }
    return false;
}

fn isKeyword(lang: Lang, word: []const u8) bool {
    if (scanBlob(blobFor(lang), word)) return true;
    const extra = switch (lang) {
        .ts => ts_extra_keywords,
        .cpp => cpp_extra_keywords,
        else => return false,
    };
    return scanBlob(extra, word);
}

fn isWordChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

const Tokenizer = struct {
    line: []const u8,
    out: []Segment,
    count: usize = 0,
    seg_start: usize = 0,
    seg_class: Class = .plain,

    fn pushRun(self: *Tokenizer, end: usize, class: Class) bool {
        // Close the open run at `end` and start a new one of `class`.
        // Same-class calls are no-ops (the trailing run is closed once by
        // finish). Returns false on overflow.
        if (class == self.seg_class) return true;
        if (end > self.seg_start) {
            if (self.count >= self.out.len) return false;
            self.out[self.count] = .{
                .start = @intCast(self.seg_start),
                .end = @intCast(end),
                .class = self.seg_class,
            };
            self.count += 1;
        }
        self.seg_start = end;
        self.seg_class = class;
        return true;
    }

    fn finish(self: *Tokenizer) bool {
        // Emit the still-open trailing run (pushRun only closes a run when
        // the class changes, so the tail would otherwise be lost).
        if (self.line.len > self.seg_start) {
            if (self.count >= self.out.len) return false;
            self.out[self.count] = .{
                .start = @intCast(self.seg_start),
                .end = @intCast(self.line.len),
                .class = self.seg_class,
            };
            self.count += 1;
        }
        return true;
    }

    fn segments(self: *Tokenizer) []Segment {
        return self.out[0..self.count];
    }
};

/// End offset (past closing `'`) of a Rust character literal starting at `p`
/// (`'x'`, `'\n'`, `'\''`, `'\x7f'`, `'\u{1F600}'`, `'é'`), or null when `'`
/// opens a lifetime/label (`'a`, `'static`, `'outer:`).
fn rustCharLiteralEnd(line: []const u8, p: usize) ?usize {
    if (p + 1 >= line.len) return null;
    const next = line[p + 1];
    if (next == '\\') {
        if (p + 2 >= line.len) return null;
        const esc = line[p + 2];
        if (esc == 'x') {
            if (p + 5 < line.len and line[p + 5] == '\'') return p + 6;
            return null;
        }
        if (esc == 'u' and p + 3 < line.len and line[p + 3] == '{') {
            var q = p + 4;
            while (q < line.len and line[q] != '}' and q - (p + 4) <= 8) : (q += 1) {}
            if (q < line.len and line[q] == '}' and q + 1 < line.len and line[q + 1] == '\'') {
                return q + 2;
            }
            return null;
        }
        if (p + 3 < line.len and line[p + 3] == '\'') return p + 4;
        return null;
    }
    if (next == '\'') return null;
    const clen: usize = if (next < 0x80)
        1
    else
        std.unicode.utf8ByteSequenceLength(next) catch 1;
    if (p + 1 + clen < line.len and line[p + 1 + clen] == '\'') {
        return p + 1 + clen + 1;
    }
    return null;
}

/// Tokenize one code line. Returns null when the line must render as a
/// plain run (unsupported language or segment overflow). Otherwise returns
/// segments covering the line; an empty slice means an empty line.
pub fn tokenize(lang: Lang, line: []const u8, out: []Segment) ?[]Segment {
    if (lang == .none) return null;
    if (lang == .diff) return tokenizeDiff(line, out);
    if (lang == .latex) return tokenizeLatex(line, out);

    const c_like = lang == .zig or lang == .c or lang == .js or lang == .ts or
        lang == .rust or lang == .go or lang == .java or lang == .swift or
        lang == .kotlin or lang == .php or lang == .cpp or lang == .csharp;
    const line_comment_slash = c_like;
    const line_comment_hash = lang == .python or lang == .bash or lang == .ruby or lang == .php or lang == .yaml or lang == .toml;
    const line_comment_dash = lang == .sql or lang == .lua;
    const block_comment = c_like or lang == .css or lang == .sql;
    const block_html = lang == .html;
    const backtick = lang == .js or lang == .ts or lang == .go;

    var t = Tokenizer{ .line = line, .out = out };
    var p: usize = 0;
    while (p < line.len) {
        const c = line[p];
        // Line comments.
        if (line_comment_slash and c == '/' and p + 1 < line.len and line[p + 1] == '/') {
            if (!t.pushRun(p, .comment)) return null;
            t.seg_class = .comment;
            p = line.len;
            break;
        }
        if (line_comment_hash and c == '#') {
            const hash_ok = if (lang == .bash)
                p == 0 or line[p - 1] == ' ' or line[p - 1] == '\t' or line[p - 1] == ';'
            else
                true;
            if (hash_ok) {
                if (!t.pushRun(p, .comment)) return null;
                t.seg_class = .comment;
                p = line.len;
                break;
            }
        }
        if (line_comment_dash and c == '-' and p + 1 < line.len and line[p + 1] == '-') {
            if (!t.pushRun(p, .comment)) return null;
            t.seg_class = .comment;
            p = line.len;
            break;
        }
        // Block comments (same-line close; unclosed tints to end-of-line).
        if (block_comment and c == '/' and p + 1 < line.len and line[p + 1] == '*') {
            if (!t.pushRun(p, .comment)) return null;
            t.seg_class = .comment;
            var q = p + 2;
            var closed = false;
            while (q + 1 < line.len) : (q += 1) {
                if (line[q] == '*' and line[q + 1] == '/') {
                    closed = true;
                    q += 2;
                    break;
                }
            }
            if (!t.pushRun(if (closed) q else line.len, .plain)) return null;
            t.seg_class = .plain;
            if (!closed) {
                p = line.len;
                break;
            }
            p = q;
            continue;
        }
        // HTML comments (`<!--` … `-->`); same single-line semantics.
        if (block_html and c == '<' and p + 3 < line.len and line[p + 1] == '!' and
            line[p + 2] == '-' and line[p + 3] == '-')
        {
            if (!t.pushRun(p, .comment)) return null;
            t.seg_class = .comment;
            var q = p + 4;
            var closed = false;
            while (q + 2 < line.len) : (q += 1) {
                if (line[q] == '-' and line[q + 1] == '-' and line[q + 2] == '>') {
                    closed = true;
                    q += 3;
                    break;
                }
            }
            if (!t.pushRun(if (closed) q else line.len, .plain)) return null;
            t.seg_class = .plain;
            if (!closed) {
                p = line.len;
                break;
            }
            p = q;
            continue;
        }
        // Strings.
        if (lang == .rust and c == '\'') {
            if (rustCharLiteralEnd(line, p)) |end| {
                if (!t.pushRun(p, .string)) return null;
                t.seg_class = .string;
                if (!t.pushRun(end, .plain)) return null;
                t.seg_class = .plain;
                p = end;
                continue;
            }
            p += 1;
            continue;
        }
        const is_dq = c == '"';
        const is_sq = c == '\'' and lang != .json;
        const is_bt = backtick and c == '`';
        if (is_dq or is_sq or is_bt) {
            // Bash/YAML/TOML single-quotes and Go raw backtick strings take no
            // backslash escapes; everything else does.
            const escapes = !((is_sq and (lang == .bash or lang == .yaml or lang == .toml)) or (is_bt and lang == .go));
            if (!t.pushRun(p, .string)) return null;
            t.seg_class = .string;
            var q = p + 1;
            var done = false;
            while (q < line.len) {
                if (escapes and line[q] == '\\' and q + 1 < line.len) {
                    q += 2;
                    continue;
                }
                if (line[q] == c) {
                    done = true;
                    q += 1;
                    break;
                }
                q += 1;
            }
            if (!t.pushRun(if (done) q else line.len, .plain)) return null;
            t.seg_class = .plain;
            if (!done) {
                p = line.len;
                break;
            }
            p = q;
            continue;
        }
        // Numbers: digit at a word start consumes alnum/underscore/dots
        // (covers 42, 3.14, 0xFF, 1_000).
        if (isDigit(c) and (p == 0 or !isWordChar(line[p - 1]))) {
            if (!t.pushRun(p, .number)) return null;
            t.seg_class = .number;
            var q = p + 1;
            while (q < line.len and (isWordChar(line[q]) or line[q] == '.')) : (q += 1) {}
            if (!t.pushRun(q, .plain)) return null;
            t.seg_class = .plain;
            p = q;
            continue;
        }
        // Words: keyword lookup, else plain.
        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_') {
            if (p == 0 or !isWordChar(line[p - 1])) {
                var q = p + 1;
                while (q < line.len and isWordChar(line[q])) : (q += 1) {}
                if (isKeyword(lang, line[p..q])) {
                    if (!t.pushRun(p, .keyword)) return null;
                    t.seg_class = .keyword;
                    if (!t.pushRun(q, .plain)) return null;
                    t.seg_class = .plain;
                    p = q;
                    continue;
                }
            }
        }
        p += 1;
    }
    if (!t.finish()) return null;
    return t.segments();
}

/// LaTeX tinting: backslash commands (`\name`, plus one-char escapes
/// like `\\`, `\%`, `\{`) read as keywords, `%` starts a comment to
/// end-of-line, everything else stays plain. Braces, math shifts, and
/// environments get no special treatment: a family approximation, like
/// every lexer above. The backslash check runs before the comment check
/// so `\%` never starts a comment.
fn tokenizeLatex(line: []const u8, out: []Segment) ?[]Segment {
    if (out.len == 0) return null;
    var t = Tokenizer{ .line = line, .out = out };
    var p: usize = 0;
    while (p < line.len) {
        const c = line[p];
        if (c == '\\' and p + 1 < line.len) {
            const n = line[p + 1];
            var q = p + 2;
            if ((n >= 'a' and n <= 'z') or (n >= 'A' and n <= 'Z')) {
                while (q < line.len and ((line[q] >= 'a' and line[q] <= 'z') or (line[q] >= 'A' and line[q] <= 'Z'))) : (q += 1) {}
            }
            if (!t.pushRun(p, .keyword)) return null;
            t.seg_class = .keyword;
            if (!t.pushRun(q, .plain)) return null;
            t.seg_class = .plain;
            p = q;
            continue;
        }
        if (c == '%') {
            if (!t.pushRun(p, .comment)) return null;
            t.seg_class = .comment;
            p = line.len;
            break;
        }
        p += 1;
    }
    if (!t.finish()) return null;
    return t.segments();
}

/// Diff tinting by first character: `+` additions, `-` removals, `@@`
/// hunk headers, file headers muted. No keyword table.
fn tokenizeDiff(line: []const u8, out: []Segment) ?[]Segment {
    if (out.len == 0) return null;
    if (line.len == 0) return out[0..0];
    const class: Class = if (line.len >= 2 and line[0] == '@' and line[1] == '@')
        .keyword
    else if (line[0] == '+')
        // `+++` file headers read as muted metadata, not additions.
        (if (line.len >= 3 and line[1] == '+' and line[2] == '+') .comment else .string)
    else if (line[0] == '-')
        (if (line.len >= 3 and line[1] == '-' and line[2] == '-') .comment else .number)
    else if (std.mem.startsWith(u8, line, "diff ") or std.mem.startsWith(u8, line, "index "))
        .comment
    else
        .plain;
    out[0] = .{ .start = 0, .end = @intCast(line.len), .class = class };
    return out[0..1];
}

test "fence info string language detection" {
    try std.testing.expectEqual(Lang.zig, langFromFenceLine("```zig"));
    try std.testing.expectEqual(Lang.python, langFromFenceLine("   ```python extra"));
    try std.testing.expectEqual(Lang.js, langFromFenceLine("~~~js"));
    try std.testing.expectEqual(Lang.bash, langFromFenceLine("```bash  "));
    try std.testing.expectEqual(Lang.c, langFromFenceLine("```c"));
    try std.testing.expectEqual(Lang.diff, langFromFenceLine("```diff"));
    try std.testing.expectEqual(Lang.none, langFromFenceLine("```"));
    try std.testing.expectEqual(Lang.zig, langFromFenceLine("```ZIG"));
    try std.testing.expectEqual(Lang.none, langFromFenceLine("not a fence"));
}

test "fenceToken scanner edges agree with lang mapping" {
    // Tokens the plugin cache also relies on (shared scanner contract).
    try std.testing.expectEqualStrings("mermaid", fenceToken("```mermaid"));
    try std.testing.expectEqualStrings("rust", fenceToken("   ```rust extra"));
    try std.testing.expectEqualStrings("", fenceToken("```"));
    try std.testing.expectEqualStrings("", fenceToken("not a fence"));
    try std.testing.expectEqualStrings("", fenceToken("  "));
    try std.testing.expectEqualStrings("", fenceToken("``mermaid"));
    try std.testing.expectEqualStrings("ZIG", fenceToken("```ZIG"));
    // Case-insensitive mapping resolves ASCII uppercase tokens.
    try std.testing.expectEqual(Lang.zig, langFromFenceLine("```ZIG"));
    try std.testing.expectEqual(Lang.none, langFromFenceLine("```"));
}

test "fence info string top-20 detection and aliases" {
    // New families (issue #333); every one resolved .none before.
    try std.testing.expectEqual(Lang.ts, langFromFenceLine("```ts"));
    try std.testing.expectEqual(Lang.rust, langFromFenceLine("```rust"));
    try std.testing.expectEqual(Lang.go, langFromFenceLine("```go"));
    try std.testing.expectEqual(Lang.java, langFromFenceLine("```java"));
    try std.testing.expectEqual(Lang.ruby, langFromFenceLine("```ruby"));
    try std.testing.expectEqual(Lang.swift, langFromFenceLine("```swift"));
    try std.testing.expectEqual(Lang.kotlin, langFromFenceLine("```kotlin"));
    try std.testing.expectEqual(Lang.php, langFromFenceLine("```php"));
    try std.testing.expectEqual(Lang.cpp, langFromFenceLine("```cpp"));
    try std.testing.expectEqual(Lang.csharp, langFromFenceLine("```csharp"));
    try std.testing.expectEqual(Lang.html, langFromFenceLine("```html"));
    try std.testing.expectEqual(Lang.css, langFromFenceLine("```css"));
    try std.testing.expectEqual(Lang.sql, langFromFenceLine("```sql"));
    try std.testing.expectEqual(Lang.lua, langFromFenceLine("```lua"));
    // Common aliases resolve to their canonical family.
    try std.testing.expectEqual(Lang.js, langFromFenceLine("```javascript"));
    try std.testing.expectEqual(Lang.ts, langFromFenceLine("```typescript"));
    try std.testing.expectEqual(Lang.bash, langFromFenceLine("```sh"));
    try std.testing.expectEqual(Lang.bash, langFromFenceLine("```shell"));
    try std.testing.expectEqual(Lang.cpp, langFromFenceLine("```c++"));
    try std.testing.expectEqual(Lang.csharp, langFromFenceLine("```c#"));
    try std.testing.expectEqual(Lang.python, langFromFenceLine("```py"));
    try std.testing.expectEqual(Lang.rust, langFromFenceLine("```rs"));
    try std.testing.expectEqual(Lang.ruby, langFromFenceLine("```rb"));
    try std.testing.expectEqual(Lang.csharp, langFromFenceLine("```cs"));
    try std.testing.expectEqual(Lang.js, langFromFenceLine("```jsx"));
    try std.testing.expectEqual(Lang.ts, langFromFenceLine("```tsx"));
    try std.testing.expectEqual(Lang.json, langFromFenceLine("```json"));
    try std.testing.expectEqual(Lang.yaml, langFromFenceLine("```yaml"));
    try std.testing.expectEqual(Lang.yaml, langFromFenceLine("```yml"));
    try std.testing.expectEqual(Lang.toml, langFromFenceLine("```toml"));
    // Unknown languages still fall back to the plain run; uppercase known names resolve.
    try std.testing.expectEqual(Lang.none, langFromFenceLine("```haskell"));
    try std.testing.expectEqual(Lang.rust, langFromFenceLine("```RUST"));
    // LaTeX spellings resolve to the latex family (highlighted code,
    // never a math plugin render).
    try std.testing.expectEqual(Lang.latex, langFromFenceLine("```latex"));
    try std.testing.expectEqual(Lang.latex, langFromFenceLine("```tex"));
    try std.testing.expectEqual(Lang.latex, langFromFenceLine("```katex"));
    try std.testing.expectEqual(Lang.latex, langFromFenceLine("```LATEX"));
}

test "latex tints commands and comments" {
    var out: [MAX_SEGMENTS]Segment = undefined;
    // \frac is a keyword, the rest plain.
    const segs = tokenize(.latex, "\\frac{a}{b}", &out).?;
    try std.testing.expectEqual(@as(usize, 2), segs.len);
    try std.testing.expectEqual(Class.keyword, segs[0].class);
    try std.testing.expectEqual(@as(u32, 0), segs[0].start);
    try std.testing.expectEqual(@as(u32, 5), segs[0].end);
    try std.testing.expectEqual(Class.plain, segs[1].class);
    // One-char escape is a keyword; \% never starts a comment, while a
    // bare % does.
    const line2 = "a \\% b % hi";
    const segs2 = tokenize(.latex, line2, &out).?;
    try std.testing.expectEqual(Class.keyword, segs2[1].class);
    try std.testing.expectEqual(@as(u32, 2), segs2[1].start);
    try std.testing.expectEqual(@as(u32, 4), segs2[1].end);
    try std.testing.expectEqual(Class.comment, segs2[segs2.len - 1].class);
    try std.testing.expectEqualStrings("% hi", line2[segs2[segs2.len - 1].start..segs2[segs2.len - 1].end]);
    // Trailing backslash stays plain, empty line yields no segments.
    const segs3 = tokenize(.latex, "x\\", &out).?;
    try std.testing.expectEqual(@as(usize, 1), segs3.len);
    try std.testing.expectEqual(Class.plain, segs3[0].class);
    try std.testing.expectEqual(@as(usize, 0), tokenize(.latex, "", &out).?.len);
}

test "ts/cpp share base blobs plus extras" {
    // Shared words resolve through the base-family blob ...
    try std.testing.expect(isKeyword(.ts, "const"));
    try std.testing.expect(isKeyword(.cpp, "return"));
    try std.testing.expect(isKeyword(.cpp, "NULL"));
    // ... family-only words through the delta blob ...
    try std.testing.expect(isKeyword(.ts, "interface"));
    try std.testing.expect(isKeyword(.ts, "satisfies"));
    try std.testing.expect(isKeyword(.cpp, "nullptr"));
    try std.testing.expect(isKeyword(.cpp, "namespace"));
    // ... and non-keywords stay plain on both sides of the split.
    try std.testing.expect(!isKeyword(.ts, "i32"));
    try std.testing.expect(!isKeyword(.cpp, "interface"));
    try std.testing.expect(!isKeyword(.ts, "nullptr"));
    try std.testing.expect(!isKeyword(.js, "interface"));
    try std.testing.expect(!isKeyword(.c, "nullptr"));
}

fn classAt(segs: []Segment, idx: usize) Class {
    return segs[idx].class;
}

fn textOf(line: []const u8, seg: Segment) []const u8 {
    return line[seg.start..seg.end];
}

test "zig keyword string comment number" {
    const line = "const x: i32 = 42; // answer";
    var buf: [MAX_SEGMENTS]Segment = undefined;
    const segs = tokenize(.zig, line, &buf).?;
    // First segment is the keyword "const".
    try std.testing.expectEqualStrings("const", textOf(line, segs[0]));
    try std.testing.expectEqual(Class.keyword, classAt(segs, 0));
    // Some segment is the number 42, last is the comment.
    var saw_number = false;
    for (segs) |sg| {
        if (std.mem.eql(u8, textOf(line, sg), "42"))
            saw_number = sg.class == .number;
        // i32 must NOT be a keyword.
        if (std.mem.eql(u8, textOf(line, sg), "i32"))
            try std.testing.expectEqual(Class.plain, sg.class);
    }
    try std.testing.expect(saw_number);
    try std.testing.expectEqual(Class.comment, classAt(segs, segs.len - 1));
    try std.testing.expectEqualStrings("// answer", textOf(line, segs[segs.len - 1]));
}

test "strings with escapes and block comments" {
    var buf: [MAX_SEGMENTS]Segment = undefined;
    {
        const line = "const s = \"a\\\"b\"; /* done */ const t = 1;";
        const segs = tokenize(.zig, line, &buf).?;
        var saw_string = false;
        var saw_block = false;
        var saw_second_const = false;
        for (segs) |sg| {
            const t = textOf(line, sg);
            if (std.mem.eql(u8, t, "\"a\\\"b\"")) saw_string = sg.class == .string;
            if (std.mem.eql(u8, t, "/* done */")) saw_block = sg.class == .comment;
            if (std.mem.eql(u8, t, "const") and sg.start > 0) saw_second_const = sg.class == .keyword;
        }
        try std.testing.expect(saw_string);
        try std.testing.expect(saw_block);
        try std.testing.expect(saw_second_const);
    }
    {
        // Unclosed block comment tints to end-of-line.
        const line = "const x = 1; /* trailing";
        const segs = tokenize(.c, line, &buf).?;
        try std.testing.expectEqual(Class.comment, classAt(segs, segs.len - 1));
        try std.testing.expectEqualStrings("/* trailing", textOf(line, segs[segs.len - 1]));
    }
}

test "python and bash hash comments" {
    var buf: [MAX_SEGMENTS]Segment = undefined;
    {
        const line = "def f(): # hello";
        const segs = tokenize(.python, line, &buf).?;
        try std.testing.expectEqual(Class.keyword, classAt(segs, 0));
        try std.testing.expectEqualStrings("def", textOf(line, segs[0]));
        try std.testing.expectEqual(Class.comment, classAt(segs, segs.len - 1));
    }
    {
        // Bash # needs line-start/space/semicolon; the $# stays out of
        // any comment: exactly one comment segment, the trailing one.
        const line = "echo $#; # count";
        const segs = tokenize(.bash, line, &buf).?;
        try std.testing.expectEqual(Class.keyword, classAt(segs, 0));
        var comment_count: usize = 0;
        for (segs) |sg| {
            if (sg.class == .comment) comment_count += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), comment_count);
        try std.testing.expectEqual(Class.comment, classAt(segs, segs.len - 1));
        try std.testing.expectEqualStrings("# count", textOf(line, segs[segs.len - 1]));
    }
    {
        // Bash single-quotes take no escapes.
        const line = "echo 'a\\nb'";
        const segs = tokenize(.bash, line, &buf).?;
        var saw = false;
        for (segs) |sg| {
            if (std.mem.eql(u8, textOf(line, sg), "'a\\nb'")) saw = sg.class == .string;
        }
        try std.testing.expect(saw);
    }
}

test "js backtick strings and diff lines" {
    var buf: [MAX_SEGMENTS]Segment = undefined;
    {
        const line = "const s = `hi ${x}`; // done";
        const segs = tokenize(.js, line, &buf).?;
        var saw_tick = false;
        for (segs) |sg| {
            if (std.mem.eql(u8, textOf(line, sg), "`hi ${x}`")) saw_tick = sg.class == .string;
        }
        try std.testing.expect(saw_tick);
        try std.testing.expectEqual(Class.comment, classAt(segs, segs.len - 1));
    }
    {
        const added = tokenize(.diff, "+const x = 1;", &buf).?;
        try std.testing.expectEqual(Class.string, classAt(added, 0));
        const removed = tokenize(.diff, "-const x = 1;", &buf).?;
        try std.testing.expectEqual(Class.number, classAt(removed, 0));
        const hunk = tokenize(.diff, "@@ -1,2 +3,4 @@", &buf).?;
        try std.testing.expectEqual(Class.keyword, classAt(hunk, 0));
        const header = tokenize(.diff, "--- a/f.md", &buf).?;
        try std.testing.expectEqual(Class.comment, classAt(header, 0));
        const ctx = tokenize(.diff, " context", &buf).?;
        try std.testing.expectEqual(Class.plain, classAt(ctx, 0));
    }
}

test "new families: dash comments, html comments, keywords" {
    var buf: [MAX_SEGMENTS]Segment = undefined;
    // SQL `--` comment tints to end-of-line; SELECT matches either case.
    {
        const line = "SELECT a FROM t -- fetch all";
        const segs = tokenize(.sql, line, &buf).?;
        try std.testing.expectEqual(Class.keyword, segs[0].class);
        try std.testing.expectEqualStrings("SELECT", line[segs[0].start..segs[0].end]);
        try std.testing.expectEqual(Class.comment, segs[segs.len - 1].class);
        const low = tokenize(.sql, "select 1", &buf).?;
        try std.testing.expectEqual(Class.keyword, low[0].class);
    }
    // Lua `--` comment; `function`/`end` keywords.
    {
        const line = "function f() -- maker";
        const segs = tokenize(.lua, line, &buf).?;
        try std.testing.expectEqual(Class.keyword, segs[0].class);
        try std.testing.expectEqualStrings("function", line[segs[0].start..segs[0].end]);
        try std.testing.expectEqual(Class.comment, segs[segs.len - 1].class);
    }
    // HTML `<!-- -->` comment; tag names tint as keywords.
    {
        const line = "<div><!-- note --></div>";
        const segs = tokenize(.html, line, &buf).?;
        var saw_tag = false;
        var saw_comment = false;
        for (segs) |sg| {
            const t = line[sg.start..sg.end];
            if (std.mem.eql(u8, t, "div")) saw_tag = sg.class == .keyword;
            if (std.mem.eql(u8, t, "<!-- note -->")) saw_comment = sg.class == .comment;
        }
        try std.testing.expect(saw_tag);
        try std.testing.expect(saw_comment);
    }
    // C-family keyword in a new member (rust `fn`, ts backtick string).
    {
        const r = tokenize(.rust, "fn main() {", &buf).?;
        try std.testing.expectEqual(Class.keyword, r[0].class);
        const t = tokenize(.ts, "const s = `hi`;", &buf).?;
        var saw_tick = false;
        for (t) |sg| {
            if (std.mem.eql(u8, textOf("const s = `hi`;", sg), "`hi`")) saw_tick = sg.class == .string;
        }
        try std.testing.expect(saw_tick);
    }
}

test "plain fallback cases" {
    var buf: [MAX_SEGMENTS]Segment = undefined;
    // Unknown language.
    try std.testing.expect(tokenize(.none, "const x = 1;", &buf) == null);
    // Tabs and UTF-8 bytes tokenize instead of bailing to plain.
    {
        const line = "const\tx = 1;";
        const segs = tokenize(.zig, line, &buf).?;
        try std.testing.expectEqual(Class.keyword, segs[0].class);
        try std.testing.expectEqualStrings("const", textOf(line, segs[0]));
    }
    {
        const line = "const x = \"héllo\"; // café";
        const segs = tokenize(.zig, line, &buf).?;
        var saw_str = false;
        var saw_cmt = false;
        for (segs) |sg| {
            if (std.mem.eql(u8, textOf(line, sg), "\"héllo\"")) saw_str = sg.class == .string;
            if (std.mem.eql(u8, textOf(line, sg), "// café")) saw_cmt = sg.class == .comment;
        }
        try std.testing.expect(saw_str);
        try std.testing.expect(saw_cmt);
    }
    // Segment overflow bails rather than truncating colors.
    var long: [512]u8 = undefined;
    const unit = "a\"b\" ";
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        @memcpy(long[i * unit.len ..][0..unit.len], unit);
    }
    try std.testing.expect(tokenize(.zig, long[0 .. 40 * unit.len], &buf) == null);
    // Empty line yields no segments (renderer emits the plain run).
    const empty = tokenize(.zig, "", &buf).?;
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "rust lifetimes vs char literals, php # comments, go raw backticks, json/yaml/toml" {
    var buf: [MAX_SEGMENTS]Segment = undefined;
    // Rust lifetimes do not open string spans; char literals do.
    {
        const line = "fn f<'a>(x: &'a str) -> char { '\\n' } // 'x'";
        const segs = tokenize(.rust, line, &buf).?;
        var saw_char = false;
        var saw_cmt = false;
        for (segs) |sg| {
            const txt = textOf(line, sg);
            if (sg.class == .string) {
                try std.testing.expectEqualStrings("'\\n'", txt);
                saw_char = true;
            }
            if (sg.class == .comment) saw_cmt = std.mem.eql(u8, txt, "// 'x'");
        }
        try std.testing.expect(saw_char);
        try std.testing.expect(saw_cmt);
    }
    {
        const line = "let c = 'x';";
        const segs = tokenize(.rust, line, &buf).?;
        var saw_x = false;
        for (segs) |sg| {
            if (std.mem.eql(u8, textOf(line, sg), "'x'")) saw_x = sg.class == .string;
        }
        try std.testing.expect(saw_x);
    }
    // PHP `#` line comment.
    {
        const line = "echo 1; # note";
        const segs = tokenize(.php, line, &buf).?;
        try std.testing.expectEqual(Class.keyword, segs[0].class);
        try std.testing.expectEqual(Class.comment, segs[segs.len - 1].class);
        try std.testing.expectEqualStrings("# note", textOf(line, segs[segs.len - 1]));
    }
    // Go raw backtick strings take no escapes (trailing backslash closes cleanly).
    {
        const line = "var s = `raw\\`; return";
        const segs = tokenize(.go, line, &buf).?;
        var saw_raw = false;
        var saw_ret = false;
        for (segs) |sg| {
            if (std.mem.eql(u8, textOf(line, sg), "`raw\\`")) saw_raw = sg.class == .string;
            if (std.mem.eql(u8, textOf(line, sg), "return")) saw_ret = sg.class == .keyword;
        }
        try std.testing.expect(saw_raw);
        try std.testing.expect(saw_ret);
    }
    // JSON, YAML, TOML basic lexing.
    {
        const line = "{\"ok\": true, \"n\": 42}";
        const segs = tokenize(.json, line, &buf).?;
        var saw_kw = false;
        var saw_num = false;
        for (segs) |sg| {
            if (std.mem.eql(u8, textOf(line, sg), "true")) saw_kw = sg.class == .keyword;
            if (std.mem.eql(u8, textOf(line, sg), "42")) saw_num = sg.class == .number;
        }
        try std.testing.expect(saw_kw);
        try std.testing.expect(saw_num);
    }
    {
        const line = "enabled: true # flag";
        const segs = tokenize(.yaml, line, &buf).?;
        try std.testing.expectEqual(Class.comment, segs[segs.len - 1].class);
    }
    {
        const line = "debug = false # toml";
        const segs = tokenize(.toml, line, &buf).?;
        try std.testing.expectEqual(Class.comment, segs[segs.len - 1].class);
    }
}
