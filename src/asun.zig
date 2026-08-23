//! ASUN (Array-Schema Unified Notation) — Zig implementation
//!
//! High-performance, zero-copy serialization/deserialization with SIMD acceleration.
//!
//! Public API:
//!   encode(T, value, allocator) -> []const u8
//!   decode(T, input, allocator) -> T
//!   encodeBinary(T, value, allocator) -> []u8
//!   decodeBinary(T, input) -> T           (zero-copy where possible)
//!
//! Wire format (binary): LEB128 varint, no field names, positional
//! (matches the Rust reference — cross-language binary compatible).
//!   bool  → 1 byte (0/1)
//!   i8    → 1 byte
//!   u8    → 1 byte
//!   i16/i32/i64 → zigzag + LEB128 varint
//!   u16/u32/u64 → LEB128 unsigned varint
//!   f32   → 4 bytes LE (IEEE 754 bitcast)
//!   f64   → 8 bytes LE (IEEE 754 bitcast)
//!   []const u8 (string) → uvarint length + UTF-8 bytes (zero-copy on decode)
//!   ?T    → u8 tag (0=null,1=some) + [T if some]
//!   []T   → uvarint count + [T × count]
//!   struct → fields in declaration order

const std = @import("std");
const mem = std.mem;
const math = std.math;
const Allocator = mem.Allocator;

pub const AsunError = error{
    Eof,
    InvalidFormat,
    InvalidNumber,
    InvalidBool,
    InvalidEscape,
    UnclosedString,
    UnclosedComment,
    UnclosedParen,
    UnclosedBracket,
    ExpectedColon,
    ExpectedOpenBrace,
    ExpectedOpenParen,
    ExpectedCloseParen,
    TrailingCharacters,
    OutOfMemory,
    BufferOverflow,
    Utf8Error,
    UnsupportedType,
};

// ============================================================================
// Writer: wraps unmanaged ArrayList(u8) + stored allocator
// ============================================================================

const Writer = struct {
    buf: std.ArrayList(u8) = .empty,
    gpa: Allocator,

    fn init(gpa: Allocator) Writer {
        return .{ .gpa = gpa };
    }

    fn initCapacity(gpa: Allocator, cap: usize) Allocator.Error!Writer {
        var w = Writer{ .gpa = gpa };
        try w.buf.ensureTotalCapacity(gpa, cap);
        return w;
    }

    fn deinit(self: *Writer) void {
        self.buf.deinit(self.gpa);
    }

    fn append(self: *Writer, byte: u8) Allocator.Error!void {
        return self.buf.append(self.gpa, byte);
    }

    fn appendSlice(self: *Writer, bytes: []const u8) Allocator.Error!void {
        return self.buf.appendSlice(self.gpa, bytes);
    }

    fn ensureUnusedCapacity(self: *Writer, n: usize) Allocator.Error!void {
        return self.buf.ensureUnusedCapacity(self.gpa, n);
    }

    fn toOwnedSlice(self: *Writer) Allocator.Error![]u8 {
        return self.buf.toOwnedSlice(self.gpa);
    }
};

// ============================================================================
// SIMD helpers
// ============================================================================

const LANES = 16;

/// SIMD-accelerated: check if bytes contain any ASUN special char
/// Special chars: control (<= 0x1f), structural syntax, quote, backslash
pub inline fn simdHasSpecialChars(bytes: []const u8) bool {
    var i: usize = 0;

    while (i + LANES <= bytes.len) : (i += LANES) {
        const chunk = simdLoad(bytes.ptr + i);
        const mask = simdSpecialMask(chunk);
        if (mask != 0) return true;
    }

    while (i < bytes.len) : (i += 1) {
        if (needsQuoteLut(bytes[i])) return true;
    }
    return false;
}

/// SIMD-accelerated: find first byte needing escape in a string (" \ or control)
pub inline fn simdFindEscape(bytes: []const u8, start: usize) usize {
    var i = start;

    while (i + LANES <= bytes.len) : (i += LANES) {
        const chunk = simdLoad(bytes.ptr + i);
        const mask = simdEscapeMask(chunk);
        if (mask != 0) return i + @ctz(mask);
    }

    while (i < bytes.len) : (i += 1) {
        const b = bytes[i];
        if (b <= 0x1f or b == '"' or b == '\\') return i;
    }
    return bytes.len;
}

/// SIMD-accelerated: find first quote or backslash
pub inline fn simdFindQuoteOrBackslash(bytes: []const u8, start: usize) usize {
    var i = start;

    while (i + LANES <= bytes.len) : (i += LANES) {
        const chunk = simdLoad(bytes.ptr + i);
        const mask = simdQuoteBackslashMask(chunk);
        if (mask != 0) return i + @ctz(mask);
    }

    while (i < bytes.len) : (i += 1) {
        const b = bytes[i];
        if (b == '"' or b == '\\') return i;
    }
    return bytes.len;
}

/// SIMD-accelerated: find first delimiter (, ) ] \)
pub inline fn simdFindPlainDelimiter(bytes: []const u8, start: usize) usize {
    var i = start;

    while (i + LANES <= bytes.len) : (i += LANES) {
        const chunk = simdLoad(bytes.ptr + i);
        const mask = simdDelimiterMask(chunk);
        if (mask != 0) return i + @ctz(mask);
    }

    while (i < bytes.len) : (i += 1) {
        switch (bytes[i]) {
            ',', ')', ']', '\\' => return i,
            else => {},
        }
    }
    return bytes.len;
}

/// SIMD-accelerated: skip whitespace
pub inline fn simdSkipWhitespace(bytes: []const u8, start: usize) usize {
    var i = start;

    while (i + LANES <= bytes.len) : (i += LANES) {
        const chunk = simdLoad(bytes.ptr + i);
        const ws_mask = simdWhitespaceMask(chunk);
        if (ws_mask == 0xFFFF) continue;
        if (ws_mask == 0) return i;
        const non_ws = ~ws_mask & 0xFFFF;
        return i + @ctz(non_ws);
    }

    while (i < bytes.len) : (i += 1) {
        switch (bytes[i]) {
            ' ', '\t', '\n', '\r' => {},
            else => return i,
        }
    }
    return i;
}

/// SIMD bulk memory copy for binary serialization
pub inline fn simdBulkExtend(w: *Writer, src: []const u8) !void {
    if (src.len == 0) return;
    if (src.len < 32) {
        try w.appendSlice(src);
        return;
    }
    try w.ensureUnusedCapacity(src.len);
    const dst_start = w.buf.items.len;
    var i: usize = 0;
    while (i + LANES <= src.len) : (i += LANES) {
        const chunk = simdLoad(src.ptr + i);
        simdStore(w.buf.items.ptr + dst_start + i, chunk);
    }
    if (i < src.len) {
        @memcpy(w.buf.items.ptr[dst_start + i .. dst_start + src.len], src[i..]);
    }
    w.buf.items.len = dst_start + src.len;
}

// ---- Platform SIMD primitives ----

const SimdVec = @Vector(LANES, u8);

inline fn simdLoad(ptr: [*]const u8) SimdVec {
    return ptr[0..LANES].*;
}

inline fn simdStore(ptr: [*]u8, v: SimdVec) void {
    ptr[0..LANES].* = v;
}

inline fn simdSplat(b: u8) SimdVec {
    return @splat(b);
}

inline fn simdCmpeq(a: SimdVec, b: SimdVec) u16 {
    const cmp: @Vector(LANES, bool) = a == b;
    return @bitCast(cmp);
}

inline fn simdCmple(a: SimdVec, b: SimdVec) u16 {
    const cmp: @Vector(LANES, bool) = a <= b;
    return @bitCast(cmp);
}

inline fn simdSpecialMask(chunk: SimdVec) u16 {
    const ctrl = simdCmple(chunk, simdSplat(0x1f));
    const comma = simdCmpeq(chunk, simdSplat(','));
    const lparen = simdCmpeq(chunk, simdSplat('('));
    const rparen = simdCmpeq(chunk, simdSplat(')'));
    const lbracket = simdCmpeq(chunk, simdSplat('['));
    const rbracket = simdCmpeq(chunk, simdSplat(']'));
    const lbrace = simdCmpeq(chunk, simdSplat('{'));
    const rbrace = simdCmpeq(chunk, simdSplat('}'));
    const at = simdCmpeq(chunk, simdSplat('@'));
    const colon = simdCmpeq(chunk, simdSplat(':'));
    const lt = simdCmpeq(chunk, simdSplat('<'));
    const gt = simdCmpeq(chunk, simdSplat('>'));
    const quote = simdCmpeq(chunk, simdSplat('"'));
    const backslash = simdCmpeq(chunk, simdSplat('\\'));
    return ctrl | comma | lparen | rparen | lbracket | rbracket | lbrace | rbrace | at | colon | lt | gt | quote | backslash;
}

inline fn simdEscapeMask(chunk: SimdVec) u16 {
    const ctrl = simdCmple(chunk, simdSplat(0x1f));
    const quote = simdCmpeq(chunk, simdSplat('"'));
    const backslash = simdCmpeq(chunk, simdSplat('\\'));
    return ctrl | quote | backslash;
}

inline fn simdQuoteBackslashMask(chunk: SimdVec) u16 {
    const quote = simdCmpeq(chunk, simdSplat('"'));
    const backslash = simdCmpeq(chunk, simdSplat('\\'));
    return quote | backslash;
}

inline fn simdDelimiterMask(chunk: SimdVec) u16 {
    const comma = simdCmpeq(chunk, simdSplat(','));
    const rparen = simdCmpeq(chunk, simdSplat(')'));
    const rbracket = simdCmpeq(chunk, simdSplat(']'));
    const backslash = simdCmpeq(chunk, simdSplat('\\'));
    return comma | rparen | rbracket | backslash;
}

inline fn simdWhitespaceMask(chunk: SimdVec) u16 {
    const sp = simdCmpeq(chunk, simdSplat(' '));
    const tab = simdCmpeq(chunk, simdSplat('\t'));
    const nl = simdCmpeq(chunk, simdSplat('\n'));
    const cr = simdCmpeq(chunk, simdSplat('\r'));
    return sp | tab | nl | cr;
}

fn needsQuoteLut(b: u8) bool {
    return b <= 0x1f or b == ',' or b == '@' or b == '(' or b == ')' or b == '[' or b == ']' or b == '{' or b == '}' or b == ':' or b == '<' or b == '>' or b == '"' or b == '\\';
}

// ============================================================================
// Two-digit lookup for fast integer formatting
// ============================================================================

const DEC_DIGITS: *const [200]u8 = "00010203040506070809101112131415161718192021222324252627282930313233343536373839404142434445464748495051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899";

// ============================================================================
// Text Serializer (encode)
// ============================================================================

pub fn encode(comptime T: type, value: T, allocator: Allocator) ![]const u8 {
    comptime assertNoLegacyMap(T);
    var w = if (comptime isStructSlice(T))
        try Writer.initCapacity(allocator, value.len * 64 + 128)
    else
        Writer.init(allocator);
    errdefer w.deinit();
    if (comptime isStructSlice(T)) {
        const E = @typeInfo(T).pointer.child;
        try w.append('[');
        try writeSchema(E, &w, false);
        try w.append(']');
        try w.append(':');
        for (value, 0..) |v, i| {
            if (i > 0) try w.append(',');
            try writeTupleData(E, v, &w);
        }
    } else {
        try serializeValue(T, value, &w, false);
    }
    return w.toOwnedSlice();
}

pub fn encodeTyped(comptime T: type, value: T, allocator: Allocator) ![]const u8 {
    comptime assertNoLegacyMap(T);
    var w = if (comptime isStructSlice(T))
        try Writer.initCapacity(allocator, value.len * 64 + 128)
    else
        Writer.init(allocator);
    errdefer w.deinit();
    if (comptime isStructSlice(T)) {
        const E = @typeInfo(T).pointer.child;
        try w.append('[');
        try writeSchema(E, &w, true);
        try w.append(']');
        try w.append(':');
        for (value, 0..) |v, i| {
            if (i > 0) try w.append(',');
            try writeTupleData(E, v, &w);
        }
    } else {
        try serializeValue(T, value, &w, true);
    }
    return w.toOwnedSlice();
}

/// Encode to pretty-formatted ASUN with smart indentation.
pub fn encodePretty(comptime T: type, value: T, allocator: Allocator) ![]const u8 {
    const compact = try encode(T, value, allocator);
    defer allocator.free(compact);
    return prettyFormat(compact, allocator);
}

/// Encode to pretty-formatted ASUN with type annotations.
pub fn encodePrettyTyped(comptime T: type, value: T, allocator: Allocator) ![]const u8 {
    const compact = try encodeTyped(T, value, allocator);
    defer allocator.free(compact);
    return prettyFormat(compact, allocator);
}

/// Reformat compact ASUN with smart indentation (max 100 chars inline).
pub fn prettyFormat(src: []const u8, allocator: Allocator) ![]const u8 {
    const n = src.len;
    if (n == 0) {
        const empty = try allocator.alloc(u8, 0);
        return empty;
    }

    // Build matching bracket table
    const mat = try allocator.alloc(i32, n);
    defer allocator.free(mat);
    for (mat) |*m| m.* = -1;
    var stack_buf: [256]usize = undefined;
    var sp: usize = 0;
    var in_quote = false;
    var bi: usize = 0;
    while (bi < n) : (bi += 1) {
        if (in_quote) {
            if (src[bi] == '\\' and bi + 1 < n) {
                bi += 1;
                continue;
            }
            if (src[bi] == '"') in_quote = false;
            continue;
        }
        switch (src[bi]) {
            '"' => in_quote = true,
            '{', '(', '[' => {
                stack_buf[sp] = bi;
                sp += 1;
            },
            '}', ')', ']' => {
                if (sp > 0) {
                    sp -= 1;
                    const j = stack_buf[sp];
                    mat[j] = @intCast(bi);
                    mat[bi] = @intCast(j);
                }
            },
            else => {},
        }
    }

    var out = Writer.init(allocator);
    errdefer out.deinit();
    try out.ensureUnusedCapacity(n * 2);

    var state = PrettyState{ .src = src, .mat = mat, .out = &out, .pos = 0, .depth = 0 };
    try state.writeTop();
    return out.toOwnedSlice();
}

const PRETTY_MAX_WIDTH: usize = 100;

const PrettyState = struct {
    src: []const u8,
    mat: []const i32,
    out: *Writer,
    pos: usize,
    depth: usize,

    fn writeTop(self: *PrettyState) Allocator.Error!void {
        if (self.pos >= self.src.len) return;
        if (self.src[self.pos] == '[' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '{') {
            try self.writeArrayTop();
        } else if (self.src[self.pos] == '{') {
            try self.writeObjectTop();
        } else {
            try self.out.appendSlice(self.src[self.pos..]);
        }
    }

    fn writeObjectTop(self: *PrettyState) Allocator.Error!void {
        try self.writeGroup();
        if (self.pos < self.src.len and self.src[self.pos] == ':') {
            try self.out.append(':');
            self.pos += 1;
            if (self.pos < self.src.len) {
                const cl = self.mat[self.pos];
                if (cl >= 0 and @as(usize, @intCast(cl)) - self.pos + 1 <= PRETTY_MAX_WIDTH) {
                    const end_pos = @as(usize, @intCast(cl)) + 1;
                    try self.writeInline(self.pos, end_pos);
                    self.pos = end_pos;
                } else {
                    try self.out.append('\n');
                    self.depth += 1;
                    try self.writeIndent();
                    try self.writeGroup();
                    self.depth -= 1;
                }
            }
        }
    }

    fn writeArrayTop(self: *PrettyState) Allocator.Error!void {
        try self.out.append('[');
        self.pos += 1;
        try self.writeGroup();
        if (self.pos < self.src.len and self.src[self.pos] == ']') {
            try self.out.append(']');
            self.pos += 1;
        }
        if (self.pos < self.src.len and self.src[self.pos] == ':') {
            try self.out.appendSlice(":\n");
            self.pos += 1;
        }
        self.depth += 1;
        var first = true;
        while (self.pos < self.src.len) {
            if (self.src[self.pos] == ',') self.pos += 1;
            if (self.pos >= self.src.len) break;
            if (!first) try self.out.appendSlice(",\n");
            first = false;
            try self.writeIndent();
            try self.writeGroup();
        }
        try self.out.append('\n');
        self.depth -= 1;
    }

    fn writeGroup(self: *PrettyState) Allocator.Error!void {
        if (self.pos >= self.src.len) return;
        const ch = self.src[self.pos];
        if (ch != '{' and ch != '(' and ch != '[') {
            try self.writeValue();
            return;
        }

        // Special: [{...}] array schema
        if (ch == '[' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '{') {
            const cb = self.mat[self.pos + 1];
            const ck = self.mat[self.pos];
            if (cb >= 0 and ck >= 0 and cb + 1 == ck) {
                const width = @as(usize, @intCast(ck)) - self.pos + 1;
                if (width <= PRETTY_MAX_WIDTH) {
                    const end_pos = @as(usize, @intCast(ck)) + 1;
                    try self.writeInline(self.pos, end_pos);
                    self.pos = end_pos;
                    return;
                }
                try self.out.append('[');
                self.pos += 1;
                try self.writeGroup();
                try self.out.append(']');
                self.pos += 1;
                return;
            }
        }

        const close_i32 = self.mat[self.pos];
        if (close_i32 < 0) {
            try self.out.append(ch);
            self.pos += 1;
            return;
        }
        const close = @as(usize, @intCast(close_i32));
        const width = close - self.pos + 1;
        if (width <= PRETTY_MAX_WIDTH) {
            try self.writeInline(self.pos, close + 1);
            self.pos = close + 1;
            return;
        }

        const close_ch = self.src[close];
        try self.out.append(ch);
        self.pos += 1;
        if (self.pos >= close) {
            try self.out.append(close_ch);
            self.pos = close + 1;
            return;
        }

        try self.out.append('\n');
        self.depth += 1;
        var first = true;
        while (self.pos < close) {
            if (self.src[self.pos] == ',') self.pos += 1;
            if (!first) try self.out.appendSlice(",\n");
            first = false;
            try self.writeIndent();
            try self.writeElement(close);
        }
        try self.out.append('\n');
        self.depth -= 1;
        try self.writeIndent();
        try self.out.append(close_ch);
        self.pos = close + 1;
    }

    fn writeElement(self: *PrettyState, boundary: usize) Allocator.Error!void {
        while (self.pos < boundary and self.src[self.pos] != ',') {
            const ch = self.src[self.pos];
            if (ch == '{' or ch == '(' or ch == '[') {
                try self.writeGroup();
            } else if (ch == '"') {
                try self.writeQuoted();
            } else {
                try self.out.append(ch);
                self.pos += 1;
            }
        }
    }

    fn writeValue(self: *PrettyState) Allocator.Error!void {
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == ',' or ch == ')' or ch == '}' or ch == ']') break;
            if (ch == '"') {
                try self.writeQuoted();
            } else {
                try self.out.append(ch);
                self.pos += 1;
            }
        }
    }

    fn writeQuoted(self: *PrettyState) Allocator.Error!void {
        try self.out.append('"');
        self.pos += 1;
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            try self.out.append(ch);
            self.pos += 1;
            if (ch == '\\' and self.pos < self.src.len) {
                try self.out.append(self.src[self.pos]);
                self.pos += 1;
            } else if (ch == '"') break;
        }
    }

    fn writeInline(self: *PrettyState, start: usize, end: usize) Allocator.Error!void {
        var d: i32 = 0;
        var inq = false;
        var i = start;
        while (i < end) : (i += 1) {
            const ch = self.src[i];
            if (inq) {
                try self.out.append(ch);
                if (ch == '\\' and i + 1 < end) {
                    i += 1;
                    try self.out.append(self.src[i]);
                } else if (ch == '"') inq = false;
                continue;
            }
            switch (ch) {
                '"' => {
                    inq = true;
                    try self.out.append(ch);
                },
                '{', '(', '[' => {
                    d += 1;
                    try self.out.append(ch);
                },
                '}', ')', ']' => {
                    d -= 1;
                    try self.out.append(ch);
                },
                ',' => {
                    try self.out.append(',');
                    if (d == 1) try self.out.append(' ');
                },
                else => try self.out.append(ch),
            }
        }
    }

    fn writeIndent(self: *PrettyState) Allocator.Error!void {
        for (0..self.depth) |_| {
            try self.out.appendSlice("  ");
        }
    }
};

fn writeSchema(comptime T: type, w: *Writer, typed: bool) !void {
    const info = @typeInfo(T);
    switch (info) {
        .@"struct" => |s| {
            try w.append('{');
            inline for (s.fields, 0..) |field, i| {
                if (i > 0) try w.append(',');
                try w.appendSlice(field.name);
                const FT = comptime unwrapOptional(field.type);
                if (comptime @typeInfo(FT) == .@"struct") {
                    // Always output nested struct schema: field@{f1,f2,...}
                    try w.append('@');
                    try writeSchema(FT, w, typed);
                } else if (comptime isStructSlice(FT)) {
                    // Always output nested struct-array schema: field@[{f1,f2,...}]
                    try w.appendSlice("@[");
                    try writeSchema(@typeInfo(FT).pointer.child, w, typed);
                    try w.append(']');
                } else if (typed) {
                    try w.append('@');
                    try writeTypeHint(field.type, w);
                }
            }
            try w.append('}');
        },
        else => return error.UnsupportedType,
    }
}

fn writeTypeHint(comptime T: type, w: *Writer) !void {
    const info = @typeInfo(T);
    switch (info) {
        .bool => try w.appendSlice("bool"),
        .int => {
            try w.appendSlice("int");
        },
        .float => try w.appendSlice("float"),
        .pointer => |ptr| {
            if (ptr.size == .slice and ptr.child == u8) {
                try w.appendSlice("str");
            } else if (ptr.size == .slice) {
                try w.append('[');
                try writeTypeHint(ptr.child, w);
                try w.append(']');
            } else {
                try w.appendSlice("str");
            }
        },
        .optional => |opt| try writeTypeHint(opt.child, w),
        .@"struct" => |s| {
            try w.append('{');
            inline for (s.fields, 0..) |field, i| {
                if (i > 0) try w.append(',');
                try w.appendSlice(field.name);
                try w.append('@');
                try writeTypeHint(field.type, w);
            }
            try w.append('}');
        },
        else => {
            if (comptime isSlice(T)) {
                try w.append('[');
                try writeTypeHint(SliceChild(T), w);
                try w.append(']');
            } else {
                try w.appendSlice("str");
            }
        },
    }
}

fn writeTupleData(comptime T: type, value: T, w: *Writer) !void {
    const info = @typeInfo(T);
    switch (info) {
        .@"struct" => |s| {
            try w.append('(');
            inline for (s.fields, 0..) |field, i| {
                if (i > 0) try w.append(',');
                try serializeField(field.type, @field(value, field.name), w);
            }
            try w.append(')');
        },
        else => return error.UnsupportedType,
    }
}

fn serializeValue(comptime T: type, value: T, w: *Writer, typed: bool) !void {
    if (comptime T == std.json.Value) {
        return serializeJsonValueAsun(value, w);
    }
    const info = @typeInfo(T);
    switch (info) {
        .@"struct" => {
            try writeSchema(T, w, typed);
            try w.append(':');
            try writeTupleData(T, value, w);
        },
        else => try serializeField(T, value, w),
    }
}

fn serializeField(comptime T: type, value: T, w: *Writer) !void {
    if (comptime T == std.json.Value) {
        return serializeJsonValueAsun(value, w);
    }
    const info = @typeInfo(T);
    switch (info) {
        .bool => {
            if (value) {
                try w.appendSlice("true");
            } else {
                try w.appendSlice("false");
            }
        },
        .int => |i_info| {
            if (i_info.signedness == .signed) {
                try writeI64(w, @as(i64, @intCast(value)));
            } else {
                try writeU64(w, @as(u64, @intCast(value)));
            }
        },
        .float => {
            try writeF64(w, @as(f64, @floatCast(value)));
        },
        .optional => |opt| {
            if (value) |v| {
                try serializeField(opt.child, v, w);
            }
            // else: empty (null)
        },
        .pointer => |ptr| {
            if (ptr.size == .slice and ptr.child == u8) {
                try writeString(w, value);
            } else if (ptr.size == .slice) {
                try w.append('[');
                for (value, 0..) |item, i| {
                    if (i > 0) try w.append(',');
                    try serializeField(ptr.child, item, w);
                }
                try w.append(']');
            } else {
                return error.UnsupportedType;
            }
        },
        .@"struct" => |s| {
            try w.append('(');
            inline for (s.fields, 0..) |field, i| {
                if (i > 0) try w.append(',');
                try serializeField(field.type, @field(value, field.name), w);
            }
            try w.append(')');
        },
        else => return error.UnsupportedType,
    }
}

fn serializeJsonValueAsun(value: std.json.Value, w: *Writer) !void {
    switch (value) {
        .null => {},
        .bool => |b| try w.appendSlice(if (b) "true" else "false"),
        .integer => |i| try writeI64(w, i),
        .float => |f| try writeF64(w, f),
        .number_string => |s| try w.appendSlice(s),
        .string => |s| try writeString(w, s),
        .array => |arr| {
            try w.append('[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try w.append(',');
                try serializeJsonValueAsun(item, w);
            }
            if (arr.items.len > 0 and arr.items[arr.items.len - 1] == .null) {
                try w.append(',');
            }
            try w.append(']');
        },
        .object => return error.UnsupportedType,
    }
}

fn needsQuoting(s: []const u8) bool {
    if (s.len == 0) return true;
    if (s[0] == ' ' or s[s.len - 1] == ' ') return true;
    if (mem.eql(u8, s, "true") or mem.eql(u8, s, "false")) return true;
    if (mem.indexOf(u8, s, "/*") != null or mem.indexOf(u8, s, "*/") != null) return true;
    if (isStrictExponentFloatToken(s)) return true;
    if (simdHasSpecialChars(s)) return true;

    var start: usize = 0;
    if (s[0] == '-') start = 1;
    if (start < s.len) {
        var could_be_number = true;
        for (s[start..]) |c| {
            if (!std.ascii.isDigit(c) and c != '.') {
                could_be_number = false;
                break;
            }
        }
        if (could_be_number) return true;
    }
    return false;
}

fn isStrictIntegerToken(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = 0;
    if (s[0] == '-') {
        if (s.len == 1) return false;
        i = 1;
    }
    while (i < s.len) : (i += 1) {
        if (!std.ascii.isDigit(s[i])) return false;
    }
    return true;
}

fn isStrictFloatToken(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = 0;
    if (s[0] == '-') {
        if (s.len == 1) return false;
        i = 1;
    }
    var before: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
        before += 1;
    }
    if (before == 0 or i >= s.len or s[i] != '.') return false;
    i += 1;
    var after: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
        after += 1;
    }
    return after > 0 and i == s.len;
}

fn isStrictExponentFloatToken(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = 0;
    if (s[0] == '-') {
        if (s.len == 1) return false;
        i = 1;
    }
    var before: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
        before += 1;
    }
    // ABNF requires ≥1 integer digit before optional fraction/exponent.
    if (before == 0) return false;
    var after_dot: usize = 0;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
            after_dot += 1;
        }
        if (after_dot == 0) return false;
    }
    if (i >= s.len or (s[i] != 'e' and s[i] != 'E')) return false;
    i += 1;
    if (i < s.len and (s[i] == '-' or s[i] == '+')) i += 1;
    const exp_start = i;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
    return i > exp_start and i == s.len;
}

fn writeString(w: *Writer, s: []const u8) !void {
    if (needsQuoting(s)) {
        try writeEscaped(w, s);
    } else {
        try w.appendSlice(s);
    }
}

fn writeEscaped(w: *Writer, s: []const u8) !void {
    try w.append('"');
    var start: usize = 0;
    while (start < s.len) {
        const next = simdFindEscape(s, start);
        if (next > start) {
            try w.appendSlice(s[start..next]);
        }
        if (next >= s.len) break;
        const b = s[next];
        switch (b) {
            '"' => try w.appendSlice("\\\""),
            '\\' => try w.appendSlice("\\\\"),
            '\n' => try w.appendSlice("\\n"),
            '\t' => try w.appendSlice("\\t"),
            '\r' => try w.appendSlice("\\r"),
            else => {
                try w.appendSlice("\\u00");
                const HEX = "0123456789abcdef";
                try w.append(HEX[b >> 4]);
                try w.append(HEX[b & 0xf]);
            },
        }
        start = next + 1;
    }
    try w.append('"');
}

fn writeI64(w: *Writer, v: i64) !void {
    if (v < 0) {
        try w.append('-');
        if (v == math.minInt(i64)) {
            try w.appendSlice("9223372036854775808");
            return;
        }
        try writeU64(w, @intCast(-v));
    } else {
        try writeU64(w, @intCast(v));
    }
}

fn writeU64(w: *Writer, v: u64) !void {
    if (v < 10) {
        try w.append(@as(u8, @intCast(v)) + '0');
        return;
    }
    if (v < 100) {
        const idx: usize = @intCast(v * 2);
        try w.append(DEC_DIGITS[idx]);
        try w.append(DEC_DIGITS[idx + 1]);
        return;
    }
    var tmp: [20]u8 = undefined;
    var i: usize = 20;
    var val = v;
    while (val >= 100) {
        const rem: usize = @intCast(val % 100);
        val /= 100;
        i -= 2;
        tmp[i] = DEC_DIGITS[rem * 2];
        tmp[i + 1] = DEC_DIGITS[rem * 2 + 1];
    }
    if (val >= 10) {
        const idx: usize = @intCast(val * 2);
        i -= 2;
        tmp[i] = DEC_DIGITS[idx];
        tmp[i + 1] = DEC_DIGITS[idx + 1];
    } else {
        i -= 1;
        tmp[i] = @as(u8, @intCast(val)) + '0';
    }
    try w.appendSlice(tmp[i..20]);
}

fn writeF64(w: *Writer, v: f64) !void {
    // NaN / Inf
    if (v != v) {
        try w.appendSlice("NaN");
        return;
    }
    if (v == std.math.inf(f64)) {
        try w.appendSlice("Inf");
        return;
    }
    if (v == -std.math.inf(f64)) {
        try w.appendSlice("-Inf");
        return;
    }
    // Preserve the sign of negative zero, which the integer fast-path below
    // would otherwise flatten to "0.0" (P1-4).
    if (v == 0.0 and std.math.signbit(v)) {
        try w.appendSlice("-0.0");
        return;
    }
    // Fast path: integer-valued float renders as "<int>.0". The former
    // x10/x100 fast-paths produced non-shortest / non-round-tripping output
    // for values such as 0.1 or 2.675, so everything else goes through the
    // shortest-round-trip formatter below.
    if (v == @trunc(v) and @abs(v) < 1e15) {
        if (v < 0) {
            try w.append('-');
            try writeU64(w, @intFromFloat(-v));
        } else {
            try writeU64(w, @intFromFloat(v));
        }
        try w.appendSlice(".0");
        return;
    }
    // Fallback: std.fmt (shortest round-trip)
    var tmp: [512]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{d}", .{v}) catch return error.InvalidNumber;
    try w.appendSlice(s);
    if (mem.indexOfScalar(u8, s, '.') == null and mem.indexOfScalar(u8, s, 'e') == null) {
        try w.appendSlice(".0");
    }
}

// ============================================================================
// Helper: is a Zig type a slice?
// ============================================================================

fn isSlice(comptime T: type) bool {
    const info = @typeInfo(T);
    return info == .pointer and info.pointer.size == .slice;
}

fn SliceChild(comptime T: type) type {
    return @typeInfo(T).pointer.child;
}

fn isStructSlice(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .pointer) return false;
    if (info.pointer.size != .slice) return false;
    return @typeInfo(info.pointer.child) == .@"struct";
}

fn isLegacyMapType(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .@"struct") return false;
    return @hasDecl(T, "KV") and @hasDecl(T, "put") and @hasDecl(T, "get") and @hasDecl(T, "init");
}

fn assertNoLegacyMap(comptime T: type) void {
    switch (@typeInfo(T)) {
        .pointer => |ptr| {
            if (ptr.size == .slice and ptr.child != u8) {
                assertNoLegacyMap(ptr.child);
            }
        },
        .optional => |opt| assertNoLegacyMap(opt.child),
        .@"struct" => |s| {
            if (comptime isLegacyMapType(T)) {
                @compileError("ASUN-Zig no longer supports map types; model keyed collections as []Entry structs.");
            }
            inline for (s.fields) |field| {
                assertNoLegacyMap(field.type);
            }
        },
        else => {},
    }
}

/// Unwrap an optional type to its child; returns T unchanged if not optional.
fn unwrapOptional(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
}

// ============================================================================
// Text Deserializer (decode)
// ============================================================================

// Schema-aware decoding types
const MAX_SCHEMA = 64;

// Bounds recursion in every self/mutually-recursive parser so deeply nested
// payloads raise error.MaxDepthExceeded instead of overflowing the stack (P0-2).
const MAX_DEPTH = 128;

// Decode a \uXXXX escape whose 4 hex digits start at `input[at]` (the leading
// "\u" is already consumed). Combines a high surrogate (0xD800-0xDBFF) with an
// immediately following "\uXXXX" low surrogate (0xDC00-0xDFFF) into a single
// astral code point; rejects lone/unpaired surrogates and bad hex rather than
// emitting broken UTF-8 (P2-7). Returns the UTF-8 bytes and how many input
// bytes were consumed *after* `at` (4, or 10 when a pair was combined).
const UnicodeEscape = struct { buf: [4]u8, len: usize, consumed: usize };

fn decodeUnicodeEscape(input: []const u8, at: usize) !UnicodeEscape {
    if (at + 4 > input.len) return error.InvalidEscape;
    const hi = std.fmt.parseInt(u16, input[at .. at + 4], 16) catch return error.InvalidEscape;
    var cp: u21 = hi;
    var consumed: usize = 4;
    if (hi >= 0xD800 and hi <= 0xDBFF) {
        // High surrogate: require a following \uXXXX low surrogate.
        const lo_at = at + 4;
        if (lo_at + 6 > input.len or input[lo_at] != '\\' or input[lo_at + 1] != 'u') {
            return error.InvalidEscape;
        }
        const lo = std.fmt.parseInt(u16, input[lo_at + 2 .. lo_at + 6], 16) catch return error.InvalidEscape;
        if (lo < 0xDC00 or lo > 0xDFFF) return error.InvalidEscape;
        cp = 0x10000 + (@as(u21, hi - 0xD800) << 10) + (lo - 0xDC00);
        consumed = 10;
    } else if (hi >= 0xDC00 and hi <= 0xDFFF) {
        // Lone low surrogate.
        return error.InvalidEscape;
    }
    var res = UnicodeEscape{ .buf = undefined, .len = 0, .consumed = consumed };
    res.len = std.unicode.utf8Encode(cp, &res.buf) catch return error.InvalidEscape;
    return res;
}
const SchemaField = struct {
    name: []const u8,
    sub_fields: ?[]SchemaField = null,
};

pub fn DecodedZerocopy(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        value: T,

        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
        }
    };
}

fn decodeWithOptions(
    comptime T: type,
    input: []const u8,
    allocator: Allocator,
    scratch: Allocator,
    zero_copy_strings: bool,
) !T {
    var parser = Parser{
        .input = input,
        .pos = 0,
        .allocator = allocator,
        .scratch = scratch,
        .zero_copy_strings = zero_copy_strings,
    };
    parser.skipWhitespaceAndComments();
    if (parser.unterminated_comment) return error.UnclosedComment;

    if (comptime T == std.json.Value) {
        const result = try parser.parseJsonValue();
        parser.skipWhitespaceAndComments();
        if (parser.unterminated_comment) return error.UnclosedComment;
        if (parser.pos < parser.input.len) return error.TrailingCharacters;
        return result;
    }

    if (comptime isStructSlice(T)) {
        const E = @typeInfo(T).pointer.child;
        // Require '[' for slice format
        if (parser.pos >= parser.input.len or parser.input[parser.pos] != '[') {
            return error.InvalidFormat;
        }
        parser.pos += 1;
        parser.skipWhitespaceAndComments();

        var schema_buf: [MAX_SCHEMA]SchemaField = undefined;
        var schema_count: usize = 0;
        var has_schema = false;
        var field_map_buf: [MAX_SCHEMA]i16 = undefined;
        var field_map: []const i16 = &.{};

        if (parser.pos < parser.input.len and parser.input[parser.pos] == '{') {
            schema_count = try parser.parseSchemaIntoFields(&schema_buf);
            has_schema = true;
            parser.skipWhitespaceAndComments();
            field_map = buildFieldMap(E, schema_buf[0..schema_count], &field_map_buf);
        }
        // Require ']' after schema
        if (parser.pos >= parser.input.len or parser.input[parser.pos] != ']') {
            return error.InvalidFormat;
        }
        parser.pos += 1;
        parser.skipWhitespaceAndComments();
        // Require ':'
        if (parser.pos >= parser.input.len or parser.input[parser.pos] != ':') {
            return error.ExpectedColon;
        }
        parser.pos += 1;
        parser.skipWhitespaceAndComments();

        const estimated = parser.countTupleRowsUntilEnd();
        var results = try std.ArrayList(E).initCapacity(allocator, estimated);
        errdefer {
            for (results.items) |item| freeDecoded(E, item, allocator);
            results.deinit(allocator);
        }

        while (parser.pos < parser.input.len) {
            parser.skipWhitespaceAndComments();
            if (parser.pos >= parser.input.len) break;
            if (parser.input[parser.pos] != '(') break;

            const val = if (has_schema)
                try parser.parseStructWithFieldMap(E, schema_buf[0..schema_count], field_map)
            else
                try parser.parseStruct(E);
            try results.append(allocator, val);

            parser.skipWhitespaceAndComments();
            if (parser.pos < parser.input.len and parser.input[parser.pos] == ',') {
                parser.pos += 1;
                parser.skipWhitespaceAndComments();
            }
        }

        return results.toOwnedSlice(allocator);
    } else {
        var schema_buf: [MAX_SCHEMA]SchemaField = undefined;
        var schema_count: usize = 0;
        var has_schema = false;
        var field_map_buf: [MAX_SCHEMA]i16 = undefined;
        var field_map: []const i16 = &.{};

        if (parser.pos < parser.input.len and parser.input[parser.pos] == '{') {
            schema_count = try parser.parseSchemaIntoFields(&schema_buf);
            has_schema = true;
            parser.skipWhitespaceAndComments();
            if (parser.pos < parser.input.len and parser.input[parser.pos] == ':') {
                parser.pos += 1;
            }
            parser.skipWhitespaceAndComments();
            field_map = buildFieldMap(T, schema_buf[0..schema_count], &field_map_buf);
        }
        const result = if (has_schema)
            try parser.parseStructWithFieldMap(T, schema_buf[0..schema_count], field_map)
        else
            try parser.parseStruct(T);
        errdefer freeDecoded(T, result, allocator);
        parser.skipWhitespaceAndComments();
        if (parser.unterminated_comment) return error.UnclosedComment;
        if (parser.pos < parser.input.len) return error.TrailingCharacters;
        return result;
    }
}

pub fn decode(comptime T: type, input: []const u8, allocator: Allocator) !T {
    comptime assertNoLegacyMap(T);
    var scratch_arena = std.heap.ArenaAllocator.init(allocator);
    defer scratch_arena.deinit();
    return decodeWithOptions(T, input, allocator, scratch_arena.allocator(), false);
}

pub fn decodeZerocopy(comptime T: type, input: []const u8, allocator: Allocator) !DecodedZerocopy(T) {
    comptime assertNoLegacyMap(T);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const value = try decodeWithOptions(T, input, arena.allocator(), arena.allocator(), true);
    return .{ .arena = arena, .value = value };
}

pub fn freeDecoded(comptime T: type, val: T, allocator: Allocator) void {
    const info = @typeInfo(T);
    switch (info) {
        .@"struct" => |s| {
            inline for (s.fields) |f| {
                freeDecoded(f.type, @field(val, f.name), allocator);
            }
        },
        .pointer => |ptr| {
            if (ptr.size == .slice) {
                if (ptr.child == u8) {
                    if (val.len > 0) allocator.free(val);
                } else {
                    for (val) |v| {
                        freeDecoded(ptr.child, v, allocator);
                    }
                    if (val.len > 0) allocator.free(val);
                }
            }
        },
        .optional => |opt| {
            if (val) |v| {
                freeDecoded(opt.child, v, allocator);
            }
        },
        else => {},
    }
}

fn buildFieldMap(comptime T: type, schema: []const SchemaField, buf: *[MAX_SCHEMA]i16) []const i16 {
    const info = @typeInfo(T).@"struct";
    for (schema, 0..) |sf, i| {
        buf[i] = -1;
        inline for (info.fields, 0..) |field, field_idx| {
            if (std.mem.eql(u8, sf.name, field.name)) {
                buf[i] = @intCast(field_idx);
                break;
            }
        }
    }
    return buf[0..schema.len];
}

fn isIdentityFieldMap(field_map: []const i16) bool {
    for (field_map, 0..) |idx, i| {
        if (idx != @as(i16, @intCast(i))) return false;
    }
    return true;
}

const Parser = struct {
    input: []const u8,
    pos: usize,
    allocator: Allocator,
    scratch: Allocator,
    zero_copy_strings: bool,
    unterminated_comment: bool = false,
    depth: u32 = 0,

    fn peekByte(self: *Parser) !u8 {
        if (self.pos < self.input.len) return self.input[self.pos];
        return error.Eof;
    }

    fn nextByte(self: *Parser) !u8 {
        if (self.pos < self.input.len) {
            const b = self.input[self.pos];
            self.pos += 1;
            return b;
        }
        return error.Eof;
    }

    fn skipWhitespaceAndComments(self: *Parser) void {
        while (self.pos < self.input.len) {
            const b = self.input[self.pos];
            switch (b) {
                ' ', '\t', '\n', '\r' => {
                    self.pos = simdSkipWhitespace(self.input, self.pos);
                },
                '/' => {
                    if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '*') {
                        const search_start = self.pos + 2;
                        if (std.mem.indexOfPos(u8, self.input, search_start, "*/")) |end| {
                            self.pos = end + 2;
                            continue;
                        }
                        self.pos = self.input.len;
                        self.unterminated_comment = true;
                        return;
                    }
                    return;
                },
                else => return,
            }
        }
    }

    fn skipSchema(self: *Parser) !void {
        if (self.input[self.pos] != '{') return error.ExpectedOpenBrace;
        var depth: usize = 0;
        while (self.pos < self.input.len) {
            const b = self.input[self.pos];
            self.pos += 1;
            if (b == '{') {
                depth += 1;
            } else if (b == '}') {
                depth -= 1;
                if (depth == 0) return;
            }
        }
        return error.Eof;
    }

    fn countTupleRowsUntilEnd(self: *Parser) usize {
        var p = self.pos;
        var depth_paren: usize = 0;
        var depth_bracket: usize = 0;
        var depth_angle: usize = 0;
        var depth_brace: usize = 0;
        var in_string = false;
        var count: usize = 0;

        while (p < self.input.len) : (p += 1) {
            const c = self.input[p];
            if (in_string) {
                if (c == '\\' and p + 1 < self.input.len) {
                    p += 1;
                } else if (c == '"') {
                    in_string = false;
                }
                continue;
            }
            switch (c) {
                '"' => in_string = true,
                '/' => {
                    if (p + 1 < self.input.len and self.input[p + 1] == '*') {
                        p += 2;
                        while (p + 1 < self.input.len) : (p += 1) {
                            if (self.input[p] == '*' and self.input[p + 1] == '/') {
                                p += 1;
                                break;
                            }
                        }
                    }
                },
                '(' => {
                    if (depth_paren == 0 and depth_bracket == 0 and depth_angle == 0 and depth_brace == 0) count += 1;
                    depth_paren += 1;
                },
                ')' => {
                    if (depth_paren > 0) depth_paren -= 1;
                },
                '[' => depth_bracket += 1,
                ']' => {
                    if (depth_bracket > 0) depth_bracket -= 1;
                },
                '<' => depth_angle += 1,
                '>' => {
                    if (depth_angle > 0) depth_angle -= 1;
                },
                '{' => depth_brace += 1,
                '}' => {
                    if (depth_brace > 0) depth_brace -= 1;
                },
                else => {},
            }
        }
        return count;
    }

    fn countArrayItems(self: *Parser) usize {
        var p = self.pos;
        var depth_paren: usize = 0;
        var depth_bracket: usize = 0;
        var depth_angle: usize = 0;
        var depth_brace: usize = 0;
        var in_string = false;
        var items: usize = 0;
        var has_token = false;

        while (p < self.input.len) : (p += 1) {
            const c = self.input[p];
            if (in_string) {
                has_token = true;
                if (c == '\\' and p + 1 < self.input.len) {
                    p += 1;
                } else if (c == '"') {
                    in_string = false;
                }
                continue;
            }
            switch (c) {
                ' ', '\t', '\n', '\r' => {},
                '"' => {
                    in_string = true;
                    has_token = true;
                },
                '/' => {
                    if (p + 1 < self.input.len and self.input[p + 1] == '*') {
                        p += 2;
                        while (p + 1 < self.input.len) : (p += 1) {
                            if (self.input[p] == '*' and self.input[p + 1] == '/') {
                                p += 1;
                                break;
                            }
                        }
                    } else {
                        has_token = true;
                    }
                },
                '(' => {
                    if (depth_paren == 0 and depth_bracket == 0 and depth_angle == 0 and depth_brace == 0 and !has_token) {
                        items += 1;
                    }
                    depth_paren += 1;
                    has_token = true;
                },
                '[' => {
                    if (depth_paren == 0 and depth_bracket == 0 and depth_angle == 0 and depth_brace == 0 and !has_token) {
                        items += 1;
                    }
                    depth_bracket += 1;
                    has_token = true;
                },
                '<' => {
                    if (depth_paren == 0 and depth_bracket == 0 and depth_angle == 0 and depth_brace == 0 and !has_token) {
                        items += 1;
                    }
                    depth_angle += 1;
                    has_token = true;
                },
                '{' => {
                    if (depth_paren == 0 and depth_bracket == 0 and depth_angle == 0 and depth_brace == 0 and !has_token) {
                        items += 1;
                    }
                    depth_brace += 1;
                    has_token = true;
                },
                ')' => {
                    if (depth_paren > 0) depth_paren -= 1;
                },
                ']' => {
                    if (depth_bracket == 0 and depth_paren == 0 and depth_angle == 0 and depth_brace == 0) {
                        if (has_token and items == 0) items = 1;
                        break;
                    }
                    if (depth_bracket > 0) depth_bracket -= 1;
                },
                '>' => {
                    if (depth_angle > 0) depth_angle -= 1;
                },
                '}' => {
                    if (depth_brace > 0) depth_brace -= 1;
                },
                ',' => {
                    if (depth_paren == 0 and depth_bracket == 0 and depth_angle == 0 and depth_brace == 0) {
                        if (has_token) items += 1;
                        has_token = false;
                    } else {
                        has_token = true;
                    }
                },
                else => {
                    if (!has_token and depth_paren == 0 and depth_bracket == 0 and depth_angle == 0 and depth_brace == 0) {
                        items += 1;
                    }
                    has_token = true;
                },
            }
        }
        return items;
    }

    fn countMapEntries(self: *Parser) usize {
        var p = self.pos;
        var depth_paren: usize = 0;
        var depth_bracket: usize = 0;
        var depth_angle: usize = 0;
        var depth_brace: usize = 0;
        var in_string = false;
        var entries: usize = 0;
        var expecting_key = true;
        var saw_content = false;

        while (p < self.input.len) : (p += 1) {
            const c = self.input[p];
            if (in_string) {
                saw_content = true;
                if (c == '\\' and p + 1 < self.input.len) {
                    p += 1;
                } else if (c == '"') {
                    in_string = false;
                }
                continue;
            }
            switch (c) {
                ' ', '\t', '\n', '\r' => {},
                '"' => {
                    if (depth_paren == 0 and depth_bracket == 0 and depth_angle == 0 and depth_brace == 0 and expecting_key) {
                        entries += 1;
                        expecting_key = false;
                    }
                    in_string = true;
                    saw_content = true;
                },
                '/' => {
                    if (p + 1 < self.input.len and self.input[p + 1] == '*') {
                        p += 2;
                        while (p + 1 < self.input.len) : (p += 1) {
                            if (self.input[p] == '*' and self.input[p + 1] == '/') {
                                p += 1;
                                break;
                            }
                        }
                    } else {
                        if (depth_paren == 0 and depth_bracket == 0 and depth_angle == 0 and depth_brace == 0 and expecting_key) {
                            entries += 1;
                            expecting_key = false;
                        }
                        saw_content = true;
                    }
                },
                '(' => {
                    depth_paren += 1;
                    saw_content = true;
                },
                ')' => {
                    if (depth_paren > 0) depth_paren -= 1;
                },
                '[' => {
                    depth_bracket += 1;
                    saw_content = true;
                },
                ']' => {
                    if (depth_bracket > 0) depth_bracket -= 1;
                },
                '<' => {
                    depth_angle += 1;
                    saw_content = true;
                },
                '>' => {
                    if (depth_angle == 0 and depth_paren == 0 and depth_bracket == 0 and depth_brace == 0) {
                        return if (saw_content) entries else 0;
                    }
                    if (depth_angle > 0) depth_angle -= 1;
                },
                '{' => {
                    depth_brace += 1;
                    saw_content = true;
                },
                '}' => {
                    if (depth_brace > 0) depth_brace -= 1;
                },
                ',' => {
                    if (depth_paren == 0 and depth_bracket == 0 and depth_angle == 0 and depth_brace == 0) {
                        expecting_key = true;
                    } else {
                        saw_content = true;
                    }
                },
                ':' => {
                    saw_content = true;
                },
                else => {
                    if (depth_paren == 0 and depth_bracket == 0 and depth_angle == 0 and depth_brace == 0 and expecting_key) {
                        entries += 1;
                        expecting_key = false;
                    }
                    saw_content = true;
                },
            }
        }
        return entries;
    }

    /// Skip any single ASUN value (string, number, bool, tuple, array, etc.)
    fn skipValue(self: *Parser) !void {
        self.skipWhitespaceAndComments();
        if (self.pos >= self.input.len) return error.Eof;
        const b = self.input[self.pos];
        if (b == '(' or b == '[' or b == '{' or b == '<') {
            const open = b;
            const close: u8 = if (b == '(') ')' else if (b == '[') ']' else if (b == '<') '>' else '}';
            var depth: usize = 0;
            while (self.pos < self.input.len) {
                const c = self.input[self.pos];
                self.pos += 1;
                if (c == open) {
                    depth += 1;
                } else if (c == close) {
                    depth -= 1;
                    if (depth == 0) return;
                }
            }
            return error.Eof;
        }
        if (b == '"') {
            self.pos += 1;
            while (self.pos < self.input.len) {
                if (self.input[self.pos] == '\\') {
                    self.pos += 1;
                } else if (self.input[self.pos] == '"') {
                    self.pos += 1;
                    return;
                }
                self.pos += 1;
            }
            return error.Eof;
        }
        // Bare value: skip until delimiter
        while (self.pos < self.input.len) {
            const c = self.input[self.pos];
            if (c == ',' or c == ')' or c == ']') return;
            self.pos += 1;
        }
    }

    /// Skip remaining comma-separated values in a tuple until ')' is found.
    /// Used when the target struct has fewer fields than the source data.
    fn skipRemainingTupleValues(self: *Parser) !void {
        while (true) {
            self.skipWhitespaceAndComments();
            if (self.pos >= self.input.len) return;
            if (self.input[self.pos] == ')') return;
            if (self.input[self.pos] == ',') {
                self.pos += 1;
                self.skipWhitespaceAndComments();
                if (self.pos >= self.input.len) return;
                if (self.input[self.pos] == ')') return;
            } else return;
            try self.skipValue();
        }
    }

    fn parseStruct(self: *Parser, comptime T: type) !T {
        const info = @typeInfo(T);
        switch (info) {
            .@"struct" => |s| {
                self.skipWhitespaceAndComments();
                if ((try self.peekByte()) != '(') return error.ExpectedOpenParen;
                self.pos += 1;
                var result: T = undefined;
                inline for (s.fields, 0..) |field, i| {
                    if (i > 0) {
                        self.skipWhitespaceAndComments();
                        if ((try self.peekByte()) == ',') {
                            self.pos += 1;
                        }
                    }
                    self.skipWhitespaceAndComments();
                    @field(result, field.name) = try self.parseField(field.type);
                }
                try self.skipRemainingTupleValues();
                self.skipWhitespaceAndComments();
                if ((try self.peekByte()) != ')') return error.ExpectedCloseParen;
                self.pos += 1;
                return result;
            },
            else => return error.UnsupportedType,
        }
    }

    fn parseField(self: *Parser, comptime T: type) !T {
        const info = @typeInfo(T);
        switch (info) {
            .bool => return self.parseBool(),
            .int => return self.parseInt(T),
            .float => return self.parseFloat(T),
            .pointer => |ptr| {
                if (ptr.size == .slice and ptr.child == u8) {
                    return self.parseString();
                } else if (ptr.size == .slice) {
                    return self.parseArray(ptr.child);
                } else {
                    return error.UnsupportedType;
                }
            },
            .optional => |opt| {
                self.skipWhitespaceAndComments();
                const b = try self.peekByte();
                if (b == ',' or b == ')') return null;
                return try self.parseField(opt.child);
            },
            .@"struct" => {
                return self.parseStruct(T);
            },
            else => return error.UnsupportedType,
        }
    }

    fn parseBool(self: *Parser) !bool {
        self.skipWhitespaceAndComments();
        if (self.pos + 4 <= self.input.len and mem.eql(u8, self.input[self.pos .. self.pos + 4], "true")) {
            self.pos += 4;
            return true;
        }
        if (self.pos + 5 <= self.input.len and mem.eql(u8, self.input[self.pos .. self.pos + 5], "false")) {
            self.pos += 5;
            return false;
        }
        return error.InvalidBool;
    }

    fn parseInt(self: *Parser, comptime T: type) !T {
        self.skipWhitespaceAndComments();
        var negative = false;
        if (self.pos < self.input.len and self.input[self.pos] == '-') {
            negative = true;
            self.pos += 1;
        }
        // Accumulate the magnitude as u64 with an explicit overflow check so a
        // value outside the target type raises error.Overflow instead of
        // panicking on @intCast (P1-5).
        const lim: u64 = if (negative) @as(u64, std.math.maxInt(i64)) + 1 else std.math.maxInt(i64);
        var mag: u64 = 0;
        var found = false;
        while (self.pos < self.input.len and std.ascii.isDigit(self.input[self.pos])) {
            const dg: u64 = self.input[self.pos] - '0';
            if (mag > (lim - dg) / 10) return error.Overflow;
            mag = mag * 10 + dg;
            self.pos += 1;
            found = true;
        }
        if (self.pos < self.input.len and self.input[self.pos] == '.') {
            self.pos += 1;
            while (self.pos < self.input.len and std.ascii.isDigit(self.input[self.pos])) {
                self.pos += 1;
            }
        }
        if (!found) return error.InvalidNumber;
        const val: i64 = if (negative)
            (if (mag == 0) 0 else -@as(i64, @intCast(mag - 1)) - 1)
        else
            @intCast(mag);
        return std.math.cast(T, val) orelse error.Overflow;
    }

    fn parseFloat(self: *Parser, comptime T: type) !T {
        self.skipWhitespaceAndComments();
        const start = self.pos;
        if (self.pos < self.input.len and (self.input[self.pos] == '-' or self.input[self.pos] == '+')) {
            self.pos += 1;
        }
        while (self.pos < self.input.len and std.ascii.isDigit(self.input[self.pos])) {
            self.pos += 1;
        }
        if (self.pos < self.input.len and self.input[self.pos] == '.') {
            self.pos += 1;
            while (self.pos < self.input.len and std.ascii.isDigit(self.input[self.pos])) {
                self.pos += 1;
            }
        }
        if (self.pos < self.input.len and (self.input[self.pos] == 'e' or self.input[self.pos] == 'E')) {
            self.pos += 1;
            if (self.pos < self.input.len and (self.input[self.pos] == '-' or self.input[self.pos] == '+')) {
                self.pos += 1;
            }
            while (self.pos < self.input.len and std.ascii.isDigit(self.input[self.pos])) {
                self.pos += 1;
            }
        }
        if (self.pos == start) return error.InvalidNumber;
        const slice = self.input[start..self.pos];
        return std.fmt.parseFloat(T, slice) catch return error.InvalidNumber;
    }

    fn parseString(self: *Parser) ![]const u8 {
        self.skipWhitespaceAndComments();
        if (self.pos >= self.input.len) return error.Eof;

        if (self.input[self.pos] == '"') {
            return self.parseQuotedString();
        } else {
            return self.parsePlainString();
        }
    }

    fn parseQuotedString(self: *Parser) ![]const u8 {
        self.pos += 1; // skip opening "
        const start = self.pos;

        // Fast path: scan for closing " with no backslash
        const fast_end = simdFindQuoteOrBackslash(self.input, self.pos);
        if (fast_end < self.input.len and self.input[fast_end] == '"') {
            // No escapes — direct copy (avoids ArrayList overhead)
            self.pos = fast_end + 1;
            if (fast_end == start) return if (self.zero_copy_strings) "" else self.allocator.dupe(u8, "");
            return if (self.zero_copy_strings) self.input[start..fast_end] else self.allocator.dupe(u8, self.input[start..fast_end]);
        }

        if (fast_end >= self.input.len) return error.UnclosedString;
        var scan_pos = fast_end;
        var out_len: usize = fast_end - start;

        while (scan_pos < self.input.len) {
            const next = simdFindQuoteOrBackslash(self.input, scan_pos);
            out_len += next - scan_pos;
            if (next >= self.input.len) return error.UnclosedString;
            scan_pos = next;
            const b = self.input[scan_pos];
            if (b == '"') {
                scan_pos += 1;
                break;
            }
            scan_pos += 1;
            if (scan_pos >= self.input.len) return error.InvalidEscape;
            const esc = self.input[scan_pos];
            scan_pos += 1;
            switch (esc) {
                '"', '\\', 'n', 't', 'r' => out_len += 1,
                'b', 'f' => out_len += 1,
                ',', '(', ')', '[', ']', '{', '}', '@', '<', '>', ':' => out_len += 1,
                'u' => {
                    const esc_u = try decodeUnicodeEscape(self.input, scan_pos);
                    out_len += esc_u.len;
                    scan_pos += esc_u.consumed;
                },
                else => return error.InvalidEscape,
            }
        }
        if (out_len == 0) {
            self.pos = scan_pos;
            return self.allocator.dupe(u8, "");
        }

        const out = try self.allocator.alloc(u8, out_len);
        errdefer self.allocator.free(out);
        var read_pos = start;
        var write_pos: usize = 0;

        while (read_pos < scan_pos) {
            const next = simdFindQuoteOrBackslash(self.input, read_pos);
            if (next > read_pos) {
                @memcpy(out[write_pos .. write_pos + (next - read_pos)], self.input[read_pos..next]);
                write_pos += next - read_pos;
            }
            if (next >= scan_pos) break;
            const b = self.input[next];
            if (b == '"') break;
            read_pos = next + 1;
            if (read_pos >= scan_pos) return error.InvalidEscape;
            const esc = self.input[read_pos];
            read_pos += 1;
            switch (esc) {
                '"' => {
                    out[write_pos] = '"';
                    write_pos += 1;
                },
                '\\' => {
                    out[write_pos] = '\\';
                    write_pos += 1;
                },
                'n' => {
                    out[write_pos] = '\n';
                    write_pos += 1;
                },
                't' => {
                    out[write_pos] = '\t';
                    write_pos += 1;
                },
                'r' => {
                    out[write_pos] = '\r';
                    write_pos += 1;
                },
                'b' => {
                    out[write_pos] = 0x08;
                    write_pos += 1;
                },
                'f' => {
                    out[write_pos] = 0x0c;
                    write_pos += 1;
                },
                ',', '(', ')', '[', ']', '{', '}', '@', '<', '>', ':' => {
                    out[write_pos] = esc;
                    write_pos += 1;
                },
                'u' => {
                    const esc_u = try decodeUnicodeEscape(self.input, read_pos);
                    @memcpy(out[write_pos .. write_pos + esc_u.len], esc_u.buf[0..esc_u.len]);
                    write_pos += esc_u.len;
                    read_pos += esc_u.consumed;
                },
                else => return error.InvalidEscape,
            }
        }

        self.pos = scan_pos;
        return out;
    }

    fn parsePlainString(self: *Parser) ![]const u8 {
        const start = self.pos;
        var end_pos = simdFindPlainDelimiter(self.input, self.pos);
        // Fast path: no escapes — return zero-copy / dupe slice.
        if (end_pos >= self.input.len or self.input[end_pos] != '\\') {
            self.pos = end_pos;
            var end = end_pos;
            while (end > start and (self.input[end - 1] == ' ' or self.input[end - 1] == '\t')) {
                end -= 1;
            }
            if (end == start) return "";
            const slice = self.input[start..end];
            return if (self.zero_copy_strings) slice else self.allocator.dupe(u8, slice);
        }

        // Slow path: at least one backslash escape — collect into ArrayList.
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(self.allocator);
        try buf.appendSlice(self.allocator, self.input[start..end_pos]);
        self.pos = end_pos;
        while (self.pos < self.input.len and self.input[self.pos] == '\\') {
            self.pos += 1;
            if (self.pos >= self.input.len) return error.InvalidEscape;
            const esc = self.input[self.pos];
            self.pos += 1;
            switch (esc) {
                'n' => try buf.append(self.allocator, '\n'),
                't' => try buf.append(self.allocator, '\t'),
                'r' => try buf.append(self.allocator, '\r'),
                'b' => try buf.append(self.allocator, 0x08),
                'f' => try buf.append(self.allocator, 0x0c),
                '"', '\\', ',', '(', ')', '[', ']', '{', '}', '@', '<', '>', ':' => try buf.append(self.allocator, esc),
                'u' => {
                    const esc_u = try decodeUnicodeEscape(self.input, self.pos);
                    try buf.appendSlice(self.allocator, esc_u.buf[0..esc_u.len]);
                    self.pos += esc_u.consumed;
                },
                else => return error.InvalidEscape,
            }
            end_pos = simdFindPlainDelimiter(self.input, self.pos);
            try buf.appendSlice(self.allocator, self.input[self.pos..end_pos]);
            self.pos = end_pos;
        }
        // Trim trailing space/tab.
        while (buf.items.len > 0 and (buf.items[buf.items.len - 1] == ' ' or buf.items[buf.items.len - 1] == '\t')) {
            buf.items.len -= 1;
        }
        return buf.toOwnedSlice(self.allocator);
    }

    fn parseArray(self: *Parser, comptime Child: type) ![]Child {
        self.skipWhitespaceAndComments();
        if ((try self.peekByte()) != '[') return error.InvalidFormat;
        self.pos += 1;

        const estimated = self.countArrayItems();
        var result = try std.ArrayList(Child).initCapacity(self.allocator, estimated);
        errdefer {
            for (result.items) |item| freeDecoded(Child, item, self.allocator);
            result.deinit(self.allocator);
        }

        self.skipWhitespaceAndComments();
        if (self.pos < self.input.len and self.input[self.pos] == ']') {
            self.pos += 1;
            return result.toOwnedSlice(self.allocator);
        }

        while (true) {
            self.skipWhitespaceAndComments();
            const item = try self.parseField(Child);
            try result.append(self.allocator, item);
            self.skipWhitespaceAndComments();
            if (self.pos >= self.input.len) return error.Eof;
            if (self.input[self.pos] == ']') {
                self.pos += 1;
                break;
            }
            if (self.input[self.pos] == ',') {
                self.pos += 1;
            }
        }

        return result.toOwnedSlice(self.allocator);
    }

    fn parseJsonValue(self: *Parser) anyerror!std.json.Value {
        self.skipWhitespaceAndComments();
        if (self.pos >= self.input.len) return .null;
        const b = self.input[self.pos];
        return switch (b) {
            '[' => self.parseJsonArray(),
            '"' => .{ .string = try self.parseQuotedString() },
            ',', ']' => .null,
            else => self.parseJsonPlainValue(),
        };
    }

    fn parseJsonArray(self: *Parser) anyerror!std.json.Value {
        if (self.depth >= MAX_DEPTH) return error.MaxDepthExceeded;
        self.depth += 1;
        defer self.depth -= 1;
        if ((try self.peekByte()) != '[') return error.InvalidFormat;
        self.pos += 1;
        var items = std.json.Array.init(self.allocator);
        errdefer items.deinit();

        self.skipWhitespaceAndComments();
        if (self.pos < self.input.len and self.input[self.pos] == ']') {
            self.pos += 1;
            return .{ .array = items };
        }

        while (true) {
            self.skipWhitespaceAndComments();
            if (self.pos < self.input.len and self.input[self.pos] == ']') {
                self.pos += 1;
                break;
            }
            const item = try self.parseJsonValue();
            try items.append(item);
            self.skipWhitespaceAndComments();
            if (self.pos >= self.input.len) return error.Eof;
            if (self.input[self.pos] == ',') {
                self.pos += 1;
                self.skipWhitespaceAndComments();
                if (self.pos < self.input.len and self.input[self.pos] == ']') {
                    if (item != .null) {
                        self.pos += 1;
                        break;
                    }
                }
                continue;
            }
            if (self.input[self.pos] == ']') {
                self.pos += 1;
                break;
            }
            return error.InvalidFormat;
        }
        return .{ .array = items };
    }

    fn parseJsonPlainValue(self: *Parser) anyerror!std.json.Value {
        // If the token contains backslash escapes, defer to parsePlainString
        // (which builds an unescaped owned string). Such a string can never
        // be a valid number/bool/null token, so always return as string.
        const probe = simdFindPlainDelimiter(self.input, self.pos);
        if (probe < self.input.len and self.input[probe] == '\\') {
            const decoded = try self.parsePlainString();
            return .{ .string = decoded };
        }

        const start = self.pos;
        const end_pos = probe;
        self.pos = end_pos;
        var end = end_pos;
        while (end > start and (self.input[end - 1] == ' ' or self.input[end - 1] == '\t')) {
            end -= 1;
        }
        if (end == start) return .null;
        const slice = self.input[start..end];
        if (mem.eql(u8, slice, "true")) return .{ .bool = true };
        if (mem.eql(u8, slice, "false")) return .{ .bool = false };
        if (isStrictIntegerToken(slice)) {
            const parsed = std.fmt.parseInt(i64, slice, 10) catch
                return .{ .string = if (self.zero_copy_strings) slice else try self.allocator.dupe(u8, slice) };
            return .{ .integer = parsed };
        }
        if (isStrictFloatToken(slice) or isStrictExponentFloatToken(slice)) {
            const parsed = std.fmt.parseFloat(f64, slice) catch
                return .{ .string = if (self.zero_copy_strings) slice else try self.allocator.dupe(u8, slice) };
            return .{ .float = parsed };
        }
        return .{ .string = if (self.zero_copy_strings) slice else try self.allocator.dupe(u8, slice) };
    }

    // ========================================================================
    // Schema-aware parsing methods
    // ========================================================================

    fn initStructSafe(comptime T: type, alloc: Allocator) T {
        var result: T = undefined;
        const info = @typeInfo(T).@"struct";
        inline for (info.fields) |f| {
            if (f.default_value_ptr) |ptr| {
                const default_ptr: *const f.type = @ptrCast(@alignCast(ptr));
                @field(result, f.name) = default_ptr.*;
            } else if (comptime @typeInfo(f.type) == .@"struct") {
                @field(result, f.name) = initStructSafe(f.type, alloc);
            } else if (comptime @typeInfo(f.type) == .optional) {
                @field(result, f.name) = null;
            } else if (comptime @typeInfo(f.type) == .bool) {
                @field(result, f.name) = false;
            } else if (comptime @typeInfo(f.type) == .int) {
                @field(result, f.name) = 0;
            } else if (comptime @typeInfo(f.type) == .float) {
                @field(result, f.name) = 0;
            } else if (comptime f.type == []const u8 or f.type == []u8) {
                @field(result, f.name) = "";
            } else if (comptime @typeInfo(f.type) == .pointer and @typeInfo(f.type).pointer.size == .slice) {
                @field(result, f.name) = &[_]@typeInfo(f.type).pointer.child{};
            } else {
                @field(result, f.name) = undefined;
            }
        }
        return result;
    }

    fn parseSchemaIntoFields(self: *Parser, buf: *[MAX_SCHEMA]SchemaField) anyerror!usize {
        if (self.depth >= MAX_DEPTH) return error.MaxDepthExceeded;
        self.depth += 1;
        defer self.depth -= 1;
        if (self.pos >= self.input.len or self.input[self.pos] != '{') return error.ExpectedOpenBrace;
        self.pos += 1;
        var count: usize = 0;

        while (self.pos < self.input.len) {
            self.skipWhitespaceAndComments();
            if (self.pos >= self.input.len) return error.Eof;
            if (self.input[self.pos] == '}') {
                self.pos += 1;
                return count;
            }
            if (count > 0) {
                if (self.pos < self.input.len and self.input[self.pos] == ',') {
                    self.pos += 1;
                    self.skipWhitespaceAndComments();
                }
            }

            // Read field name until @ , or }
            const name_start = self.pos;
            while (self.pos < self.input.len) {
                const c = self.input[self.pos];
                if (c == '@' or c == ',' or c == '}') break;
                self.pos += 1;
            }
            const name = self.input[name_start..self.pos];
            var sub: ?[]SchemaField = null;

            if (self.pos < self.input.len and self.input[self.pos] == '@') {
                self.pos += 1; // skip '@'
                self.skipWhitespaceAndComments();
                try self.validateSchemaAnnotation(&sub);
            }

            buf[count] = .{ .name = name, .sub_fields = sub };
            count += 1;
            if (count >= MAX_SCHEMA) break;
        }
        return error.Eof;
    }

    fn validateSchemaAnnotation(self: *Parser, out_sub: *?[]SchemaField) anyerror!void {
        if (self.pos >= self.input.len) return error.InvalidSchemaType;
        if (self.input[self.pos] == '{') {
            var nested_buf: [MAX_SCHEMA]SchemaField = undefined;
            const nested_count = try self.parseSchemaIntoFields(&nested_buf);
            const nested = try self.scratch.alloc(SchemaField, nested_count);
            @memcpy(nested, nested_buf[0..nested_count]);
            out_sub.* = nested;
            return;
        }
        if (self.input[self.pos] == '[') {
            self.pos += 1;
            self.skipWhitespaceAndComments();
            if (self.pos < self.input.len and self.input[self.pos] == ']') {
                self.pos += 1;
                return;
            }
            if (self.pos < self.input.len and self.input[self.pos] == '{') {
                var nested_buf: [MAX_SCHEMA]SchemaField = undefined;
                const nested_count = try self.parseSchemaIntoFields(&nested_buf);
                const nested = try self.scratch.alloc(SchemaField, nested_count);
                @memcpy(nested, nested_buf[0..nested_count]);
                out_sub.* = nested;
            } else {
                try self.validateSchemaScalarType();
            }
            self.skipWhitespaceAndComments();
            if (self.pos >= self.input.len or self.input[self.pos] != ']') return error.InvalidSchemaType;
            self.pos += 1;
            return;
        }
        try self.validateSchemaScalarType();
    }

    fn validateSchemaScalarType(self: *Parser) anyerror!void {
        const start = self.pos;
        while (self.pos < self.input.len) {
            const c = self.input[self.pos];
            if (c == ',' or c == '}' or c == ']' or c == ' ' or c == '\t' or c == '\n' or c == '\r') break;
            self.pos += 1;
        }
        if (start == self.pos) return error.InvalidSchemaType;
        var token = self.input[start..self.pos];
        if (token.len > 0 and token[token.len - 1] == '?') token = token[0 .. token.len - 1];
        if (std.mem.eql(u8, token, "int") or
            std.mem.eql(u8, token, "str") or
            std.mem.eql(u8, token, "float") or
            std.mem.eql(u8, token, "bool"))
        {
            return;
        }
        return error.InvalidSchemaType;
    }

    fn parseStructWithFieldMap(self: *Parser, comptime T: type, schema: []const SchemaField, field_map: []const i16) !T {
        const info = @typeInfo(T).@"struct";
        self.skipWhitespaceAndComments();
        if ((try self.peekByte()) != '(') return error.ExpectedOpenParen;
        self.pos += 1;

        var result: T = undefined;

        // Initialize all fields with safe defaults
        inline for (info.fields) |field| {
            if (field.default_value_ptr) |ptr| {
                const default_ptr: *const field.type = @ptrCast(@alignCast(ptr));
                @field(result, field.name) = default_ptr.*;
            } else if (comptime @typeInfo(field.type) == .optional) {
                @field(result, field.name) = null;
            } else if (comptime @typeInfo(field.type) == .bool) {
                @field(result, field.name) = false;
            } else if (comptime @typeInfo(field.type) == .int) {
                @field(result, field.name) = 0;
            } else if (comptime @typeInfo(field.type) == .float) {
                @field(result, field.name) = 0;
            } else if (comptime field.type == []const u8 or field.type == []u8) {
                @field(result, field.name) = "";
            } else if (comptime @typeInfo(field.type) == .pointer and @typeInfo(field.type).pointer.size == .slice) {
                @field(result, field.name) = &[_]@typeInfo(field.type).pointer.child{};
            } else if (comptime @typeInfo(field.type) == .@"struct") {
                @field(result, field.name) = initStructSafe(field.type, self.allocator);
            } else {
                @field(result, field.name) = undefined;
            }
        }

        if (schema.len == info.fields.len and isIdentityFieldMap(field_map)) {
            inline for (info.fields, 0..) |field, i| {
                if (i > 0) {
                    self.skipWhitespaceAndComments();
                    if (self.pos < self.input.len and self.input[self.pos] == ',') self.pos += 1;
                }
                self.skipWhitespaceAndComments();
                if (schema[i].sub_fields) |sub_fields| {
                    @field(result, field.name) = try self.parseFieldWithSubSchema(field.type, sub_fields);
                } else {
                    @field(result, field.name) = try self.parseField(field.type);
                }
            }
            try self.skipRemainingTupleValues();
            self.skipWhitespaceAndComments();
            if ((try self.peekByte()) != ')') return error.ExpectedCloseParen;
            self.pos += 1;
            return result;
        }

        // Read values positionally according to schema, match by name
        for (schema, 0..) |sf, si| {
            if (si > 0) {
                self.skipWhitespaceAndComments();
                if (self.pos < self.input.len and self.input[self.pos] == ',')
                    self.pos += 1;
            }
            self.skipWhitespaceAndComments();

            if (field_map[si] < 0) {
                try self.skipValue();
                continue;
            }
            const target_idx: usize = @intCast(field_map[si]);
            inline for (info.fields, 0..) |field, field_idx| {
                if (target_idx == field_idx) {
                    @field(result, field.name) = try self.parseFieldWithSubSchema(field.type, sf.sub_fields);
                }
            }
        }

        try self.skipRemainingTupleValues();
        self.skipWhitespaceAndComments();
        if ((try self.peekByte()) != ')') return error.ExpectedCloseParen;
        self.pos += 1;
        return result;
    }

    fn parseFieldWithSubSchema(self: *Parser, comptime T: type, sub_fields: ?[]SchemaField) !T {
        const info = @typeInfo(T);
        switch (info) {
            .@"struct" => {
                if (sub_fields) |fields| {
                    var map_buf: [MAX_SCHEMA]i16 = undefined;
                    const field_map = buildFieldMap(T, fields, &map_buf);
                    return self.parseStructWithFieldMap(T, fields, field_map);
                }
                return self.parseStruct(T);
            },
            .pointer => |ptr| {
                if (ptr.size == .slice and ptr.child == u8) {
                    return self.parseString();
                } else if (ptr.size == .slice and @typeInfo(ptr.child) == .@"struct") {
                    return self.parseArrayOfStructWithSubSchema(ptr.child, sub_fields);
                } else if (ptr.size == .slice) {
                    return self.parseArray(ptr.child);
                }
                return error.UnsupportedType;
            },
            .optional => |opt| {
                self.skipWhitespaceAndComments();
                const b = try self.peekByte();
                if (b == ',' or b == ')') return null;
                return try self.parseFieldWithSubSchema(opt.child, sub_fields);
            },
            else => return self.parseField(T),
        }
    }

    fn parseArrayOfStructWithSubSchema(self: *Parser, comptime E: type, sub_fields: ?[]SchemaField) ![]E {
        self.skipWhitespaceAndComments();
        if ((try self.peekByte()) != '[') return error.InvalidFormat;
        self.pos += 1;

        const estimated = self.countArrayItems();
        var result = try std.ArrayList(E).initCapacity(self.allocator, estimated);
        errdefer {
            for (result.items) |item| freeDecoded(E, item, self.allocator);
            result.deinit(self.allocator);
        }

        self.skipWhitespaceAndComments();
        if (self.pos < self.input.len and self.input[self.pos] == ']') {
            self.pos += 1;
            return result.toOwnedSlice(self.allocator);
        }

        // Check for inline schema [{schema}]:
        var schema_buf: [MAX_SCHEMA]SchemaField = undefined;
        var schema_count: usize = 0;
        var has_inline_schema = false;

        if (self.pos < self.input.len and self.input[self.pos] == '{') {
            schema_count = try self.parseSchemaIntoFields(&schema_buf);
            has_inline_schema = true;
            self.skipWhitespaceAndComments();
            if (self.pos < self.input.len and self.input[self.pos] == ']') {
                self.pos += 1;
                self.skipWhitespaceAndComments();
            }
            if (self.pos < self.input.len and self.input[self.pos] == ':') {
                self.pos += 1;
                self.skipWhitespaceAndComments();
            }
        }

        // Determine effective schema
        var effective_fields: []const SchemaField = &.{};
        var has_effective = false;
        var field_map_buf: [MAX_SCHEMA]i16 = undefined;
        var field_map: []const i16 = &.{};

        if (has_inline_schema) {
            has_effective = true;
            effective_fields = schema_buf[0..schema_count];
        } else if (sub_fields) |fields| {
            has_effective = true;
            effective_fields = fields;
        }
        if (has_effective) {
            field_map = buildFieldMap(E, effective_fields, &field_map_buf);
        }

        while (self.pos < self.input.len) {
            self.skipWhitespaceAndComments();
            if (self.pos >= self.input.len) break;
            if (self.input[self.pos] == ']') {
                self.pos += 1;
                break;
            }
            if (self.input[self.pos] != '(') break;

            const val = if (has_effective)
                try self.parseStructWithFieldMap(E, effective_fields, field_map)
            else
                try self.parseStruct(E);

            try result.append(self.allocator, val);

            self.skipWhitespaceAndComments();
            if (self.pos < self.input.len and self.input[self.pos] == ',') {
                self.pos += 1;
            }
        }

        return result.toOwnedSlice(self.allocator);
    }
};

// ============================================================================
// Binary Serializer (encodeBinary)
// ============================================================================

pub fn encodeBinary(comptime T: type, value: T, allocator: Allocator) ![]u8 {
    comptime assertNoLegacyMap(T);
    var w = Writer.init(allocator);
    errdefer w.deinit();
    if (comptime isStructSlice(T)) {
        const E = @typeInfo(T).pointer.child;
        try binWriteUvarint(&w, @intCast(value.len));
        for (value) |v| {
            try binSerialize(E, v, &w);
        }
    } else {
        try binSerialize(T, value, &w);
    }
    return w.toOwnedSlice();
}

fn binSerialize(comptime T: type, value: T, w: *Writer) !void {
    const info = @typeInfo(T);
    switch (info) {
        .bool => try w.append(@intFromBool(value)),
        .int => |i_info| {
            switch (i_info.bits) {
                8 => try w.append(@bitCast(value)),
                16, 32, 64 => {
                    if (i_info.signedness == .signed) {
                        const v: i64 = @intCast(value);
                        try binWriteIvarint(w, v);
                    } else {
                        const v: u64 = @intCast(value);
                        try binWriteUvarint(w, v);
                    }
                },
                else => return error.UnsupportedType,
            }
        },
        .float => |f_info| {
            switch (f_info.bits) {
                32 => {
                    const bits: u32 = @bitCast(@as(f32, @floatCast(value)));
                    try w.appendSlice(&mem.toBytes(mem.nativeToLittle(u32, bits)));
                },
                64 => {
                    const bits: u64 = @bitCast(@as(f64, value));
                    try w.appendSlice(&mem.toBytes(mem.nativeToLittle(u64, bits)));
                },
                else => return error.UnsupportedType,
            }
        },
        .pointer => |ptr| {
            if (ptr.size == .slice and ptr.child == u8) {
                try binWriteUvarint(w, @intCast(value.len));
                try simdBulkExtend(w, value);
            } else if (ptr.size == .slice) {
                try binWriteUvarint(w, @intCast(value.len));
                if (comptime isBulkCopyType(ptr.child)) {
                    // i8/u8/f32/f64 keep their fixed width → contiguous memcpy.
                    const byte_len = value.len * @sizeOf(ptr.child);
                    const bytes: [*]const u8 = @ptrCast(value.ptr);
                    try simdBulkExtend(w, bytes[0..byte_len]);
                } else {
                    for (value) |item| {
                        try binSerialize(ptr.child, item, w);
                    }
                }
            } else {
                return error.UnsupportedType;
            }
        },
        .optional => |opt| {
            if (value) |v| {
                try w.append(1);
                try binSerialize(opt.child, v, w);
            } else {
                try w.append(0);
            }
        },
        .@"struct" => |s| {
            inline for (s.fields) |field| {
                try binSerialize(field.type, @field(value, field.name), w);
            }
        },
        else => return error.UnsupportedType,
    }
}

fn isNumericType(comptime T: type) bool {
    const info = @typeInfo(T);
    return info == .int or info == .float;
}

/// Types that keep a fixed byte width in the varint wire format, so slices of
/// them can be bulk-memcpy'd: i8/u8 (1 byte) and floats (4/8 bytes LE).
fn isBulkCopyType(comptime T: type) bool {
    const info = @typeInfo(T);
    return info == .float or (info == .int and info.int.bits == 8);
}

/// LEB128 unsigned varint.
fn binWriteUvarint(w: *Writer, value: u64) !void {
    var v = value;
    while (v >= 0x80) {
        try w.append(@as(u8, @truncate(v)) | 0x80);
        v >>= 7;
    }
    try w.append(@truncate(v));
}

/// zigzag + LEB128 signed varint.
fn binWriteIvarint(w: *Writer, value: i64) !void {
    const zz: u64 = @bitCast((value << 1) ^ (value >> 63));
    try binWriteUvarint(w, zz);
}

// ============================================================================
// Binary Deserializer (decodeBinary) — zero-copy
// ============================================================================

pub fn decodeBinary(comptime T: type, data: []const u8, allocator: Allocator) !T {
    comptime assertNoLegacyMap(T);
    var reader = BinReader{ .data = data, .pos = 0, .allocator = allocator };
    if (comptime isStructSlice(T)) {
        const E = @typeInfo(T).pointer.child;
        const count: usize = @intCast(try reader.readUvarint());
        var result = try std.ArrayList(E).initCapacity(allocator, count);
        errdefer {
            for (result.items) |item| freeBinaryDecoded(E, item, allocator);
            result.deinit(allocator);
        }
        for (0..count) |_| {
            try result.append(allocator, try reader.readValue(E));
        }
        return result.toOwnedSlice(allocator);
    } else {
        return reader.readValue(T);
    }
}

pub fn freeBinaryDecoded(comptime T: type, val: T, allocator: Allocator) void {
    const info = @typeInfo(T);
    switch (info) {
        .@"struct" => |s| {
            inline for (s.fields) |f| {
                freeBinaryDecoded(f.type, @field(val, f.name), allocator);
            }
        },
        .pointer => |ptr| {
            if (ptr.size == .slice) {
                if (ptr.child == u8) {
                    // String slices are zero-copy in binary decode, do not free
                } else {
                    for (val) |v| {
                        freeBinaryDecoded(ptr.child, v, allocator);
                    }
                    if (val.len > 0) allocator.free(val);
                }
            }
        },
        .optional => |opt| {
            if (val) |v| {
                freeBinaryDecoded(opt.child, v, allocator);
            }
        },
        else => {},
    }
}

const BinReader = struct {
    data: []const u8,
    pos: usize,
    allocator: Allocator,

    inline fn ensure(self: *BinReader, n: usize) !void {
        if (self.pos + n > self.data.len) return error.Eof;
    }

    inline fn readU8(self: *BinReader) !u8 {
        try self.ensure(1);
        const v = self.data[self.pos];
        self.pos += 1;
        return v;
    }

    inline fn readU16(self: *BinReader) !u16 {
        try self.ensure(2);
        const v = mem.readInt(u16, self.data[self.pos..][0..2], .little);
        self.pos += 2;
        return v;
    }

    inline fn readU32(self: *BinReader) !u32 {
        try self.ensure(4);
        const v = mem.readInt(u32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }

    inline fn readU64(self: *BinReader) !u64 {
        try self.ensure(8);
        const v = mem.readInt(u64, self.data[self.pos..][0..8], .little);
        self.pos += 8;
        return v;
    }

    inline fn readI8(self: *BinReader) !i8 {
        return @bitCast(try self.readU8());
    }

    inline fn readI16(self: *BinReader) !i16 {
        try self.ensure(2);
        const v = mem.readInt(i16, self.data[self.pos..][0..2], .little);
        self.pos += 2;
        return v;
    }

    inline fn readI32(self: *BinReader) !i32 {
        try self.ensure(4);
        const v = mem.readInt(i32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }

    inline fn readI64(self: *BinReader) !i64 {
        try self.ensure(8);
        const v = mem.readInt(i64, self.data[self.pos..][0..8], .little);
        self.pos += 8;
        return v;
    }

    inline fn readF32(self: *BinReader) !f32 {
        const bits = try self.readU32();
        return @bitCast(bits);
    }

    inline fn readF64(self: *BinReader) !f64 {
        const bits = try self.readU64();
        return @bitCast(bits);
    }

    /// LEB128 unsigned varint.
    fn readUvarint(self: *BinReader) !u64 {
        var result: u64 = 0;
        var shift: u6 = 0;
        while (true) {
            if (self.pos >= self.data.len) return error.Eof;
            const b = self.data[self.pos];
            self.pos += 1;
            result |= @as(u64, b & 0x7F) << shift;
            if (b & 0x80 == 0) return result;
            if (shift >= 63) return error.Overflow;
            shift += 7;
        }
    }

    /// zigzag + LEB128 signed varint.
    fn readIvarint(self: *BinReader) !i64 {
        const v = try self.readUvarint();
        return @bitCast((v >> 1) ^ (~(v & 1) +% 1));
    }

    /// Zero-copy string read: returns slice into input data
    inline fn readStrZerocopy(self: *BinReader) ![]const u8 {
        const len = try self.readUvarint();
        try self.ensure(len);
        const slice = self.data[self.pos .. self.pos + len];
        self.pos += len;
        return slice;
    }

    fn readValue(self: *BinReader, comptime T: type) !T {
        const info = @typeInfo(T);
        switch (info) {
            .bool => return (try self.readU8()) != 0,
            .int => |i_info| {
                switch (i_info.bits) {
                    8 => {
                        if (i_info.signedness == .signed) return try self.readI8();
                        return try self.readU8();
                    },
                    16, 32, 64 => {
                        // Narrowing i64/u64 → the target width must fail on
                        // out-of-range rather than panic on @intCast (P1-5).
                        if (i_info.signedness == .signed)
                            return std.math.cast(T, try self.readIvarint()) orelse error.Overflow;
                        return std.math.cast(T, try self.readUvarint()) orelse error.Overflow;
                    },
                    else => return error.UnsupportedType,
                }
            },
            .float => |f_info| {
                switch (f_info.bits) {
                    32 => return try self.readF32(),
                    64 => return try self.readF64(),
                    else => return error.UnsupportedType,
                }
            },
            .pointer => |ptr| {
                if (ptr.size == .slice and ptr.child == u8) {
                    return try self.readStrZerocopy();
                } else if (ptr.size == .slice) {
                    const count: usize = @intCast(try self.readUvarint());
                    if (comptime isBulkCopyType(ptr.child)) {
                        const byte_len = count * @sizeOf(ptr.child);
                        try self.ensure(byte_len);
                        const res = try self.allocator.alloc(ptr.child, count);
                        const dst_bytes: [*]u8 = @ptrCast(res.ptr);
                        @memcpy(dst_bytes[0..byte_len], self.data[self.pos .. self.pos + byte_len]);
                        self.pos += byte_len;
                        return res;
                    }
                    const res = try self.allocator.alloc(ptr.child, count);
                    errdefer self.allocator.free(res);
                    var init_count: usize = 0;
                    errdefer {
                        for (0..init_count) |i| freeBinaryDecoded(ptr.child, res[i], self.allocator);
                    }
                    while (init_count < count) : (init_count += 1) {
                        res[init_count] = try self.readValue(ptr.child);
                    }
                    return res;
                } else {
                    return error.UnsupportedType;
                }
            },
            .optional => |opt| {
                const tag = try self.readU8();
                if (tag == 0) return null;
                return try self.readValue(opt.child);
            },
            .@"struct" => |s| {
                var result: T = undefined;
                inline for (s.fields) |field| {
                    @field(result, field.name) = try self.readValue(field.type);
                }
                return result;
            },
            else => return error.UnsupportedType,
        }
    }
};

// ============================================================================
// JSON helpers (minimal encode/decode for benchmarking)
// ============================================================================

pub fn jsonEncode(comptime T: type, value: T, allocator: Allocator) ![]const u8 {
    comptime assertNoLegacyMap(T);
    var w = Writer.init(allocator);
    errdefer w.deinit();
    if (comptime isStructSlice(T)) {
        const E = @typeInfo(T).pointer.child;
        try w.append('[');
        for (value, 0..) |v, i| {
            if (i > 0) try w.append(',');
            try jsonSerialize(E, v, &w);
        }
        try w.append(']');
    } else {
        try jsonSerialize(T, value, &w);
    }
    return w.toOwnedSlice();
}

fn jsonSerialize(comptime T: type, value: T, w: *Writer) !void {
    const info = @typeInfo(T);
    switch (info) {
        .bool => {
            if (value) {
                try w.appendSlice("true");
            } else {
                try w.appendSlice("false");
            }
        },
        .int => |i_info| {
            if (i_info.signedness == .signed) {
                try writeI64(w, @as(i64, @intCast(value)));
            } else {
                try writeU64(w, @as(u64, @intCast(value)));
            }
        },
        .float => {
            try writeF64(w, @as(f64, @floatCast(value)));
        },
        .pointer => |ptr| {
            if (ptr.size == .slice and ptr.child == u8) {
                try jsonWriteString(w, value);
            } else if (ptr.size == .slice) {
                try w.append('[');
                for (value, 0..) |item, i| {
                    if (i > 0) try w.append(',');
                    try jsonSerialize(ptr.child, item, w);
                }
                try w.append(']');
            } else {
                return error.UnsupportedType;
            }
        },
        .optional => |opt| {
            if (value) |v| {
                try jsonSerialize(opt.child, v, w);
            } else {
                try w.appendSlice("null");
            }
        },
        .@"struct" => |s| {
            try w.append('{');
            inline for (s.fields, 0..) |field, i| {
                if (i > 0) try w.append(',');
                try w.append('"');
                try w.appendSlice(field.name);
                try w.appendSlice("\":");
                try jsonSerialize(field.type, @field(value, field.name), w);
            }
            try w.append('}');
        },
        else => return error.UnsupportedType,
    }
}

fn jsonWriteString(w: *Writer, s: []const u8) !void {
    try w.append('"');
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        switch (s[i]) {
            '"' => try w.appendSlice("\\\""),
            '\\' => try w.appendSlice("\\\\"),
            '\n' => try w.appendSlice("\\n"),
            '\t' => try w.appendSlice("\\t"),
            '\r' => try w.appendSlice("\\r"),
            else => |c| {
                if (c < 0x20) {
                    try w.appendSlice("\\u00");
                    const HEX = "0123456789abcdef";
                    try w.append(HEX[c >> 4]);
                    try w.append(HEX[c & 0xf]);
                } else {
                    try w.append(c);
                }
            },
        }
    }
    try w.append('"');
}

/// Minimal JSON decoder
pub fn jsonDecode(comptime T: type, input: []const u8, allocator: Allocator) !T {
    comptime assertNoLegacyMap(T);
    var p = JsonParser{ .input = input, .pos = 0, .allocator = allocator };
    if (comptime isStructSlice(T)) {
        const E = @typeInfo(T).pointer.child;
        return p.parseJsonArray(E);
    } else {
        return p.parseValue(T);
    }
}

const JsonParser = struct {
    input: []const u8,
    pos: usize,
    allocator: Allocator,

    fn skipWs(self: *JsonParser) void {
        while (self.pos < self.input.len and (self.input[self.pos] == ' ' or self.input[self.pos] == '\t' or self.input[self.pos] == '\n' or self.input[self.pos] == '\r')) {
            self.pos += 1;
        }
    }

    fn parseValue(self: *JsonParser, comptime T: type) !T {
        const info = @typeInfo(T);
        self.skipWs();
        switch (info) {
            .bool => {
                if (self.pos + 4 <= self.input.len and mem.eql(u8, self.input[self.pos .. self.pos + 4], "true")) {
                    self.pos += 4;
                    return true;
                }
                if (self.pos + 5 <= self.input.len and mem.eql(u8, self.input[self.pos .. self.pos + 5], "false")) {
                    self.pos += 5;
                    return false;
                }
                return error.InvalidBool;
            },
            .int => return self.parseJsonInt(T),
            .float => return self.parseJsonFloat(T),
            .pointer => |ptr| {
                if (ptr.size == .slice and ptr.child == u8) {
                    return self.parseJsonString();
                } else if (ptr.size == .slice) {
                    return self.parseJsonArray(ptr.child);
                } else {
                    return error.UnsupportedType;
                }
            },
            .optional => |opt| {
                if (self.pos + 4 <= self.input.len and mem.eql(u8, self.input[self.pos .. self.pos + 4], "null")) {
                    self.pos += 4;
                    return null;
                }
                return try self.parseValue(opt.child);
            },
            .@"struct" => return self.parseJsonObject(T),
            else => return error.UnsupportedType,
        }
    }

    fn parseJsonInt(self: *JsonParser, comptime T: type) !T {
        self.skipWs();
        var negative = false;
        if (self.pos < self.input.len and self.input[self.pos] == '-') {
            negative = true;
            self.pos += 1;
        }
        // Bounded magnitude accumulation with overflow check (P1-5).
        const lim: u64 = if (negative) @as(u64, std.math.maxInt(i64)) + 1 else std.math.maxInt(i64);
        var mag: u64 = 0;
        while (self.pos < self.input.len and std.ascii.isDigit(self.input[self.pos])) {
            const dg: u64 = self.input[self.pos] - '0';
            if (mag > (lim - dg) / 10) return error.Overflow;
            mag = mag * 10 + dg;
            self.pos += 1;
        }
        if (self.pos < self.input.len and self.input[self.pos] == '.') {
            self.pos += 1;
            while (self.pos < self.input.len and std.ascii.isDigit(self.input[self.pos])) {
                self.pos += 1;
            }
        }
        const val: i64 = if (negative)
            (if (mag == 0) 0 else -@as(i64, @intCast(mag - 1)) - 1)
        else
            @intCast(mag);
        return std.math.cast(T, val) orelse error.Overflow;
    }

    fn parseJsonFloat(self: *JsonParser, comptime T: type) !T {
        self.skipWs();
        const start = self.pos;
        if (self.pos < self.input.len and (self.input[self.pos] == '-' or self.input[self.pos] == '+')) {
            self.pos += 1;
        }
        while (self.pos < self.input.len and std.ascii.isDigit(self.input[self.pos])) {
            self.pos += 1;
        }
        if (self.pos < self.input.len and self.input[self.pos] == '.') {
            self.pos += 1;
            while (self.pos < self.input.len and std.ascii.isDigit(self.input[self.pos])) {
                self.pos += 1;
            }
        }
        if (self.pos < self.input.len and (self.input[self.pos] == 'e' or self.input[self.pos] == 'E')) {
            self.pos += 1;
            if (self.pos < self.input.len and (self.input[self.pos] == '-' or self.input[self.pos] == '+')) {
                self.pos += 1;
            }
            while (self.pos < self.input.len and std.ascii.isDigit(self.input[self.pos])) {
                self.pos += 1;
            }
        }
        return std.fmt.parseFloat(T, self.input[start..self.pos]) catch return error.InvalidNumber;
    }

    fn parseJsonString(self: *JsonParser) ![]const u8 {
        self.skipWs();
        if (self.pos >= self.input.len or self.input[self.pos] != '"') return error.InvalidFormat;
        self.pos += 1;
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(self.allocator);
        while (self.pos < self.input.len) {
            const b = self.input[self.pos];
            if (b == '"') {
                self.pos += 1;
                return result.toOwnedSlice(self.allocator);
            }
            if (b == '\\') {
                self.pos += 1;
                if (self.pos >= self.input.len) return error.InvalidEscape;
                const esc = self.input[self.pos];
                self.pos += 1;
                switch (esc) {
                    '"' => try result.append(self.allocator, '"'),
                    '\\' => try result.append(self.allocator, '\\'),
                    'n' => try result.append(self.allocator, '\n'),
                    't' => try result.append(self.allocator, '\t'),
                    'r' => try result.append(self.allocator, '\r'),
                    'u' => {
                        const esc_u = try decodeUnicodeEscape(self.input, self.pos);
                        try result.appendSlice(self.allocator, esc_u.buf[0..esc_u.len]);
                        self.pos += esc_u.consumed;
                    },
                    else => try result.append(self.allocator, esc),
                }
            } else {
                try result.append(self.allocator, b);
                self.pos += 1;
            }
        }
        return error.UnclosedString;
    }

    fn parseJsonArray(self: *JsonParser, comptime Child: type) ![]Child {
        self.skipWs();
        if (self.pos >= self.input.len or self.input[self.pos] != '[') return error.InvalidFormat;
        self.pos += 1;
        var result: std.ArrayList(Child) = .empty;
        errdefer result.deinit(self.allocator);
        self.skipWs();
        if (self.pos < self.input.len and self.input[self.pos] == ']') {
            self.pos += 1;
            return result.toOwnedSlice(self.allocator);
        }
        while (true) {
            self.skipWs();
            const item = try self.parseValue(Child);
            try result.append(self.allocator, item);
            self.skipWs();
            if (self.pos >= self.input.len) return error.Eof;
            if (self.input[self.pos] == ']') {
                self.pos += 1;
                break;
            }
            if (self.input[self.pos] == ',') {
                self.pos += 1;
            }
        }
        return result.toOwnedSlice(self.allocator);
    }

    fn parseJsonObject(self: *JsonParser, comptime T: type) !T {
        self.skipWs();
        if (self.pos >= self.input.len or self.input[self.pos] != '{') return error.InvalidFormat;
        self.pos += 1;
        var result: T = undefined;
        const s = @typeInfo(T).@"struct";
        inline for (s.fields) |f| {
            if (@typeInfo(f.type) == .optional) @field(result, f.name) = null;
        }

        self.skipWs();
        if (self.pos < self.input.len and self.input[self.pos] == '}') {
            self.pos += 1;
            return result;
        }
        while (true) {
            self.skipWs();
            const key = try self.parseJsonString();
            self.skipWs();
            if (self.pos < self.input.len and self.input[self.pos] == ':') {
                self.pos += 1;
            }
            self.skipWs();
            var matched = false;
            inline for (s.fields) |field| {
                if (mem.eql(u8, key, field.name)) {
                    @field(result, field.name) = try self.parseValue(field.type);
                    matched = true;
                }
            }
            self.allocator.free(key);
            if (!matched) {
                try self.skipJsonValue();
            }
            self.skipWs();
            if (self.pos >= self.input.len) break;
            if (self.input[self.pos] == '}') {
                self.pos += 1;
                break;
            }
            if (self.input[self.pos] == ',') {
                self.pos += 1;
            }
        }
        return result;
    }

    fn skipJsonValue(self: *JsonParser) !void {
        self.skipWs();
        if (self.pos >= self.input.len) return;
        const b = self.input[self.pos];
        if (b == '"') {
            const s = try self.parseJsonString();
            self.allocator.free(s);
            return;
        }
        if (b == '{') {
            self.pos += 1;
            var depth: usize = 1;
            while (self.pos < self.input.len and depth > 0) {
                if (self.input[self.pos] == '{') depth += 1;
                if (self.input[self.pos] == '}') depth -= 1;
                if (self.input[self.pos] == '"') {
                    const s = try self.parseJsonString();
                    self.allocator.free(s);
                    continue;
                }
                self.pos += 1;
            }
            return;
        }
        if (b == '[') {
            self.pos += 1;
            var depth: usize = 1;
            while (self.pos < self.input.len and depth > 0) {
                if (self.input[self.pos] == '[') depth += 1;
                if (self.input[self.pos] == ']') depth -= 1;
                if (self.input[self.pos] == '"') {
                    const s = try self.parseJsonString();
                    self.allocator.free(s);
                    continue;
                }
                self.pos += 1;
            }
            return;
        }
        while (self.pos < self.input.len and self.input[self.pos] != ',' and self.input[self.pos] != '}' and self.input[self.pos] != ']') {
            self.pos += 1;
        }
    }
};

// ============================================================================
// Tests
// ============================================================================

test "encode and decode basic struct" {
    const allocator = std.testing.allocator;
    const User = struct {
        id: i64,
        name: []const u8,
        active: bool,
    };
    const user = User{ .id = 1, .name = "Alice", .active = true };
    const encoded = try encode(User, user, allocator);
    defer allocator.free(encoded);
    const decoded = try decode(User, encoded, allocator);
    defer allocator.free(decoded.name);
    try std.testing.expectEqual(@as(i64, 1), decoded.id);
    try std.testing.expectEqualStrings("Alice", decoded.name);
    try std.testing.expect(decoded.active);
}

test "binary roundtrip" {
    const allocator = std.testing.allocator;
    const User = struct {
        id: i64,
        name: []const u8,
        score: f64,
        active: bool,
    };
    const user = User{ .id = 42, .name = "Alice", .score = 9.5, .active = true };
    const bin = try encodeBinary(User, user, allocator);
    defer allocator.free(bin);
    const decoded = try decodeBinary(User, bin, allocator);
    try std.testing.expectEqual(@as(i64, 42), decoded.id);
    try std.testing.expectEqualStrings("Alice", decoded.name);
    try std.testing.expectEqual(@as(f64, 9.5), decoded.score);
    try std.testing.expect(decoded.active);
}

test "binary vec roundtrip" {
    const allocator = std.testing.allocator;
    const User = struct {
        id: i64,
        name: []const u8,
        active: bool,
    };
    const users = [_]User{
        .{ .id = 1, .name = "Alice", .active = true },
        .{ .id = 2, .name = "Bob", .active = false },
    };
    const bin = try encodeBinary([]const User, &users, allocator);
    defer allocator.free(bin);
    const decoded = try decodeBinary([]User, bin, allocator);
    defer allocator.free(decoded);
    try std.testing.expectEqual(@as(usize, 2), decoded.len);
    try std.testing.expectEqualStrings("Alice", decoded[0].name);
    try std.testing.expectEqualStrings("Bob", decoded[1].name);
}

test "binary entry-list roundtrip" {
    const allocator = std.testing.allocator;
    const AttrEntry = struct {
        key: []const u8,
        value: i64,
    };
    const User = struct {
        id: i64,
        name: []const u8,
        attrs: []const AttrEntry,
    };

    const attrs = [_]AttrEntry{
        .{ .key = "age", .value = 30 },
        .{ .key = "score", .value = 95 },
    };

    const user = User{ .id = 7, .name = "Alice", .attrs = &attrs };
    const bin = try encodeBinary(User, user, allocator);
    defer allocator.free(bin);
    const decoded = try decodeBinary(User, bin, allocator);
    defer freeBinaryDecoded(User, decoded, allocator);

    try std.testing.expectEqual(@as(i64, 7), decoded.id);
    try std.testing.expectEqualStrings("Alice", decoded.name);
    try std.testing.expectEqual(@as(usize, 2), decoded.attrs.len);
    try std.testing.expectEqualStrings("age", decoded.attrs[0].key);
    try std.testing.expectEqual(@as(i64, 95), decoded.attrs[1].value);
}

test "complex entry-list typed roundtrip" {
    const allocator = std.testing.allocator;
    const Person = struct { name: []const u8, age: i64 };
    const GroupEntry = struct {
        key: []const u8,
        value: []const Person,
    };
    const TeamBook = struct { groups: []const GroupEntry };

    const team_a = [_]Person{
        .{ .name = "Alice", .age = 30 },
        .{ .name = "Bob", .age = 28 },
    };
    const team_b = [_]Person{
        .{ .name = "Carol", .age = 41 },
    };
    const groups = [_]GroupEntry{
        .{ .key = "teamA", .value = &team_a },
        .{ .key = "teamB", .value = &team_b },
    };

    const book = TeamBook{ .groups = &groups };
    const typed = try encodeTyped(TeamBook, book, allocator);
    defer allocator.free(typed);
    try std.testing.expect(std.mem.indexOf(u8, typed, "{groups@[{key@str,value@[{name@str,age@int}]}]}") != null);

    const decoded = try decode(TeamBook, typed, allocator);
    defer freeDecoded(TeamBook, decoded, allocator);
    try std.testing.expectEqual(@as(usize, 2), decoded.groups.len);
    try std.testing.expectEqualStrings("teamA", decoded.groups[0].key);
    try std.testing.expectEqual(@as(usize, 2), decoded.groups[0].value.len);
    try std.testing.expectEqualStrings("Alice", decoded.groups[0].value[0].name);
    try std.testing.expectEqual(@as(i64, 41), decoded.groups[1].value[0].age);
}

test "binary complex entry-list roundtrip" {
    const allocator = std.testing.allocator;
    const Person = struct { name: []const u8, age: i64 };
    const GroupEntry = struct {
        key: []const u8,
        value: []const Person,
    };
    const TeamBook = struct { groups: []const GroupEntry };

    const team_a = [_]Person{
        .{ .name = "Alice", .age = 30 },
        .{ .name = "Bob", .age = 28 },
    };
    const team_b = [_]Person{
        .{ .name = "Carol", .age = 41 },
    };
    const groups = [_]GroupEntry{
        .{ .key = "teamA", .value = &team_a },
        .{ .key = "teamB", .value = &team_b },
    };

    const book = TeamBook{ .groups = &groups };
    const bin = try encodeBinary(TeamBook, book, allocator);
    defer allocator.free(bin);
    const decoded = try decodeBinary(TeamBook, bin, allocator);
    defer freeBinaryDecoded(TeamBook, decoded, allocator);

    try std.testing.expectEqual(@as(usize, 2), decoded.groups.len);
    try std.testing.expectEqualStrings("teamA", decoded.groups[0].key);
    try std.testing.expectEqual(@as(usize, 2), decoded.groups[0].value.len);
    try std.testing.expectEqualStrings("Bob", decoded.groups[0].value[1].name);
    try std.testing.expectEqual(@as(i64, 41), decoded.groups[1].value[0].age);
}

test "SIMD has special chars" {
    try std.testing.expect(!simdHasSpecialChars("hello world"));
    try std.testing.expect(simdHasSpecialChars("hello,world"));
    try std.testing.expect(simdHasSpecialChars("hello@world"));
    try std.testing.expect(simdHasSpecialChars("hello(world"));
    try std.testing.expect(simdHasSpecialChars("hello\"world"));
    try std.testing.expect(!simdHasSpecialChars("abcdefghijklmnop"));
    try std.testing.expect(simdHasSpecialChars("abcdefghijklmnop,"));
}

test "SIMD skip whitespace" {
    try std.testing.expectEqual(@as(usize, 3), simdSkipWhitespace("   hello", 0));
    try std.testing.expectEqual(@as(usize, 0), simdSkipWhitespace("hello", 0));
    try std.testing.expectEqual(@as(usize, 18), simdSkipWhitespace("                  hello", 0));
}

test "pretty format simple" {
    const allocator = std.testing.allocator;
    const result = try prettyFormat("{id,name,active}:(1,Alice,true)", allocator);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("{id, name, active}:(1, Alice, true)", result);
}

test "pretty format array" {
    const allocator = std.testing.allocator;
    const result = try prettyFormat("[{id,name}]:(1,Alice),(2,Bob)", allocator);
    defer allocator.free(result);
    // Should contain the schema and both tuples
    try std.testing.expect(std.mem.indexOf(u8, result, "[{id, name}]:") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "(1, Alice)") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "(2, Bob)") != null);
}

test "pretty encode roundtrip" {
    const allocator = std.testing.allocator;
    const T = struct { id: i64, name: []const u8, active: bool };
    const val = T{ .id = 42, .name = "Test", .active = true };
    const pretty = try encodePretty(T, val, allocator);
    defer allocator.free(pretty);
    const decoded = try decode(T, pretty, allocator);
    defer allocator.free(decoded.name);
    try std.testing.expectEqual(@as(i64, 42), decoded.id);
    try std.testing.expectEqualStrings("Test", decoded.name);
    try std.testing.expect(decoded.active);
}

test "pretty encode typed" {
    const allocator = std.testing.allocator;
    const T = struct { id: i64, name: []const u8 };
    const val = T{ .id = 1, .name = "Alice" };
    const pretty = try encodePrettyTyped(T, val, allocator);
    defer allocator.free(pretty);
    // Should contain type annotations
    try std.testing.expect(std.mem.indexOf(u8, pretty, "int") != null or std.mem.indexOf(u8, pretty, "str") != null);
}

// ============================================================================
// Format validation: {schema}: must be rejected for slices; [{schema}]: required
// ============================================================================

test "bad format: {schema}: rejected for slice" {
    const allocator = std.testing.allocator;
    const Row = struct { id: i64, name: []const u8 };
    const bad = "{id@int,name@str}:\n  (1,Alice),\n  (2,Bob),\n  (3,Carol)";
    const result = decode([]Row, bad, allocator);
    try std.testing.expectError(error.InvalidFormat, result);
}

test "bad format: trailing rows rejected for single struct" {
    const allocator = std.testing.allocator;
    const Row = struct { id: i64, name: []const u8 };
    const bad = "{id@int,name@str}:\n  (1,Alice),\n  (2,Bob),\n  (3,Carol)";
    const result = decode(Row, bad, allocator);
    try std.testing.expectError(error.TrailingCharacters, result);
}

test "good format: [{schema}]: accepted for slice" {
    const allocator = std.testing.allocator;
    const Row = struct { id: i64, name: []const u8 };
    const good = "[{id@int,name@str}]:\n  (1,Alice),\n  (2,Bob),\n  (3,Carol)";
    const rows = try decode([]Row, good, allocator);
    defer {
        for (rows) |r| allocator.free(r.name);
        allocator.free(rows);
    }
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqual(@as(i64, 1), rows[0].id);
    try std.testing.expectEqualStrings("Alice", rows[0].name);
    try std.testing.expectEqualStrings("Carol", rows[2].name);
}

test "bad format: extra tuple after single struct rejected" {
    const allocator = std.testing.allocator;
    const Row = struct { id: i64, name: []const u8 };
    const bad = "{id@int,name@str}:(10,Dave),(11,Eve)";
    const result = decode(Row, bad, allocator);
    try std.testing.expectError(error.TrailingCharacters, result);
}

test "bad format: many rows no [] wrapper rejected for slice" {
    const allocator = std.testing.allocator;
    const Row = struct { id: i64, name: []const u8 };
    const bad = "{id,name}:(1,A),(2,B),(3,C),(4,D),(5,E)";
    const result = decode([]Row, bad, allocator);
    try std.testing.expectError(error.InvalidFormat, result);
}

// ============================================================================
// encodePretty -> decode roundtrip tests (complex cases)
// ============================================================================

test "pretty simple roundtrip" {
    const allocator = std.testing.allocator;
    const T = struct { id: i64, name: []const u8, active: bool };
    const val = T{ .id = 42, .name = "Alice", .active = true };
    const pretty = try encodePretty(T, val, allocator);
    defer allocator.free(pretty);
    const decoded = try decode(T, pretty, allocator);
    defer allocator.free(decoded.name);
    try std.testing.expectEqual(@as(i64, 42), decoded.id);
    try std.testing.expectEqualStrings("Alice", decoded.name);
    try std.testing.expect(decoded.active);
}

test "pretty typed roundtrip" {
    const allocator = std.testing.allocator;
    const T = struct { id: i64, name: []const u8, active: bool };
    const val = T{ .id = 99, .name = "Zara", .active = false };
    const pretty = try encodePrettyTyped(T, val, allocator);
    defer allocator.free(pretty);
    try std.testing.expect(std.mem.indexOf(u8, pretty, "int") != null);
    const decoded = try decode(T, pretty, allocator);
    defer allocator.free(decoded.name);
    try std.testing.expectEqual(@as(i64, 99), decoded.id);
    try std.testing.expectEqualStrings("Zara", decoded.name);
    try std.testing.expect(!decoded.active);
}

test "pretty slice roundtrip" {
    const allocator = std.testing.allocator;
    const Row = struct { id: i64, name: []const u8 };
    const rows = [_]Row{
        .{ .id = 1, .name = "Alice" },
        .{ .id = 2, .name = "Bob" },
        .{ .id = 3, .name = "Carol" },
    };
    const pretty = try encodePretty([]const Row, &rows, allocator);
    defer allocator.free(pretty);
    try std.testing.expect(std.mem.indexOf(u8, pretty, "\n") != null);
    const decoded = try decode([]Row, pretty, allocator);
    defer {
        for (decoded) |r| allocator.free(r.name);
        allocator.free(decoded);
    }
    try std.testing.expectEqual(@as(usize, 3), decoded.len);
    try std.testing.expectEqual(@as(i64, 1), decoded[0].id);
    try std.testing.expectEqualStrings("Alice", decoded[0].name);
    try std.testing.expectEqualStrings("Carol", decoded[2].name);
}

test "pretty nested struct roundtrip" {
    const allocator = std.testing.allocator;
    const Inner = struct { x: i64, label: []const u8 };
    const Outer = struct { id: i64, inner: Inner };
    const val = Outer{ .id = 5, .inner = .{ .x = 10, .label = "test" } };
    const pretty = try encodePretty(Outer, val, allocator);
    defer allocator.free(pretty);
    const decoded = try decode(Outer, pretty, allocator);
    defer allocator.free(decoded.inner.label);
    try std.testing.expectEqual(@as(i64, 5), decoded.id);
    try std.testing.expectEqual(@as(i64, 10), decoded.inner.x);
    try std.testing.expectEqualStrings("test", decoded.inner.label);
}

test "pretty score slice roundtrip" {
    const allocator = std.testing.allocator;
    const Score = struct { id: i64, value: f64, label: []const u8 };
    const scores = [_]Score{
        .{ .id = 1, .value = 95.5, .label = "excellent" },
        .{ .id = 2, .value = 72.3, .label = "good" },
        .{ .id = 3, .value = 40.0, .label = "fail" },
    };
    const pretty = try encodePretty([]const Score, &scores, allocator);
    defer allocator.free(pretty);
    const decoded = try decode([]Score, pretty, allocator);
    defer {
        for (decoded) |s| allocator.free(s.label);
        allocator.free(decoded);
    }
    try std.testing.expectEqual(@as(usize, 3), decoded.len);
    try std.testing.expectApproxEqAbs(@as(f64, 95.5), decoded[0].value, 1e-9);
    try std.testing.expectEqualStrings("excellent", decoded[0].label);
    try std.testing.expectApproxEqAbs(@as(f64, 40.0), decoded[2].value, 1e-9);
}

// ============================================================================
// Typed encoding: primitive slice fields
// ============================================================================

test "encode typed struct with bool slice field" {
    const allocator = std.testing.allocator;
    const T = struct { flags: []const bool };
    const flags = [_]bool{ true, false, true };
    const val = T{ .flags = &flags };
    const out = try encodeTyped(T, val, allocator);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "flags@[bool]") != null);
    const decoded = try decode(T, out, allocator);
    defer allocator.free(decoded.flags);
    try std.testing.expectEqual(@as(usize, 3), decoded.flags.len);
    try std.testing.expect(decoded.flags[0] == true);
    try std.testing.expect(decoded.flags[1] == false);
    try std.testing.expect(decoded.flags[2] == true);
}

test "encode typed struct with int slice field" {
    const allocator = std.testing.allocator;
    const T = struct { nums: []const i64 };
    const nums = [_]i64{ 10, 20, 30 };
    const val = T{ .nums = &nums };
    const out = try encodeTyped(T, val, allocator);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "nums@[int]") != null);
    const decoded = try decode(T, out, allocator);
    defer allocator.free(decoded.nums);
    try std.testing.expectEqual(@as(usize, 3), decoded.nums.len);
    try std.testing.expectEqual(@as(i64, 10), decoded.nums[0]);
    try std.testing.expectEqual(@as(i64, 30), decoded.nums[2]);
}

test "encode typed struct with str slice field" {
    const allocator = std.testing.allocator;
    const T = struct { tags: []const []const u8 };
    const tags = [_][]const u8{ "a", "b" };
    const val = T{ .tags = &tags };
    const out = try encodeTyped(T, val, allocator);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "tags@[str]") != null);
    const decoded = try decode(T, out, allocator);
    defer {
        for (decoded.tags) |s| allocator.free(s);
        allocator.free(decoded.tags);
    }
    try std.testing.expectEqual(@as(usize, 2), decoded.tags.len);
    try std.testing.expectEqualStrings("a", decoded.tags[0]);
    try std.testing.expectEqualStrings("b", decoded.tags[1]);
}

test "encode typed struct with empty bool slice field" {
    const allocator = std.testing.allocator;
    const T = struct { flags: []const bool };
    const flags = [_]bool{};
    const val = T{ .flags = &flags };
    const out = try encodeTyped(T, val, allocator);
    defer allocator.free(out);
    // Must contain type annotation [bool] even when empty
    try std.testing.expect(std.mem.indexOf(u8, out, "flags@[bool]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[]") != null);
}

test "encode pretty typed struct with bool slice field" {
    const allocator = std.testing.allocator;
    const T = struct { flags: []const bool };
    const flags = [_]bool{ true, false };
    const val = T{ .flags = &flags };
    const out = try encodePrettyTyped(T, val, allocator);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "bool") != null);
    const decoded = try decode(T, out, allocator);
    defer allocator.free(decoded.flags);
    try std.testing.expectEqual(@as(usize, 2), decoded.flags.len);
    try std.testing.expect(decoded.flags[0] == true);
    try std.testing.expect(decoded.flags[1] == false);
}

test "decode field names with underscore" {
    const allocator = std.testing.allocator;
    const T = struct { user_name: []const u8, is_active: bool };
    const input = "{user_name,is_active}:(Alice,true)";
    const decoded = try decode(T, input, allocator);
    defer allocator.free(decoded.user_name);
    try std.testing.expectEqualStrings("Alice", decoded.user_name);
    try std.testing.expect(decoded.is_active);
}

test "text zerocopy decode borrows plain strings" {
    const allocator = std.testing.allocator;
    const T = struct { name: []const u8, city: []const u8 };
    const input = "{name,city}:(Alice,NYC)";
    var decoded = try decodeZerocopy(T, input, allocator);
    defer decoded.deinit();
    try std.testing.expect(@intFromPtr(decoded.value.name.ptr) >= @intFromPtr(input.ptr));
    try std.testing.expect(@intFromPtr(decoded.value.name.ptr) < @intFromPtr(input.ptr) + input.len);
    try std.testing.expectEqualStrings("Alice", decoded.value.name);
    try std.testing.expectEqualStrings("NYC", decoded.value.city);
}

test "string values containing @ are quoted and roundtrip" {
    const allocator = std.testing.allocator;
    const T = struct { text: []const u8 };
    const value = T{ .text = "@Alice" };

    const compact = try encode(T, value, allocator);
    defer allocator.free(compact);
    try std.testing.expectEqualStrings("{text}:(\"@Alice\")", compact);

    const typed = try encodeTyped(T, value, allocator);
    defer allocator.free(typed);
    try std.testing.expectEqualStrings("{text@str}:(\"@Alice\")", typed);

    const pretty = try encodePretty(T, value, allocator);
    defer allocator.free(pretty);
    const pretty_typed = try encodePrettyTyped(T, value, allocator);
    defer allocator.free(pretty_typed);

    const decoded1 = try decode(T, compact, allocator);
    defer allocator.free(decoded1.text);
    try std.testing.expectEqualStrings("@Alice", decoded1.text);

    const decoded2 = try decode(T, typed, allocator);
    defer allocator.free(decoded2.text);
    try std.testing.expectEqualStrings("@Alice", decoded2.text);

    const decoded3 = try decode(T, pretty, allocator);
    defer allocator.free(decoded3.text);
    try std.testing.expectEqualStrings("@Alice", decoded3.text);

    const decoded4 = try decode(T, pretty_typed, allocator);
    defer allocator.free(decoded4.text);
    try std.testing.expectEqualStrings("@Alice", decoded4.text);

    const bin = try encodeBinary(T, value, allocator);
    defer allocator.free(bin);
    const decoded_bin = try decodeBinary(T, bin, allocator);
    try std.testing.expectEqualStrings("@Alice", decoded_bin.text);
}

test "decode rejects invalid schema types" {
    const allocator = std.testing.allocator;
    const T = struct { id: i64, name: []const u8 };

    try std.testing.expectError(error.InvalidSchemaType, decode(T, "{id@numx,name@str}:(1,Alice)", allocator));
    try std.testing.expectError(error.InvalidSchemaType, decode(T, "{id@int,name@textx}:(1,Alice)", allocator));
    try std.testing.expectError(error.InvalidSchemaType, decode(T, "{score@decimalx}:(3.5)", allocator));
    try std.testing.expectError(error.InvalidSchemaType, decode(T, "{active@flagx}:(true)", allocator));
    try std.testing.expectError(error.InvalidSchemaType, decode(T, "{tags@[textx]}:([Alice])", allocator));
    try std.testing.expectError(error.InvalidSchemaType, decode(T, "{profile@{name@textx}}:((Alice))", allocator));
}

// P0-2: deeply nested untyped/dynamic input must error, not overflow the stack.
test "P0-2 deep nesting bounded" {
    const allocator = std.testing.allocator;
    var buf: [4000]u8 = undefined;
    @memset(buf[0..2000], '[');
    @memset(buf[2000..4000], ']');
    try std.testing.expectError(error.MaxDepthExceeded, decode(std.json.Value, &buf, allocator));
}

test "P0-2 nesting within limit ok" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: [200]u8 = undefined;
    @memset(buf[0..100], '[');
    @memset(buf[100..200], ']');
    const v = try decode(std.json.Value, &buf, arena.allocator());
    try std.testing.expect(v == .array);
}

// P1-4: -0.0 keeps its sign; fractional doubles round-trip.
test "P1-4 negative zero and float roundtrip" {
    const allocator = std.testing.allocator;
    const T = struct { v: f64 };

    const nz = try encode(T, .{ .v = -0.0 }, allocator);
    defer allocator.free(nz);
    try std.testing.expectEqualStrings("{v}:(-0.0)", nz);

    const vals = [_]f64{ 0.1, 0.2, 0.3, 8.61, 2.675, 9.95, 1.15, -0.3 };
    for (vals) |x| {
        const enc = try encode(T, .{ .v = x }, allocator);
        defer allocator.free(enc);
        const dec = try decode(T, enc, allocator);
        try std.testing.expectEqual(x, dec.v);
    }
}

// P1-5: integer out of range must error, not panic/wrap.
test "P1-5 integer overflow rejected" {
    const allocator = std.testing.allocator;
    const T = struct { v: i64 };
    try std.testing.expectError(error.Overflow, decode(T, "{v}:(9223372036854775808)", allocator));
    try std.testing.expectError(error.Overflow, decode(T, "{v}:(-9223372036854775809)", allocator));

    const lo = try decode(T, "{v}:(-9223372036854775808)", allocator);
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), lo.v);
    const hi = try decode(T, "{v}:(9223372036854775807)", allocator);
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), hi.v);
}

// P2-7: \uXXXX combines surrogate pairs and rejects lone/unpaired ones.
test "P2-7 surrogate pairs combined" {
    const allocator = std.testing.allocator;
    const T = struct { s: []const u8 };
    const dec = try decode(T, "{s}:(\"\\uD83D\\uDE00\")", allocator);
    defer allocator.free(dec.s);
    try std.testing.expectEqualStrings("\u{1F600}", dec.s);
}

test "P2-7 lone surrogate rejected" {
    const allocator = std.testing.allocator;
    const T = struct { s: []const u8 };
    try std.testing.expectError(error.InvalidEscape, decode(T, "{s}:(\"\\uD800\")", allocator));
    try std.testing.expectError(error.InvalidEscape, decode(T, "{s}:(\"\\uDC00\")", allocator));
    try std.testing.expectError(error.InvalidEscape, decode(T, "{s}:(\"\\uD83Dabcd\")", allocator));
    try std.testing.expectError(error.InvalidEscape, decode(T, "{s}:(\"\\u00ZZ\")", allocator));
}
