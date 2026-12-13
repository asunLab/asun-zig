//! ASUN text grammar v1.7 semantic rules: column types (S12), map key types
//! (S11), tuples need a schema (S13), dynamic integer range (S4), integers
//! into float targets (S3), and the canonical encoder rules C7
//! (`mixed-column`) and C11 (enum form). Every test runs under
//! std.testing.allocator, so leaks (including on error paths) fail the test.

const std = @import("std");
const asun = @import("asun");
const testing = std.testing;
const gpa = testing.allocator;

const Zip = struct { zip: []const u8 };
const OptZip = struct { zip: ?[]const u8 };
const Color = enum { red, green, blue };
const Shape = union(enum) { none, circle: f64, rect: struct { w: f64, h: f64 } };
const Flag = union(enum) { on, off };

fn expectDecodeError(comptime T: type, input: []const u8, err: anyerror) !void {
    if (asun.decode(T, input, gpa)) |v| {
        asun.freeDecoded(T, v, gpa);
        std.debug.print("expected {s} for {s}\n", .{ @errorName(err), input });
        return error.TestExpectedError;
    } else |e| try testing.expectEqual(err, @as(anyerror, e));
    if (asun.decodeZerocopy(T, input, gpa)) |r| {
        var rr = r;
        rr.deinit();
        std.debug.print("expected {s} (zero-copy) for {s}\n", .{ @errorName(err), input });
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
    var zc = try asun.decodeZerocopy(std.json.Value, input, gpa);
    defer zc.deinit();
    const got2 = try std.json.Stringify.valueAlloc(gpa, zc.value, .{});
    defer gpa.free(got2);
    try testing.expectEqualStrings(want, got2);
}

fn expectOk(comptime T: type, input: []const u8) !void {
    const v = try asun.decode(T, input, gpa);
    asun.freeDecoded(T, v, gpa);
    var zc = try asun.decodeZerocopy(T, input, gpa);
    zc.deinit();
}

fn parseJson(text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, gpa, text, .{});
}

test "S12 dynamic: a column keeps the kind of its first non-null value" {
    try expectDynamic("[{zip}]:(90210),(12345)", "[{\"zip\":90210},{\"zip\":12345}]");
    try expectDynamic("[{zip}]:(\"90210\"),(007)", "[{\"zip\":\"90210\"},{\"zip\":\"007\"}]");
    try expectDynamic("[{zip@str}]:(90210),(007)", "[{\"zip\":\"90210\"},{\"zip\":\"007\"}]");
    // integers and floats are one kind and keep their own type
    try expectDynamic("[{s}]:(87),(95.5)", "[{\"s\":87},{\"s\":95.5}]");
    try expectDynamic("[{v}]:(_),(x),(_),(y)", "[{\"v\":null},{\"v\":\"x\"},{\"v\":null},{\"v\":\"y\"}]");
    try expectDynamic("[{b}]:(\"true\"),(x)", "[{\"b\":\"true\"},{\"b\":\"x\"}]");
    // array elements and map values are not columns
    try expectDynamic("[{t}]:([1,a]),([b,true])", "[{\"t\":[1,\"a\"]},{\"t\":[\"b\",true]}]");
    try expectDynamic("{m@[:]}:([a:1,b:x,c:true])", "{\"m\":{\"a\":1,\"b\":\"x\",\"c\":true}}");
    // every field declaration is its own column
    try expectDynamic("{a@{v},b@{v}}:((1),(x))", "{\"a\":{\"v\":1},\"b\":{\"v\":\"x\"}}");
    try expectDynamic("{m@[str:{v}]}:([a:(1),b:(2)])", "{\"m\":{\"a\":{\"v\":1},\"b\":{\"v\":2}}}");

    const V = std.json.Value;
    try expectDecodeError(V, "[{zip}]:(90210),(007)", error.MixedColumn);
    try expectDecodeError(V, "[{zip}]:(007),(90210)", error.MixedColumn);
    try expectDecodeError(V, "[{zip}]:(90210),(\"90210\")", error.MixedColumn);
    try expectDecodeError(V, "[{v}]:(true),(1)", error.MixedColumn);
    try expectDecodeError(V, "[{v}]:(x),([1])", error.MixedColumn);
    try expectDecodeError(V, "[{v}]:(_),(1),(x)", error.MixedColumn);
    try expectDecodeError(V, "{a@[{v}]}:([(1),(x)])", error.MixedColumn);
    try expectDecodeError(V, "{m@[str:{v}]}:([a:(1),b:(x)])", error.MixedColumn);
    try expectDecodeError(V, "[{p@{q@{v}}}]:(((1))),(((x)))", error.MixedColumn);
    try expectDecodeError(V, "[{a@[{v}]}]:([(1)]),([(x)])", error.MixedColumn);
    // repetition inside a single object
    try expectDecodeError(V, "{id,a@[{v}]}:(1,[(true),(x)])", error.MixedColumn);
    // also inside a value a typed decoder skips
    try expectDecodeError(Zip, "{zip,a@[{v}]}:(x,[(1),(x)])", error.MixedColumn);
}

test "S12 typed: string, enum, union and dynamic targets track their column" {
    // A string target takes any bare token's text, but the column's tokens
    // must still agree in kind: the type's own schema text (not parsed) ...
    try expectDecodeError([]const Zip, "[{zip}]:(90210),(007)", error.MixedColumn);
    try expectDecodeError([]const Zip, "[{zip}]:(90210),(\"90210\")", error.MixedColumn);
    try expectDecodeError([]const Zip, "[{zip}]:(x),(true)", error.MixedColumn);
    try expectDecodeError([]const OptZip, "[{zip}]:(_),(1),(x)", error.MixedColumn);
    // ... a parsed schema (extra field, other order) ...
    try expectDecodeError([]const Zip, "[{zip,n}]:(90210,1),(007,2)", error.MixedColumn);
    // ... and structs nested below the rows or below a single root object
    const P = struct { p: Zip };
    try expectDecodeError([]const P, "[{p@{zip}}]:((1)),((x))", error.MixedColumn);
    const A = struct { id: i64, a: []const Zip };
    try expectDecodeError(A, "{id,a@[{zip}]}:(1,[(1),(x)])", error.MixedColumn);
    try expectDecodeError(A, "{a@[{zip}],id}:([(1),(x)],1)", error.MixedColumn);
    const M = struct { m: std.StringHashMapUnmanaged(Zip) };
    try expectDecodeError(M, "{m@[:{zip}]}:([a:(1),b:(x)])", error.MixedColumn);
    // distinct declarations are distinct columns
    const AB = struct { a: Zip, b: Zip };
    try expectOk([]const AB, "[{a@{zip},b@{zip}}]:((1),(x)),((2),(y))");

    // same-kind columns, hints, nulls and quoted text are fine
    const ok = try asun.decode([]const Zip, "[{zip}]:(90210),(12345)", gpa);
    defer asun.freeDecoded([]const Zip, ok, gpa);
    try testing.expectEqualStrings("12345", ok[1].zip);
    try expectOk([]const Zip, "[{zip}]:(\"90210\"),(007),(a b)");
    try expectOk([]const Zip, "[{zip@str}]:(90210),(007)");
    try expectOk([]const Zip, "[{zip@str,n}]:(90210,1),(007,2)");
    try expectOk([]const OptZip, "[{zip}]:(_),(x),(_),(y)");
    // the root object's own slots are visited once
    try expectOk(Zip, "{zip}:(90210)");
    // a source field the target lacks is not checked
    try expectOk([]const Zip, "[{zip,x}]:(a,1),(b,c)");

    // enums: `red` and `[red]` are both accepted, but not mixed in a column
    const C = struct { c: Color };
    const e1 = try asun.decode([]const C, "[{c}]:([red]),([blue])", gpa);
    defer asun.freeDecoded([]const C, e1, gpa);
    try testing.expectEqual(Color.blue, e1[1].c);
    try expectOk([]const C, "[{c}]:(red),(\"blue\")");
    try expectDecodeError([]const C, "[{c}]:(red),([blue])", error.MixedColumn);
    try expectDecodeError(C, "{c@str}:([red])", error.UnexpectedCharacter);
    // unions likewise
    const S = struct { s: Shape };
    try expectOk([]const S, "[{s}]:([none]),([circle,1.5])");
    try expectDecodeError([]const S, "[{s}]:(none),([circle,1.5])", error.MixedColumn);
    // recursive types: every declaration in the (parsed) header is a column
    const Node = struct { name: []const u8, kids: []const @This() };
    try expectDecodeError([]const Node, "[{name,kids@[]}]:(1,[]),(x,[])", error.MixedColumn);
    try expectDecodeError(Node, "{name,kids@[{name,kids@[]}]}:(r,[(1,[]),(x,[])])", error.MixedColumn);
    try expectOk(Node, "{name,kids@[{name,kids@[]}]}:(1,[(x,[]),(y,[])])");
    // ... and the type's own (unparsed) header the same way: its recursive
    // positions have no binding, so no columns
    try expectOk([]const Node, "[{name,kids@[]}]:(a,[(1,[]),(x,[])]),(b,[])");
    const L = struct { name: []const u8, next: ?*const @This() };
    try expectDecodeError([]const L, "[{name,next}]:(1,_),(x,_)", error.MixedColumn);
    try expectOk(L, "{name,next}:(1,(x,_))");
    const NM = struct { v: i64, meta: Zip, kids: []const @This() };
    try expectDecodeError([]const NM, "[{v,meta@{zip},kids@[]}]:(1,(1),[]),(2,(x),[])", error.MixedColumn);
    try expectDecodeError(NM, "{v,meta@{zip},kids@[{v,meta@{zip},kids@[]}]}:(0,(a),[(1,(1),[]),(2,(x),[])])", error.MixedColumn);
    try expectOk([]const NM, "[{v@int,meta@{zip@str},kids@[]}]:(1,(1),[]),(2,(x),[])");
    try expectOk(NM, "{v,meta@{zip},kids@[]}:(0,(1),[(1,(x),[])])");
    // a std.json.Value field is a column too
    const D = struct { id: i64, x: std.json.Value };
    try expectDecodeError([]const D, "[{id,x}]:(1,2),(2,a)", error.MixedColumn);
    try expectDecodeError([]const D, "[{x,id}]:(2,1),(a,2)", error.MixedColumn);
    try expectOk([]const D, "[{id,x}]:(1,[1,a]),(2,[b])");
}

test "S11: keys of a map without a key type agree with the first key" {
    try expectDynamic("{m@[:]}:([1:x,-2:y])", "{\"m\":{\"1\":\"x\",\"-2\":\"y\"}}");
    try expectDynamic("{m@[:]}:([a:1,\"1\":2])", "{\"m\":{\"a\":1,\"1\":2}}");
    try expectDynamic("{m@[str:]}:([a:x,1:y])", "{\"m\":{\"a\":\"x\",\"1\":\"y\"}}");
    const V = std.json.Value;
    try expectDecodeError(V, "{m@[:]}:([1:x,\"1\":y])", error.MixedKeys);
    try expectDecodeError(V, "{m@[:]}:([a:1,b:x,1:true])", error.MixedKeys);
    try expectDecodeError(V, "{m@[:]}:([1:x,a:y])", error.MixedKeys);
    try expectDecodeError(V, "{m@[:int]}:([a:1,2:3])", error.MixedKeys);

    // typed: a string-keyed map still reads keys by S2 without a key type
    const SM = struct { m: std.StringHashMapUnmanaged(i64) };
    try expectDecodeError(SM, "{m@[:]}:([a:1,1:2])", error.MixedKeys);
    try expectDecodeError(SM, "{m@[:]}:([1:1,\"2\":2])", error.MixedKeys);
    const sm = try asun.decode(SM, "{m@[str:]}:([a:1,1:2])", gpa);
    defer asun.freeDecoded(SM, sm, gpa);
    try testing.expectEqual(@as(i64, 2), sm.m.get("1").?);
    try expectOk(SM, "{m@[:]}:([1:1,2:2])");
    try expectOk(SM, "{m@[:]}:([a:1,\"1\":2])");
    const IM = struct { m: std.AutoHashMapUnmanaged(i64, i64) };
    try expectOk(IM, "{m@[:]}:([1:1,-2:2])");
}

test "S13: an untyped decoder rejects a tuple no schema gives fields to" {
    const V = std.json.Value;
    try expectDecodeError(V, "[(1,a),(2,b)]", error.UnboundTuple);
    try expectDecodeError(V, "{t}:((1,a))", error.UnboundTuple);
    try expectDecodeError(V, "{t@[]}:([(1)])", error.UnboundTuple);
    try expectDecodeError(V, "{m@[str:]}:([a:(1)])", error.UnboundTuple);
    try expectDecodeError(V, "[[(1)]]", error.UnboundTuple);
    try expectDynamic("{t@{x,y}}:((1,a))", "{\"t\":{\"x\":1,\"y\":\"a\"}}");
    // a std.json.Value field of a typed struct is decoded untyped
    const D = struct { t: std.json.Value };
    try expectDecodeError(D, "{t}:((1,a))", error.UnboundTuple);
    // typed decoders keep the S8 leniency: a struct target may take a tuple
    // without a binding, and a skipped field may hold one
    const T = struct { t: struct { x: i64, y: []const u8 } };
    const t = try asun.decode(T, "{t}:((1,a))", gpa);
    defer asun.freeDecoded(T, t, gpa);
    try testing.expectEqualStrings("a", t.t.y);
    const Id = struct { id: i64 };
    try testing.expectEqual(@as(i64, 7), (try asun.decode(Id, "{id,t}:(7,(1,a))", gpa)).id);
}

test "S4: dynamic integers are exact in [-2^63, 2^64-1]; S3: integers into floats" {
    try expectDynamic("[18446744073709551615]", "[18446744073709551615]");
    try expectDynamic("[-9223372036854775808,9223372036854775807]", "[-9223372036854775808,9223372036854775807]");
    const big = try asun.decode(std.json.Value, "[18446744073709551615]", gpa);
    defer asun.freeDecoded(std.json.Value, big, gpa);
    try testing.expectEqualStrings("18446744073709551615", big.array.items[0].number_string);
    const V = std.json.Value;
    try expectDecodeError(V, "[18446744073709551616]", error.Overflow);
    try expectDecodeError(V, "[-9223372036854775809]", error.Overflow);
    try expectDecodeError(V, "{a}:(99999999999999999999999)", error.Overflow);
    try expectDecodeError(V, "{a@int}:(18446744073709551616)", error.Overflow);
    // under @float an integer literal is a float
    const f = try asun.decode(V, "{a@float}:(18446744073709551616)", gpa);
    defer asun.freeDecoded(V, f, gpa);
    try testing.expectEqual(@as(f64, 18446744073709551616.0), f.object.get("a").?.float);

    const F = struct { x: f64, y: f32 };
    const a = try asun.decode(F, "{x@int,y}:(87,-3)", gpa);
    try testing.expectEqual(@as(f64, 87.0), a.x);
    try testing.expectEqual(@as(f32, -3.0), a.y);
    try expectDecodeError(F, "{x@int,y}:(87.5,1)", error.HintMismatch);
}

test "C7: a dynamic column mixing kinds is an encode error" {
    const rows = try parseJson("[{\"zip\":90210},{\"zip\":\"007\"}]");
    defer rows.deinit();
    try testing.expectError(error.MixedColumn, asun.encode(std.json.Value, rows.value, gpa));
    try testing.expectError(error.MixedColumn, asun.encodeTyped(std.json.Value, rows.value, gpa));
    const arr = try parseJson("[{\"v\":1},{\"v\":[1]}]");
    defer arr.deinit();
    try testing.expectError(error.MixedColumn, asun.encode(std.json.Value, arr.value, gpa));
    // a column below an array of objects, inside a single object
    const nested = try parseJson("{\"id\":1,\"a\":[{\"v\":true},{\"v\":\"x\"}]}");
    defer nested.deinit();
    try testing.expectError(error.MixedColumn, asun.encode(std.json.Value, nested.value, gpa));
    // numbers are one kind; nulls are allowed; array elements may mix
    const ok = try parseJson("[{\"s\":87,\"t\":[1,\"a\",true]},{\"s\":95.5,\"t\":null}]");
    defer ok.deinit();
    const out = try asun.encodeTyped(std.json.Value, ok.value, gpa);
    defer gpa.free(out);
    try testing.expectEqualStrings("[{s@float,t@[]}]:(87,[1,a,true]),(95.5,_)", out);
    const elems = try parseJson("[1,\"a\",true,null]");
    defer elems.deinit();
    const out2 = try asun.encode(std.json.Value, elems.value, gpa);
    defer gpa.free(out2);
    try testing.expectEqualStrings("[1,a,true,_]", out2);
}

test "C11: a union with data writes every variant as an array" {
    // all variants void, or a plain enum: the bare name
    try testing.expectEqualStrings("on", try encodeTmp(Flag, .on));
    try testing.expectEqualStrings("blue", try encodeTmp(Color, .blue));
    // at least one data variant: `[Unit]` for the void ones
    try testing.expectEqualStrings("[none]", try encodeTmp(Shape, .none));
    try testing.expectEqualStrings("[circle,1.5]", try encodeTmp(Shape, .{ .circle = 1.5 }));
    const W = struct { f: Flag, s: Shape, ss: []const Shape, o: ?Shape };
    const v = W{ .f = .off, .s = .none, .ss = &.{ .none, .{ .rect = .{ .w = 1, .h = 2 } } }, .o = .none };
    const out = try asun.encode(W, v, gpa);
    defer gpa.free(out);
    try testing.expectEqualStrings("{f,s,ss@[],o}:(off,[none],[[none],[rect,1.0,2.0]],[none])", out);
    const back = try asun.decode(W, out, gpa);
    defer asun.freeDecoded(W, back, gpa);
    try testing.expect(back.s == .none and back.o.? == .none and back.ss[1].rect.h == 2);
    // decoders accept both forms of a unit variant
    const old = try asun.decode(W, "{f,s,ss,o}:([off],none,[none,[none]],_)", gpa);
    defer asun.freeDecoded(W, old, gpa);
    try testing.expect(old.f == .off and old.s == .none and old.o == null);
    const top = try asun.decode(Shape, "[none]", gpa);
    try testing.expect(top == .none);
    const c = try asun.decode(Color, "[green]", gpa);
    try testing.expectEqual(Color.green, c);
    try expectDecodeError(Color, "[green,1]", error.FieldCountMismatch);
}

var tmp_buf: [64]u8 = undefined;

fn encodeTmp(comptime T: type, v: T) ![]const u8 {
    const s = try asun.encode(T, v, gpa);
    defer gpa.free(s);
    @memcpy(tmp_buf[0..s.len], s);
    return tmp_buf[0..s.len];
}

test "S4: number_string values encode only when every decoder reads them" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = [_][2][]const u8{
        .{ "[18446744073709551615]", "[18446744073709551615]" },
        .{ "[-9223372036854775808]", "[-9223372036854775808]" },
    };
    for (ok) |c| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, c[0], .{});
        try testing.expectEqualStrings(c[1], try asun.encode(std.json.Value, v, a));
    }
    const bad = [_]struct { []const u8, anyerror }{
        .{ "[1e400]", error.NonFiniteFloat },
        .{ "[-1e400]", error.NonFiniteFloat },
        .{ "[18446744073709551616]", error.IntegerOutOfRange },
        .{ "[-9223372036854775809]", error.IntegerOutOfRange },
        .{ "[99999999999999999999999]", error.IntegerOutOfRange },
    };
    for (bad) |c| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, c[0], .{});
        try testing.expectError(c[1], asun.encode(std.json.Value, v, a));
    }
}

test "C12: a rows document with zero rows has no trailing newline" {
    const out = try asun.prettyFormat("[{a@int}]:", gpa);
    defer gpa.free(out);
    try testing.expectEqualStrings("[{a@int}]:", out);
    const two = try asun.prettyFormat("[{a@int}]:(1),(2)", gpa);
    defer gpa.free(two);
    try testing.expectEqualStrings("[{a@int}]:\n  (1),\n  (2)", two);
}
