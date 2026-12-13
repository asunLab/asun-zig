//! ASUN (Array-Schema Unified Notation) — Zig implementation
//!
//! Text format: ASUN grammar v1.7 (`conformance/GRAMMAR.abnf` in the ASUN
//! repository). Binary format: positional, cross-language compatible.
//!
//! Public API:
//!   encode(T, value, allocator)            -> []const u8   plain schema
//!   encodeTyped(T, value, allocator)       -> []const u8   schema with @int/@str/...
//!   encodePretty / encodePrettyTyped                       indented output
//!   decode(T, input, allocator)            -> T            owned (freeDecoded)
//!   decodeZerocopy(T, input, allocator)    -> DecodedZerocopy(T) (arena, borrows input)
//!   encodeBinary(T, value, allocator)      -> []u8
//!   decodeBinary(T, input, allocator)      -> T            (zero-copy strings)
//!
//! Text mapping of Zig types:
//!   struct               {schema}:(tuple) at the top level, (tuple) nested,
//!                        [{schema}]:(row),(row) for a top-level []struct
//!   bool / ints / floats true false / 42 / 1.5 (NaN and ±Inf are rejected)
//!   []const u8           plain or "quoted" string (quoted when S7 requires it)
//!   ?T                   `_` for null
//!   []T                  [a,b,c]
//!   std hash maps        [k:v,...] with a @[K:V] binding (string or int keys)
//!   enum                 the tag name
//!   union(enum)          Tag when every variant is void; otherwise every
//!                        variant is an array: [Tag] or [Tag,payload...]
//!   tuple struct         [a,b,c]
//!   std.json.Value       dynamic (shape taken from the text / the value)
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
//!   enum  → uvarint variant index; union(enum) → uvarint index + payload
//!   map   → uvarint count + (key, value) × count

const std = @import("std");
const mem = std.mem;
const math = std.math;
const Allocator = mem.Allocator;

/// Every error the text and binary codecs return.
pub const AsunError = DecodeError || EncodeError || error{
    ExpectedCloseParen,
    BufferOverflow,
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

    /// appendSlice for short runtime-length text (string values, digits).
    fn appendToken(self: *Writer, bytes: []const u8) Allocator.Error!void {
        try self.buf.ensureUnusedCapacity(self.gpa, bytes.len);
        const n = bytes.len;
        const dst = self.buf.items.ptr + self.buf.items.len;
        self.buf.items.len += n;
        // Most appends are short tokens: copy them with two overlapping
        // loads/stores instead of a call into memcpy.
        if (n <= 16) {
            if (n >= 8) {
                const lo: [8]u8 = bytes[0..8].*;
                const hi: [8]u8 = bytes[n - 8 ..][0..8].*;
                dst[0..8].* = lo;
                dst[n - 8 ..][0..8].* = hi;
            } else if (n >= 4) {
                const lo: [4]u8 = bytes[0..4].*;
                const hi: [4]u8 = bytes[n - 4 ..][0..4].*;
                dst[0..4].* = lo;
                dst[n - 4 ..][0..4].* = hi;
            } else if (n > 0) {
                dst[0] = bytes[0];
                dst[n / 2] = bytes[n / 2];
                dst[n - 1] = bytes[n - 1];
            }
            return;
        }
        @memcpy(dst[0..n], bytes);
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
pub inline fn simdBulkExtend(w: *Writer, src: []const u8) Allocator.Error!void {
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
// Type classification (comptime)
// ============================================================================

/// How a Zig type maps onto ASUN text.
const Kind = enum {
    /// `std.json.Value`: shape known only at runtime.
    dynamic,
    bool_,
    int,
    float,
    /// `[]const u8` / `[]u8`.
    string,
    /// Plain Zig `enum`: written as its tag name.
    enum_,
    /// `union(enum)`: `Tag` (void payload) or `[Tag,payload...]`.
    union_,
    optional,
    /// `*T` / `*const T`: transparent.
    one_ptr,
    /// `[]T` (T != u8): `[v,...]`.
    slice,
    /// Tuple struct `struct { A, B }`: `[a,b]`.
    tuple,
    /// `std.StringHashMap`, `std.AutoHashMap`, array hash maps, ...: `[k:v,...]`.
    map,
    /// Named struct: `(f1,f2,...)` described by a `{schema}`.
    record,
    void_,
    unsupported,
};

fn kindOf(comptime T: type) Kind {
    if (T == std.json.Value) return .dynamic;
    return switch (@typeInfo(T)) {
        .bool => .bool_,
        .int => .int,
        .float => .float,
        .@"enum" => .enum_,
        .@"union" => |u| if (u.tag_type != null) .union_ else .unsupported,
        .optional => .optional,
        .void => .void_,
        .pointer => |p| switch (p.size) {
            .slice => if (p.child == u8 and p.sentinel_ptr == null) .string else if (p.sentinel_ptr == null) .slice else .unsupported,
            .one => .one_ptr,
            else => .unsupported,
        },
        .@"struct" => |s| if (isMapType(T)) .map else if (s.is_tuple) .tuple else .record,
        else => .unsupported,
    };
}

/// A std hash map (managed or unmanaged, hashed or array-backed): anything
/// exposing `KV`, `getOrPut`, `iterator` and `count`.
fn isMapType(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    if (!(@hasDecl(T, "KV") and @hasDecl(T, "getOrPut") and @hasDecl(T, "iterator") and @hasDecl(T, "count"))) return false;
    const KV = T.KV;
    return @typeInfo(KV) == .@"struct" and @hasField(KV, "key") and @hasField(KV, "value");
}

fn MapKey(comptime T: type) type {
    return @FieldType(T.KV, "key");
}

fn MapValue(comptime T: type) type {
    return @FieldType(T.KV, "value");
}

/// Managed maps (`std.StringHashMap`, `std.AutoHashMap`) carry their
/// allocator; unmanaged ones take it per call.
fn isManagedMap(comptime T: type) bool {
    return @hasField(T, "allocator");
}

const MapKeyKind = enum { string, int };

fn mapKeyKind(comptime K: type) MapKeyKind {
    return switch (comptime kindOf(K)) {
        .string => .string,
        .int => .int,
        else => @compileError("ASUN map keys must be strings or integers, got " ++ @typeName(K)),
    };
}

fn SliceChild(comptime T: type) type {
    return @typeInfo(T).pointer.child;
}

fn OptChild(comptime T: type) type {
    return @typeInfo(T).optional.child;
}

fn isStructSlice(comptime T: type) bool {
    return comptime kindOf(T) == .slice and kindOf(SliceChild(T)) == .record;
}

/// One struct field, flattened from the Zig 0.17 `std.builtin.Type.Struct`
/// parallel arrays (`field_names` / `field_types` / `field_attrs`).
const FieldInfo = struct {
    name: [:0]const u8,
    type: type,
    default_value_ptr: ?*const anyopaque,
};

fn structFields(comptime T: type) [@typeInfo(T).@"struct".field_names.len]FieldInfo {
    const s = @typeInfo(T).@"struct";
    var out: [s.field_names.len]FieldInfo = undefined;
    for (s.field_names, s.field_types, s.field_attrs, 0..) |n, t, a, i| {
        out[i] = .{ .name = n, .type = t, .default_value_ptr = a.default_value_ptr };
    }
    return out;
}

/// Unwrap an optional type to its child; returns T unchanged if not optional.
fn unwrapOptional(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
}

// ============================================================================
// Schema / binding text, derived from types at comptime (GRAMMAR `binding`)
// ============================================================================

/// `bare-name = 1*( ALPHA / DIGIT / "_" )` (CANONICAL C6): `65`, `007`,
/// `true`, `null` and `_` are bare too; everything else is quoted.
fn isBareFieldName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_')) return false;
    }
    return true;
}

/// JSON-escaped quoted form of `s`, at comptime.
fn comptimeQuoted(comptime s: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "\"";
        for (s) |c| {
            out = out ++ switch (c) {
                '"' => "\\\"",
                '\\' => "\\\\",
                '\n' => "\\n",
                '\r' => "\\r",
                '\t' => "\\t",
                0x08 => "\\b",
                0x0c => "\\f",
                0...0x07, 0x0b, 0x0e...0x1f => std.fmt.comptimePrint("\\u{x:0>4}", .{c}),
                else => &[_]u8{c},
            };
        }
        return out ++ "\"";
    }
}

fn fieldNameText(comptime name: []const u8) []const u8 {
    if (comptime isBareFieldName(name)) return name;
    return comptime comptimeQuoted(name);
}

fn keyTypeText(comptime K: type) []const u8 {
    return switch (comptime mapKeyKind(K)) {
        .string => "str",
        .int => "int",
    };
}

/// The binding written after `@` for a field of type `T`, or "" when `T`
/// has none. Scalars carry a binding only in typed mode; arrays always keep
/// the bracket scaffold (`@[]`), structs and maps always get their structural
/// binding (S8) — all derived from the type, so empty slices, `null`
/// optionals and empty maps still describe their shape.
fn bindingText(comptime T: type, comptime typed: bool, comptime open: []const type) []const u8 {
    comptime {
        return switch (kindOf(T)) {
            .bool_ => if (typed) "bool" else "",
            .int => if (typed) "int" else "",
            .float => if (typed) "float" else "",
            .string => if (typed) "str" else "",
            .optional => bindingText(OptChild(T), typed, open),
            .one_ptr => bindingText(@typeInfo(T).pointer.child, typed, open),
            .slice => "[" ++ bindingText(SliceChild(T), typed, open) ++ "]",
            .tuple => "[]",
            .map => "[" ++ (if (typed) keyTypeText(MapKey(T)) else "") ++ ":" ++ bindingText(MapValue(T), typed, open) ++ "]",
            .record => recordSchemaText(T, typed, open),
            // Enums and unions have no binding (as in asun-rs); a dynamic
            // value has no static shape.
            .dynamic, .enum_, .union_, .void_ => "",
            .unsupported => @compileError("ASUN: unsupported type " ++ @typeName(T)),
        };
    }
}

/// `{name@binding,...}` for a named struct, or "" when `T` is already being
/// described further up (a recursive position with no value, CANONICAL C8;
/// `encode` derives the real depth from the value, see `writeBindingRT`).
fn recordSchemaText(comptime T: type, comptime typed: bool, comptime open: []const type) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        if (inTypes(T, open)) return "";
        const inner: []const type = open ++ &[_]type{T};
        var out: []const u8 = "{";
        for (structFields(T), 0..) |f, i| {
            if (i > 0) out = out ++ ",";
            out = out ++ fieldNameText(f.name);
            const b = bindingText(f.type, typed, inner);
            if (b.len > 0) out = out ++ "@" ++ b;
        }
        return out ++ "}";
    }
}

/// `{schema}` of a root struct.
fn schemaText(comptime T: type, comptime typed: bool) []const u8 {
    return comptime recordSchemaText(T, typed, &.{});
}

fn inTypes(comptime T: type, comptime list: []const type) bool {
    comptime {
        for (list) |o| {
            if (o == T) return true;
        }
        return false;
    }
}

/// `open` plus `T` (unchanged when `T` is already in it).
fn withType(comptime open: []const type, comptime T: type) []const type {
    comptime {
        if (inTypes(T, open)) return open;
        return open ++ &[_]type{T};
    }
}

fn PtrChild(comptime T: type) type {
    return @typeInfo(T).pointer.child;
}

/// Whether the binding of `T`, at a position below the struct types `open`,
/// depends on the value (CANONICAL C7 / C8): it reaches a struct type that is
/// already being expanded (a recursive position, expanded again only when a
/// value exists there) or a `std.json.Value` (binding derived from the
/// values). Every other binding is the comptime `bindingText`.
fn bindingDependsOnValue(comptime T: type, comptime open: []const type) bool {
    comptime {
        @setEvalBranchQuota(100_000);
        return switch (kindOf(T)) {
            .dynamic => true,
            .optional => bindingDependsOnValue(OptChild(T), open),
            .one_ptr => bindingDependsOnValue(PtrChild(T), open),
            .slice => bindingDependsOnValue(SliceChild(T), open),
            .map => bindingDependsOnValue(MapValue(T), open),
            .record => blk: {
                if (inTypes(T, open)) break :blk true;
                const inner = open ++ &[_]type{T};
                for (structFields(T)) |f| {
                    if (bindingDependsOnValue(f.type, inner)) break :blk true;
                }
                break :blk false;
            },
            else => false,
        };
    }
}

/// Whether writing the data of `T` needs the merged shape of a
/// `std.json.Value` that sits at a bound position (reached through structs,
/// slices, optionals, pointers and map values; values inside enum payloads
/// and tuples have no binding).
fn hasBoundDyn(comptime T: type) bool {
    return comptime hasBoundDynIn(T, &.{});
}

fn hasBoundDynIn(comptime T: type, comptime seen: []const type) bool {
    comptime {
        @setEvalBranchQuota(100_000);
        return switch (kindOf(T)) {
            .dynamic => true,
            .optional => hasBoundDynIn(OptChild(T), seen),
            .one_ptr => hasBoundDynIn(PtrChild(T), seen),
            .slice => hasBoundDynIn(SliceChild(T), seen),
            .map => hasBoundDynIn(MapValue(T), seen),
            .record => blk: {
                if (inTypes(T, seen)) break :blk false;
                const inner = seen ++ &[_]type{T};
                for (structFields(T)) |f| {
                    if (hasBoundDynIn(f.type, inner)) break :blk true;
                }
                break :blk false;
            },
            else => false,
        };
    }
}

/// A `union(enum)` payload that is written flattened: a Zig tuple (a Rust
/// tuple variant) or a struct declared inline in the union (a Rust struct
/// variant; Zig names it `Union__struct_N`). Any other payload, including a
/// named struct, is one element (a newtype variant).
fn isFlattenedPayload(comptime U: type, comptime P: type) bool {
    comptime {
        return switch (kindOf(P)) {
            .tuple => true,
            .record => mem.startsWith(u8, @typeName(P), @typeName(U) ++ "__struct_"),
            else => false,
        };
    }
}

/// CANONICAL C11 "is or contains a tuple (struct) or a map", from the type.
/// A `std.json.Value` is judged from its value when written.
fn containsStructOrMap(comptime T: type, comptime seen: []const type) bool {
    comptime {
        @setEvalBranchQuota(100_000);
        return switch (kindOf(T)) {
            .record, .map => true,
            .optional => containsStructOrMap(OptChild(T), seen),
            .one_ptr => containsStructOrMap(PtrChild(T), seen),
            .slice => containsStructOrMap(SliceChild(T), seen),
            .tuple => blk: {
                for (structFields(T)) |f| {
                    if (containsStructOrMap(f.type, seen)) break :blk true;
                }
                break :blk false;
            },
            .union_ => blk: {
                if (inTypes(T, seen)) break :blk false;
                break :blk unionPayloadHasStructOrMap(T, seen ++ &[_]type{T});
            },
            else => false,
        };
    }
}

/// Whether some payload component of the union `U` is or contains a struct
/// or a map (the fields of a flattened payload are its components).
fn unionPayloadHasStructOrMap(comptime U: type, comptime seen: []const type) bool {
    comptime {
        for (@typeInfo(U).@"union".field_types) |P| {
            if (P == void) continue;
            if (isFlattenedPayload(U, P)) {
                for (structFields(P)) |f| {
                    if (containsStructOrMap(f.type, seen)) return true;
                }
            } else if (containsStructOrMap(P, seen)) return true;
        }
        return false;
    }
}

/// CANONICAL C11: `T` reaches an enum payload or a tuple element that is or
/// contains a struct or a map. Such a value has no binding form (S8), so
/// encoding any value of `T` is `error.NoBinding`, whatever its variant.
fn hasUnbindable(comptime T: type, comptime seen: []const type) bool {
    comptime {
        @setEvalBranchQuota(100_000);
        return switch (kindOf(T)) {
            .optional => hasUnbindable(OptChild(T), seen),
            .one_ptr => hasUnbindable(PtrChild(T), seen),
            .slice => hasUnbindable(SliceChild(T), seen),
            .map => hasUnbindable(MapValue(T), seen),
            .record => blk: {
                if (inTypes(T, seen)) break :blk false;
                const inner = seen ++ &[_]type{T};
                for (structFields(T)) |f| {
                    if (hasUnbindable(f.type, inner)) break :blk true;
                }
                break :blk false;
            },
            .tuple => blk: {
                for (structFields(T)) |f| {
                    if (containsStructOrMap(f.type, &.{})) break :blk true;
                }
                break :blk false;
            },
            .union_ => unionPayloadHasStructOrMap(T, &.{T}),
            else => false,
        };
    }
}

// ============================================================================
// Text Serializer (encode)
// ============================================================================

pub const EncodeError = error{
    OutOfMemory,
    /// NaN / ±Infinity have no textual form (S4).
    NonFiniteFloat,
    /// A `std.json.Value` `.number_string` integer outside [-2^63, 2^64-1],
    /// the range every decoder reads exactly (S4).
    IntegerOutOfRange,
    /// A string is not valid UTF-8.
    Utf8Error,
    /// A map can never be the top-level form (S11, CANONICAL C9).
    TopLevelMap,
    /// `std.json.Value`s at one position have incompatible shapes (an object
    /// and a scalar, an array and a scalar, ...), so no single binding
    /// describes them (CANONICAL C7).
    InconsistentShape,
    /// `std.json.Value`s of one column (an object field, across all rows /
    /// elements) mix kinds, e.g. a number and a string: no decoder accepts
    /// such a column (S12, CANONICAL C7 `mixed-column`). Array elements may
    /// mix kinds.
    MixedColumn,
    /// A struct or map at a position that has no binding (S8, CANONICAL C10
    /// and C11): an enum payload or tuple element that is or contains one
    /// (judged from the type), an element of a top-level slice that is not
    /// written as rows (`[]?T`, `[][]T`, `[]Map`), or a `std.json.Value`
    /// object at such a position.
    NoBinding,
    /// The output would nest brackets deeper than `MAX_DEPTH` (128, CANONICAL
    /// C13), e.g. a recursive list of more than 128 nodes; no conforming
    /// decoder accepts such a document.
    DepthLimit,
    /// A non-exhaustive enum value without a name.
    UnsupportedType,
};

pub fn encode(comptime T: type, value: T, allocator: Allocator) EncodeError![]const u8 {
    return encodeMode(T, value, allocator, false);
}

pub fn encodeTyped(comptime T: type, value: T, allocator: Allocator) EncodeError![]const u8 {
    return encodeMode(T, value, allocator, true);
}

fn encodeMode(comptime T: type, value: T, allocator: Allocator, comptime typed: bool) EncodeError![]const u8 {
    // C11: decided from the type, whatever the value.
    if (comptime hasUnbindable(T, &.{})) return error.NoBinding;
    var w = if (comptime isStructSlice(T))
        try Writer.initCapacity(allocator, value.len * 64 + 128)
    else
        try Writer.initCapacity(allocator, 128);
    errdefer w.deinit();
    try writeRoot(T, value, &w, typed);
    return w.toOwnedSlice();
}

/// `T` with every `*T` / `*const T` layer removed.
fn Deref(comptime T: type) type {
    return if (kindOf(T) == .one_ptr) Deref(PtrChild(T)) else T;
}

/// The top-level form (CANONICAL C10).
fn writeRoot(comptime T: type, value: T, w: *Writer, comptime typed: bool) EncodeError!void {
    switch (comptime kindOf(T)) {
        .dynamic => try writeDynamicRoot(value, w, typed),
        .record => {
            if (comptime bindingDependsOnValue(T, &.{})) {
                const one: []const T = (&value)[0..1];
                return writeRecordsDependent(T, one, w, typed, false);
            }
            if (comptime textDepth(schemaText(T, typed)) > MAX_DEPTH) return error.DepthLimit;
            try checkDataDepth(T, value, 0);
            try w.appendSlice(comptime schemaText(T, typed) ++ ":");
            try writeValue(T, value, w);
        },
        .optional => {
            if (value) |v| return writeRoot(OptChild(T), v, w, typed);
            try w.append('_');
        },
        .one_ptr => try writeRoot(PtrChild(T), value.*, w, typed),
        .slice => {
            const E = SliceChild(T);
            switch (comptime kindOf(Deref(E))) {
                .record => {
                    // [{schema}]:(row),(row); zero rows is `[]`.
                    if (value.len == 0) return w.appendSlice("[]");
                    if (comptime bindingDependsOnValue(E, &.{})) return writeRecordsDependent(E, value, w, typed, true);
                    if (comptime 1 + textDepth(schemaText(Deref(E), typed)) > MAX_DEPTH) return error.DepthLimit;
                    if (comptime !dataDepthFits(E, 0)) {
                        for (value) |row| try checkDataDepth(E, row, 0);
                    }
                    try w.appendSlice("[" ++ comptime schemaText(Deref(E), typed) ++ "]:");
                    for (value, 0..) |row, i| {
                        if (i > 0) try w.append(',');
                        try writeValue(E, row, w);
                    }
                },
                .dynamic => try writeDynamicArrayRoot(E, value, w, typed),
                else => {
                    // A plain array has no place for the binding a struct or
                    // map element needs (S8): `[]?T`, `[][]T`, `[]Map`.
                    if (comptime containsStructOrMap(E, &.{})) return error.NoBinding;
                    try checkDataDepth(T, value, 0);
                    try writeValue(T, value, w);
                },
            }
        },
        .map => return error.TopLevelMap,
        else => {
            try checkDataDepth(T, value, 0);
            try writeValue(T, value, w);
        },
    }
}

// ---- Nesting limit (CANONICAL C13) -------------------------------------------

/// Largest number of brackets open at once in `s` (quoted strings skipped).
fn textDepth(s: []const u8) u32 {
    @setEvalBranchQuota(1_000_000);
    var d: u32 = 0;
    var m: u32 = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        switch (s[i]) {
            '"' => {
                i += 1;
                while (i < s.len and s[i] != '"') : (i += 1) {
                    if (s[i] == '\\') i += 1;
                }
            },
            '{', '(', '[' => {
                d += 1;
                if (d > m) m = d;
            },
            '}', ')', ']' => d -|= 1,
            else => {},
        }
    }
    return m;
}

/// Most brackets the data of a `T` can open, or null when unbounded (a
/// recursive type or a `std.json.Value`).
fn dataDepthBound(comptime T: type) ?u32 {
    return comptime dataDepthBoundIn(T, &.{});
}

fn maxBound(comptime a: ?u32, comptime b: ?u32) ?u32 {
    comptime {
        const x = a orelse return null;
        const y = b orelse return null;
        return @max(x, y);
    }
}

fn dataDepthBoundIn(comptime T: type, comptime seen: []const type) ?u32 {
    comptime {
        @setEvalBranchQuota(100_000);
        return switch (kindOf(T)) {
            .dynamic => null,
            .bool_, .int, .float, .string, .enum_, .void_ => 0,
            .optional => dataDepthBoundIn(OptChild(T), seen),
            .one_ptr => dataDepthBoundIn(PtrChild(T), seen),
            .slice => if (dataDepthBoundIn(SliceChild(T), seen)) |b| b + 1 else null,
            .map => if (dataDepthBoundIn(MapValue(T), seen)) |b| b + 1 else null,
            .tuple, .record => blk: {
                if (inTypes(T, seen)) break :blk null;
                const inner = seen ++ &[_]type{T};
                var m: ?u32 = 0;
                for (structFields(T)) |f| m = maxBound(m, dataDepthBoundIn(f.type, inner));
                break :blk if (m) |x| x + 1 else null;
            },
            .union_ => blk: {
                if (inTypes(T, seen)) break :blk null;
                const inner = seen ++ &[_]type{T};
                var m: ?u32 = 0;
                for (@typeInfo(T).@"union".field_types) |P| {
                    if (P == void) continue;
                    // `[Name,payload...]`: the payload sits inside one bracket.
                    const pb: ?u32 = if (isFlattenedPayload(T, P)) fb: {
                        var x: ?u32 = 0;
                        for (structFields(P)) |f| x = maxBound(x, dataDepthBoundIn(f.type, inner));
                        break :fb x;
                    } else dataDepthBoundIn(P, inner);
                    m = maxBound(m, if (pb) |x| x + 1 else null);
                }
                break :blk m;
            },
            .unsupported => @compileError("ASUN: unsupported type " ++ @typeName(T)),
        };
    }
}

/// Whether the data of any `T` written with `d` brackets open stays within
/// `MAX_DEPTH`, judged from the type alone.
fn dataDepthFits(comptime T: type, comptime d: u32) bool {
    comptime {
        const b = dataDepthBound(T) orelse return false;
        return d + b <= MAX_DEPTH;
    }
}

/// `error.DepthLimit` when the data of `value`, written with `d` brackets
/// open, would open one beyond `MAX_DEPTH`. Free when the type bounds it.
fn checkDataDepth(comptime T: type, value: T, d: u32) EncodeError!void {
    if (comptime dataDepthBound(T)) |b| {
        if (d + b <= MAX_DEPTH) return;
    }
    switch (comptime kindOf(T)) {
        .dynamic => try checkDynDepth(value, d),
        .optional => if (value) |v| try checkDataDepth(OptChild(T), v, d),
        .one_ptr => try checkDataDepth(PtrChild(T), value.*, d),
        .slice => {
            if (d + 1 > MAX_DEPTH) return error.DepthLimit;
            for (value) |item| try checkDataDepth(SliceChild(T), item, d + 1);
        },
        .map => {
            if (d + 1 > MAX_DEPTH) return error.DepthLimit;
            var it = value.iterator();
            while (it.next()) |e| try checkDataDepth(MapValue(T), e.value_ptr.*, d + 1);
        },
        .tuple, .record => {
            if (d + 1 > MAX_DEPTH) return error.DepthLimit;
            inline for (comptime structFields(T)) |f| try checkDataDepth(f.type, @field(value, f.name), d + 1);
        },
        .union_ => switch (value) {
            inline else => |payload| {
                const P = @TypeOf(payload);
                // `[Name]` unless every variant is void (C11).
                if (P == void and comptime unionAllVoid(T)) return;
                if (d + 1 > MAX_DEPTH) return error.DepthLimit;
                if (P == void) return;
                if (comptime isFlattenedPayload(T, P)) {
                    inline for (comptime structFields(P)) |f| try checkDataDepth(f.type, @field(payload, f.name), d + 1);
                } else {
                    try checkDataDepth(P, payload, d + 1);
                }
            },
        },
        else => {},
    }
}

fn checkDynDepth(v: std.json.Value, d: u32) EncodeError!void {
    switch (v) {
        .array => |arr| {
            if (d + 1 > MAX_DEPTH) return error.DepthLimit;
            for (arr.items) |item| try checkDynDepth(item, d + 1);
        },
        .object => |obj| {
            if (d + 1 > MAX_DEPTH) return error.DepthLimit;
            var it = obj.iterator();
            while (it.next()) |e| try checkDynDepth(e.value_ptr.*, d + 1);
        },
        else => {},
    }
}

/// Write the data of `value` (no schema; nested shapes are described by the
/// enclosing binding).
fn writeValue(comptime T: type, value: T, w: *Writer) EncodeError!void {
    switch (comptime kindOf(T)) {
        .dynamic => try writeDynamicNested(value, w),
        .bool_ => try w.appendToken(if (value) "true" else "false"),
        .int => try writeInt(T, value, w),
        .float => try writeFloat(T, value, w),
        .string => try writeString(w, value),
        .enum_ => {
            const name = std.enums.tagName(T, value) orelse return error.UnsupportedType;
            try writeString(w, name);
        },
        .union_ => try writeUnion(T, value, w),
        .optional => {
            if (value) |v| return writeValue(OptChild(T), v, w);
            try w.append('_');
        },
        .one_ptr => try writeValue(PtrChild(T), value.*, w),
        .slice => {
            const E = SliceChild(T);
            try w.append('[');
            for (value, 0..) |item, i| {
                if (i > 0) try w.append(',');
                try writeValue(E, item, w);
            }
            try w.append(']');
        },
        .tuple => {
            try w.append('[');
            inline for (comptime structFields(T), 0..) |f, i| {
                if (i > 0) try w.append(',');
                try writeValue(f.type, @field(value, f.name), w);
            }
            try w.append(']');
        },
        .map => try writeMap(T, value, null, w, false),
        .record => {
            try w.append('(');
            inline for (comptime structFields(T), 0..) |f, i| {
                if (i > 0) try w.append(',');
                try writeValue(f.type, @field(value, f.name), w);
            }
            try w.append(')');
        },
        .void_ => try w.append('_'),
        .unsupported => @compileError("ASUN: unsupported type " ++ @typeName(T)),
    }
}

/// asun-rs compatible enum encoding (CANONICAL C11), chosen from the type:
/// a union whose variants are all void is written as the variant name;
/// otherwise every variant is an array, `[Name]` for a void variant and
/// `[Name,payload...]` for the others, where a tuple payload or a struct
/// declared inline in the union is flattened (Rust tuple / struct variants)
/// and anything else is one element (a Rust newtype variant). Payloads that
/// are or contain a struct or map were rejected up front (`hasUnbindable`).
fn writeUnion(comptime T: type, value: T, w: *Writer) EncodeError!void {
    const all_void = comptime unionAllVoid(T);
    switch (value) {
        inline else => |payload, tag| {
            const P = @TypeOf(payload);
            const name = @tagName(tag);
            if (all_void) return writeString(w, name);
            try w.append('[');
            try writeString(w, name);
            if (P == void) return w.append(']');
            if (comptime isFlattenedPayload(T, P)) {
                inline for (comptime structFields(P)) |f| {
                    try w.append(',');
                    try writeValue(f.type, @field(payload, f.name), w);
                }
            } else {
                try w.append(',');
                try writeValue(P, payload, w);
            }
            try w.append(']');
        },
    }
}

fn unionAllVoid(comptime U: type) bool {
    comptime {
        for (@typeInfo(U).@"union".field_types) |P| {
            if (P != void) return false;
        }
        return true;
    }
}

// ---- Maps (CANONICAL C9) -----------------------------------------------------

/// Maps up to this many entries are ordered in a stack buffer.
const MAP_STACK_ENTRIES = 16;

fn MapEntry(comptime T: type) type {
    return struct { key: MapKey(T), val: *const MapValue(T) };
}

fn SortedEntries(comptime T: type) type {
    return struct { items: []MapEntry(T), heap: bool };
}

fn mapKeyLess(comptime K: type, a: K, b: K) bool {
    return switch (comptime mapKeyKind(K)) {
        .string => mem.order(u8, a, b) == .lt,
        .int => a < b,
    };
}

fn mapEntryLess(comptime T: type) fn (void, MapEntry(T), MapEntry(T)) bool {
    return struct {
        fn less(_: void, a: MapEntry(T), b: MapEntry(T)) bool {
            return mapKeyLess(MapKey(T), a.key, b.key);
        }
    }.less;
}

/// The entries of `map` in canonical key order: integer keys ascending,
/// string keys by bytes (= code points). Small maps use `buf`; larger ones
/// are allocated from `gpa` (`heap`), which the caller frees. An already
/// ordered map (e.g. an array hash map filled in key order) is not sorted.
fn sortedMapEntries(comptime T: type, map: T, gpa: Allocator, buf: *[MAP_STACK_ENTRIES]MapEntry(T)) Allocator.Error!SortedEntries(T) {
    const n: usize = map.count();
    const heap = n > MAP_STACK_ENTRIES;
    var it = map.iterator();
    if (!heap) {
        // Insert each entry at its place: one comparison per entry when the
        // map is already ordered.
        const items = buf[0..n];
        var i: usize = 0;
        while (it.next()) |e| : (i += 1) {
            const x: MapEntry(T) = .{ .key = e.key_ptr.*, .val = e.value_ptr };
            var j = i;
            while (j > 0 and mapKeyLess(MapKey(T), x.key, items[j - 1].key)) : (j -= 1) items[j] = items[j - 1];
            items[j] = x;
        }
        return .{ .items = items, .heap = false };
    }
    const items = try gpa.alloc(MapEntry(T), n);
    var i: usize = 0;
    var ordered = true;
    while (it.next()) |e| : (i += 1) {
        items[i] = .{ .key = e.key_ptr.*, .val = e.value_ptr };
        if (i > 0 and !mapKeyLess(MapKey(T), items[i - 1].key, items[i].key)) ordered = false;
    }
    if (!ordered) std.sort.pdq(MapEntry(T), items, {}, mapEntryLess(T));
    return .{ .items = items, .heap = true };
}

/// `[k:v,...]` in key order. `dependent`: the values are written with their
/// binding nodes (`writeValueRT`).
fn writeMap(comptime T: type, value: T, node: ?*const BindNode, w: *Writer, comptime dependent: bool) EncodeError!void {
    const K = MapKey(T);
    const V = MapValue(T);
    var buf: [MAP_STACK_ENTRIES]MapEntry(T) = undefined;
    const sorted = try sortedMapEntries(T, value, w.gpa, &buf);
    defer if (sorted.heap) w.gpa.free(sorted.items);
    try w.append('[');
    for (sorted.items, 0..) |e, i| {
        if (i > 0) try w.append(',');
        switch (comptime mapKeyKind(K)) {
            .string => try writeMapKeyStr(w, e.key),
            .int => try writeInt(K, e.key, w),
        }
        try w.append(':');
        if (dependent) {
            try writeValueRT(V, e.val.*, node, w);
        } else {
            try writeValue(V, e.val.*, w);
        }
    }
    try w.append(']');
}

// ---- Value-dependent bindings (CANONICAL C7 dynamic, C8) ---------------------
//
// Most types get their schema at comptime. A type whose binding depends on
// the value (`bindingDependsOnValue`: a recursive struct, or a
// `std.json.Value` at a bound position) is first walked once: every value is
// folded into a `BindNode` tree that mirrors the type (one node per struct
// or `std.json.Value` position; slices, optionals, pointers and maps are
// transparent). The header is then written from the type plus that tree,
// and the data as usual.

const BindNode = struct {
    /// A non-null struct value exists at this position. A struct type that
    /// is already being expanded further up is expanded again only then (C8).
    present: bool = false,
    /// Per-field nodes of the struct at this position (null: never reached).
    fields: []?*BindNode = &.{},
    /// Merged shape of the `std.json.Value`s at this position (C7 dynamic).
    shape: Shape = .{},
};

/// Root struct or rows whose binding depends on the value.
fn writeRecordsDependent(comptime E: type, rows: []const E, w: *Writer, comptime typed: bool, comptime as_rows: bool) EncodeError!void {
    const R = Deref(E);
    var arena_impl = std.heap.ArenaAllocator.init(w.gpa);
    defer arena_impl.deinit();
    const a = arena_impl.allocator();
    var root: BindNode = .{};
    // Rows are not inside a bracket; the value pass checks their depth (C13).
    for (rows) |row| try observeStatic(E, &.{}, a, &root, row, 0, false);
    if (as_rows) try w.append('[');
    try writeRecordSchemaRT(R, &.{R}, typed, &root, w, @intFromBool(as_rows));
    try w.appendSlice(if (as_rows) "]:" else ":");
    for (rows, 0..) |row, i| {
        if (i > 0) try w.append(',');
        try writeValueRT(E, row, &root, w);
    }
}

fn newBindNode(a: Allocator) Allocator.Error!*BindNode {
    const n = try a.create(BindNode);
    n.* = .{};
    return n;
}

/// Fold `value` (of type `T`, below the struct types `open`) into `node`.
/// `d` brackets are open before its data: the walk also enforces C13.
/// `col`: the value is a struct field (a column, S12), not an array element
/// or map value.
fn observeStatic(comptime T: type, comptime open: []const type, a: Allocator, node: *BindNode, value: T, d: u32, comptime col: bool) EncodeError!void {
    switch (comptime kindOf(T)) {
        .dynamic => try observe(a, &node.shape, value, d, col),
        .optional => if (value) |v| try observeStatic(OptChild(T), open, a, node, v, d, col),
        .one_ptr => try observeStatic(PtrChild(T), open, a, node, value.*, d, col),
        .slice => {
            if (d + 1 > MAX_DEPTH) return error.DepthLimit;
            for (value) |item| try observeStatic(SliceChild(T), open, a, node, item, d + 1, false);
        },
        .map => {
            if (d + 1 > MAX_DEPTH) return error.DepthLimit;
            const V = MapValue(T);
            if (comptime hasBoundDyn(V)) {
                // Dynamic field order is first-seen: fold in document order.
                var buf: [MAP_STACK_ENTRIES]MapEntry(T) = undefined;
                const sorted = try sortedMapEntries(T, value, a, &buf);
                for (sorted.items) |e| try observeStatic(V, open, a, node, e.val.*, d + 1, false);
            } else {
                var it = value.iterator();
                while (it.next()) |e| try observeStatic(V, open, a, node, e.value_ptr.*, d + 1, false);
            }
        },
        .record => {
            if (d + 1 > MAX_DEPTH) return error.DepthLimit;
            node.present = true;
            const inner = comptime withType(open, T);
            const fields = comptime structFields(T);
            inline for (fields, 0..) |f, i| {
                if (comptime bindingDependsOnValue(f.type, inner)) {
                    if (node.fields.len == 0) {
                        node.fields = try a.alloc(?*BindNode, fields.len);
                        @memset(node.fields, null);
                    }
                    const kid = node.fields[i] orelse blk: {
                        const k = try newBindNode(a);
                        node.fields[i] = k;
                        break :blk k;
                    };
                    try observeStatic(f.type, inner, a, kid, @field(value, f.name), d + 1, true);
                } else {
                    try checkDataDepth(f.type, @field(value, f.name), d + 1);
                }
            }
        },
        else => try checkDataDepth(T, value, d),
    }
}

fn fieldNode(node: ?*const BindNode, i: usize) ?*const BindNode {
    const n = node orelse return null;
    return if (i < n.fields.len) n.fields[i] else null;
}

/// The binding of `T` (below the struct types `open`) from the type and the
/// folded values; "" when empty. `d` brackets are open before it (C13).
fn writeBindingRT(comptime T: type, comptime open: []const type, comptime typed: bool, node: ?*const BindNode, w: *Writer, d: u32) EncodeError!void {
    if (comptime !bindingDependsOnValue(T, open)) {
        const b = comptime bindingText(T, typed, open);
        if (d + (comptime textDepth(b)) > MAX_DEPTH) return error.DepthLimit;
        return w.appendSlice(b);
    }
    switch (comptime kindOf(T)) {
        .dynamic => if (node) |n| try writeShapeBinding(w, &n.shape, typed, d),
        .optional => try writeBindingRT(OptChild(T), open, typed, node, w, d),
        .one_ptr => try writeBindingRT(PtrChild(T), open, typed, node, w, d),
        .slice => {
            if (d + 1 > MAX_DEPTH) return error.DepthLimit;
            try w.append('[');
            try writeBindingRT(SliceChild(T), open, typed, node, w, d + 1);
            try w.append(']');
        },
        .map => {
            if (d + 1 > MAX_DEPTH) return error.DepthLimit;
            try w.appendSlice(comptime "[" ++ (if (typed) keyTypeText(MapKey(T)) else "") ++ ":");
            try writeBindingRT(MapValue(T), open, typed, node, w, d + 1);
            try w.append(']');
        },
        .record => {
            if (comptime inTypes(T, open)) {
                const n = node orelse return;
                if (!n.present) return;
            }
            try writeRecordSchemaRT(T, comptime withType(open, T), typed, node, w, d);
        },
        else => unreachable,
    }
}

/// `{name@binding,...}` of the struct `T`; `inner` already contains `T`.
/// `d` brackets are open before the `{` (C13).
fn writeRecordSchemaRT(comptime T: type, comptime inner: []const type, comptime typed: bool, node: ?*const BindNode, w: *Writer, d: u32) EncodeError!void {
    if (d + 1 > MAX_DEPTH) return error.DepthLimit;
    try w.append('{');
    inline for (comptime structFields(T), 0..) |f, i| {
        const sep = if (i > 0) "," else "";
        if (comptime !bindingDependsOnValue(f.type, inner)) {
            const b = comptime bindingText(f.type, typed, inner);
            if (comptime textDepth(b) > 0) {
                if (d + 1 + (comptime textDepth(b)) > MAX_DEPTH) return error.DepthLimit;
            }
            try w.appendSlice(comptime sep ++ fieldNameText(f.name) ++ (if (b.len > 0) "@" ++ b else ""));
        } else {
            try w.appendSlice(comptime sep ++ fieldNameText(f.name) ++ "@");
            const mark = w.buf.items.len;
            try writeBindingRT(f.type, inner, typed, fieldNode(node, i), w, d + 1);
            // An empty binding is written as the bare name (C7).
            if (w.buf.items.len == mark) w.buf.items.len = mark - 1;
        }
    }
    try w.append('}');
}

/// `writeValue`, plus the merged shapes for `std.json.Value`s at bound
/// positions (they decide field order and `_` for missing fields).
fn writeValueRT(comptime T: type, value: T, node: ?*const BindNode, w: *Writer) EncodeError!void {
    if (comptime !hasBoundDyn(T)) return writeValue(T, value, w);
    switch (comptime kindOf(T)) {
        .dynamic => try writeDynShaped(value, if (node) |n| &n.shape else null, w),
        .optional => {
            if (value) |v| return writeValueRT(OptChild(T), v, node, w);
            try w.append('_');
        },
        .one_ptr => try writeValueRT(PtrChild(T), value.*, node, w),
        .slice => {
            const E = SliceChild(T);
            try w.append('[');
            for (value, 0..) |item, i| {
                if (i > 0) try w.append(',');
                try writeValueRT(E, item, node, w);
            }
            try w.append(']');
        },
        .map => try writeMap(T, value, node, w, true),
        .record => {
            try w.append('(');
            inline for (comptime structFields(T), 0..) |f, i| {
                if (i > 0) try w.append(',');
                if (comptime hasBoundDyn(f.type)) {
                    try writeValueRT(f.type, @field(value, f.name), fieldNode(node, i), w);
                } else {
                    try writeValue(f.type, @field(value, f.name), w);
                }
            }
            try w.append(')');
        },
        else => unreachable,
    }
}

fn writeInt(comptime T: type, value: T, w: *Writer) EncodeError!void {
    const info = @typeInfo(T).int;
    if (info.bits <= 64) {
        if (info.signedness == .signed) {
            try writeI64(w, @as(i64, value));
        } else {
            try writeU64(w, @as(u64, value));
        }
    } else {
        var tmp: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "{d}", .{value}) catch unreachable;
        try w.appendSlice(s);
    }
}

// ---- Strings ----------------------------------------------------------------

/// Per-byte class for the plain-string scan.
///   0 = ordinary pchar, 1 = forces quotes, 2 = '/' (only "/*" forces quotes),
///   3 = non-ASCII (string must be valid UTF-8)
const QUOTE_CLASS: [256]u8 = blk: {
    var t: [256]u8 = @splat(0);
    for (0..0x20) |c| t[c] = 1;
    for (",()[]{}\"\\") |c| t[c] = 1;
    t['/'] = 2;
    for (0x80..0x100) |c| t[c] = 3;
    break :blk t;
};

/// Whether a string value must be written quoted (GRAMMAR `plain-string`
/// plus S7). `error.Utf8Error` when it is not valid UTF-8.
///
/// Quoted (CANONICAL C4) when: empty; leading/trailing space; contains a
/// control character, one of `, ( ) [ ] { } " \`, or `/*`; is exactly `_`,
/// `true`, `false`; is exactly a GRAMMAR `number` (`42`, `-1.5e3`; not `007`,
/// `+1`, `.5`, `5.`); starts with a BOM. Everything else — including
/// `@ : # ' / *` and interior spaces — stays bare.
fn needsQuote(s: []const u8) EncodeError!bool {
    if (s.len == 0) return true;
    var force = false;
    var high = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        switch (QUOTE_CLASS[s[i]]) {
            0 => {},
            1 => force = true,
            2 => {
                if (i + 1 < s.len and s[i + 1] == '*') force = true;
            },
            else => high = true,
        }
    }
    if (high) {
        if (!std.unicode.utf8ValidateSlice(s)) return error.Utf8Error;
        // A leading U+FEFF would be skipped as a BOM at document start.
        if (mem.startsWith(u8, s, "\u{FEFF}")) return true;
    }
    if (force) return true;
    if (s[0] == ' ' or s[s.len - 1] == ' ') return true;
    return switch (s[0]) {
        '_' => s.len == 1,
        't' => mem.eql(u8, s, "true"),
        'f' => mem.eql(u8, s, "false"),
        '-', '0'...'9' => isNumberToken(s),
        else => false,
    };
}

/// Exactly GRAMMAR `number` (`-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`),
/// for a non-empty `s`. Same language as `isNumberLiteral`; kept small so it
/// inlines into `needsQuote`.
fn isNumberToken(s: []const u8) bool {
    var i: usize = @intFromBool(s[0] == '-');
    if (i >= s.len) return false;
    if (s[i] == '0') {
        i += 1;
    } else if (s[i] >= '1' and s[i] <= '9') {
        while (i < s.len and s[i] >= '0' and s[i] <= '9') i += 1;
    } else return false;
    if (i < s.len and s[i] == '.') {
        i += 1;
        const f = i;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') i += 1;
        if (i == f) return false;
    }
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const e = i;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') i += 1;
        if (i == e) return false;
    }
    return i == s.len;
}

fn writeString(w: *Writer, s: []const u8) EncodeError!void {
    if (try needsQuote(s)) {
        try writeEscaped(w, s);
    } else {
        try w.appendToken(s);
    }
}

/// A plain map key additionally ends at its first `:` (S11), so a key
/// containing `:` is quoted.
fn writeMapKeyStr(w: *Writer, s: []const u8) EncodeError!void {
    if ((try needsQuote(s)) or mem.indexOfScalar(u8, s, ':') != null) {
        try writeEscaped(w, s);
    } else {
        try w.appendToken(s);
    }
}

/// Write a JSON quoted string. `s` must already be known to be valid UTF-8.
fn writeEscaped(w: *Writer, s: []const u8) Allocator.Error!void {
    try w.ensureUnusedCapacity(s.len + 2);
    try w.append('"');
    var start: usize = 0;
    while (start < s.len) {
        const next = simdFindEscape(s, start);
        if (next > start) try w.appendSlice(s[start..next]);
        if (next >= s.len) break;
        const b = s[next];
        switch (b) {
            '"' => try w.appendSlice("\\\""),
            '\\' => try w.appendSlice("\\\\"),
            '\n' => try w.appendSlice("\\n"),
            '\t' => try w.appendSlice("\\t"),
            '\r' => try w.appendSlice("\\r"),
            0x08 => try w.appendSlice("\\b"),
            0x0c => try w.appendSlice("\\f"),
            else => {
                const HEX = "0123456789abcdef";
                try w.appendSlice("\\u00");
                try w.append(HEX[b >> 4]);
                try w.append(HEX[b & 0xf]);
            },
        }
        start = next + 1;
    }
    try w.append('"');
}

fn writeFieldName(w: *Writer, name: []const u8) EncodeError!void {
    if (isBareFieldName(name)) return w.appendSlice(name);
    if (!std.unicode.utf8ValidateSlice(name)) return error.Utf8Error;
    try writeEscaped(w, name);
}

// ============================================================================
// Dynamic encode (std.json.Value)
//
// Objects need one structural binding that fits every value at a position
// (S8, CANONICAL C7 dynamic), so the encoder first folds all values of a
// position into a Shape (field names are the union, in first-seen order; a
// missing field is `_`), exactly like asun-js. This also applies to a
// `std.json.Value` inside a typed struct (merged across all rows). JSON
// objects are written as ASUN objects; ASUN maps have no JSON counterpart
// and are never produced here.
// ============================================================================

const ShapeKind = enum(u8) { null_, bool_, int, float, str, any, obj, arr };

const Shape = struct {
    kind: ShapeKind = .null_,
    names: std.ArrayList([]const u8) = .empty,
    kids: std.ArrayList(*Shape) = .empty,
    elem: ?*Shape = null,
};

fn dynScalarKind(v: std.json.Value) ?ShapeKind {
    return switch (v) {
        .null => .null_,
        .bool => .bool_,
        .integer => .int,
        .float => .float,
        .number_string => |s| if (isIntLiteral(s)) .int else .float,
        .string => .str,
        else => null,
    };
}

/// A `std.json.Value` at a position without a binding (an enum payload, a
/// tuple element, a plain top-level array) must not contain an object. `d`
/// brackets are open before it (C13).
fn checkUnbound(v: std.json.Value, d: u32) EncodeError!void {
    switch (v) {
        .object => return error.NoBinding,
        .array => |a| {
            if (d + 1 > MAX_DEPTH) return error.DepthLimit;
            for (a.items) |item| try checkUnbound(item, d + 1);
        },
        else => {},
    }
}

/// Merge `v` into the shape of its position (CANONICAL C7 dynamic): nulls
/// add nothing; objects merge field-wise. `col`: the position is a column
/// (an object field, S12), whose values must all have one kind (number,
/// string, boolean, object or array): any mix is `error.MixedColumn`.
/// Elsewhere (array elements) scalars merge into one hint only when they
/// agree (integers and floats together are floats) and any other mix of
/// kinds (object / array / scalar) is `error.InconsistentShape`. `depth`
/// brackets are open before `v` in the data (C13).
fn observe(a: Allocator, sh: *Shape, v: std.json.Value, depth: u32, col: bool) EncodeError!void {
    const mismatch: EncodeError = if (col) error.MixedColumn else error.InconsistentShape;
    if (dynScalarKind(v)) |k| {
        if (k == .null_) return;
        const cur = sh.kind;
        switch (cur) {
            .null_ => sh.kind = k,
            .bool_, .int, .float, .str => if (cur != k) {
                const numbers = (cur == .int and k == .float) or (cur == .float and k == .int);
                if (!numbers and col) return error.MixedColumn;
                sh.kind = if (numbers) .float else .any;
            },
            .any => {},
            .arr, .obj => return mismatch,
        }
        return;
    }
    if (depth + 1 > MAX_DEPTH) return error.DepthLimit;
    switch (v) {
        .array => |arr| {
            switch (sh.kind) {
                .null_ => {
                    sh.kind = .arr;
                    const e = try a.create(Shape);
                    e.* = .{};
                    sh.elem = e;
                },
                .arr => {},
                else => return mismatch,
            }
            for (arr.items) |item| try observe(a, sh.elem.?, item, depth + 1, false);
        },
        .object => |obj| {
            switch (sh.kind) {
                .null_ => sh.kind = .obj,
                .obj => {},
                else => return mismatch,
            }
            var it = obj.iterator();
            var i: usize = 0;
            while (it.next()) |e| : (i += 1) {
                const key = e.key_ptr.*;
                var idx: ?usize = null;
                if (i < sh.names.items.len and mem.eql(u8, sh.names.items[i], key)) {
                    idx = i;
                } else {
                    for (sh.names.items, 0..) |n, j| {
                        if (mem.eql(u8, n, key)) {
                            idx = j;
                            break;
                        }
                    }
                }
                const kid = if (idx) |j| sh.kids.items[j] else blk: {
                    const nk = try a.create(Shape);
                    nk.* = .{};
                    try sh.names.append(a, key);
                    try sh.kids.append(a, nk);
                    break :blk nk;
                };
                try observe(a, kid, e.value_ptr.*, depth + 1, true);
            }
        },
        else => unreachable,
    }
}

/// `d` brackets are open before the binding (C13).
fn writeShapeBinding(w: *Writer, sh: *const Shape, typed: bool, d: u32) EncodeError!void {
    switch (sh.kind) {
        .obj => try writeShapeSchema(w, sh, typed, d),
        .arr => {
            if (d + 1 > MAX_DEPTH) return error.DepthLimit;
            try w.append('[');
            try writeShapeBinding(w, sh.elem.?, typed, d + 1);
            try w.append(']');
        },
        .bool_ => if (typed) try w.appendSlice("bool"),
        .int => if (typed) try w.appendSlice("int"),
        .float => if (typed) try w.appendSlice("float"),
        .str => if (typed) try w.appendSlice("str"),
        .null_, .any => {},
    }
}

fn shapeHasBinding(sh: *const Shape, typed: bool) bool {
    return switch (sh.kind) {
        .obj, .arr => true,
        .bool_, .int, .float, .str => typed,
        .null_, .any => false,
    };
}

fn writeShapeSchema(w: *Writer, sh: *const Shape, typed: bool, d: u32) EncodeError!void {
    if (d + 1 > MAX_DEPTH) return error.DepthLimit;
    try w.append('{');
    for (sh.names.items, sh.kids.items, 0..) |name, kid, i| {
        if (i > 0) try w.append(',');
        try writeFieldName(w, name);
        if (shapeHasBinding(kid, typed)) {
            try w.append('@');
            try writeShapeBinding(w, kid, typed, d + 1);
        }
    }
    try w.append('}');
}

fn writeDynScalar(v: std.json.Value, w: *Writer) EncodeError!void {
    switch (v) {
        .null => try w.append('_'),
        .bool => |b| try w.appendToken(if (b) "true" else "false"),
        .integer => |i| try writeI64(w, i),
        .float => |f| try writeF64(w, f),
        .number_string => |s| {
            if (!isNumberLiteral(s)) return writeString(w, s);
            // std.json keeps integers beyond i64 and floats that overflow f64
            // as text. Integers are written as they are when every decoder
            // reads them exactly (S4); floats are parsed and written as
            // floats (C3), so an overflow is NonFiniteFloat.
            if (isIntLiteral(s)) {
                if (std.fmt.parseInt(i64, s, 10)) |_| {} else |_| {
                    _ = std.fmt.parseInt(u64, s, 10) catch return error.IntegerOutOfRange;
                }
                try w.appendSlice(s);
            } else {
                const f = std.fmt.parseFloat(f64, s) catch return error.NonFiniteFloat;
                try writeF64(w, f);
            }
        },
        .string => |s| try writeString(w, s),
        else => unreachable,
    }
}

/// Write `v` at a position described by `sh` (null: no binding).
fn writeDynShaped(v: std.json.Value, sh: ?*const Shape, w: *Writer) EncodeError!void {
    switch (v) {
        .array => |arr| {
            const elem: ?*const Shape = if (sh) |s| (if (s.kind == .arr) s.elem else null) else null;
            try w.append('[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try w.append(',');
                try writeDynShaped(item, elem, w);
            }
            try w.append(']');
        },
        .object => |obj| {
            const s = sh orelse return error.InconsistentShape;
            if (s.kind != .obj) return error.InconsistentShape;
            try w.append('(');
            for (s.names.items, s.kids.items, 0..) |name, kid, i| {
                if (i > 0) try w.append(',');
                if (obj.get(name)) |fv| {
                    try writeDynShaped(fv, kid, w);
                } else {
                    try w.append('_');
                }
            }
            try w.append(')');
        },
        else => try writeDynScalar(v, w),
    }
}

fn writeDynamicRoot(v: std.json.Value, w: *Writer, typed: bool) EncodeError!void {
    switch (v) {
        .object => {
            var arena_impl = std.heap.ArenaAllocator.init(w.gpa);
            defer arena_impl.deinit();
            var sh: Shape = .{};
            try observe(arena_impl.allocator(), &sh, v, 0, false);
            try writeShapeSchema(w, &sh, typed, 0);
            try w.append(':');
            try writeDynShaped(v, &sh, w);
        },
        .array => |arr| try writeDynamicArrayRoot(std.json.Value, arr.items, w, typed),
        else => try writeDynScalar(v, w),
    }
}

fn dynOf(comptime E: type, x: E) std.json.Value {
    if (E == std.json.Value) return x;
    return dynOf(PtrChild(E), x.*);
}

/// A top-level array of dynamic values (CANONICAL C10): `[]` when empty,
/// `[{schema}]:(row),...` when every element is an object (the schema merged
/// across the rows), otherwise a plain array, which has no binding and so
/// cannot hold an object anywhere (`error.NoBinding`).
fn writeDynamicArrayRoot(comptime E: type, items: []const E, w: *Writer, typed: bool) EncodeError!void {
    var all_objects = items.len > 0;
    for (items) |item| {
        if (dynOf(E, item) != .object) {
            all_objects = false;
            break;
        }
    }
    if (!all_objects) {
        for (items) |item| try checkUnbound(dynOf(E, item), 1);
        try w.append('[');
        for (items, 0..) |item, i| {
            if (i > 0) try w.append(',');
            try writeDynShaped(dynOf(E, item), null, w);
        }
        return w.append(']');
    }
    var arena_impl = std.heap.ArenaAllocator.init(w.gpa);
    defer arena_impl.deinit();
    const a = arena_impl.allocator();
    var sh: Shape = .{};
    for (items) |item| try observe(a, &sh, dynOf(E, item), 0, false);
    try w.append('[');
    try writeShapeSchema(w, &sh, typed, 1);
    try w.appendSlice("]:");
    for (items, 0..) |item, i| {
        if (i > 0) try w.append(',');
        try writeDynShaped(dynOf(E, item), &sh, w);
    }
}

/// A `std.json.Value` at a position without a binding (enum payload, tuple
/// element, element of a plain top-level array): it must not contain objects.
fn writeDynamicNested(v: std.json.Value, w: *Writer) EncodeError!void {
    try checkUnbound(v, 0);
    try writeDynShaped(v, null, w);
}

/// `int` = ["-"] ( "0" / %x31-39 *DIGIT )
fn isIntLiteral(s: []const u8) bool {
    var i: usize = 0;
    if (s.len > 0 and s[0] == '-') i = 1;
    if (i >= s.len) return false;
    if (s[i] == '0') return i + 1 == s.len;
    while (i < s.len) : (i += 1) {
        if (s[i] < '0' or s[i] > '9') return false;
    }
    return true;
}

/// GRAMMAR `number` (exactly the JSON number grammar).
fn isNumberLiteral(s: []const u8) bool {
    return numberLiteralLen(s, 0) == s.len and s.len > 0;
}

/// Length of the longest prefix of `s[start..]` that is a complete JSON
/// number, or 0. `frac_or_exp` (optional) reports whether it has a fraction
/// or exponent.
fn numberLiteralLenEx(s: []const u8, start: usize, frac_or_exp: ?*bool) usize {
    var i = start;
    if (i < s.len and s[i] == '-') i += 1;
    if (i >= s.len) return 0;
    if (s[i] == '0') {
        i += 1;
    } else if (s[i] >= '1' and s[i] <= '9') {
        while (i < s.len and s[i] >= '0' and s[i] <= '9') i += 1;
    } else return 0;
    var fe = false;
    if (i < s.len and s[i] == '.') {
        const f = i + 1;
        var j = f;
        while (j < s.len and s[j] >= '0' and s[j] <= '9') j += 1;
        if (j == f) return 0;
        i = j;
        fe = true;
    }
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        const e = j;
        while (j < s.len and s[j] >= '0' and s[j] <= '9') j += 1;
        if (j == e) return 0;
        i = j;
        fe = true;
    }
    if (frac_or_exp) |p| p.* = fe;
    return i - start;
}

fn numberLiteralLen(s: []const u8, start: usize) usize {
    return numberLiteralLenEx(s, start, null);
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

/// Reformat compact ASUN with smart indentation (CANONICAL C12: groups up to
/// 100 bytes stay on one line with `, ` between elements at every depth;
/// longer groups get one element per line; no trailing newline). A pure
/// function of the bytes, identical in every ASUN implementation.
pub fn prettyFormat(src: []const u8, allocator: Allocator) ![]const u8 {
    const n = src.len;
    if (n == 0) {
        const empty = try allocator.alloc(u8, 0);
        return empty;
    }

    // Matching bracket table (quoted strings and comments are skipped).
    const mat = try allocator.alloc(i64, n);
    defer allocator.free(mat);
    @memset(mat, -1);
    // Bracket stack: heap-backed, so arbitrarily deep documents cannot
    // overflow a fixed buffer.
    var stack: std.ArrayList(usize) = .empty;
    defer stack.deinit(allocator);
    var bi: usize = 0;
    while (bi < n) {
        switch (src[bi]) {
            '"', '/' => {
                const al = prettyAtomLen(src, bi);
                if (al > 0) {
                    bi += al;
                    continue;
                }
            },
            '{', '(', '[' => try stack.append(allocator, bi),
            '}', ')', ']' => {
                if (stack.pop()) |j| {
                    mat[j] = @intCast(bi);
                    mat[bi] = @intCast(j);
                }
            },
            else => {},
        }
        bi += 1;
    }

    var out = Writer.init(allocator);
    errdefer out.deinit();
    try out.ensureUnusedCapacity(n + n / 2 + 16);

    var state = PrettyState{ .src = src, .mat = mat, .out = &out, .pos = 0, .depth = 0 };
    try state.writeTop();
    return out.toOwnedSlice();
}

const PRETTY_MAX_WIDTH: usize = 100;

/// Length of the quoted string or `/* comment */` starting at `i`, else 0
/// (an unterminated one runs to the end).
fn prettyAtomLen(src: []const u8, i: usize) usize {
    const n = src.len;
    const c = src[i];
    if (c == '"') {
        var j = i + 1;
        while (j < n) {
            if (src[j] == '\\') {
                j += 2;
            } else if (src[j] == '"') {
                return j + 1 - i;
            } else {
                j += 1;
            }
        }
        return n - i;
    }
    if (c == '/' and i + 1 < n and src[i + 1] == '*') {
        var j = i + 2;
        while (j + 1 < n) : (j += 1) {
            if (src[j] == '*' and src[j + 1] == '/') return j + 2 - i;
        }
        return n - i;
    }
    return 0;
}

/// Bytes `writeInline` handles one at a time: brackets, `,`, and the
/// starts of quoted strings and comments.
const PRETTY_SPECIAL: [256]bool = blk: {
    var t: [256]bool = @splat(false);
    for ("\"/{}()[],") |c| t[c] = true;
    break :blk t;
};

fn isOpenBracket(c: u8) bool {
    return c == '{' or c == '(' or c == '[';
}

const PrettyState = struct {
    src: []const u8,
    mat: []const i64,
    out: *Writer,
    pos: usize,
    depth: usize,

    fn at(self: *const PrettyState, i: usize) ?u8 {
        return if (i < self.src.len) self.src[i] else null;
    }

    fn writeTop(self: *PrettyState) Allocator.Error!void {
        if (self.pos >= self.src.len) return;
        if (self.src[self.pos] == '[' and self.at(self.pos + 1) == '{') {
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
                const close = self.mat[self.pos];
                if (close >= 0 and close - @as(i64, @intCast(self.pos)) < PRETTY_MAX_WIDTH) {
                    const end: usize = @intCast(close + 1);
                    try self.writeInline(self.pos, end);
                    self.pos = end;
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
        const s = self.src;
        try self.out.append('[');
        self.pos += 1;
        try self.writeGroup();
        if (self.pos < s.len and s[self.pos] == ']') {
            try self.out.append(']');
            self.pos += 1;
        }
        if (self.pos < s.len and s[self.pos] == ':') {
            try self.out.append(':');
            self.pos += 1;
        }
        self.depth += 1;
        var first = true;
        while (self.pos < s.len) {
            if (s[self.pos] == ',') self.pos += 1;
            if (self.pos >= s.len) break;
            // Each row starts a line; zero rows leave `[{...}]:` alone (C12:
            // no trailing newline).
            try self.out.appendSlice(if (first) "\n" else ",\n");
            first = false;
            try self.writeIndent();
            const before = self.pos;
            try self.writeGroup();
            if (self.pos == before) {
                try self.out.append(s[self.pos]);
                self.pos += 1;
            }
        }
        // No trailing newline (C12).
        self.depth -= 1;
    }

    fn writeGroup(self: *PrettyState) Allocator.Error!void {
        const s = self.src;
        if (self.pos >= s.len) return;
        const ch = s[self.pos];
        if (!isOpenBracket(ch)) {
            try self.writeValue();
            return;
        }

        // Special: [{...}] array schema
        if (ch == '[' and self.at(self.pos + 1) == '{') {
            const cb = self.mat[self.pos + 1];
            const ck = self.mat[self.pos];
            if (cb >= 0 and ck >= 0 and cb + 1 == ck) {
                const close: usize = @intCast(ck);
                if (close - self.pos + 1 <= PRETTY_MAX_WIDTH) {
                    try self.writeInline(self.pos, close + 1);
                    self.pos = close + 1;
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

        const close_i = self.mat[self.pos];
        if (close_i < 0) {
            try self.out.append(ch);
            self.pos += 1;
            return;
        }
        const close: usize = @intCast(close_i);
        if (close - self.pos + 1 <= PRETTY_MAX_WIDTH) {
            try self.writeInline(self.pos, close + 1);
            self.pos = close + 1;
            return;
        }

        const close_ch = s[close];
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
            if (!first and s[self.pos] == ',') self.pos += 1;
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

    /// Copy ordinary bytes up to the next `PRETTY_SPECIAL` byte or `limit`.
    fn copyRun(self: *PrettyState, limit: usize) Allocator.Error!void {
        var j = self.pos;
        while (j < limit and !PRETTY_SPECIAL[self.src[j]]) j += 1;
        try self.out.appendSlice(self.src[self.pos..j]);
        self.pos = j;
    }

    fn writeElement(self: *PrettyState, boundary: usize) Allocator.Error!void {
        while (self.pos < boundary and self.src[self.pos] != ',') {
            const ch = self.src[self.pos];
            if (isOpenBracket(ch)) {
                try self.writeGroup();
            } else if ((ch == '"' or ch == '/') and prettyAtomLen(self.src, self.pos) > 0) {
                try self.writeAtom();
            } else if (PRETTY_SPECIAL[ch]) {
                try self.out.append(ch);
                self.pos += 1;
            } else {
                try self.copyRun(boundary);
            }
        }
    }

    fn writeValue(self: *PrettyState) Allocator.Error!void {
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == ',' or ch == ')' or ch == '}' or ch == ']') break;
            if ((ch == '"' or ch == '/') and prettyAtomLen(self.src, self.pos) > 0) {
                try self.writeAtom();
            } else if (PRETTY_SPECIAL[ch]) {
                try self.out.append(ch);
                self.pos += 1;
            } else {
                try self.copyRun(self.src.len);
            }
        }
    }

    fn writeAtom(self: *PrettyState) Allocator.Error!void {
        const end = self.pos + prettyAtomLen(self.src, self.pos);
        try self.out.appendSlice(self.src[self.pos..end]);
        self.pos = end;
    }

    /// One line: `, ` after every separating comma at every depth (C12).
    fn writeInline(self: *PrettyState, start: usize, end: usize) Allocator.Error!void {
        const s = self.src;
        // At most one space per input byte is added.
        try self.out.ensureUnusedCapacity(2 * (end - start));
        const buf = &self.out.buf;
        var depth: i64 = 0;
        var i = start;
        while (i < end) {
            var j = i;
            while (j < end and !PRETTY_SPECIAL[s[j]]) j += 1;
            buf.appendSliceAssumeCapacity(s[i..j]);
            i = j;
            if (i >= end) break;
            const ch = s[i];
            switch (ch) {
                '"', '/' => {
                    const al = @min(prettyAtomLen(s, i), end - i);
                    if (al > 0) {
                        buf.appendSliceAssumeCapacity(s[i .. i + al]);
                        i += al;
                        continue;
                    }
                },
                '{', '(', '[' => depth += 1,
                '}', ')', ']' => depth -= 1,
                else => {},
            }
            buf.appendAssumeCapacity(ch);
            if (ch == ',' and depth >= 1) buf.appendAssumeCapacity(' ');
            i += 1;
        }
    }

    fn writeIndent(self: *PrettyState) Allocator.Error!void {
        for (0..self.depth) |_| {
            try self.out.appendSlice("  ");
        }
    }
};

fn writeI64(w: *Writer, v: i64) Allocator.Error!void {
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

fn writeU64(w: *Writer, v: u64) Allocator.Error!void {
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
    try w.appendToken(tmp[i..20]);
}

/// A float at its own precision (CANONICAL C3).
fn writeFloat(comptime T: type, v: T, w: *Writer) EncodeError!void {
    if (T == f64) return writeF64(w, v);
    if (T == f32) return writeF32(w, v);
    return writeFloatSlow(T, v, w);
}

/// CANONICAL C3 for `f64`: the shortest round-trip digits; a plain decimal
/// for 1e-5 <= |x| < 1e16 (judged on those digits; an integral value gets
/// `.0`), else `D[.DDD]e[-]N`.
fn writeF64(w: *Writer, v: f64) EncodeError!void {
    // NaN / ±Infinity have no textual form (S4): encoders must reject them.
    if (!std.math.isFinite(v)) return error.NonFiniteFloat;
    // Preserve the sign of negative zero, which the integer fast-path below
    // would otherwise flatten to "0.0" (P1-4).
    if (v == 0.0 and std.math.signbit(v)) {
        try w.appendSlice("-0.0");
        return;
    }
    // Fast path: an integral |v| < 1e16 prints as `<int>.0`. Its shortest
    // digits are its integer digits: the ulp is at most 2 there, so no other
    // integer with as few digits rounds to it.
    if (v == @trunc(v) and @abs(v) < 1e16) {
        if (v < 0) {
            try w.append('-');
            try writeU64(w, @intFromFloat(-v));
        } else {
            try writeU64(w, @intFromFloat(v));
        }
        try w.appendSlice(".0");
        return;
    }
    const a = @abs(v);
    if (a >= 1e-5 and a < 1e14) {
        // Same text as the shortest round-trip form below, without Ryu.
        if (shortDecimal(a)) |sd| return writeShortDecimal(w, v < 0, sd);
    }
    var tmp: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{e}", .{v}) catch unreachable;
    try writeSciCanonical(w, s);
}

/// CANONICAL C3 for `f32`: the shortest digits that round-trip as `f32`
/// (`1.5e-7`, not `1.500000053056283e-7`), laid out like `writeF64`.
fn writeF32(w: *Writer, v: f32) EncodeError!void {
    if (!std.math.isFinite(v)) return error.NonFiniteFloat;
    if (v == 0.0 and std.math.signbit(v)) {
        try w.appendSlice("-0.0");
        return;
    }
    const a = @abs(v);
    // Below 2^24 the f32 ulp is at most 1: an integral value prints as its
    // integer digits.
    if (v == @trunc(v) and a < 0x1p24) {
        if (v < 0) try w.append('-');
        try writeU64(w, @intFromFloat(a));
        try w.appendSlice(".0");
        return;
    }
    if (a >= 1e-5) {
        if (shortDecimal32(a)) |sd| return writeShortDecimal(w, v < 0, sd);
    }
    var tmp: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{e}", .{v}) catch unreachable;
    try writeSciCanonical(w, s);
}

/// Other float types (f16, f80, f128): shortest digits at their precision.
fn writeFloatSlow(comptime T: type, v: T, w: *Writer) EncodeError!void {
    if (!std.math.isFinite(v)) return error.NonFiniteFloat;
    if (v == 0) return w.appendSlice(if (std.math.signbit(v)) "-0.0" else "0.0");
    var tmp: [96]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{e}", .{v}) catch unreachable;
    try writeSciCanonical(w, s);
}

/// `sci` is the `{e}` text of a nonzero float: its shortest round-trip
/// digits as `[-]D[.DDD]e[-]N`, which is already the C3 exponent form (no
/// `+`, no exponent zeros, no `.0` mantissa). Inside 1e-5 <= |x| < 1e16
/// (-5 <= N <= 15) it is written as a plain decimal instead.
fn writeSciCanonical(w: *Writer, sci: []const u8) Allocator.Error!void {
    const e_at = mem.indexOfScalar(u8, sci, 'e').?;
    const exp = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch unreachable;
    if (exp < -5 or exp > 15) return w.appendSlice(sci);
    var i: usize = 0;
    if (sci[0] == '-') {
        try w.append('-');
        i = 1;
    }
    var digits_buf: [48]u8 = undefined;
    var nd: usize = 0;
    for (sci[i..e_at]) |c| {
        if (c == '.') continue;
        digits_buf[nd] = c;
        nd += 1;
    }
    const d = digits_buf[0..nd];
    if (exp >= 0) {
        const ip: usize = @intCast(exp + 1);
        if (nd <= ip) {
            try w.appendSlice(d);
            for (0..ip - nd) |_| try w.append('0');
            try w.appendSlice(".0");
        } else {
            try w.appendSlice(d[0..ip]);
            try w.append('.');
            try w.appendSlice(d[ip..]);
        }
    } else {
        try w.appendSlice("0.");
        for (0..@as(usize, @intCast(-exp - 1))) |_| try w.append('0');
        try w.appendSlice(d);
    }
}

const ShortDec = struct { n: u64, k: usize };

/// `n / 10^k` as a plain decimal (`k` >= 1 fraction digits).
inline fn writeShortDecimal(w: *Writer, neg: bool, sd: ShortDec) Allocator.Error!void {
    if (neg) try w.append('-');
    var buf: [20]u8 = undefined;
    const digits = u64Digits(&buf, sd.n);
    const n = digits.len;
    if (n > sd.k) {
        try w.appendToken(digits[0 .. n - sd.k]);
        try w.append('.');
        try w.appendToken(digits[n - sd.k ..]);
    } else {
        try w.appendSlice("0.");
        for (0..sd.k - n) |_| try w.append('0');
        try w.appendToken(digits);
    }
}

/// Decimal digits of `v`, written at the end of `buf`.
fn u64Digits(buf: *[20]u8, v: u64) []const u8 {
    var i: usize = buf.len;
    var val = v;
    while (val >= 100) {
        const rem: usize = @intCast(val % 100);
        val /= 100;
        i -= 2;
        buf[i] = DEC_DIGITS[rem * 2];
        buf[i + 1] = DEC_DIGITS[rem * 2 + 1];
    }
    if (val >= 10) {
        const idx: usize = @intCast(val * 2);
        i -= 2;
        buf[i] = DEC_DIGITS[idx];
        buf[i + 1] = DEC_DIGITS[idx + 1];
    } else {
        i -= 1;
        buf[i] = @as(u8, @intCast(val)) + '0';
    }
    return buf[i..];
}

/// `a` (positive, finite, not an integer) as `n / 10^k` with the fewest
/// fraction digits k <= 8, if that decimal parses back to exactly `a`.
///
/// With n < 2^50 the search finds the minimal k: if some k-digit decimal
/// N/10^k rounds to `a`, then fl(a * 10^k) is within N * 2^-52 < 0.5 of N,
/// so rounding recovers N, and the division check (correctly rounded, both
/// operands exact) is what a decimal parser returns for that text. At that
/// magnitude adjacent k-digit decimals are farther apart than one ulp, so the
/// candidate is unique: it is the shortest round-trip form Ryu would print.
fn shortDecimal(a: f64) ?ShortDec {
    var k: usize = 1;
    while (k <= 8) : (k += 1) {
        const p = POW10[k];
        const r = @round(a * p);
        if (r >= 0x1p50) return null;
        if (r / p == a) return .{ .n = @intFromFloat(r), .k = k };
    }
    return null;
}

/// `shortDecimal` for an `f32` (positive, finite, not an integer): the
/// fewest fraction digits k <= 8 whose nearest decimal reads back as `a` in
/// f32. `a * 10^k` is exact in f64 (24 + 19 significant bits). While it is
/// below 2^23, adjacent k-digit decimals are farther apart than one f32 ulp,
/// so at most one of them rounds to `a` and it is the nearest one; the f64
/// quotient never lands on an f32 rounding midpoint (k <= 8), so casting it
/// to f32 is the correctly rounded f32 of the decimal.
fn shortDecimal32(a: f32) ?ShortDec {
    const x: f64 = a;
    var k: usize = 1;
    while (k <= 8) : (k += 1) {
        const p = POW10[k];
        const t = x * p;
        if (t >= 0x1p23) return null;
        const r = @round(t);
        if (@as(f32, @floatCast(r / p)) == a) return .{ .n = @intFromFloat(r), .k = k };
    }
    return null;
}

// ============================================================================
// Text Deserializer (decode)
// ============================================================================

/// Deepest bracket nesting of a document (CANONICAL C13): the decoder
/// rejects deeper input with error.MaxDepthExceeded (which also bounds its
/// recursion, P0-2) and the encoder refuses to produce it (error.DepthLimit).
const MAX_DEPTH = 128;

pub const DecodeError = error{
    OutOfMemory,
    /// Input ended inside a value.
    Eof,
    /// No value at all (only layout) — an empty document is not valid.
    EmptyDocument,
    /// A blank position: `(a,)`, `[,1]`, `[1,,3]` (there are no empty slots;
    /// null is `_`).
    EmptySlot,
    UnexpectedCharacter,
    /// More text after the top-level value.
    TrailingCharacters,
    /// The top-level form does not fit the target (e.g. `{schema}:` into a slice).
    InvalidFormat,
    ExpectedOpenBrace,
    ExpectedColon,
    ExpectedOpenParen,
    ExpectedOpenBracket,
    UnclosedString,
    UnclosedComment,
    UnclosedParen,
    UnclosedBracket,
    /// A tuple has more or fewer elements than its schema has fields (S1).
    FieldCountMismatch,
    /// Two fields with the same name in one schema (S6).
    DuplicateField,
    /// Two map entries with the same key (S11).
    DuplicateKey,
    /// A map key that is `_`, `true`, `false`, a float or empty (S11).
    InvalidMapKey,
    /// A map entry without `key:value` (S11).
    ExpectedMapEntry,
    /// An unknown binding (`@INT`, `@integer`, `@[float:int]`, ...).
    InvalidSchemaType,
    /// A value that does not satisfy its `@` binding, or a binding that does
    /// not fit the target type (S3).
    HintMismatch,
    InvalidNumber,
    InvalidBool,
    /// A bad or unknown escape, a lone surrogate, or `\` outside quotes (S5).
    InvalidEscape,
    /// A raw control character where the grammar forbids it.
    ControlCharacter,
    Utf8Error,
    /// The value does not fit the target type, or a float overflows to
    /// infinity (S4).
    Overflow,
    MaxDepthExceeded,
    /// `_` into a non-optional target.
    NullNotAllowed,
    /// An enum / union tag that the target type does not have.
    UnknownVariant,
    /// A field absent from the schema whose type has no default (enums,
    /// unions, pointers without a default value).
    MissingField,
    /// A map can never be the top-level form (S11).
    TopLevelMap,
    /// A column (one field declaration of a schema) whose non-null values
    /// change kind, e.g. `[{zip}]:(90210),(007)`: a number, then a string
    /// (S12).
    MixedColumn,
    /// A map without a key type whose keys resolve to both integers and
    /// strings, e.g. `[1:x,"1":y]` or `[a:1,1:2]` (S11).
    MixedKeys,
    /// A tuple that no schema gives fields to, decoded without a target
    /// type: `[(1,a)]`, `{t}:((1,a))` (S13).
    UnboundTuple,
};

// ---- Column kinds (S12) -------------------------------------------------------
//
// Every field declaration of a schema is a column: the non-null values that
// go through it, across every tuple that uses the declaration, keep the kind
// of the first one. Most targets fix the kind themselves (an integer target
// only takes numbers) and hinted slots are fixed by the hint, so state is
// kept only where a value of more than one kind would be accepted: dynamic
// values, and typed string / enum / union targets of unhinted slots.
// The state lives per decode call: on the schema parsed from this document,
// or (when the schema text is the type's own, see `skipKnownSchema`) in a
// stack array laid out from the type (`colSlots`).

const ColKind = enum(u8) { none, number, string, boolean, tuple, array, map };

// The column state handed to one value is an `anytype` whose type is
// decided at comptime, so a value without state costs nothing:
//   @TypeOf(null)  not a column (array element, map value, enum payload), or
//                  a column whose kind the target or a hint already fixes
//   *ColKind       the column of a string / enum / union / dynamic value
//   ?*ColKind      the same, decided per slot (a parsed slot may be hinted)
//   Layout(h)      a struct decoded under its type's own schema text: the
//                  `colSlots` state of its fields and of the structs below
//   SchemaCols     the fields of a struct decoded under a parsed schema

/// `open`: the struct types being expanded above (only kept below a
/// recursive type, where the type's schema text stops at a type already
/// being expanded: such a position has no binding, hence no columns).
fn Layout(comptime hinted: bool, comptime open: []const type) type {
    return struct {
        p: [*]ColKind,
        /// The schema text was the typed one: string slots carry `@str`.
        const str_hinted = hinted;
        const open_types = open;
    };
}

const SchemaCols = struct { k: [*]ColKind };

/// The slot of a leaf value, or null.
inline fn leafSlot(col: anytype) ?*ColKind {
    const C = @TypeOf(col);
    if (C == @TypeOf(null)) return null;
    if (C == *ColKind or C == ?*ColKind) return col;
    @compileError("ASUN: column state " ++ @typeName(C) ++ " at a leaf");
}

/// The struct types open below the struct `T` decoded with layout `C`.
/// An acyclic `T` reaches none of the types above it, so they are dropped
/// (one instantiation per type).
fn innerOpen(comptime C: type, comptime T: type) []const type {
    return comptime if (colCyclic(T)) withType(C.open_types, T) else &.{};
}

/// The state of a field of type `F` of the struct `T`, given the state `C`
/// of its tuple (the elements / values of a container field get the same
/// state as the field: a layout when they are structs, none otherwise).
/// `once`: the tuple is the document's root object, whose own slots are
/// visited once and so cannot change kind.
fn FieldCol(comptime C: type, comptime T: type, comptime F: type, comptime once: bool) type {
    comptime {
        if (C == @TypeOf(null)) return @TypeOf(null);
        if (C == SchemaCols) return if (colLeaf(F) and !once) ?*ColKind else @TypeOf(null);
        if (colLeaf(F)) return if (once or (C.str_hinted and isStringLeaf(F))) @TypeOf(null) else *ColKind;
        const inner = innerOpen(C, T);
        if (nestedColSlots(F, inner) > 0) return Layout(C.str_hinted, inner);
        return @TypeOf(null);
    }
}

/// The state of field `fi` (type `F`) of `T`, read from schema slot `si`.
inline fn fieldCol(comptime T: type, comptime fi: usize, comptime F: type, sc: ?*Schema, si: usize, cols: anytype, comptime once: bool) FieldCol(@TypeOf(cols), T, F, once) {
    const C = @TypeOf(cols);
    const R = FieldCol(C, T, F, once);
    if (R == @TypeOf(null)) return null;
    // A hint fixes the kind (S12).
    if (C == SchemaCols) return if (sc.?.types[si] == .any) &cols.k[si] else null;
    const off = comptime colOffset(T, C.open_types, fi);
    if (R == *ColKind) return &cols.p[off];
    return .{ .p = cols.p + off };
}

/// The state of the fields of `T` under a parsed schema.
fn SchemaColsOf(comptime T: type, comptime once: bool) type {
    return if (once or !hasColLeafField(T)) @TypeOf(null) else SchemaCols;
}

/// `kind` `.none` is a null value, allowed in every column.
inline fn checkColumn(slot: *ColKind, kind: ColKind) DecodeError!void {
    if (slot.* == kind) return;
    if (slot.* == .none) {
        slot.* = kind;
        return;
    }
    if (kind == .none) return;
    return error.MixedColumn;
}

/// First bytes of an element that is not necessarily a string (S2): a
/// number, `true`, `false`, `_`, or `[` (an array or `[Name]`).
const SCALAR_START: [256]u8 = blk: {
    var t: [256]u8 = @splat(0);
    for ("-0123456789tf_[") |c| t[c] = 1;
    break :blk t;
};

/// The kind an element starting with this byte has, or 0xff when the byte
/// alone does not decide it (never equal to a column's state).
const FIRST_KIND: [256]u8 = blk: {
    var t: [256]u8 = @splat(@backingInt(ColKind.string));
    for ("-0123456789tf_") |c| t[c] = 0xff;
    t['['] = @backingInt(ColKind.array);
    break :blk t;
};

fn dynKind(v: std.json.Value) ColKind {
    return switch (v) {
        .null => .none,
        .bool => .boolean,
        .integer, .float, .number_string => .number,
        .string => .string,
        .array => .array,
        .object => .tuple,
    };
}

/// S11: all keys of a map without a key type resolve like its first key.
inline fn checkKeyType(first: *KeyTy, kt: KeyTy) DecodeError!void {
    if (first.* == kt) return;
    if (first.* == .any) {
        first.* = kt;
        return;
    }
    return error.MixedKeys;
}

/// A field of type `T` accepts values of more than one kind (S2: a string
/// target takes any bare token's text; an enum or union takes `Name` or
/// `[Name,...]`; a dynamic value takes anything), so its column needs state.
fn colLeaf(comptime T: type) bool {
    comptime {
        return switch (kindOf(T)) {
            .string, .enum_, .union_, .dynamic => true,
            .optional => colLeaf(OptChild(T)),
            .one_ptr => colLeaf(PtrChild(T)),
            else => false,
        };
    }
}

/// The struct types below `T` (through optionals, pointers, slices and map
/// values) reach `T` or another struct type on the path again.
fn colCyclic(comptime T: type) bool {
    return comptime colCyclicIn(T, &.{});
}

fn colCyclicIn(comptime T: type, comptime path: []const type) bool {
    comptime {
        @setEvalBranchQuota(100_000);
        return switch (kindOf(T)) {
            .optional => colCyclicIn(OptChild(T), path),
            .one_ptr => colCyclicIn(PtrChild(T), path),
            .slice => colCyclicIn(SliceChild(T), path),
            .map => colCyclicIn(MapValue(T), path),
            .record => blk: {
                if (inTypes(T, path)) break :blk true;
                for (structFields(T)) |f| {
                    if (colCyclicIn(f.type, path ++ &[_]type{T})) break :blk true;
                }
                break :blk false;
            },
            else => false,
        };
    }
}

/// Column state slots of the struct `T` decoded under its own comptime
/// schema text, below the struct types `open`: one per field that is a
/// `colLeaf`, plus the layouts of the structs nested below its fields (their
/// declarations are distinct columns). Like the schema text (`bindingText`),
/// a struct type already open has no binding there, so no slots.
fn colSlots(comptime T: type, comptime open: []const type) usize {
    comptime {
        @setEvalBranchQuota(100_000);
        if (inTypes(T, open)) return 0;
        const inner = withType(open, T);
        var n: usize = 0;
        for (structFields(T)) |f| n += fieldColSlots(f.type, inner);
        return n;
    }
}

fn fieldColSlots(comptime F: type, comptime inner: []const type) usize {
    return comptime if (colLeaf(F)) 1 else nestedColSlots(F, inner);
}

/// Slots of the struct a field of type `F` holds (directly, or as the
/// elements / values of its arrays and maps), 0 if none.
fn nestedColSlots(comptime F: type, comptime inner: []const type) usize {
    comptime {
        return switch (kindOf(F)) {
            .optional => nestedColSlots(OptChild(F), inner),
            .one_ptr => nestedColSlots(PtrChild(F), inner),
            .slice => nestedColSlots(SliceChild(F), inner),
            .map => nestedColSlots(MapValue(F), inner),
            .record => colSlots(F, inner),
            else => 0,
        };
    }
}

/// Some field of `T` is a `colLeaf` (needs column state of its own).
fn hasColLeafField(comptime T: type) bool {
    comptime {
        for (structFields(T)) |f| {
            if (colLeaf(f.type)) return true;
        }
        return false;
    }
}

/// Some field of the root struct `T` holds structs with column state (the
/// root object's own slots are visited once; only these need the layout).
fn nestedSlotsBelow(comptime T: type) bool {
    comptime {
        for (structFields(T)) |f| {
            if (!colLeaf(f.type) and nestedColSlots(f.type, &.{T}) > 0) return true;
        }
        return false;
    }
}

/// First slot of field `i` of `T` (below `open`) in its `colSlots` layout.
fn colOffset(comptime T: type, comptime open: []const type, comptime i: usize) usize {
    comptime {
        const inner = withType(open, T);
        var n: usize = 0;
        for (structFields(T)[0..i]) |f| n += fieldColSlots(f.type, inner);
        return n;
    }
}

fn isStringLeaf(comptime T: type) bool {
    comptime {
        return switch (kindOf(T)) {
            .string => true,
            .optional => isStringLeaf(OptChild(T)),
            .one_ptr => isStringLeaf(PtrChild(T)),
            else => false,
        };
    }
}

// ---- Schema bindings, as parsed from the text --------------------------------

const KeyTy = enum(u8) { any, str, int };

/// The binding of one schema slot (GRAMMAR `binding`); `.any` when unbound.
const Ty = union(enum) {
    any,
    int,
    float,
    str,
    bool,
    obj: *Schema,
    arr: *const Ty,
    map: MapTy,
};

const MapTy = struct { key: KeyTy, val: *const Ty };

const ty_any: Ty = .any;

const Schema = struct {
    names: []const []const u8,
    types: []const Ty,
    /// Cached mapping from schema slots to the fields of one Zig struct type
    /// (computed once per schema and target type, not once per row).
    plan_owner: usize = 0,
    plan: []const i16 = &.{},
    plan_identity: bool = false,
    /// S12 column state, one per slot; allocated on first use. The schema
    /// is parsed from (and lives for) one decode call.
    kinds: []ColKind = &.{},
};

fn TypeIdHolder(comptime T: type) type {
    return struct {
        const Target = T;
        var byte: u8 = 0;
    };
}

/// A process-unique address per type, used as a cache key.
fn typeId(comptime T: type) usize {
    return @intFromPtr(&TypeIdHolder(T).byte);
}

pub fn DecodedZerocopy(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        value: T,

        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
        }
    };
}

/// Decode `input` into `T`. Strings, slices and maps in the result are
/// allocated with `allocator`; release them with `freeDecoded(T, value, allocator)`.
pub fn decode(comptime T: type, input: []const u8, allocator: Allocator) DecodeError!T {
    var scratch_arena = std.heap.ArenaAllocator.init(allocator);
    defer scratch_arena.deinit();
    // Schemas and plans of small documents fit on the stack; the arena is
    // only touched when they do not.
    var buf: [2048]u8 = undefined;
    var scratch = std.heap.BufferFirstAllocator.init(&buf, scratch_arena.allocator());
    return decodeWithOptions(T, input, allocator, scratch.allocator(), false);
}

/// Decode `input` into `T` with all allocations in an arena; unescaped
/// strings borrow from `input`, which must outlive the result.
pub fn decodeZerocopy(comptime T: type, input: []const u8, allocator: Allocator) DecodeError!DecodedZerocopy(T) {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const value = try decodeWithOptions(T, input, arena.allocator(), arena.allocator(), true);
    return .{ .arena = arena, .value = value };
}

fn decodeWithOptions(
    comptime T: type,
    input: []const u8,
    allocator: Allocator,
    scratch: Allocator,
    zero_copy: bool,
) DecodeError!T {
    var p = Parser{ .src = input, .alloc = allocator, .scratch = scratch, .zero_copy = zero_copy };
    // S10: a decoder skips a single leading U+FEFF.
    if (mem.startsWith(u8, input, "\u{FEFF}")) p.pos = 3;
    try p.skipLayout();
    if (p.pos >= input.len) return error.EmptyDocument;
    const result = try p.decodeRoot(T);
    errdefer if (!zero_copy) freeDecoded(T, result, allocator);
    try p.skipLayout();
    if (p.pos < input.len) return error.TrailingCharacters;
    return result;
}

/// Index of the first byte of `chunk` whose PLAIN_CLASS is not PC_PLAIN
/// (controls, non-ASCII, `, ( ) [ ] { } " / \\ :`), or LANES if none.
/// The lane mask is read as two u64 halves instead of a 16-bit movemask,
/// which has no single-instruction form on AArch64.
inline fn plainStopIndex(chunk: SimdVec) usize {
    const ones = simdSplat(0xff);
    const zeros = simdSplat(0);
    // c < 0x20 or c >= 0x80, in one unsigned compare.
    var m: SimdVec = @select(u8, (chunk -% simdSplat(0x20)) > simdSplat(0x5f), ones, zeros);
    inline for (",()[]{}\"/\\:") |c| m |= @select(u8, chunk == simdSplat(c), ones, zeros);
    const halves: [2]u64 = @bitCast(m);
    const big = comptime @import("builtin").cpu.arch.endian() == .big;
    inline for (halves, 0..) |h, k| {
        if (h != 0) return k * 8 + (if (big) @clz(h) else @ctz(h)) / 8;
    }
    return LANES;
}

/// Exact powers of ten for the float fast path (all exact in f64; up to
/// 1e10 in f32, the largest the f32 path uses).
const POW10 = [_]f64{ 1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22 };

/// Byte classes for scanning a plain (unquoted) token.
const PC_PLAIN = 0;
const PC_STOP = 1; // , ( ) [ ] { } "
const PC_SLASH = 2; // "/*" opens a comment
const PC_HIGH = 3; // non-ASCII: validate UTF-8
const PC_BACKSLASH = 4; // never allowed outside quotes (S5)
const PC_COLON = 5; // ends a plain map key
const PC_NEWLINE = 6; // CR / LF: layout after the token
const PC_CTRL = 7; // other control characters: error
const PC_TAB = 8; // allowed between words

const PLAIN_CLASS: [256]u8 = blk: {
    var t: [256]u8 = @splat(PC_PLAIN);
    for (0..0x20) |c| t[c] = PC_CTRL;
    t['\t'] = PC_TAB;
    t['\n'] = PC_NEWLINE;
    t['\r'] = PC_NEWLINE;
    for (",()[]{}\"") |c| t[c] = PC_STOP;
    t['/'] = PC_SLASH;
    t['\\'] = PC_BACKSLASH;
    t[':'] = PC_COLON;
    for (0x80..0x100) |c| t[c] = PC_HIGH;
    break :blk t;
};

fn isNameChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}

fn hexVal(c: u8) ?u16 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Exactly four hex digits at `s[at..]` (std.fmt.parseInt would also accept
/// a sign or `_` separators).
fn hex4(s: []const u8, at: usize) ?u16 {
    if (at + 4 > s.len) return null;
    var v: u16 = 0;
    for (s[at .. at + 4]) |c| v = (v << 4) | (hexVal(c) orelse return null);
    return v;
}

/// Decode a \uXXXX escape whose 4 hex digits start at `input[at]` (the leading
/// "\u" is already consumed). Combines a high surrogate (0xD800-0xDBFF) with an
/// immediately following "\uXXXX" low surrogate (0xDC00-0xDFFF) into a single
/// astral code point; rejects lone/unpaired surrogates and bad hex rather than
/// emitting broken UTF-8 (P2-7, S5). Returns the UTF-8 bytes and how many input
/// bytes were consumed *after* `at` (4, or 10 when a pair was combined).
const UnicodeEscape = struct { buf: [4]u8, len: usize, consumed: usize };

fn decodeUnicodeEscape(input: []const u8, at: usize) DecodeError!UnicodeEscape {
    const hi = hex4(input, at) orelse return error.InvalidEscape;
    var cp: u21 = hi;
    var consumed: usize = 4;
    if (hi >= 0xD800 and hi <= 0xDBFF) {
        const lo_at = at + 4;
        if (lo_at + 2 > input.len or input[lo_at] != '\\' or input[lo_at + 1] != 'u') {
            return error.InvalidEscape;
        }
        const lo = hex4(input, lo_at + 2) orelse return error.InvalidEscape;
        if (lo < 0xDC00 or lo > 0xDFFF) return error.InvalidEscape;
        cp = 0x10000 + (@as(u21, hi - 0xD800) << 10) + (lo - 0xDC00);
        consumed = 10;
    } else if (hi >= 0xDC00 and hi <= 0xDFFF) {
        return error.InvalidEscape;
    }
    var res = UnicodeEscape{ .buf = undefined, .len = 0, .consumed = consumed };
    res.len = std.unicode.utf8Encode(cp, &res.buf) catch return error.InvalidEscape;
    return res;
}

fn initMap(comptime M: type, a: Allocator) M {
    if (comptime isManagedMap(M)) return M.init(a);
    return .empty;
}

fn deinitMap(comptime M: type, m: *M, a: Allocator) void {
    if (comptime isManagedMap(M)) {
        m.deinit();
    } else {
        m.deinit(a);
    }
}

const Parser = struct {
    src: []const u8,
    pos: usize = 0,
    /// Owns the decoded value.
    alloc: Allocator,
    /// Per-decode temporaries (schemas, skipped values); freed after decode.
    scratch: Allocator,
    /// Strings may borrow from `src`, and `alloc` is an arena (nothing is
    /// freed individually).
    zero_copy: bool,
    depth: u32 = 0,
    /// The root schema text was the type's typed text (`skipKnownSchema`):
    /// every string slot carries `@str`, so string columns need no state.
    known_hinted: bool = false,
    /// Inside `skipValue`: an unbound tuple of a field the target lacks is
    /// accepted (S8 leniency of typed decoders) rather than rejected (S13).
    skipping: bool = false,

    inline fn peek(self: *const Parser) ?u8 {
        return if (self.pos < self.src.len) self.src[self.pos] else null;
    }

    inline fn enter(self: *Parser) DecodeError!void {
        self.depth += 1;
        if (self.depth > MAX_DEPTH) return error.MaxDepthExceeded;
    }

    inline fn leave(self: *Parser) void {
        self.depth -= 1;
    }

    // ---- Layout -------------------------------------------------------------

    /// Skip `ows`: SP, HTAB, CR, LF and `/* ... */` comments (not nestable).
    inline fn skipLayout(self: *Parser) DecodeError!void {
        if (self.pos < self.src.len) {
            switch (self.src[self.pos]) {
                ' ', '\t', '\n', '\r', '/' => return self.skipLayoutSlow(),
                else => {},
            }
        }
    }

    fn skipLayoutSlow(self: *Parser) DecodeError!void {
        const s = self.src;
        while (self.pos < s.len) {
            switch (s[self.pos]) {
                ' ', '\t', '\n', '\r' => self.pos += 1,
                '/' => {
                    if (self.pos + 1 < s.len and s[self.pos + 1] == '*') {
                        const end = mem.indexOfPos(u8, s, self.pos + 2, "*/") orelse {
                            self.pos = s.len;
                            return error.UnclosedComment;
                        };
                        self.pos = end + 2;
                    } else return;
                },
                else => return,
            }
        }
    }

    /// Position after the layout starting at `start` (an unclosed comment is
    /// left in place).
    fn layoutEnd(self: *const Parser, start: usize) usize {
        const s = self.src;
        var p = start;
        while (p < s.len) {
            switch (s[p]) {
                ' ', '\t', '\n', '\r' => p += 1,
                '/' => {
                    if (p + 1 < s.len and s[p + 1] == '*') {
                        const end = mem.indexOfPos(u8, s, p + 2, "*/") orelse return p;
                        p = end + 2;
                    } else return p;
                },
                else => return p,
            }
        }
        return p;
    }

    /// After optional layout at `p`, the slot ends (`,` `)` `]`, end of input,
    /// or `:` after a map key).
    fn slotEndsAt(self: *const Parser, p: usize, comptime key: bool) bool {
        const q = self.layoutEnd(p);
        if (q >= self.src.len) return true;
        return switch (self.src[q]) {
            ',', ')', ']' => true,
            ':' => key,
            else => false,
        };
    }

    /// A token starting at `pos` ends at `p` (it is the whole token).
    inline fn tokenEndsAt(self: *const Parser, p: usize, comptime key: bool) bool {
        if (p >= self.src.len) return true;
        return switch (self.src[p]) {
            ',', ')', ']' => true,
            ':' => key,
            ' ', '\t', '\r', '\n', '/' => self.slotEndsAt(p, key),
            else => false,
        };
    }

    /// The cursor is on a `_` that is a whole token (null).
    inline fn atNullToken(self: *const Parser) bool {
        return self.pos < self.src.len and self.src[self.pos] == '_' and self.tokenEndsAt(self.pos + 1, false);
    }

    /// Skip layout before an element; a blank position is an error.
    inline fn beginElement(self: *Parser) DecodeError!void {
        try self.skipLayout();
        if (self.pos >= self.src.len) return error.Eof;
        switch (self.src[self.pos]) {
            ',', ')', ']' => return error.EmptySlot,
            else => {},
        }
    }

    fn unclosed(comptime closer: u8) DecodeError {
        return if (closer == ')') error.UnclosedParen else error.UnclosedBracket;
    }

    /// After an element of a variable-length list closed by `closer`: `true`
    /// when the list ended. The next element (if any) must not be blank.
    inline fn listNext(self: *Parser, comptime closer: u8) DecodeError!bool {
        try self.skipLayout();
        if (self.pos >= self.src.len) return unclosed(closer);
        const c = self.src[self.pos];
        if (c == ',') {
            self.pos += 1;
            return false;
        }
        if (c == closer) {
            self.pos += 1;
            return true;
        }
        return error.UnexpectedCharacter;
    }

    /// Before slot 0 of a fixed-width group with at least one slot: `()` /
    /// `[]` is zero elements (S1), not one blank one.
    inline fn firstSlot(self: *Parser, comptime closer: u8) DecodeError!void {
        try self.skipLayout();
        if (self.pos < self.src.len and self.src[self.pos] == closer) return error.FieldCountMismatch;
    }

    /// Before slot i > 0 of a fixed-width group.
    inline fn slotComma(self: *Parser, comptime closer: u8) DecodeError!void {
        if (self.pos < self.src.len and self.src[self.pos] == ',') {
            self.pos += 1;
            return;
        }
        try self.skipLayout();
        if (self.pos >= self.src.len) return unclosed(closer);
        const c = self.src[self.pos];
        if (c == ',') {
            self.pos += 1;
            return;
        }
        if (c == closer) return error.FieldCountMismatch;
        return error.UnexpectedCharacter;
    }

    /// Close a fixed-width group: more elements than slots is an error (S1).
    inline fn groupClose(self: *Parser, comptime closer: u8) DecodeError!void {
        if (self.pos < self.src.len and self.src[self.pos] == closer) {
            self.pos += 1;
            return;
        }
        try self.skipLayout();
        if (self.pos >= self.src.len) return unclosed(closer);
        const c = self.src[self.pos];
        if (c == closer) {
            self.pos += 1;
            return;
        }
        if (c == ',') return error.FieldCountMismatch;
        return error.UnexpectedCharacter;
    }

    // ---- Tokens ---------------------------------------------------------------

    /// Scan a plain token at `pos` (layout already skipped): up to a
    /// structural character, a newline, `/*`, or (for a map key) `:`. Trailing
    /// SP/HTAB are layout, not content. May return an empty slice.
    fn scanPlain(self: *Parser, comptime key: bool) DecodeError![]const u8 {
        const s = self.src;
        const start = self.pos;
        var i = start;
        var high = false;
        while (i < s.len) : (i += 1) {
            // Skip runs of ordinary bytes 16 at a time; the switch below
            // handles the first byte that is not one.
            while (i + LANES <= s.len) {
                const k = plainStopIndex(simdLoad(s.ptr + i));
                i += k;
                if (k < LANES) break;
            }
            if (i >= s.len) break;
            switch (PLAIN_CLASS[s[i]]) {
                PC_PLAIN, PC_TAB => {},
                PC_STOP, PC_NEWLINE => break,
                PC_SLASH => {
                    if (i + 1 < s.len and s[i + 1] == '*') break;
                },
                PC_HIGH => high = true,
                PC_COLON => {
                    if (key) break;
                },
                PC_BACKSLASH => {
                    self.pos = i;
                    return error.InvalidEscape;
                },
                else => {
                    self.pos = i;
                    return error.ControlCharacter;
                },
            }
        }
        self.pos = i;
        var end = i;
        while (end > start and (s[end - 1] == ' ' or s[end - 1] == '\t')) end -= 1;
        const tok = s[start..end];
        if (high and !std.unicode.utf8ValidateSlice(tok)) return error.Utf8Error;
        return tok;
    }

    /// Parse a quoted string (cursor on the opening quote). The content is
    /// borrowed from the input when `borrow` and it has no escapes; otherwise
    /// it is allocated with `a` (an empty string is never allocated).
    fn parseQuoted(self: *Parser, a: Allocator, borrow: bool) DecodeError![]const u8 {
        const s = self.src;
        const start = self.pos + 1;
        var i = start;
        var high = false;
        while (i < s.len) : (i += 1) {
            const c = s[i];
            if (c == '"' or c == '\\' or c < 0x20) break;
            if (c >= 0x80) high = true;
        }
        if (i >= s.len) return error.UnclosedString;
        if (s[i] == '"') {
            const content = s[start..i];
            if (high and !std.unicode.utf8ValidateSlice(content)) return error.Utf8Error;
            self.pos = i + 1;
            if (borrow or content.len == 0) return content;
            return a.dupe(u8, content);
        }
        if (s[i] != '\\') return error.ControlCharacter;

        // Slow path: at least one escape.
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(a);
        try buf.ensureTotalCapacity(a, (i - start) + 16);
        buf.appendSliceAssumeCapacity(s[start..i]);
        var run = i;
        while (true) {
            if (i >= s.len) return error.UnclosedString;
            const c = s[i];
            if (c == '"') {
                try buf.appendSlice(a, s[run..i]);
                break;
            }
            if (c < 0x20) return error.ControlCharacter;
            if (c >= 0x80) high = true;
            if (c != '\\') {
                i += 1;
                continue;
            }
            try buf.appendSlice(a, s[run..i]);
            if (i + 1 >= s.len) return error.UnclosedString;
            const esc = s[i + 1];
            i += 2;
            switch (esc) {
                '"' => try buf.append(a, '"'),
                '\\' => try buf.append(a, '\\'),
                '/' => try buf.append(a, '/'),
                'b' => try buf.append(a, 0x08),
                'f' => try buf.append(a, 0x0c),
                'n' => try buf.append(a, '\n'),
                'r' => try buf.append(a, '\r'),
                't' => try buf.append(a, '\t'),
                'u' => {
                    const u = try decodeUnicodeEscape(s, i);
                    try buf.appendSlice(a, u.buf[0..u.len]);
                    i += u.consumed;
                },
                else => return error.InvalidEscape,
            }
            run = i;
        }
        self.pos = i + 1;
        if (high and !std.unicode.utf8ValidateSlice(buf.items)) return error.Utf8Error;
        if (buf.items.len == 0) {
            buf.deinit(a);
            return "";
        }
        return buf.toOwnedSlice(a);
    }

    /// A string slot (after `beginElement`): quoted, or a plain token taken
    /// as its text (S2/S3). `_` is null, which a string target rejects.
    fn parseStringValue(self: *Parser, a: Allocator, borrow: bool) DecodeError![]const u8 {
        if (self.src[self.pos] == '"') return self.parseQuoted(a, borrow);
        const tok = try self.scanPlain(false);
        if (tok.len == 0) return error.UnexpectedCharacter;
        if (tok.len == 1 and tok[0] == '_') return error.NullNotAllowed;
        if (borrow) return tok;
        return a.dupe(u8, tok);
    }

    /// S12: the S2 kind of the unhinted element at the cursor (after
    /// `beginElement`), read without consuming it, must be the column's.
    /// One table lookup settles the common case (the column's kind already
    /// set and the first byte deciding the kind).
    inline fn checkScalarColumn(self: *const Parser, slot: *ColKind) DecodeError!void {
        if (FIRST_KIND[self.src[self.pos]] == @backingInt(slot.*)) return;
        return self.checkScalarColumnSlow(slot);
    }

    noinline fn checkScalarColumnSlow(self: *const Parser, slot: *ColKind) DecodeError!void {
        const c = self.src[self.pos];
        const kind: ColKind = if (SCALAR_START[c] == 0) .string else if (c == '[') .array else self.peekBareKind();
        return checkColumn(slot, kind);
    }

    fn peekBareKind(self: *const Parser) ColKind {
        const s = self.src;
        const p = self.pos;
        switch (s[p]) {
            '-', '0'...'9' => {
                const n = numberLiteralLen(s, p);
                return if (n > 0 and self.tokenEndsAt(p + n, false)) .number else .string;
            },
            't' => return if (mem.startsWith(u8, s[p..], "true") and self.tokenEndsAt(p + 4, false)) .boolean else .string,
            'f' => return if (mem.startsWith(u8, s[p..], "false") and self.tokenEndsAt(p + 5, false)) .boolean else .string,
            '_' => return if (self.tokenEndsAt(p + 1, false)) .none else .string,
            else => return .string,
        }
    }

    /// The column state of the slots of `sc` (allocated on first use).
    inline fn schemaKinds(self: *Parser, sc: *Schema) DecodeError![*]ColKind {
        if (sc.kinds.len != sc.names.len) try self.allocKinds(sc);
        return sc.kinds.ptr;
    }

    noinline fn allocKinds(self: *Parser, sc: *Schema) DecodeError!void {
        const k = try self.scratch.alloc(ColKind, sc.names.len);
        @memset(k, .none);
        sc.kinds = k;
    }

    inline fn schemaCols(self: *Parser, comptime T: type, sc: *Schema, comptime once: bool) DecodeError!SchemaColsOf(T, once) {
        if (SchemaColsOf(T, once) == @TypeOf(null)) return null;
        return .{ .k = try self.schemaKinds(sc) };
    }

    /// Own a token borrowed from the input (or from scratch in zero-copy mode).
    inline fn own(self: *Parser, s: []const u8) DecodeError![]const u8 {
        if (self.zero_copy or s.len == 0) return s;
        return self.alloc.dupe(u8, s);
    }

    /// An integer literal token at `pos` (layout skipped, not blank).
    fn parseIntToken(self: *Parser, comptime T: type, comptime key: bool) DecodeError!T {
        const s = self.src;
        var i = self.pos;
        const neg = s[i] == '-';
        if (neg) i += 1;
        if (i >= s.len or s[i] < '0' or s[i] > '9') return self.notAScalar(error.InvalidNumber);
        const bits = @typeInfo(T).int.bits;
        const Mag = if (bits > 64) u128 else u64;
        var mag: Mag = 0;
        if (s[i] == '0') {
            i += 1;
        } else {
            while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
                const m1 = @mulWithOverflow(mag, 10);
                const m2 = @addWithOverflow(m1[0], @as(Mag, s[i] - '0'));
                if (m1[1] != 0 or m2[1] != 0) return error.Overflow;
                mag = m2[0];
            }
        }
        // The literal must be the whole token: `007`, `1.5`, `1e3`, `42abc`
        // and `4 2` are not integers.
        if (!self.tokenEndsAt(i, key)) return error.InvalidNumber;
        self.pos = i;
        const Wide = @Int(.signed, @bitSizeOf(Mag) + 1);
        const v: Wide = if (neg) -@as(Wide, mag) else @as(Wide, mag);
        return std.math.cast(T, v) orelse error.Overflow;
    }

    /// A number literal token at `pos` into a float target. `int_only`: an
    /// `@int` hint, so a fraction or exponent is a hint violation.
    ///
    /// One pass validates the JSON number grammar and accumulates the
    /// decimal significand. When it is exact in T and the power of ten is
    /// too (Clinger's fast path: <= 2^53 and 10^±22 for f64), a single
    /// multiply or divide is correctly rounded; everything else goes to
    /// std.fmt.parseFloat.
    fn parseFloatToken(self: *Parser, comptime T: type, int_only: bool) DecodeError!T {
        const s = self.src;
        const start = self.pos;
        var i = start;
        const neg = i < s.len and s[i] == '-';
        if (neg) i += 1;
        if (i >= s.len or s[i] < '0' or s[i] > '9') return self.notAScalar(error.InvalidNumber);
        var mant: u64 = 0;
        var digits: u32 = 0; // significand digits after leading zeros
        var scale: i32 = 0; // decimal exponent applied to `mant`
        if (s[i] == '0') {
            i += 1;
        } else {
            while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
                mant = mant *% 10 +% (s[i] - '0');
                digits += 1;
            }
        }
        var fe = false;
        if (i < s.len and s[i] == '.') {
            i += 1;
            const f = i;
            while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
                mant = mant *% 10 +% (s[i] - '0');
                if (mant != 0) digits += 1;
                scale -= 1;
            }
            if (i == f) return error.InvalidNumber;
            fe = true;
        }
        if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
            i += 1;
            var eneg = false;
            if (i < s.len and (s[i] == '+' or s[i] == '-')) {
                eneg = s[i] == '-';
                i += 1;
            }
            const e = i;
            var ev: i32 = 0;
            while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
                if (ev < 100_000) ev = ev * 10 + (s[i] - '0');
            }
            if (i == e) return error.InvalidNumber;
            scale += if (eneg) -ev else ev;
            fe = true;
        }
        if (!self.tokenEndsAt(i, false)) return error.InvalidNumber;
        if (int_only and fe) return error.HintMismatch;
        self.pos = i;

        if (comptime (T == f32 or T == f64)) {
            const max_mant: u64 = if (T == f32) 1 << 24 else 1 << 53;
            const max_pow: i32 = if (T == f32) 10 else 22;
            if (digits <= 19 and mant <= max_mant and scale >= -max_pow and scale <= max_pow) {
                const m: T = @floatFromInt(mant);
                const p: T = @floatCast(POW10[@abs(scale)]);
                const v = if (scale >= 0) m * p else m / p;
                return if (neg) -v else v;
            }
        }
        const v = std.fmt.parseFloat(T, s[start..i]) catch return error.InvalidNumber;
        // S4: a literal whose magnitude overflows to infinity is an error.
        if (std.math.isInf(v)) return error.Overflow;
        return v;
    }

    fn parseBoolToken(self: *Parser) DecodeError!bool {
        const rest = self.src[self.pos..];
        if (mem.startsWith(u8, rest, "true") and self.tokenEndsAt(self.pos + 4, false)) {
            self.pos += 4;
            return true;
        }
        if (mem.startsWith(u8, rest, "false") and self.tokenEndsAt(self.pos + 5, false)) {
            self.pos += 5;
            return false;
        }
        return self.notAScalar(error.InvalidBool);
    }

    /// Error for a token that is not the expected scalar: `_` (null) into a
    /// non-optional target is reported as NullNotAllowed.
    fn notAScalar(self: *const Parser, err: DecodeError) DecodeError {
        return if (self.atNullToken()) error.NullNotAllowed else err;
    }

    // ---- Schema ---------------------------------------------------------------

    fn parseFieldName(self: *Parser) DecodeError![]const u8 {
        const c = self.peek() orelse return error.Eof;
        if (c == '"') return self.parseQuoted(self.scratch, true);
        const start = self.pos;
        while (self.pos < self.src.len and isNameChar(self.src[self.pos])) self.pos += 1;
        if (self.pos == start) return error.UnexpectedCharacter;
        return self.src[start..self.pos];
    }

    /// `{field, ...}` at the cursor.
    fn parseSchema(self: *Parser) DecodeError!*Schema {
        try self.enter();
        defer self.leave();
        self.pos += 1; // '{'
        var names: std.ArrayList([]const u8) = .empty;
        var types: std.ArrayList(Ty) = .empty;
        try self.skipLayout();
        if (self.peek() == '}') {
            self.pos += 1;
        } else {
            while (true) {
                try self.skipLayout();
                const name = try self.parseFieldName();
                // S6: field names compare after unescaping; duplicates are errors.
                for (names.items) |prev| {
                    if (mem.eql(u8, prev, name)) return error.DuplicateField;
                }
                try self.skipLayout();
                var ty: Ty = .any;
                if (self.peek() == '@') {
                    self.pos += 1;
                    try self.skipLayout();
                    ty = try self.parseBinding();
                    try self.skipLayout();
                }
                try names.append(self.scratch, name);
                try types.append(self.scratch, ty);
                const c = self.peek() orelse return error.Eof;
                if (c == ',') {
                    self.pos += 1;
                    continue;
                }
                if (c == '}') {
                    self.pos += 1;
                    break;
                }
                return error.UnexpectedCharacter;
            }
        }
        const sc = try self.scratch.create(Schema);
        sc.* = .{ .names = names.items, .types = types.items };
        return sc;
    }

    fn boxTy(self: *Parser, ty: Ty) DecodeError!*const Ty {
        if (ty == .any) return &ty_any;
        const p = try self.scratch.create(Ty);
        p.* = ty;
        return p;
    }

    fn parseBinding(self: *Parser) DecodeError!Ty {
        const c = self.peek() orelse return error.InvalidSchemaType;
        switch (c) {
            '{' => return .{ .obj = try self.parseSchema() },
            '[' => {
                try self.enter();
                defer self.leave();
                self.pos += 1;
                try self.skipLayout();
                const c2 = self.peek() orelse return error.InvalidSchemaType;
                if (c2 == ']') {
                    self.pos += 1;
                    return .{ .arr = &ty_any };
                }
                if (c2 == ':') return self.parseMapRest(.any);
                const inner = try self.parseBinding();
                try self.skipLayout();
                const c3 = self.peek() orelse return error.InvalidSchemaType;
                if (c3 == ']') {
                    self.pos += 1;
                    return .{ .arr = try self.boxTy(inner) };
                }
                if (c3 == ':') {
                    const kt: KeyTy = switch (inner) {
                        .str => .str,
                        .int => .int,
                        else => return error.InvalidSchemaType,
                    };
                    return self.parseMapRest(kt);
                }
                return error.InvalidSchemaType;
            },
            else => {
                const start = self.pos;
                while (self.pos < self.src.len and isNameChar(self.src[self.pos])) self.pos += 1;
                const word = self.src[start..self.pos];
                if (mem.eql(u8, word, "int")) return .int;
                if (mem.eql(u8, word, "float")) return .float;
                if (mem.eql(u8, word, "str")) return .str;
                if (mem.eql(u8, word, "bool")) return .bool;
                return error.InvalidSchemaType;
            },
        }
    }

    /// The rest of a map-type after its key type, cursor on `:`.
    fn parseMapRest(self: *Parser, kt: KeyTy) DecodeError!Ty {
        self.pos += 1; // ':'
        try self.skipLayout();
        var val: *const Ty = &ty_any;
        if (self.peek() != ']') {
            val = try self.boxTy(try self.parseBinding());
            try self.skipLayout();
        }
        if (self.peek() != ']') return error.InvalidSchemaType;
        self.pos += 1;
        return .{ .map = .{ .key = kt, .val = val } };
    }

    /// After `[` at `pos`, does `{` follow (a `[{schema}]:` header)?
    fn rowsHeaderFollows(self: *const Parser) bool {
        const q = self.layoutEnd(self.pos + 1);
        return q < self.src.len and self.src[q] == '{';
    }

    /// Fast path: `pre ++ schema ++ post` at the cursor is byte-for-byte what
    /// `encode` / `encodeTyped` writes for `T`. Every slot then maps to the
    /// field at the same position and every hint is the one the field type
    /// implies, so decoding positionally (no schema) is equivalent and the
    /// schema need not be parsed. Typed text with a `[str:` key type is
    /// excluded: for string-keyed maps that hint is not implied.
    /// Column state (S12) then follows the type's layout (`colSlots`).
    fn skipKnownSchema(self: *Parser, comptime T: type, comptime pre: []const u8, comptime post: []const u8) bool {
        const rest = self.src[self.pos..];
        const plain = comptime pre ++ schemaText(T, false) ++ post;
        // A schema deeper than the nesting limit must be parsed (and rejected).
        if (comptime textDepth(plain) > MAX_DEPTH) return false;
        if (rest.len >= plain.len and mem.eql(u8, rest[0..plain.len], plain)) {
            self.pos += plain.len;
            return true;
        }
        const typed = comptime pre ++ schemaText(T, true) ++ post;
        if (comptime (mem.indexOf(u8, typed, "[str:") == null and !mem.eql(u8, typed, plain))) {
            if (rest.len >= typed.len and mem.eql(u8, rest[0..typed.len], typed)) {
                self.pos += typed.len;
                self.known_hinted = true;
                return true;
            }
        }
        return false;
    }

    /// `[{schema}]:` at the cursor. The `[` counts toward the nesting limit
    /// (C13), the rows after `:` do not.
    fn parseRowsHeader(self: *Parser) DecodeError!*Schema {
        try self.enter();
        defer self.leave();
        self.pos += 1; // '['
        try self.skipLayout();
        const sc = try self.parseSchema();
        try self.skipLayout();
        if (self.peek() != ']') return error.InvalidFormat;
        self.pos += 1;
        try self.skipLayout();
        if (self.peek() != ':') return error.ExpectedColon;
        self.pos += 1;
        return sc;
    }

    /// After a row: `true` when another row follows (cursor on its `(`).
    /// Rows are never blank and the list has no trailing comma (S9).
    fn nextRow(self: *Parser) DecodeError!bool {
        try self.skipLayout();
        if (self.peek() != ',') return false;
        self.pos += 1;
        try self.skipLayout();
        const c = self.peek() orelse return error.Eof;
        if (c == '(') return true;
        if (c == ',') return error.EmptySlot;
        return error.UnexpectedCharacter;
    }

    // ---- Typed decode ---------------------------------------------------------

    fn decodeRoot(self: *Parser, comptime T: type) DecodeError!T {
        switch (comptime kindOf(T)) {
            .dynamic => return self.parseRootDynamic(),
            .record => {
                if (self.src[self.pos] != '{') return error.ExpectedOpenBrace;
                const sc: ?*Schema = if (self.skipKnownSchema(T, "", "")) null else try self.parseSchema();
                try self.skipLayout();
                if (self.peek() != ':') return error.ExpectedColon;
                self.pos += 1;
                try self.skipLayout();
                if (self.peek() != '(') return error.ExpectedOpenParen;
                if (comptime nestedSlotsBelow(T)) {
                    if (sc == null) {
                        // S12 state of the columns nested below the root
                        // object, laid out from the type.
                        var kinds: [colSlots(T, &.{})]ColKind = @splat(.none);
                        if (self.known_hinted) return self.decodeRecordBody(T, null, Layout(true, &.{}){ .p = &kinds }, true);
                        return self.decodeRecordBody(T, null, Layout(false, &.{}){ .p = &kinds }, true);
                    }
                }
                return self.decodeRecordBody(T, sc, null, true);
            },
            .optional => {
                if (self.atNullToken()) {
                    self.pos += 1;
                    return null;
                }
                return try self.decodeRoot(OptChild(T));
            },
            .one_ptr => {
                const P = @typeInfo(T).pointer.child;
                const ptr = try self.alloc.create(P);
                errdefer if (!self.zero_copy) self.alloc.destroy(ptr);
                ptr.* = try self.decodeRoot(P);
                return ptr;
            },
            .slice => {
                if (self.src[self.pos] != '[') return error.InvalidFormat;
                const E = SliceChild(T);
                const R = unwrapOptional(E);
                if (self.rowsHeaderFollows()) {
                    if (comptime kindOf(R) != .record) return error.InvalidFormat;
                    return try self.decodeRows(E, R);
                }
                return try self.decodeValue(T, .any, null);
            },
            .map => return error.TopLevelMap,
            else => return self.decodeValue(T, .any, null),
        }
    }

    fn decodeRows(self: *Parser, comptime E: type, comptime R: type) DecodeError![]E {
        const sc: ?*Schema = if (self.skipKnownSchema(R, "[", "]:")) null else try self.parseRowsHeader();
        if (comptime colSlots(R, &.{}) > 0) {
            if (sc == null) {
                // S12 state of the columns, laid out from the type.
                var kinds: [colSlots(R, &.{})]ColKind = @splat(.none);
                if (self.known_hinted) return self.decodeRowList(E, R, null, Layout(true, &.{}){ .p = &kinds });
                return self.decodeRowList(E, R, null, Layout(false, &.{}){ .p = &kinds });
            }
        }
        return self.decodeRowList(E, R, sc, null);
    }

    fn decodeRowList(self: *Parser, comptime E: type, comptime R: type, sc: ?*Schema, col: anytype) DecodeError![]E {
        var list: std.ArrayList(E) = .empty;
        errdefer {
            if (!self.zero_copy) for (list.items) |it| freeDecoded(E, it, self.alloc);
            list.deinit(self.alloc);
        }
        try self.skipLayout();
        if (self.peek() != '(') return self.alloc.alloc(E, 0);
        const rows_start = self.pos;
        while (true) {
            const row = try self.decodeRecordBody(R, sc, col, false);
            list.append(self.alloc, row) catch |e| {
                if (!self.zero_copy) freeDecoded(R, row, self.alloc);
                return e;
            };
            if (list.items.len == 1) {
                // Size the list from the first row instead of growing through
                // ~log2(n) reallocations.
                const row_len = self.pos - rows_start + 1;
                const rest = self.src.len - self.pos;
                try list.ensureTotalCapacity(self.alloc, 1 + rest / row_len);
            }
            if (!try self.nextRow()) break;
        }
        return list.toOwnedSlice(self.alloc);
    }

    /// `col`: the S12 column state of this value (see `Layout`).
    fn decodeValue(self: *Parser, comptime T: type, ty: Ty, col: anytype) DecodeError!T {
        switch (comptime kindOf(T)) {
            .dynamic => {
                const v = try self.parseAny(ty);
                if (leafSlot(col)) |c| {
                    checkColumn(c, dynKind(v)) catch |e| {
                        if (!self.zero_copy) freeDynamic(v, self.alloc);
                        return e;
                    };
                }
                return v;
            },
            .bool_ => {
                switch (ty) {
                    .any, .bool => {},
                    else => return error.HintMismatch,
                }
                try self.beginElement();
                return self.parseBoolToken();
            },
            .int => {
                switch (ty) {
                    .any, .int => {},
                    else => return error.HintMismatch,
                }
                try self.beginElement();
                return self.parseIntToken(T, false);
            },
            .float => {
                const int_only = switch (ty) {
                    .any, .float => false,
                    .int => true,
                    else => return error.HintMismatch,
                };
                try self.beginElement();
                return self.parseFloatToken(T, int_only);
            },
            .string => {
                switch (ty) {
                    .any, .str => {},
                    else => return error.HintMismatch,
                }
                try self.beginElement();
                if (leafSlot(col)) |c| try self.checkScalarColumn(c);
                const is_const = @typeInfo(T).pointer.attrs.@"const";
                const s = try self.parseStringValue(self.alloc, self.zero_copy and is_const);
                if (is_const) return s;
                return @constCast(s);
            },
            .enum_ => {
                switch (ty) {
                    .any, .str => {},
                    else => return error.HintMismatch,
                }
                try self.beginElement();
                if (leafSlot(col)) |c| try self.checkScalarColumn(c);
                // C11: a unit variant is `Name` or `[Name]`.
                if (self.src[self.pos] == '[' and ty == .any) {
                    try self.enter();
                    defer self.leave();
                    self.pos += 1;
                    try self.beginElement();
                    const v = try enumByName(T, try self.parseStringValue(self.scratch, true));
                    try self.groupClose(']');
                    return v;
                }
                return enumByName(T, try self.parseStringValue(self.scratch, true));
            },
            .union_ => return self.decodeUnion(T, ty, col),
            .optional => {
                try self.skipLayout();
                if (self.atNullToken()) {
                    self.pos += 1;
                    return null;
                }
                return try self.decodeValue(OptChild(T), ty, col);
            },
            .one_ptr => {
                const P = @typeInfo(T).pointer.child;
                const ptr = try self.alloc.create(P);
                errdefer if (!self.zero_copy) self.alloc.destroy(ptr);
                ptr.* = try self.decodeValue(P, ty, col);
                return ptr;
            },
            .slice => return try self.decodeSlice(SliceChild(T), ty, col),
            .tuple => return self.decodeTuple(T, ty),
            .map => return self.decodeMap(T, ty, col),
            .record => {
                const sc: ?*Schema = switch (ty) {
                    .any => null,
                    .obj => |s| s,
                    else => return error.HintMismatch,
                };
                try self.beginElement();
                // A zero-field struct also accepts `_`: that is how Rust
                // writes a unit struct (`struct Unit;`).
                if (comptime @typeInfo(T).@"struct".field_names.len == 0) {
                    if (self.atNullToken()) {
                        self.pos += 1;
                        return .{};
                    }
                }
                if (self.src[self.pos] != '(') return error.ExpectedOpenParen;
                if (sc) |s| return self.decodeRecordBody(T, s, null, false);
                return self.decodeRecordBody(T, null, col, false);
            },
            .void_ => {
                try self.beginElement();
                if (!self.atNullToken()) return error.UnexpectedCharacter;
                self.pos += 1;
                return {};
            },
            .unsupported => @compileError("ASUN: unsupported type " ++ @typeName(T)),
        }
    }

    fn enumByName(comptime T: type, name: []const u8) DecodeError!T {
        inline for (@typeInfo(T).@"enum".field_names) |fname| {
            if (mem.eql(u8, name, fname)) return @field(T, fname);
        }
        return error.UnknownVariant;
    }

    /// `col`: the layout of the struct elements, if any (elements themselves
    /// are not columns).
    fn decodeSlice(self: *Parser, comptime E: type, ty: Ty, col: anytype) DecodeError![]E {
        const elem: Ty = switch (ty) {
            .any => .any,
            .arr => |e| e.*,
            else => return error.HintMismatch,
        };
        const ecol = col;
        try self.beginElement();
        if (self.src[self.pos] != '[') return error.ExpectedOpenBracket;
        try self.enter();
        defer self.leave();
        self.pos += 1;
        try self.skipLayout();
        if (self.peek() == ']') {
            self.pos += 1;
            return self.alloc.alloc(E, 0);
        }
        var list: std.ArrayList(E) = .empty;
        errdefer {
            if (!self.zero_copy) for (list.items) |it| freeDecoded(E, it, self.alloc);
            list.deinit(self.alloc);
        }
        while (true) {
            const item = try self.decodeValue(E, elem, ecol);
            list.append(self.alloc, item) catch |e| {
                if (!self.zero_copy) freeDecoded(E, item, self.alloc);
                return e;
            };
            if (try self.listNext(']')) break;
        }
        return list.toOwnedSlice(self.alloc);
    }

    /// Tuple struct: `[a,b,...]` with exactly one element per field.
    fn decodeTuple(self: *Parser, comptime T: type, ty: Ty) DecodeError!T {
        switch (ty) {
            .any, .arr => {},
            else => return error.HintMismatch,
        }
        try self.beginElement();
        if (self.src[self.pos] != '[') return error.ExpectedOpenBracket;
        try self.enter();
        defer self.leave();
        self.pos += 1;
        return self.decodeFixed(T, ']', null, null, false);
    }

    /// The fields of `T` positionally, cursor after the opener; consumes the
    /// closer. `sc`: the schema whose slots are the fields in order (null:
    /// unbound, or the type's own schema text); `cols`: the fields' column
    /// state (`SchemaCols` with `sc`, a `Layout` or none without).
    fn decodeFixed(self: *Parser, comptime T: type, comptime closer: u8, sc: ?*Schema, cols: anytype, comptime once: bool) DecodeError!T {
        const fields = comptime structFields(T);
        var result: T = undefined;
        if (fields.len == 0) {
            try self.groupClose(closer);
            return result;
        }
        var done: usize = 0;
        errdefer if (!self.zero_copy) {
            inline for (fields, 0..) |f, i| {
                if (i < done) freeDecoded(f.type, @field(result, f.name), self.alloc);
            }
        };
        inline for (fields, 0..) |f, i| {
            if (i == 0) try self.firstSlot(closer) else try self.slotComma(closer);
            const ty: Ty = if (sc) |s| s.types[i] else .any;
            const fcol = fieldCol(T, i, f.type, sc, i, cols, once);
            @field(result, f.name) = try self.decodeValue(f.type, ty, fcol);
            done = i + 1;
        }
        try self.groupClose(closer);
        return result;
    }

    fn ensurePlan(self: *Parser, comptime T: type, sc: *Schema) DecodeError!void {
        const id = typeId(T);
        if (sc.plan_owner == id) return;
        const fields = comptime structFields(T);
        const plan = try self.scratch.alloc(i16, sc.names.len);
        var identity = sc.names.len == fields.len;
        for (sc.names, 0..) |name, si| {
            var idx: i16 = -1;
            inline for (fields, 0..) |f, fi| {
                if (idx < 0 and mem.eql(u8, name, f.name)) idx = fi;
            }
            plan[si] = idx;
            if (idx < 0 or @as(usize, @intCast(idx)) != si) identity = false;
        }
        sc.plan = plan;
        sc.plan_identity = identity;
        sc.plan_owner = id;
    }

    /// A struct tuple, cursor on `(`. With a schema, slots map to fields by
    /// name (unknown slots are skipped, fields absent from the schema get
    /// their default); without one, slots map to fields by position (S8).
    /// `col`: without a parsed schema, the `Layout` of the column state when
    /// the schema text was the type's own (none when unbound); `once`: the
    /// document's root object.
    fn decodeRecordBody(self: *Parser, comptime T: type, schema: ?*Schema, col: anytype, comptime once: bool) DecodeError!T {
        try self.enter();
        defer self.leave();
        self.pos += 1; // '('
        const sc = schema orelse return self.decodeFixed(T, ')', null, col, once);
        try self.ensurePlan(T, sc);
        if (sc.plan_identity) return self.decodeFixed(T, ')', sc, try self.schemaCols(T, sc, once), once);
        return self.decodeRecordMapped(T, sc, once);
    }

    fn decodeRecordMapped(self: *Parser, comptime T: type, sc: *Schema, comptime once: bool) DecodeError!T {
        const fields = comptime structFields(T);
        var result: T = undefined;
        var set: [fields.len]bool = @splat(false);
        errdefer if (!self.zero_copy) {
            inline for (fields, 0..) |f, i| {
                if (set[i]) freeDecoded(f.type, @field(result, f.name), self.alloc);
            }
        };
        const n = sc.names.len;
        const cols = try self.schemaCols(T, sc, once);
        if (n == 0) {
            try self.groupClose(')');
        } else {
            for (0..n) |si| {
                if (si == 0) try self.firstSlot(')') else try self.slotComma(')');
                const idx = sc.plan[si];
                if (idx < 0) {
                    try self.skipValue(sc.types[si]);
                    continue;
                }
                inline for (fields, 0..) |f, i| {
                    if (idx == i) {
                        const fcol = fieldCol(T, i, f.type, sc, si, cols, once);
                        @field(result, f.name) = try self.decodeValue(f.type, sc.types[si], fcol);
                        set[i] = true;
                    }
                }
            }
            try self.groupClose(')');
        }
        inline for (fields, 0..) |f, i| {
            if (!set[i]) {
                @field(result, f.name) = try self.fieldDefault(f);
                set[i] = true;
            }
        }
        return result;
    }

    fn fieldDefault(self: *Parser, comptime f: FieldInfo) DecodeError!f.type {
        if (f.default_value_ptr) |p| {
            const v = @as(*const f.type, @ptrCast(@alignCast(p))).*;
            if (self.zero_copy) return v;
            return cloneValue(f.type, v, self.alloc);
        }
        return self.zeroValue(f.type);
    }

    /// The value of a field that is absent from the source schema.
    fn zeroValue(self: *Parser, comptime T: type) DecodeError!T {
        switch (comptime kindOf(T)) {
            .dynamic => return .null,
            .bool_ => return false,
            .int, .float => return 0,
            .string => return @constCast(""),
            .optional => return null,
            .slice => return self.alloc.alloc(SliceChild(T), 0),
            .map => return initMap(T, self.alloc),
            .void_ => return {},
            .record, .tuple => {
                const fields = comptime structFields(T);
                var result: T = undefined;
                var done: usize = 0;
                errdefer if (!self.zero_copy) {
                    inline for (fields, 0..) |f, i| {
                        if (i < done) freeDecoded(f.type, @field(result, f.name), self.alloc);
                    }
                };
                inline for (fields, 0..) |f, i| {
                    @field(result, f.name) = try self.fieldDefault(f);
                    done = i + 1;
                }
                return result;
            },
            .enum_, .union_, .one_ptr => return error.MissingField,
            .unsupported => @compileError("ASUN: unsupported type " ++ @typeName(T)),
        }
    }

    /// Skip a value of the source that the target does not have. It is still
    /// fully validated (decoded into scratch memory and discarded).
    fn skipValue(self: *Parser, ty: Ty) DecodeError!void {
        const saved_alloc = self.alloc;
        const saved_zc = self.zero_copy;
        const saved_skipping = self.skipping;
        self.alloc = self.scratch;
        self.zero_copy = true;
        self.skipping = true;
        defer {
            self.alloc = saved_alloc;
            self.zero_copy = saved_zc;
            self.skipping = saved_skipping;
        }
        _ = try self.parseAny(ty);
    }

    /// asun-rs compatible enum decoding (CANONICAL C11): `[Name,payload...]`,
    /// and a void variant as `[Name]` or a bare `Name` (see `writeUnion`).
    fn decodeUnion(self: *Parser, comptime T: type, ty: Ty, col: anytype) DecodeError!T {
        switch (ty) {
            .any, .str, .arr => {},
            else => return error.HintMismatch,
        }
        const info = @typeInfo(T).@"union";
        try self.beginElement();
        if (leafSlot(col)) |c| try self.checkScalarColumn(c);
        if (self.src[self.pos] == '[') {
            try self.enter();
            defer self.leave();
            self.pos += 1;
            try self.beginElement();
            const name = try self.parseStringValue(self.scratch, true);
            inline for (info.field_names, info.field_types) |fname, P| {
                if (mem.eql(u8, name, fname)) {
                    const payload = try self.decodeVariantPayload(P);
                    errdefer if (!self.zero_copy) freeDecoded(P, payload, self.alloc);
                    try self.groupClose(']');
                    return @unionInit(T, fname, payload);
                }
            }
            return error.UnknownVariant;
        }
        const name = try self.parseStringValue(self.scratch, true);
        inline for (info.field_names, info.field_types) |fname, P| {
            if (mem.eql(u8, name, fname)) {
                if (P != void) return error.ExpectedOpenBracket;
                return @unionInit(T, fname, {});
            }
        }
        return error.UnknownVariant;
    }

    /// Payload elements after the variant name (cursor after the name).
    fn decodeVariantPayload(self: *Parser, comptime P: type) DecodeError!P {
        if (P == void) return {};
        switch (comptime kindOf(P)) {
            .record, .tuple => {
                const fields = comptime structFields(P);
                var result: P = undefined;
                var done: usize = 0;
                errdefer if (!self.zero_copy) {
                    inline for (fields, 0..) |f, i| {
                        if (i < done) freeDecoded(f.type, @field(result, f.name), self.alloc);
                    }
                };
                inline for (fields, 0..) |f, i| {
                    try self.slotComma(']');
                    @field(result, f.name) = try self.decodeValue(f.type, .any, null);
                    done = i + 1;
                }
                return result;
            },
            else => {
                try self.slotComma(']');
                return self.decodeValue(P, .any, null);
            },
        }
    }

    /// `col`: the layout of the struct values, if any (values themselves are
    /// not columns).
    fn decodeMap(self: *Parser, comptime M: type, ty: Ty, col: anytype) DecodeError!M {
        const K = MapKey(M);
        const V = MapValue(M);
        const mty: MapTy = switch (ty) {
            .any => .{ .key = .any, .val = &ty_any },
            .map => |m| m,
            else => return error.HintMismatch,
        };
        const vcol = col;
        // The type of the first key, which every key must have (S11).
        var first_key: KeyTy = .any;
        try self.beginElement();
        if (self.src[self.pos] != '[') return error.ExpectedOpenBracket;
        try self.enter();
        defer self.leave();
        self.pos += 1;
        var m = initMap(M, self.alloc);
        errdefer {
            if (!self.zero_copy) freeMapEntries(M, &m, self.alloc);
            deinitMap(M, &m, self.alloc);
        }
        try self.skipLayout();
        if (self.peek() == ']') {
            self.pos += 1;
            return m;
        }
        while (true) {
            try self.beginElement();
            const key = try self.decodeMapKey(K, mty.key, &first_key);
            const val = blk: {
                errdefer if (!self.zero_copy) freeDecoded(K, key, self.alloc);
                try self.skipLayout();
                if (self.peek() != ':') return error.ExpectedMapEntry;
                self.pos += 1;
                break :blk try self.decodeValue(V, mty.val.*, vcol);
            };
            const gop = (if (comptime isManagedMap(M)) m.getOrPut(key) else m.getOrPut(self.alloc, key)) catch |e| {
                if (!self.zero_copy) {
                    freeDecoded(K, key, self.alloc);
                    freeDecoded(V, val, self.alloc);
                }
                return e;
            };
            if (gop.found_existing) {
                if (!self.zero_copy) {
                    freeDecoded(K, key, self.alloc);
                    freeDecoded(V, val, self.alloc);
                }
                return error.DuplicateKey;
            }
            gop.value_ptr.* = val;
            if (try self.listNext(']')) break;
        }
        return m;
    }

    /// A map key (after `beginElement`), resolved by the key type (S11).
    /// `first`: the type of the map's first key (`.any` before it).
    fn decodeMapKey(self: *Parser, comptime K: type, kt: KeyTy, first: *KeyTy) DecodeError!K {
        switch (comptime mapKeyKind(K)) {
            .string => {
                if (kt == .int) return error.HintMismatch;
                const is_const = @typeInfo(K).pointer.attrs.@"const";
                const s = if (self.src[self.pos] == '"') qblk: {
                    if (kt == .any) try checkKeyType(first, .str);
                    break :qblk try self.parseQuoted(self.alloc, self.zero_copy and is_const);
                } else blk: {
                    const tok = try self.scanPlain(true);
                    if (tok.len == 0) return error.InvalidMapKey;
                    if (tok.len == 1 and tok[0] == '_') return error.InvalidMapKey;
                    // Without a key type, a key resolves by S2: it must be a
                    // string or an integer, the type of the first key.
                    if (kt == .any) {
                        if (mem.eql(u8, tok, "true") or mem.eql(u8, tok, "false")) return error.InvalidMapKey;
                        var fe = false;
                        const is_num = numberLiteralLenEx(tok, 0, &fe) == tok.len;
                        if (is_num and fe) return error.InvalidMapKey;
                        try checkKeyType(first, if (is_num) .int else .str);
                    }
                    break :blk if (self.zero_copy and is_const) tok else try self.alloc.dupe(u8, tok);
                };
                if (is_const) return s;
                return @constCast(s);
            },
            .int => {
                if (kt == .str) return error.HintMismatch;
                if (self.src[self.pos] == '"') return error.InvalidMapKey;
                return self.parseIntToken(K, true) catch |e| switch (e) {
                    error.InvalidNumber, error.NullNotAllowed => error.InvalidMapKey,
                    else => e,
                };
            },
        }
    }

    // ---- Dynamic decode (std.json.Value) -------------------------------------

    fn parseRootDynamic(self: *Parser) DecodeError!std.json.Value {
        switch (self.src[self.pos]) {
            '{' => {
                const sc = try self.parseSchema();
                try self.skipLayout();
                if (self.peek() != ':') return error.ExpectedColon;
                self.pos += 1;
                try self.skipLayout();
                if (self.peek() != '(') return error.ExpectedOpenParen;
                return self.parseDynRecord(sc, true);
            },
            '[' => {
                if (self.rowsHeaderFollows()) return self.parseDynRows();
                return self.parseAny(.any);
            },
            // A bare tuple is not a top-level form.
            '(' => return error.InvalidFormat,
            else => return self.parseAny(.any),
        }
    }

    /// One element without a target type: S2 token resolution, or the type
    /// its binding declares.
    fn parseAny(self: *Parser, ty: Ty) DecodeError!std.json.Value {
        try self.beginElement();
        if (self.atNullToken()) {
            self.pos += 1;
            return .null;
        }
        switch (ty) {
            .any => {},
            .int => {
                if (self.src[self.pos] == '"') return error.HintMismatch;
                const tok = try self.scanPlain(false);
                if (!isIntLiteral(tok)) return error.HintMismatch;
                return self.dynInteger(tok);
            },
            .float => return .{ .float = try self.parseFloatToken(f64, false) },
            .str => return .{ .string = try self.parseStringValue(self.alloc, self.zero_copy) },
            .bool => return .{ .bool = self.parseBoolToken() catch return error.HintMismatch },
            .obj => |sc| {
                if (self.src[self.pos] != '(') return error.HintMismatch;
                return self.parseDynRecord(sc, false);
            },
            .arr => |e| {
                if (self.src[self.pos] != '[') return error.HintMismatch;
                return self.parseDynList(']', e.*);
            },
            .map => |m| {
                if (self.src[self.pos] != '[') return error.HintMismatch;
                return self.parseDynMap(m);
            },
        }
        switch (self.src[self.pos]) {
            '"' => return .{ .string = try self.parseQuoted(self.alloc, self.zero_copy) },
            '(' => {
                // S13: without a schema a tuple has no field names. A typed
                // decoder skipping a field its target lacks stays lenient
                // (S8) and reads it positionally.
                if (!self.skipping) return error.UnboundTuple;
                return self.parseDynList(')', .any);
            },
            '[' => return self.parseDynList(']', .any),
            else => {},
        }
        const tok = try self.scanPlain(false);
        if (tok.len == 0) return error.UnexpectedCharacter;
        if (mem.eql(u8, tok, "true")) return .{ .bool = true };
        if (mem.eql(u8, tok, "false")) return .{ .bool = false };
        var fe = false;
        if (numberLiteralLenEx(tok, 0, &fe) == tok.len) {
            if (!fe) return self.dynInteger(tok);
            const v = std.fmt.parseFloat(f64, tok) catch return error.InvalidNumber;
            if (std.math.isInf(v)) return error.Overflow;
            return .{ .float = v };
        }
        return .{ .string = try self.own(tok) };
    }

    /// An integer literal: i64, else (up to u64) a lossless `number_string`;
    /// anything larger does not fit (S4).
    fn dynInteger(self: *Parser, tok: []const u8) DecodeError!std.json.Value {
        if (std.fmt.parseInt(i64, tok, 10)) |v| {
            return .{ .integer = v };
        } else |_| {}
        _ = std.fmt.parseInt(u64, tok, 10) catch return error.Overflow;
        return .{ .number_string = try self.own(tok) };
    }

    /// `once`: the document's root object, whose slots cannot change kind.
    fn parseDynRecord(self: *Parser, sc: *Schema, comptime once: bool) DecodeError!std.json.Value {
        try self.enter();
        defer self.leave();
        self.pos += 1; // '('
        var obj: std.json.ObjectMap = .empty;
        errdefer {
            if (!self.zero_copy) freeDynamicObjectEntries(&obj, self.alloc);
            obj.deinit(self.alloc);
        }
        const n = sc.names.len;
        try obj.ensureTotalCapacity(self.alloc, n);
        if (n == 0) {
            try self.groupClose(')');
            return .{ .object = obj };
        }
        // S12: a slot keeps the kind of its first value. (A hinted slot
        // always does: its hint fixes the kind, so it needs no test of its
        // own.)
        const kinds: [*]ColKind = if (once) undefined else try self.schemaKinds(sc);
        for (0..n) |i| {
            if (i == 0) try self.firstSlot(')') else try self.slotComma(')');
            const v = try self.parseAny(sc.types[i]);
            if (!once and dynKind(v) != kinds[i]) {
                checkColumn(&kinds[i], dynKind(v)) catch |e| {
                    if (!self.zero_copy) freeDynamic(v, self.alloc);
                    return e;
                };
            }
            const key = self.own(sc.names[i]) catch |e| {
                if (!self.zero_copy) freeDynamic(v, self.alloc);
                return e;
            };
            obj.putAssumeCapacityNoClobber(key, v);
        }
        try self.groupClose(')');
        return .{ .object = obj };
    }

    fn parseDynList(self: *Parser, comptime closer: u8, elem: Ty) DecodeError!std.json.Value {
        try self.enter();
        defer self.leave();
        self.pos += 1;
        var arr = std.json.Array.init(self.alloc);
        errdefer {
            if (!self.zero_copy) for (arr.items) |it| freeDynamic(it, self.alloc);
            arr.deinit();
        }
        try self.skipLayout();
        if (self.peek() == closer) {
            self.pos += 1;
            return .{ .array = arr };
        }
        while (true) {
            const v = try self.parseAny(elem);
            arr.append(v) catch |e| {
                if (!self.zero_copy) freeDynamic(v, self.alloc);
                return e;
            };
            if (try self.listNext(closer)) break;
        }
        return .{ .array = arr };
    }

    /// A map value into an object: keys become strings (integer keys in
    /// canonical decimal).
    fn parseDynMap(self: *Parser, m: MapTy) DecodeError!std.json.Value {
        try self.enter();
        defer self.leave();
        self.pos += 1; // '['
        var obj: std.json.ObjectMap = .empty;
        errdefer {
            if (!self.zero_copy) freeDynamicObjectEntries(&obj, self.alloc);
            obj.deinit(self.alloc);
        }
        try self.skipLayout();
        if (self.peek() == ']') {
            self.pos += 1;
            return .{ .object = obj };
        }
        // The type of the first key, which every key must have (S11).
        var first_key: KeyTy = .any;
        while (true) {
            try self.beginElement();
            const key = try self.parseDynKey(m.key, &first_key);
            const v = blk: {
                errdefer if (!self.zero_copy and key.len > 0) self.alloc.free(key);
                try self.skipLayout();
                if (self.peek() != ':') return error.ExpectedMapEntry;
                self.pos += 1;
                break :blk try self.parseAny(m.val.*);
            };
            const gop = obj.getOrPut(self.alloc, key) catch |e| {
                if (!self.zero_copy) {
                    if (key.len > 0) self.alloc.free(key);
                    freeDynamic(v, self.alloc);
                }
                return e;
            };
            if (gop.found_existing) {
                if (!self.zero_copy) {
                    if (key.len > 0) self.alloc.free(key);
                    freeDynamic(v, self.alloc);
                }
                return error.DuplicateKey;
            }
            gop.value_ptr.* = v;
            if (try self.listNext(']')) break;
        }
        return .{ .object = obj };
    }

    /// `first`: the type of the map's first key (`.any` before it).
    fn parseDynKey(self: *Parser, kt: KeyTy, first: *KeyTy) DecodeError![]const u8 {
        if (self.src[self.pos] == '"') {
            if (kt == .int) return error.HintMismatch;
            if (kt == .any) try checkKeyType(first, .str);
            return self.parseQuoted(self.alloc, self.zero_copy);
        }
        const tok = try self.scanPlain(true);
        if (tok.len == 0) return error.InvalidMapKey;
        if (tok.len == 1 and tok[0] == '_') return error.InvalidMapKey;
        switch (kt) {
            .str => return self.own(tok),
            .int => {
                if (!isIntLiteral(tok)) return error.HintMismatch;
                return self.canonicalIntKey(tok);
            },
            .any => {
                if (mem.eql(u8, tok, "true") or mem.eql(u8, tok, "false")) return error.InvalidMapKey;
                if (isIntLiteral(tok)) {
                    try checkKeyType(first, .int);
                    return self.canonicalIntKey(tok);
                }
                if (isNumberLiteral(tok)) return error.InvalidMapKey;
                try checkKeyType(first, .str);
                return self.own(tok);
            },
        }
    }

    fn canonicalIntKey(self: *Parser, tok: []const u8) DecodeError![]const u8 {
        if (std.fmt.parseInt(i64, tok, 10)) |_| {} else |_| {
            _ = std.fmt.parseInt(u64, tok, 10) catch return error.Overflow;
        }
        // An integer literal has no leading zeros; only "-0" is not canonical.
        return self.own(if (mem.eql(u8, tok, "-0")) "0" else tok);
    }

    fn parseDynRows(self: *Parser) DecodeError!std.json.Value {
        const sc = try self.parseRowsHeader();
        var arr = std.json.Array.init(self.alloc);
        errdefer {
            if (!self.zero_copy) for (arr.items) |it| freeDynamic(it, self.alloc);
            arr.deinit();
        }
        try self.skipLayout();
        if (self.peek() != '(') return .{ .array = arr };
        while (true) {
            const row = try self.parseDynRecord(sc, false);
            arr.append(row) catch |e| {
                if (!self.zero_copy) freeDynamic(row, self.alloc);
                return e;
            };
            if (!try self.nextRow()) break;
        }
        return .{ .array = arr };
    }
};

// ============================================================================
// Freeing / cloning decoded values
// ============================================================================

/// Release a value returned by `decode(T, ...)` (not needed for
/// `decodeZerocopy`, whose arena owns everything).
pub fn freeDecoded(comptime T: type, val: T, allocator: Allocator) void {
    switch (comptime kindOf(T)) {
        .dynamic => freeDynamic(val, allocator),
        .string => if (val.len > 0) allocator.free(val),
        .slice => {
            for (val) |v| freeDecoded(SliceChild(T), v, allocator);
            if (val.len > 0) allocator.free(val);
        },
        .optional => if (val) |v| freeDecoded(OptChild(T), v, allocator),
        .one_ptr => {
            freeDecoded(@typeInfo(T).pointer.child, val.*, allocator);
            allocator.destroy(val);
        },
        .record, .tuple => {
            inline for (comptime structFields(T)) |f| {
                freeDecoded(f.type, @field(val, f.name), allocator);
            }
        },
        .union_ => switch (val) {
            inline else => |payload| freeDecoded(@TypeOf(payload), payload, allocator),
        },
        .map => {
            var m = val;
            freeMapEntries(T, &m, allocator);
            deinitMap(T, &m, allocator);
        },
        else => {},
    }
}

fn freeMapEntries(comptime M: type, m: *M, allocator: Allocator) void {
    var it = m.iterator();
    while (it.next()) |e| {
        freeDecoded(MapKey(M), e.key_ptr.*, allocator);
        freeDecoded(MapValue(M), e.value_ptr.*, allocator);
    }
}

fn freeDynamic(v: std.json.Value, allocator: Allocator) void {
    switch (v) {
        .string, .number_string => |s| if (s.len > 0) allocator.free(s),
        .array => |arr| {
            for (arr.items) |item| freeDynamic(item, allocator);
            var a = arr;
            a.deinit();
        },
        .object => |obj| {
            var o = obj;
            freeDynamicObjectEntries(&o, allocator);
            o.deinit(allocator);
        },
        else => {},
    }
}

fn freeDynamicObjectEntries(obj: *std.json.ObjectMap, allocator: Allocator) void {
    var it = obj.iterator();
    while (it.next()) |e| {
        if (e.key_ptr.len > 0) allocator.free(e.key_ptr.*);
        freeDynamic(e.value_ptr.*, allocator);
    }
}

/// Deep copy of a (default) value, so `freeDecoded` may free it.
fn cloneValue(comptime T: type, v: T, a: Allocator) Allocator.Error!T {
    switch (comptime kindOf(T)) {
        .string => {
            if (v.len == 0) return v;
            return a.dupe(u8, v);
        },
        .slice => {
            const E = SliceChild(T);
            const out = try a.alloc(E, v.len);
            var done: usize = 0;
            errdefer {
                for (out[0..done]) |x| freeDecoded(E, x, a);
                a.free(out);
            }
            for (v, 0..) |x, i| {
                out[i] = try cloneValue(E, x, a);
                done = i + 1;
            }
            return out;
        },
        .optional => {
            if (v) |x| return try cloneValue(OptChild(T), x, a);
            return null;
        },
        .one_ptr => {
            const P = @typeInfo(T).pointer.child;
            const p = try a.create(P);
            errdefer a.destroy(p);
            p.* = try cloneValue(P, v.*, a);
            return p;
        },
        .record, .tuple => {
            const fields = comptime structFields(T);
            var out: T = undefined;
            var done: usize = 0;
            errdefer inline for (fields, 0..) |f, i| {
                if (i < done) freeDecoded(f.type, @field(out, f.name), a);
            };
            inline for (fields, 0..) |f, i| {
                @field(out, f.name) = try cloneValue(f.type, @field(v, f.name), a);
                done = i + 1;
            }
            return out;
        },
        .union_ => switch (v) {
            inline else => |payload, tag| return @unionInit(T, @tagName(tag), try cloneValue(@TypeOf(payload), payload, a)),
        },
        .map => {
            var out = initMap(T, a);
            errdefer {
                freeMapEntries(T, &out, a);
                deinitMap(T, &out, a);
            }
            var it = v.iterator();
            while (it.next()) |e| {
                const k = try cloneValue(MapKey(T), e.key_ptr.*, a);
                const val = cloneValue(MapValue(T), e.value_ptr.*, a) catch |err| {
                    freeDecoded(MapKey(T), k, a);
                    return err;
                };
                if (comptime isManagedMap(T)) {
                    out.put(k, val) catch |err| {
                        freeDecoded(MapKey(T), k, a);
                        freeDecoded(MapValue(T), val, a);
                        return err;
                    };
                } else {
                    out.put(a, k, val) catch |err| {
                        freeDecoded(MapKey(T), k, a);
                        freeDecoded(MapValue(T), val, a);
                        return err;
                    };
                }
            }
            return out;
        },
        .dynamic => return cloneDynamic(v, a),
        else => return v,
    }
}

fn cloneDynamic(v: std.json.Value, a: Allocator) Allocator.Error!std.json.Value {
    switch (v) {
        .string => |s| return .{ .string = if (s.len == 0) s else try a.dupe(u8, s) },
        .number_string => |s| return .{ .number_string = if (s.len == 0) s else try a.dupe(u8, s) },
        .array => |arr| {
            var out = std.json.Array.init(a);
            errdefer freeDynamic(.{ .array = out }, a);
            for (arr.items) |item| {
                const c = try cloneDynamic(item, a);
                out.append(c) catch |err| {
                    freeDynamic(c, a);
                    return err;
                };
            }
            return .{ .array = out };
        },
        .object => |obj| {
            var out: std.json.ObjectMap = .empty;
            errdefer freeDynamic(.{ .object = out }, a);
            var it = obj.iterator();
            while (it.next()) |e| {
                const k = if (e.key_ptr.len == 0) e.key_ptr.* else try a.dupe(u8, e.key_ptr.*);
                const c = cloneDynamic(e.value_ptr.*, a) catch |err| {
                    if (k.len > 0) a.free(k);
                    return err;
                };
                out.put(a, k, c) catch |err| {
                    if (k.len > 0) a.free(k);
                    freeDynamic(c, a);
                    return err;
                };
            }
            return .{ .object = out };
        },
        else => return v,
    }
}

// ============================================================================
// Binary Serializer (encodeBinary)
// ============================================================================

pub const BinaryError = error{
    OutOfMemory,
    Eof,
    Overflow,
    UnsupportedType,
    UnknownVariant,
    DuplicateKey,
};

pub fn encodeBinary(comptime T: type, value: T, allocator: Allocator) BinaryError![]u8 {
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

fn binSerialize(comptime T: type, value: T, w: *Writer) BinaryError!void {
    if (comptime T == std.json.Value) @compileError("encodeBinary does not support std.json.Value");
    if (comptime isMapType(T)) {
        // asun-rs: uvarint entry count, then each key and value.
        try binWriteUvarint(w, @intCast(value.count()));
        var it = value.iterator();
        while (it.next()) |e| {
            try binSerialize(MapKey(T), e.key_ptr.*, w);
            try binSerialize(MapValue(T), e.value_ptr.*, w);
        }
        return;
    }
    const info = @typeInfo(T);
    switch (info) {
        .void => {},
        .@"enum" => |e| {
            // asun-rs: uvarint variant index (declaration order).
            inline for (e.field_names, 0..) |name, i| {
                if (value == @field(T, name)) return binWriteUvarint(w, i);
            }
            return error.UnsupportedType;
        },
        .@"union" => |u| {
            if (u.tag_type == null) return error.UnsupportedType;
            switch (value) {
                inline else => |payload, tag| {
                    const idx = comptime blk: {
                        for (u.field_names, 0..) |name, i| {
                            if (mem.eql(u8, name, @tagName(tag))) break :blk i;
                        }
                        unreachable;
                    };
                    try binWriteUvarint(w, idx);
                    try binSerialize(@TypeOf(payload), payload, w);
                },
            }
        },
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
            } else if (ptr.size == .one) {
                try binSerialize(ptr.child, value.*, w);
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
        .@"struct" => {
            inline for (comptime structFields(T)) |field| {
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
fn binWriteUvarint(w: *Writer, value: u64) Allocator.Error!void {
    var v = value;
    while (v >= 0x80) {
        try w.append(@as(u8, @truncate(v)) | 0x80);
        v >>= 7;
    }
    try w.append(@truncate(v));
}

/// zigzag + LEB128 signed varint.
fn binWriteIvarint(w: *Writer, value: i64) Allocator.Error!void {
    const zz: u64 = @bitCast((value << 1) ^ (value >> 63));
    try binWriteUvarint(w, zz);
}

// ============================================================================
// Binary Deserializer (decodeBinary) — zero-copy
// ============================================================================

pub fn decodeBinary(comptime T: type, data: []const u8, allocator: Allocator) BinaryError!T {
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
    if (comptime isMapType(T)) {
        var m = val;
        var it = m.iterator();
        while (it.next()) |e| {
            freeBinaryDecoded(MapKey(T), e.key_ptr.*, allocator);
            freeBinaryDecoded(MapValue(T), e.value_ptr.*, allocator);
        }
        deinitMap(T, &m, allocator);
        return;
    }
    const info = @typeInfo(T);
    switch (info) {
        .@"union" => |u| {
            if (u.tag_type == null) return;
            switch (val) {
                inline else => |payload| freeBinaryDecoded(@TypeOf(payload), payload, allocator),
            }
        },
        .@"struct" => {
            inline for (comptime structFields(T)) |f| {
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
            } else if (ptr.size == .one) {
                freeBinaryDecoded(ptr.child, val.*, allocator);
                allocator.destroy(val);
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

    fn readValue(self: *BinReader, comptime T: type) BinaryError!T {
        if (comptime T == std.json.Value) @compileError("decodeBinary does not support std.json.Value");
        if (comptime isMapType(T)) {
            const count: usize = @intCast(try self.readUvarint());
            var m = initMap(T, self.allocator);
            errdefer freeBinaryDecoded(T, m, self.allocator);
            for (0..count) |_| {
                const k = try self.readValue(MapKey(T));
                const v = self.readValue(MapValue(T)) catch |e| {
                    freeBinaryDecoded(MapKey(T), k, self.allocator);
                    return e;
                };
                const gop = (if (comptime isManagedMap(T)) m.getOrPut(k) else m.getOrPut(self.allocator, k)) catch |e| {
                    freeBinaryDecoded(MapKey(T), k, self.allocator);
                    freeBinaryDecoded(MapValue(T), v, self.allocator);
                    return e;
                };
                if (gop.found_existing) {
                    freeBinaryDecoded(MapKey(T), k, self.allocator);
                    freeBinaryDecoded(MapValue(T), v, self.allocator);
                    return error.DuplicateKey;
                }
                gop.value_ptr.* = v;
            }
            return m;
        }
        const info = @typeInfo(T);
        switch (info) {
            .void => return {},
            .@"enum" => |e| {
                const idx = try self.readUvarint();
                inline for (e.field_names, 0..) |name, i| {
                    if (idx == i) return @field(T, name);
                }
                return error.UnknownVariant;
            },
            .@"union" => |u| {
                if (u.tag_type == null) return error.UnsupportedType;
                const idx = try self.readUvarint();
                inline for (u.field_names, u.field_types, 0..) |name, P, i| {
                    if (idx == i) return @unionInit(T, name, try self.readValue(P));
                }
                return error.UnknownVariant;
            },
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
                        const byte_len = std.math.mul(usize, count, @sizeOf(ptr.child)) catch return error.Eof;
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
                } else if (ptr.size == .one) {
                    const p = try self.allocator.create(ptr.child);
                    errdefer self.allocator.destroy(p);
                    p.* = try self.readValue(ptr.child);
                    return p;
                } else {
                    return error.UnsupportedType;
                }
            },
            .optional => |opt| {
                const tag = try self.readU8();
                if (tag == 0) return null;
                return try self.readValue(opt.child);
            },
            .@"struct" => {
                const fields = comptime structFields(T);
                var result: T = undefined;
                // Fields read before a failure are released on the error path.
                var done: usize = 0;
                errdefer inline for (fields, 0..) |field, i| {
                    if (i < done) freeBinaryDecoded(field.type, @field(result, field.name), self.allocator);
                };
                inline for (fields) |field| {
                    @field(result, field.name) = try self.readValue(field.type);
                    done += 1;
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
        .@"struct" => {
            try w.append('{');
            inline for (comptime structFields(T), 0..) |field, i| {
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
        _ = @typeInfo(T).@"struct";
        inline for (comptime structFields(T)) |f| {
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
            inline for (comptime structFields(T)) |field| {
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

test "string values containing @ stay bare (v1.6 plain-string) and roundtrip" {
    const allocator = std.testing.allocator;
    const T = struct { text: []const u8 };
    const value = T{ .text = "@Alice" };

    // GRAMMAR v1.6: "@" is ordinary plain-string content.
    const compact = try encode(T, value, allocator);
    defer allocator.free(compact);
    try std.testing.expectEqualStrings("{text}:(@Alice)", compact);

    const typed = try encodeTyped(T, value, allocator);
    defer allocator.free(typed);
    try std.testing.expectEqualStrings("{text@str}:(@Alice)", typed);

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
