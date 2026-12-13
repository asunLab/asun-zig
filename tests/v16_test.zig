//! ASUN text grammar v1.6 behavior: null, empty slots, hints, numeric
//! range, quoting, maps, enums/unions, tuples, recursion, dynamic values
//! and binary support for the new kinds. Every test runs under
//! std.testing.allocator, so leaks (including on error paths) fail the test.

const std = @import("std");
const asun = @import("asun");
const testing = std.testing;
const gpa = testing.allocator;

const Item = struct { id: i64, label: ?[]const u8 };
const User = struct { id: i64, name: []const u8, active: bool, score: f64 };
const Addr = struct { city: []const u8, zip: i32 };
const Person = struct { name: []const u8, addr: Addr, tags: []const []const u8 };
const Color = enum { red, green, blue };
const Shape = union(enum) { none, circle: f64, rect: struct { w: f64, h: f64 }, pair: struct { i64, []const u8 } };
const Node = struct { name: []const u8, kids: []const Node };

fn expectEncode(comptime T: type, v: T, plain: []const u8, typed: []const u8) !void {
    const p = try asun.encode(T, v, gpa);
    defer gpa.free(p);
    try testing.expectEqualStrings(plain, p);
    const t = try asun.encodeTyped(T, v, gpa);
    defer gpa.free(t);
    try testing.expectEqualStrings(typed, t);
}

fn expectDecodeError(comptime T: type, input: []const u8, err: anyerror) !void {
    if (asun.decode(T, input, gpa)) |v| {
        asun.freeDecoded(T, v, gpa);
        std.debug.print("expected {s} for {s}\n", .{ @errorName(err), input });
        return error.TestExpectedError;
    } else |e| try testing.expectEqual(err, @as(anyerror, e));
    // The zero-copy path must fail the same way without leaking.
    if (asun.decodeZerocopy(T, input, gpa)) |r| {
        var rr = r;
        rr.deinit();
        return error.TestExpectedError;
    } else |e| try testing.expectEqual(err, @as(anyerror, e));
}

/// Decode dynamically and compare with `want` (std.json text).
fn expectDynamic(input: []const u8, want: []const u8) !void {
    const v = try asun.decode(std.json.Value, input, gpa);
    defer asun.freeDecoded(std.json.Value, v, gpa);
    const got = try std.json.Stringify.valueAlloc(gpa, v, .{});
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
}

test "null is _ and empty slots are errors" {
    const it = try asun.decode(Item, "{id,label}:(2,_)", gpa);
    try testing.expectEqual(@as(i64, 2), it.id);
    try testing.expect(it.label == null);
    try expectEncode(Item, .{ .id = 2, .label = null }, "{id,label}:(2,_)", "{id@int,label@str}:(2,_)");

    try expectDecodeError(Item, "{id,label}:(2,)", error.EmptySlot);
    try expectDecodeError(Item, "{id,label}:(,x)", error.EmptySlot);
    try expectDecodeError([]const i64, "[1,,3]", error.EmptySlot);
    try expectDecodeError([]const i64, "[1,2,]", error.EmptySlot);
    try expectDecodeError(std.json.Value, "[,]", error.EmptySlot);
    // `null` is an ordinary string, a quoted "_" is the string "_".
    const s = try asun.decode(Item, "{id,label}:(1,null)", gpa);
    defer asun.freeDecoded(Item, s, gpa);
    try testing.expectEqualStrings("null", s.label.?);
    const q = try asun.decode(Item, "{id,label}:(1,\"_\")", gpa);
    defer asun.freeDecoded(Item, q, gpa);
    try testing.expectEqualStrings("_", q.label.?);
    // null into a non-optional field
    try expectDecodeError(User, "{id,name,active,score}:(_,a,true,1)", error.NullNotAllowed);
}

test "field count must match the schema exactly (S1)" {
    try expectDecodeError(Addr, "{city,zip}:(x)", error.FieldCountMismatch);
    try expectDecodeError(Addr, "{city,zip}:(x,1,2)", error.FieldCountMismatch);
    try expectDecodeError(std.json.Value, "{a,b}:(1)", error.FieldCountMismatch);
    try expectDecodeError(std.json.Value, "{a,a}:(1,2)", error.DuplicateField);
    try expectDecodeError(std.json.Value, "{a,\"a\"}:(1,2)", error.DuplicateField);
}

test "scalar hints are authoritative and must fit the target (S3)" {
    try expectDecodeError(Addr, "{city,zip@str}:(x,1)", error.HintMismatch);
    try expectDecodeError(Addr, "{city@int,zip}:(1,1)", error.HintMismatch);
    try expectDecodeError(User, "{id,name,active@int,score}:(1,a,1,1)", error.HintMismatch);
    try expectDecodeError(User, "{id,name,active,score@bool}:(1,a,true,true)", error.HintMismatch);
    try expectDecodeError(Person, "{name,addr@[],tags}:(a,[],[])", error.HintMismatch);
    try expectDecodeError(Person, "{name,addr,tags@{x}}:(a,(b,1),(c))", error.HintMismatch);
    // @int needs an integer literal, @float accepts ints, @str takes text.
    try expectDecodeError(std.json.Value, "{a@int}:(1.5)", error.HintMismatch);
    try expectDecodeError(std.json.Value, "{a@int}:(007)", error.HintMismatch);
    try expectDecodeError(std.json.Value, "{a@bool}:(yes)", error.HintMismatch);
    try expectDecodeError(User, "{id,name,active,score}:(1,a,yes,1)", error.InvalidBool);
    const u = try asun.decode(User, "{id@int,name@str,active@bool,score@float}:(1,42,true,3)", gpa);
    defer asun.freeDecoded(User, u, gpa);
    try testing.expectEqualStrings("42", u.name);
    try testing.expectEqual(@as(f64, 3), u.score);
    try expectDynamic("{a@str,b@str,c,d}:(42,true,42,_)", "{\"a\":\"42\",\"b\":\"true\",\"c\":42,\"d\":null}");
    // Without a hint an unquoted token into a string target is its text (S2).
    const v = try asun.decode(Addr, "{city,zip}:(90210,1)", gpa);
    defer asun.freeDecoded(Addr, v, gpa);
    try testing.expectEqualStrings("90210", v.city);
}

test "numeric range is checked (S4)" {
    const I8 = struct { v: i8 };
    try expectDecodeError(I8, "{v}:(128)", error.Overflow);
    try expectDecodeError(I8, "{v}:(-129)", error.Overflow);
    const a = try asun.decode(I8, "{v}:(-128)", gpa);
    try testing.expectEqual(@as(i8, -128), a.v);
    const U64 = struct { v: u64 };
    const b = try asun.decode(U64, "{v}:(18446744073709551615)", gpa);
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), b.v);
    try expectDecodeError(U64, "{v}:(18446744073709551616)", error.Overflow);
    try expectDecodeError(U64, "{v}:(-1)", error.Overflow);
    try expectDecodeError(U64, "{v}:(1.0)", error.InvalidNumber);
    try expectDecodeError(U64, "{v}:(1e3)", error.InvalidNumber);
    const F = struct { v: f64 };
    try expectDecodeError(F, "{v}:(1e400)", error.Overflow);
    const tiny = try asun.decode(F, "{v}:(5e-324)", gpa);
    try testing.expectEqual(@as(f64, 5e-324), tiny.v);
    // Dynamic: i64, then u64 (kept exact as number_string), else overflow.
    try expectDynamic("[-9223372036854775808,18446744073709551615]", "[-9223372036854775808,18446744073709551615]");
    try expectDecodeError(std.json.Value, "18446744073709551616", error.Overflow);
    // Non-finite floats have no textual form.
    try testing.expectError(error.NonFiniteFloat, asun.encode(F, .{ .v = std.math.nan(f64) }, gpa));
    try testing.expectError(error.NonFiniteFloat, asun.encode(F, .{ .v = -std.math.inf(f64) }, gpa));
    try testing.expectError(error.NonFiniteFloat, asun.encode(f32, std.math.inf(f32), gpa));
}

test "float formatting is a JSON number and roundtrips" {
    const vals = [_]f64{ 0.0, -0.0, 1.0, 0.1, 1e300, -1e-300, 5e-324, 1.7976931348623157e308, 123456789012345680000.0, 1e21 };
    const out = try asun.encode([]const f64, &vals, gpa);
    defer gpa.free(out);
    // CANONICAL C3: exponent form outside 1e-5 <= |x| < 1e16.
    try testing.expectEqualStrings("[0.0,-0.0,1.0,0.1,1e300,-1e-300,5e-324,1.7976931348623157e308,1.2345678901234568e20,1e21]", out);
    const back = try asun.decode([]const f64, out, gpa);
    defer gpa.free(back);
    for (vals, back) |want, got| {
        try testing.expectEqual(want, got);
        try testing.expectEqual(std.math.signbit(want), std.math.signbit(got));
    }
}

test "strings are quoted exactly when S7 or the grammar require it" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "plain", "plain" },
        .{ "two words", "two words" },
        .{ "", "\"\"" },
        .{ "_", "\"_\"" },
        .{ "true", "\"true\"" },
        .{ "false", "\"false\"" },
        .{ "42", "\"42\"" },
        .{ "-1.5e3", "\"-1.5e3\"" },
        .{ "null", "null" },
        // CANONICAL C4: only an exact GRAMMAR `number` is quoted.
        .{ "007", "007" },
        .{ "+1", "+1" },
        .{ ".5", ".5" },
        .{ "5.", "5." },
        .{ "1e", "1e" },
        .{ "-", "-" },
        .{ "- 5", "- 5" },
        .{ "TRUE", "TRUE" },
        .{ "-0", "\"-0\"" },
        .{ "1E+5", "\"1E+5\"" },
        .{ " lead", "\" lead\"" },
        .{ "trail ", "\"trail \"" },
        .{ "a,b", "\"a,b\"" },
        .{ "(x)", "\"(x)\"" },
        .{ "[y]", "\"[y]\"" },
        .{ "{z}", "\"{z}\"" },
        .{ "q\"t", "\"q\\\"t\"" },
        .{ "b\\s", "\"b\\\\s\"" },
        .{ "a/*b", "\"a/*b\"" },
        .{ "a/b*c", "a/b*c" },
        .{ "x@y.com", "x@y.com" },
        .{ "12:30", "12:30" },
        .{ "https://a.com/x", "https://a.com/x" },
        .{ "nl\nx", "\"nl\\nx\"" },
        .{ "tab\tx", "\"tab\\tx\"" },
        .{ "\x01", "\"\\u0001\"" },
        .{ "中文 😀", "中文 😀" },
        .{ "\u{FEFF}bom", "\"\u{FEFF}bom\"" },
    };
    for (cases) |c| {
        const enc = try asun.encode([]const u8, c[0], gpa);
        defer gpa.free(enc);
        try testing.expectEqualStrings(c[1], enc);
        const dec = try asun.decode([]const u8, enc, gpa);
        defer asun.freeDecoded([]const u8, dec, gpa);
        try testing.expectEqualStrings(c[0], dec);
    }
    try testing.expectError(error.Utf8Error, asun.encode([]const u8, "\xff", gpa));
}

test "escapes are strict JSON (S5)" {
    try expectDecodeError([]const u8, "\"a\\x\"", error.InvalidEscape);
    try expectDecodeError([]const u8, "\"\\(\"", error.InvalidEscape);
    try expectDecodeError([]const u8, "a\\b", error.InvalidEscape);
    try expectDecodeError([]const u8, "\"\\ud800\"", error.InvalidEscape);
    try expectDecodeError([]const u8, "\"tab\there\"", error.ControlCharacter);
    const s = try asun.decode([]const u8, "\"\\u00e9\\/\\ud83d\\ude00\"", gpa);
    defer gpa.free(s);
    try testing.expectEqualStrings("é/😀", s);
}

test "BOM, comments and line endings are layout (S10)" {
    const input = "\u{FEFF} /* lead */ {id /* c */ ,\r\n label}:\r\n( 1 , /* x */ hello world /* y */ )\n";
    const it = try asun.decode(Item, input, gpa);
    defer asun.freeDecoded(Item, it, gpa);
    try testing.expectEqual(@as(i64, 1), it.id);
    try testing.expectEqualStrings("hello world", it.label.?);
    try expectDecodeError(Item, "{id,label}:(1,x) /* open", error.UnclosedComment);
    try expectDecodeError(Item, "", error.EmptyDocument);
    try expectDecodeError(Item, "\u{FEFF} /* only */ ", error.EmptyDocument);
}

test "plain mode emits structural bindings for every nested shape (S8)" {
    const p = Person{ .name = "Ann", .addr = .{ .city = "San Jose, CA", .zip = 95112 }, .tags = &.{ "a", "" } };
    try expectEncode(Person, p, "{name,addr@{city,zip},tags@[]}:(Ann,(\"San Jose, CA\",95112),[a,\"\"])", "{name@str,addr@{city@str,zip@int},tags@[str]}:(Ann,(\"San Jose, CA\",95112),[a,\"\"])");
    // A typed decoder may accept a missing structural binding.
    const q = try asun.decode(Person, "{name,addr,tags}:(Ann,(x,1),[a])", gpa);
    defer asun.freeDecoded(Person, q, gpa);
    try testing.expectEqualStrings("x", q.addr.city);
    // An untyped decoder rejects a tuple without a schema (1.7 S13).
    try expectDecodeError(std.json.Value, "{name,addr}:(Ann,(x,1))", error.UnboundTuple);
}

test "rows: empty, schema-mapped and nested" {
    try expectEncode([]const User, &.{}, "[]", "[]");
    const rows = try asun.decode([]const User, "[{id,name,active,score}]:", gpa);
    try testing.expectEqual(@as(usize, 0), rows.len);
    const rows2 = try asun.decode([]const User, "[]", gpa);
    try testing.expectEqual(@as(usize, 0), rows2.len);
    // fields in a different order / extra fields / missing optional fields
    const r = try asun.decode([]const Item, "[{extra,label,id}]:(x,a,1),(y,_,2)", gpa);
    defer asun.freeDecoded([]const Item, r, gpa);
    try testing.expectEqual(@as(i64, 2), r[1].id);
    try testing.expectEqualStrings("a", r[0].label.?);
    const r2 = try asun.decode(Item, "{id}:(7)", gpa);
    try testing.expectEqual(@as(i64, 7), r2.id);
    try testing.expect(r2.label == null);
    try expectDecodeError([]const Item, "[{id,label}]:(1,a),", error.Eof);
    try expectDecodeError([]const Item, "[{id,label}]:(1,a),_", error.UnexpectedCharacter);
    try expectDecodeError(Item, "{id,label}:(1,a),(2,b)", error.TrailingCharacters);
}

test "typed maps: std hash maps with @[K:V] bindings (S11)" {
    const WithMap = struct { id: i64, attrs: std.StringHashMap(i64) };
    var m = std.StringHashMap(i64).init(gpa);
    defer m.deinit();
    try m.put("k:1", 1);
    const v = WithMap{ .id = 1, .attrs = m };
    try expectEncode(WithMap, v, "{id,attrs@[:]}:(1,[\"k:1\":1])", "{id@int,attrs@[str:int]}:(1,[\"k:1\":1])");

    const d = try asun.decode(WithMap, "{id,attrs@[str:int]}:(1,[a:1,\"b:c\":2, x y : 3])", gpa);
    defer asun.freeDecoded(WithMap, d, gpa);
    try testing.expectEqual(@as(u32, 3), d.attrs.count());
    try testing.expectEqual(@as(i64, 2), d.attrs.get("b:c").?);
    try testing.expectEqual(@as(i64, 3), d.attrs.get("x y").?);

    // values may contain ':'; empty map is []
    const T2 = struct { times: std.array_hash_map.String([]const u8) };
    const t = try asun.decode(T2, "{times@[:]}:([start:12:30,end:\"13:00\"])", gpa);
    defer asun.freeDecoded(T2, t, gpa);
    try testing.expectEqualStrings("12:30", t.times.get("start").?);
    try testing.expectEqualStrings("start", t.times.keys()[0]);
    const e = try asun.decode(T2, "{times@[:]}:([])", gpa);
    defer asun.freeDecoded(T2, e, gpa);
    try testing.expectEqual(@as(usize, 0), e.times.count());

    // integer keys
    const T3 = struct { byid: std.AutoHashMap(i32, bool) };
    const i = try asun.decode(T3, "{byid@[int:bool]}:([-1:true,2:false])", gpa);
    defer asun.freeDecoded(T3, i, gpa);
    try testing.expectEqual(true, i.byid.get(-1).?);
    try expectDecodeError(T3, "{byid@[int:bool]}:([\"1\":true])", error.InvalidMapKey);
    try expectDecodeError(T3, "{byid@[:]}:([x:true])", error.InvalidMapKey);

    try expectDecodeError(WithMap, "{id,attrs@[:]}:(1,[a:1,a:2])", error.DuplicateKey);
    try expectDecodeError(WithMap, "{id,attrs@[:]}:(1,[a:1,b])", error.ExpectedMapEntry);
    try expectDecodeError(WithMap, "{id,attrs@[]}:(1,[a:1])", error.HintMismatch);
    try expectDecodeError(WithMap, "{id,attrs@[:]}:(1,[_:1])", error.InvalidMapKey);
    try expectDecodeError(WithMap, "{id,attrs@[:]}:(1,[true:1])", error.InvalidMapKey);
    try testing.expectError(error.TopLevelMap, asun.encode(std.StringHashMap(i64), m, gpa));
}

test "dynamic maps and arrays without map bindings" {
    try expectDynamic("{m@[:],a}:([x:1,y:_],[x:1])", "{\"m\":{\"x\":1,\"y\":null},\"a\":[\"x:1\"]}");
    try expectDynamic("{m@[int:str]}:([7:a,-3:b])", "{\"m\":{\"7\":\"a\",\"-3\":\"b\"}}");
    // 007 is not an integer literal (S3), so it is not an @int key.
    try expectDecodeError(std.json.Value, "{m@[int:str]}:([007:a])", error.HintMismatch);
    try expectDecodeError(std.json.Value, "{m@[:]}:([1.5:a])", error.InvalidMapKey);
    try expectDecodeError(std.json.Value, "{m@[:]}:([a:1,a:2])", error.DuplicateKey);
    try expectDecodeError(std.json.Value, "{m@[:]}:([7:1,7:2])", error.DuplicateKey);
    // 1.7 S11: an integer key, then a string key
    try expectDecodeError(std.json.Value, "{m@[:]}:([7:1,\"7\":2])", error.MixedKeys);
}

test "enums and tagged unions" {
    const W = struct { c: Color, s: Shape, ss: []const Shape };
    const v = W{ .c = .green, .s = .{ .rect = .{ .w = 3, .h = 4 } }, .ss = &.{ .none, .{ .circle = 1.5 }, .{ .pair = .{ 7, "x,y" } } } };
    // C11 (1.7): Shape has data variants, so its void variant is `[none]`.
    const want = "{c,s,ss@[]}:(green,[rect,3.0,4.0],[[none],[circle,1.5],[pair,7,\"x,y\"]])";
    try expectEncode(W, v, want, "{c,s,ss@[]}:(green,[rect,3.0,4.0],[[none],[circle,1.5],[pair,7,\"x,y\"]])");
    const d = try asun.decode(W, want, gpa);
    defer asun.freeDecoded(W, d, gpa);
    try testing.expectEqual(Color.green, d.c);
    try testing.expectEqual(@as(f64, 4), d.s.rect.h);
    try testing.expectEqualStrings("x,y", d.ss[2].pair[1]);
    try expectDecodeError(W, "{c,s,ss}:(purple,none,[])", error.UnknownVariant);
    try expectDecodeError(W, "{c,s,ss}:(red,[circle],[])", error.FieldCountMismatch);
    try expectDecodeError(W, "{c,s,ss}:(red,[nope,1],[])", error.UnknownVariant);
    try expectDecodeError(W, "{c@int,s,ss}:(1,none,[])", error.HintMismatch);
    const top = try asun.encode(Shape, .{ .circle = 2 }, gpa);
    defer gpa.free(top);
    try testing.expectEqualStrings("[circle,2.0]", top);
}

test "tuples, recursion and unit-like values" {
    const WithTup = struct { pt: struct { i64, i64 }, mixed: struct { []const u8, bool, ?f64 } };
    const v = WithTup{ .pt = .{ 1, 2 }, .mixed = .{ "x y", true, null } };
    try expectEncode(WithTup, v, "{pt@[],mixed@[]}:([1,2],[x y,true,_])", "{pt@[],mixed@[]}:([1,2],[x y,true,_])");
    const d = try asun.decode(WithTup, "{pt@[],mixed@[]}:([1,2],[x y,true,_])", gpa);
    defer asun.freeDecoded(WithTup, d, gpa);
    try testing.expectEqual(@as(i64, 2), d.pt[1]);
    try expectDecodeError(WithTup, "{pt,mixed}:([1],[a,true,_])", error.FieldCountMismatch);

    // A recursive type's binding is expanded as deep as the value (CANONICAL C8).
    const leaf = Node{ .name = "leaf", .kids = &.{} };
    const root = Node{ .name = "root", .kids = &.{ .{ .name = "mid", .kids = &.{leaf} }, leaf } };
    const want = "{name,kids@[{name,kids@[{name,kids@[]}]}]}:(root,[(mid,[(leaf,[])]),(leaf,[])])";
    try expectEncode(Node, root, want, "{name@str,kids@[{name@str,kids@[{name@str,kids@[]}]}]}:(root,[(mid,[(leaf,[])]),(leaf,[])])");
    const n = try asun.decode(Node, want, gpa);
    defer asun.freeDecoded(Node, n, gpa);
    try testing.expectEqualStrings("leaf", n.kids[0].kids[0].name);

    // Zero-field structs: `()` with `@{}`; `_` (Rust's unit struct) is accepted.
    const Unit = struct {};
    const HasUnit = struct { u: Unit, e: void, x: i64 };
    try expectEncode(HasUnit, .{ .u = .{}, .e = {}, .x = 1 }, "{u@{},e,x}:((),_,1)", "{u@{},e,x@int}:((),_,1)");
    const hu = try asun.decode(HasUnit, "{u,e,x}:(_,_,1)", gpa);
    try testing.expectEqual(@as(i64, 1), hu.x);
}

test "dynamic encode infers bindings from the values" {
    const src =
        \\{"id":1,"tags":["a","b"],"addr":{"city":"X"},"rows":[{"a":1},{"a":2,"b":"_"}],"m":null}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, src, .{});
    defer parsed.deinit();
    const out = try asun.encode(std.json.Value, parsed.value, gpa);
    defer gpa.free(out);
    try testing.expectEqualStrings("{id,tags@[],addr@{city},rows@[{a,b}],m}:(1,[a,b],(X),[(1,_),(2,\"_\")],_)", out);
    const typed = try asun.encodeTyped(std.json.Value, parsed.value, gpa);
    defer gpa.free(typed);
    try testing.expectEqualStrings("{id@int,tags@[str],addr@{city@str},rows@[{a@int,b@str}],m}:(1,[a,b],(X),[(1,_),(2,\"_\")],_)", typed);
    // the result decodes back to the same JSON (missing keys become null)
    try expectDynamic(out,
        \\{"id":1,"tags":["a","b"],"addr":{"city":"X"},"rows":[{"a":1,"b":null},{"a":2,"b":"_"}],"m":null}
    );

    const rows_src =
        \\[{"id":1},{"id":2,"x":true}]
    ;
    const rows = try std.json.parseFromSlice(std.json.Value, gpa, rows_src, .{});
    defer rows.deinit();
    const r = try asun.encode(std.json.Value, rows.value, gpa);
    defer gpa.free(r);
    try testing.expectEqualStrings("[{id,x}]:(1,_),(2,true)", r);

    const bad = try std.json.parseFromSlice(std.json.Value, gpa, "{\"a\":[{\"k\":1},2]}", .{});
    defer bad.deinit();
    try testing.expectError(error.InconsistentShape, asun.encode(std.json.Value, bad.value, gpa));
}

test "pretty output decodes and keeps bindings" {
    const W = struct { id: i64, tags: []const []const u8, rows: []const Addr, m: std.array_hash_map.String(i64) };
    var m: std.array_hash_map.String(i64) = .empty;
    defer m.deinit(gpa);
    try m.put(gpa, "a", 1);
    const v = W{ .id = 1, .tags = &.{ "x", "y z" }, .rows = &.{ .{ .city = "A", .zip = 1 }, .{ .city = "", .zip = 2 } }, .m = m };
    for ([_]bool{ false, true }) |typed| {
        const out = if (typed) try asun.encodePrettyTyped(W, v, gpa) else try asun.encodePretty(W, v, gpa);
        defer gpa.free(out);
        const d = try asun.decode(W, out, gpa);
        defer asun.freeDecoded(W, d, gpa);
        try testing.expectEqualStrings("y z", d.tags[1]);
        try testing.expectEqual(@as(i64, 1), d.m.get("a").?);
        try testing.expectEqual(@as(i32, 2), d.rows[1].zip);
    }
    const empty = try asun.encodePretty([]const Addr, &.{}, gpa);
    defer gpa.free(empty);
    try testing.expectEqualStrings("[]", empty);
}

test "zero-copy decode borrows unescaped strings" {
    const input = "{id,label}:(1,hello)";
    var r = try asun.decodeZerocopy(Item, input, gpa);
    defer r.deinit();
    const l = r.value.label.?;
    try testing.expect(@intFromPtr(l.ptr) >= @intFromPtr(input.ptr) and @intFromPtr(l.ptr) < @intFromPtr(input.ptr) + input.len);
}

test "binary: enums, unions, maps and pointers roundtrip" {
    const Tree = struct { v: i64, next: ?*const @This() };
    const W = struct { c: Color, s: []const Shape, m: std.array_hash_map.String(i64), t: Tree };
    var m: std.array_hash_map.String(i64) = .empty;
    defer m.deinit(gpa);
    try m.put(gpa, "a", 1);
    try m.put(gpa, "b", -2);
    const tail = Tree{ .v = 2, .next = null };
    const v = W{ .c = .blue, .s = &.{ .none, .{ .circle = 1.5 }, .{ .pair = .{ 3, "p" } } }, .m = m, .t = .{ .v = 1, .next = &tail } };
    const bin = try asun.encodeBinary(W, v, gpa);
    defer gpa.free(bin);
    // enum = uvarint index (blue = 2), first byte of the payload
    try testing.expectEqual(@as(u8, 2), bin[0]);
    const d = try asun.decodeBinary(W, bin, gpa);
    defer asun.freeBinaryDecoded(W, d, gpa);
    try testing.expectEqual(Color.blue, d.c);
    try testing.expectEqualStrings("p", d.s[2].pair[1]);
    try testing.expectEqual(@as(i64, -2), d.m.get("b").?);
    try testing.expectEqual(@as(i64, 2), d.t.next.?.v);
    try testing.expect(d.t.next.?.next == null);
    // truncated input fails cleanly
    try testing.expectError(error.Eof, asun.decodeBinary(W, bin[0 .. bin.len - 1], gpa));
}

test "error paths do not leak" {
    // Fail late, after strings, slices and map entries were allocated.
    const W = struct { name: []const u8, tags: []const []const u8, m: std.StringHashMap([]const u8), n: i8 };
    try expectDecodeError(W, "{name,tags@[],m@[:],n}:(\"a\\nb\",[x,\"y\\t\"],[k:\"v\\n\",j:w],999)", error.Overflow);
    try expectDecodeError(W, "{name,tags@[],m@[:],n}:(a,[x,y],[k:v,k:w],1)", error.DuplicateKey);
    try expectDecodeError([]const Node, "[{name,kids@[]}]:(a,[(b,[(c,[])])]),(d,[(e,[(f,[)])])", error.EmptySlot);
    try expectDecodeError(std.json.Value, "{a@[{b@[:]}]}:([([x:\"1\\n\"]),([y:1,y:2])])", error.DuplicateKey);
}

test "decoding an encoder-identical schema matches the general path" {
    // Exactly the text encode/encodeTyped write (schema parse is skipped)...
    const u = User{ .id = 1, .name = "true", .active = false, .score = 0.5 };
    const plain = try asun.encode(User, u, gpa);
    defer gpa.free(plain);
    const a = try asun.decode(User, plain, gpa);
    defer asun.freeDecoded(User, a, gpa);
    // ...and the same document with layout (schema parsed).
    const b = try asun.decode(User, "{ id , name , active , score }:(1,\"true\",false,0.5)", gpa);
    defer asun.freeDecoded(User, b, gpa);
    try testing.expectEqualStrings(a.name, b.name);
    try testing.expectEqual(a.score, b.score);
    try expectDecodeError(User, "{id,name,active,score}:(1,a,true)", error.FieldCountMismatch);
    try expectDecodeError(User, "{id@int,name@str,active@bool,score@float}:(1,a,true,x)", error.InvalidNumber);
    // A @[str:...] key type makes `true` a string key; without it, it is an error.
    const WithMap = struct { id: i64, attrs: std.StringHashMap(i64) };
    const m = try asun.decode(WithMap, "{id@int,attrs@[str:int]}:(1,[true:1,42:2])", gpa);
    defer asun.freeDecoded(WithMap, m, gpa);
    try testing.expectEqual(@as(i64, 1), m.attrs.get("true").?);
    try testing.expectEqual(@as(i64, 2), m.attrs.get("42").?);
    try expectDecodeError(WithMap, "{id,attrs@[:]}:(1,[true:1])", error.InvalidMapKey);
}

test "float text: parse is correctly rounded, short decimals print shortest" {
    const cases = [_]struct { []const u8, f64 }{
        .{ "0.1", 0.1 },                                         .{ "50.5", 50.5 },
        .{ "1e22", 1e22 },                                       .{ "1e23", 1e23 },
        .{ "9007199254740993", 9007199254740992 },               .{ "-0.0", -0.0 },
        .{ "123.456e-2", 1.23456 },                              .{ "0.000001", 1e-6 },
        .{ "2.2250738585072014e-308", 2.2250738585072014e-308 },
    };
    for (cases) |c| {
        const v = try asun.decode(f64, c[0], gpa);
        try testing.expectEqual(@as(u64, @bitCast(c[1])), @as(u64, @bitCast(v)));
    }
    const f = try asun.decode(f32, "1.500000053056283e-7", gpa);
    try testing.expectEqual(@as(f32, 1.5e-7), f);
    const vals = [_]f64{ 50.5, 0.001, 123.456, 1e-5, -2.25, 0.30000000000000004, 98765.4321 };
    const out = try asun.encode([]const f64, &vals, gpa);
    defer gpa.free(out);
    try testing.expectEqualStrings("[50.5,0.001,123.456,0.00001,-2.25,0.30000000000000004,98765.4321]", out);
}

// ============================================================================
// Canonical text encoding (conformance/canonical/CANONICAL.md, C1-C12)
// ============================================================================

fn parseJson(text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, gpa, text, .{});
}

test "C3: shortest digits at the value's own precision" {
    const d = [_]f64{ 1e16, 9999999999999998.0, 1e15, 1e-5, 1e-6, 123456789.125, 0.30000000000000004, -2.5e-7, 1e100 };
    const od = try asun.encode([]const f64, &d, gpa);
    defer gpa.free(od);
    try testing.expectEqualStrings("[1e16,9999999999999998.0,1000000000000000.0,0.00001,1e-6,123456789.125,0.30000000000000004,-2.5e-7,1e100]", od);
    // f32: shortest digits that round-trip as f32; above 2^24 an integral
    // f32 can have fewer digits than its exact value (2^32 -> 4294967300.0).
    const f = [_]f32{ 1.5e-7, 0.1, 16777216, 4294967296, 3.4028235e38, -0.0, 1.0e-5, 98765.43 };
    const of = try asun.encode([]const f32, &f, gpa);
    defer gpa.free(of);
    try testing.expectEqualStrings("[1.5e-7,0.1,16777216.0,4294967300.0,3.4028235e38,-0.0,0.00001,98765.43]", of);
    const back = try asun.decode([]const f32, of, gpa);
    defer gpa.free(back);
    for (f, back) |want, got| try testing.expectEqual(@as(u32, @bitCast(want)), @as(u32, @bitCast(got)));
}

test "C6: field names matching [A-Za-z0-9_]+ are bare" {
    const F = struct { b: i64, @"65": i64, @"007": i64, true: i64, null: i64, _: i64, @"a-b": i64 };
    const v = F{ .b = 1, .@"65" = 2, .@"007" = 3, .true = 4, .null = 5, ._ = 6, .@"a-b" = 7 };
    try expectEncode(F, v, "{b,65,007,true,null,_,\"a-b\"}:(1,2,3,4,5,6,7)", "{b@int,65@int,007@int,true@int,null@int,_@int,\"a-b\"@int}:(1,2,3,4,5,6,7)");
    const d = try asun.decode(F, "{b,65,007,true,null,_,\"a-b\"}:(1,2,3,4,5,6,7)", gpa);
    try testing.expectEqual(@as(i64, 6), d._);
    try testing.expectEqual(@as(i64, 4), d.true);
}

test "C7: std.json.Value fields get bindings merged across all rows" {
    const Row = struct { id: i64, x: std.json.Value };
    const a = try parseJson("{\"a\":1}");
    defer a.deinit();
    const b = try parseJson("{\"b\":[1,2],\"a\":1.5}");
    defer b.deinit();
    const rows = [_]Row{ .{ .id = 1, .x = a.value }, .{ .id = 2, .x = b.value }, .{ .id = 3, .x = .null } };
    // union of fields in first-seen order, `_` for a missing one, int + float -> @float
    try expectEncode([]const Row, &rows, "[{id,x@{a,b@[]}}]:(1,(1,_)),(2,(1.5,[1,2])),(3,_)", "[{id@int,x@{a@float,b@[int]}}]:(1,(1,_)),(2,(1.5,[1,2])),(3,_)");
    // a null-only position has no binding; mixed scalars have no hint
    const m = try parseJson("[1,\"s\",true,null]");
    defer m.deinit();
    try expectEncode(Row, .{ .id = 1, .x = m.value }, "{id,x@[]}:(1,[1,s,true,_])", "{id@int,x@[]}:(1,[1,s,true,_])");
    try expectEncode(Row, .{ .id = 1, .x = .null }, "{id,x}:(1,_)", "{id@int,x}:(1,_)");
    // a column (the field x across rows) holding values of different kinds (1.7)
    const s = try parseJson("2");
    defer s.deinit();
    try testing.expectError(error.MixedColumn, asun.encode([]const Row, &.{ .{ .id = 1, .x = b.value.object.get("b").? }, .{ .id = 2, .x = s.value } }, gpa));
    try testing.expectError(error.MixedColumn, asun.encode([]const Row, &.{ .{ .id = 1, .x = a.value }, .{ .id = 2, .x = m.value } }, gpa));
    // incompatible shapes at an array-element position
    const shapes = try parseJson("[[1],2]");
    defer shapes.deinit();
    try testing.expectError(error.InconsistentShape, asun.encode(Row, .{ .id = 1, .x = shapes.value }, gpa));
    // a top-level slice of objects is rows
    try expectEncode([]const std.json.Value, &.{ a.value, b.value }, "[{a,b@[]}]:(1,_),(1.5,[1,2])", "[{a@float,b@[int]}]:(1,_),(1.5,[1,2])");
    // first-seen = order in the written document: map values in key order (C9),
    // whatever the insertion or hash order
    const M = struct { m: std.array_hash_map.String(std.json.Value) };
    const first = try parseJson("{\"first\":1}");
    defer first.deinit();
    const second = try parseJson("{\"second\":\"x\"}");
    defer second.deinit();
    var dm: std.array_hash_map.String(std.json.Value) = .empty;
    defer dm.deinit(gpa);
    try dm.put(gpa, "z", first.value);
    try dm.put(gpa, "a", second.value);
    try expectEncode(M, .{ .m = dm }, "{m@[:{second,first}]}:([a:(x,_),z:(_,1)])", "{m@[str:{second@str,first@int}]}:([a:(x,_),z:(_,1)])");
}

test "C8: recursive bindings are expanded to the depth present in the data" {
    const L = struct { v: i64, next: ?*const @This() };
    const l3 = L{ .v = 3, .next = null };
    const l2 = L{ .v = 2, .next = &l3 };
    try expectEncode(L, .{ .v = 1, .next = &l2 }, "{v,next@{v,next@{v,next}}}:(1,(2,(3,_)))", "{v@int,next@{v@int,next@{v@int,next}}}:(1,(2,(3,_)))");
    try expectEncode(L, .{ .v = 1, .next = null }, "{v,next}:(1,_)", "{v@int,next}:(1,_)");
    // rows: as deep as the deepest row
    try expectEncode([]const L, &.{ .{ .v = 1, .next = null }, l2 }, "[{v,next@{v,next}}]:(1,_),(2,(3,_))", "[{v@int,next@{v@int,next}}]:(1,_),(2,(3,_))");
    // non-recursive parts of a recursive type stay type-derived at every depth
    const NM2 = struct { v: i64, meta: Addr, tags: []const []const u8, kids: []const @This() };
    const leaf2 = NM2{ .v = 2, .meta = .{ .city = "b", .zip = 2 }, .tags = &.{}, .kids = &.{} };
    try expectEncode(NM2, .{ .v = 1, .meta = .{ .city = "a", .zip = 1 }, .tags = &.{"x"}, .kids = &.{leaf2} }, "{v,meta@{city,zip},tags@[],kids@[{v,meta@{city,zip},tags@[],kids@[]}]}:(1,(a,1),[x],[(2,(b,2),[],[])])", "{v@int,meta@{city@str,zip@int},tags@[str],kids@[{v@int,meta@{city@str,zip@int},tags@[str],kids@[]}]}:(1,(a,1),[x],[(2,(b,2),[],[])])");
    // a recursive type below a non-recursive one is expanded once from its type
    const Holder = struct { n: ?Node };
    try expectEncode(Holder, .{ .n = null }, "{n@{name,kids@[]}}:(_)", "{n@{name@str,kids@[]}}:(_)");
    // recursion through a map: the innermost map keeps its key type
    const NM = struct { v: i64, kids: std.array_hash_map.String(@This()) };
    var inner: std.array_hash_map.String(NM) = .empty;
    defer inner.deinit(gpa);
    var outer: std.array_hash_map.String(NM) = .empty;
    defer outer.deinit(gpa);
    try outer.put(gpa, "x", .{ .v = 2, .kids = inner });
    try expectEncode(NM, .{ .v = 1, .kids = outer }, "{v,kids@[:{v,kids@[:]}]}:(1,[x:(2,[])])", "{v@int,kids@[str:{v@int,kids@[str:]}]}:(1,[x:(2,[])])");
    // the decoder reads the deeper header
    const d = try asun.decode([]const L, "[{v,next@{v,next}}]:(1,_),(2,(3,_))", gpa);
    defer asun.freeDecoded([]const L, d, gpa);
    try testing.expectEqual(@as(i64, 3), d[1].next.?.v);
}

test "C9: map keys are sorted for every map type" {
    const W = struct { s: std.StringHashMap(i64), i: std.AutoHashMapUnmanaged(i32, bool), a: std.array_hash_map.String(i64) };
    var s = std.StringHashMap(i64).init(gpa);
    defer s.deinit();
    for ([_][]const u8{ "q", "b", "é", "B", "a:b", "007", "" }, 0..) |k, n| try s.put(k, @intCast(n));
    var i: std.AutoHashMapUnmanaged(i32, bool) = .empty;
    defer i.deinit(gpa);
    for ([_]i32{ 5, -3, 100, 0 }) |k| try i.put(gpa, k, k > 0);
    // more entries than the stack buffer, inserted in reverse
    var a: std.array_hash_map.String(i64) = .empty;
    defer a.deinit(gpa);
    var names: [20][2]u8 = undefined;
    var n: usize = 20;
    while (n > 0) {
        n -= 1;
        names[n] = .{ 'k', @intCast('A' + n) };
        try a.put(gpa, &names[n], @intCast(n));
    }
    const out = try asun.encode(W, .{ .s = s, .i = i, .a = a }, gpa);
    defer gpa.free(out);
    try testing.expectEqualStrings("{s@[:],i@[:],a@[:]}:([\"\":6,007:5,B:3,\"a:b\":4,b:1,q:0,é:2],[-3:false,0:false,5:true,100:true]," ++
        "[kA:0,kB:1,kC:2,kD:3,kE:4,kF:5,kG:6,kH:7,kI:8,kJ:9,kK:10,kL:11,kM:12,kN:13,kO:14,kP:15,kQ:16,kR:17,kS:18,kT:19])", out);
}

test "C10: top-level slices that cannot carry a binding are errors" {
    try testing.expectError(error.NoBinding, asun.encode([]const ?Addr, &.{.{ .city = "a", .zip = 1 }}, gpa));
    try testing.expectError(error.NoBinding, asun.encode([]const []const Addr, &.{}, gpa));
    try testing.expectError(error.NoBinding, asun.encode([]const std.StringHashMapUnmanaged(i64), &.{}, gpa));
    try expectEncode([]const []const i64, &.{ &.{ 1, 2 }, &.{} }, "[[1,2],[]]", "[[1,2],[]]");
    const a = Addr{ .city = "a", .zip = 1 };
    try expectEncode([]const *const Addr, &.{&a}, "[{city,zip}]:(a,1)", "[{city@str,zip@int}]:(a,1)");
    // dynamic: rows only when every element is an object
    const o = try parseJson("{\"a\":1}");
    defer o.deinit();
    try testing.expectError(error.NoBinding, asun.encode([]const std.json.Value, &.{ o.value, .null }, gpa));
    try expectEncode([]const std.json.Value, &.{ .{ .integer = 1 }, .null }, "[1,_]", "[1,_]");
}

test "C11: enum payloads and tuple elements cannot be structs or maps" {
    const Ev = union(enum) { unit, wrap: Addr };
    try testing.expectError(error.NoBinding, asun.encode(Ev, .unit, gpa));
    const Ev2 = union(enum) { m: std.StringHashMapUnmanaged(i64), n: i64 };
    const W2 = struct { id: i64, e: ?Ev2 };
    try testing.expectError(error.NoBinding, asun.encode(W2, .{ .id = 1, .e = null }, gpa));
    const T = struct { id: i64, t: struct { i64, Addr } };
    try testing.expectError(error.NoBinding, asun.encode(T, .{ .id = 1, .t = .{ 1, .{ .city = "a", .zip = 1 } } }, gpa));
    // a struct declared inline in the union is a struct variant: flattened
    try expectEncode(Shape, .{ .rect = .{ .w = 1, .h = 2 } }, "[rect,1.0,2.0]", "[rect,1.0,2.0]");
    // a std.json.Value in a tuple is judged from its value
    const o = try parseJson("[1,{\"a\":1}]");
    defer o.deinit();
    const TD = struct { t: struct { i64, std.json.Value } };
    try testing.expectError(error.NoBinding, asun.encode(TD, .{ .t = .{ 1, o.value } }, gpa));
    try expectEncode(TD, .{ .t = .{ 1, o.value.array.items[0] } }, "{t@[]}:([1,1])", "{t@[]}:([1,1])");
}

test "C12: pretty layout spaces every inline depth and has no trailing newline" {
    const p = Person{ .name = "Ann", .addr = .{ .city = "NYC", .zip = 10001 }, .tags = &.{ "a", "b" } };
    const out = try asun.encodePretty(Person, p, gpa);
    defer gpa.free(out);
    try testing.expectEqualStrings("{name, addr@{city, zip}, tags@[]}:(Ann, (NYC, 10001), [a, b])", out);
    const rows = try asun.encodePretty([]const Addr, &.{ .{ .city = "a", .zip = 1 }, .{ .city = "b,c", .zip = 2 } }, gpa);
    defer gpa.free(rows);
    try testing.expectEqualStrings("[{city, zip}]:\n  (a, 1),\n  (\"b,c\", 2)", rows);
    const m = try asun.prettyFormat("{m@[:]}:([a:1,b:[x,y]])", gpa);
    defer gpa.free(m);
    try testing.expectEqualStrings("{m@[:]}:([a:1, b:[x, y]])", m);
}

fn repeat(a: std.mem.Allocator, s: []const u8, n: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..n) |_| try out.appendSlice(a, s);
    return out.items;
}

test "C13: documents nest at most 128 brackets, encode and decode" {
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const a = arena_impl.allocator();
    const L = struct { v: i64, next: ?*const @This() };
    const list = struct {
        fn make(al: std.mem.Allocator, n: usize) !L {
            var head: ?*const L = null;
            var i = n;
            while (i > 1) : (i -= 1) {
                const p = try al.create(L);
                p.* = .{ .v = @intCast(i), .next = head };
                head = p;
            }
            return .{ .v = 1, .next = head };
        }
    }.make;

    // A 128-node list: schema and data depth 128, encodes and round-trips.
    const l128 = try list(a, 128);
    for ([_]bool{ false, true }) |typed| {
        const out = if (typed) try asun.encodePrettyTyped(L, l128, gpa) else try asun.encode(L, l128, gpa);
        defer gpa.free(out);
        const d = try asun.decode(L, out, gpa);
        defer asun.freeDecoded(L, d, gpa);
        var n: usize = 1;
        var cur = d.next;
        while (cur) |c| : (cur = c.next) n += 1;
        try testing.expectEqual(@as(usize, 128), n);
    }
    // 129 nodes would be depth 129.
    const l129 = try list(a, 129);
    try testing.expectError(error.DepthLimit, asun.encode(L, l129, gpa));
    try testing.expectError(error.DepthLimit, asun.encodeTyped(L, l129, gpa));
    try testing.expectError(error.DepthLimit, asun.encodePretty(L, l129, gpa));
    // Rows: the header's `[` adds one to the schema depth.
    const r127 = try asun.encode([]const L, &.{try list(a, 127)}, gpa);
    defer gpa.free(r127);
    try testing.expectError(error.DepthLimit, asun.encode([]const L, &.{l128}, gpa));

    // Dynamic arrays: depth 128 ok, 129 is an error both ways.
    const arr128 = try std.mem.concat(a, u8, &.{ try repeat(a, "[", 128), try repeat(a, "]", 128) });
    const arr129 = try std.mem.concat(a, u8, &.{ try repeat(a, "[", 129), try repeat(a, "]", 129) });
    const j128 = try std.json.parseFromSliceLeaky(std.json.Value, a, arr128, .{});
    const j129 = try std.json.parseFromSliceLeaky(std.json.Value, a, arr129, .{});
    const e128 = try asun.encode(std.json.Value, j128, gpa);
    defer gpa.free(e128);
    try testing.expectEqualStrings(arr128, e128);
    try testing.expectError(error.DepthLimit, asun.encode(std.json.Value, j129, gpa));
    try expectDynamic(arr128, arr128);
    try expectDecodeError(std.json.Value, arr129, error.MaxDepthExceeded);

    // Decoding: schema depth 129 (typed and dynamic), a rows header of depth
    // 129 and a skipped value of depth 129 are rejected; 128 is accepted.
    const doc129 = try std.mem.concat(a, u8, &.{ try repeat(a, "{v,next@", 128), "{v,next}", try repeat(a, "}", 128), ":", try repeat(a, "(1,", 128), "(129,_)", try repeat(a, ")", 128) });
    try expectDecodeError(L, doc129, error.MaxDepthExceeded);
    try expectDecodeError(std.json.Value, doc129, error.MaxDepthExceeded);
    const rows128 = try std.mem.concat(a, u8, &.{ "[", try repeat(a, "{a@", 126), "{a}", try repeat(a, "}", 126), "]:", try repeat(a, "(", 127), "1", try repeat(a, ")", 127) });
    const rows129 = try std.mem.concat(a, u8, &.{ "[", try repeat(a, "{a@", 127), "{a}", try repeat(a, "}", 127), "]:", try repeat(a, "(", 128), "1", try repeat(a, ")", 128) });
    const ok_rows = try asun.decode(std.json.Value, rows128, gpa);
    asun.freeDecoded(std.json.Value, ok_rows, gpa);
    try expectDecodeError(std.json.Value, rows129, error.MaxDepthExceeded);
    const Id = struct { id: i64 };
    const skip128 = try std.mem.concat(a, u8, &.{ "{id,x}:(1,", try repeat(a, "[", 127), try repeat(a, "]", 127), ")" });
    const skip129 = try std.mem.concat(a, u8, &.{ "{id,x}:(1,", try repeat(a, "[", 128), try repeat(a, "]", 128), ")" });
    try testing.expectEqual(@as(i64, 1), (try asun.decode(Id, skip128, gpa)).id);
    try expectDecodeError(Id, skip129, error.MaxDepthExceeded);
}
