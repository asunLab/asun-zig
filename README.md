# ASUN-Zig

High-performance [ASUN](https://github.com/asunLab/asun) (Array-Schema Unified Notation) implementation in Zig.

Zero-copy binary decoding, SIMD-accelerated text processing, comptime-driven serialization with zero runtime reflection overhead.

## Why ASUN?

**json**

Standard JSON repeats every field name in every record. When you send structured data to an LLM, over an API, or across services, that repetition wastes tokens, bytes, and attention:

```json
[
  { "id": 1, "name": "Alice", "active": true },
  { "id": 2, "name": "Bob", "active": false },
  { "id": 3, "name": "Carol", "active": true }
]
```

**asun**

ASUN declares the schema **once** and streams data as compact tuples:

```asun
[{id, name, active}]:
  (1,Alice,true),
  (2,Bob,false),
  (3,Carol,true)
```

**Fewer tokens. Smaller payloads. Clearer structure, and faster parsing than repeated-object JSON.**

---

## Features

- **ASUN text, grammar v1.7** — decoder and encoder follow `conformance/GRAMMAR.abnf` (S1–S14); the conformance runner passes all 468 decode cases and 162 encode round-trip cases
- **Canonical encoding** — `encode` / `encodeTyped` / `encodePretty*` write exactly the canonical text of `conformance/canonical/CANONICAL.md` (C1–C13), byte-identical to asun-rs, asun-go and asun-js (`python3 conformance/canonical/run.py --only zig`)
- **Typed and dynamic decoding** — into Zig structs, slices, optionals, enums, tagged unions, tuples, std hash maps and pointers, or into `std.json.Value` when the shape is only known at runtime
- **ASUN Binary** — compact positional wire format (LEB128 varints) with zero-copy string decoding
- **JSON** — built-in minimal JSON encode/decode for benchmarking comparisons
- **SIMD** — `@Vector(16, u8)` acceleration for plain-token scanning, string escaping and bulk copy
- **Comptime** — type dispatch and schema text resolved at compile time via `@typeInfo`

Requires **Zig 0.17.1** or newer (`minimum_zig_version` in `build.zig.zon`).

## API

```zig
const asun = @import("asun");

// Text format
const encoded = try asun.encode(MyStruct, value, allocator);         // struct → ASUN text
const vec_str = try asun.encode([]const MyStruct, slice, allocator); // []struct → [{schema}]:(row),...
const typed   = try asun.encodeTyped(MyStruct, value, allocator);    // schema with @int/@float/@str/@bool hints
const pretty  = try asun.encodePretty(MyStruct, value, allocator);   // indented (also encodePrettyTyped)

// Decode: owned result, release with freeDecoded
const decoded = try asun.decode(MyStruct, asun_str, allocator);
defer asun.freeDecoded(MyStruct, decoded, allocator);

// Decode: everything in an arena; unescaped strings borrow from the input
var zc = try asun.decodeZerocopy([]MyStruct, asun_str, allocator);
defer zc.deinit();

// Dynamic: any document into std.json.Value
const dyn = try asun.decode(std.json.Value, asun_str, allocator);
defer asun.freeDecoded(std.json.Value, dyn, allocator);

// Binary format (zero-copy decode)
const bin = try asun.encodeBinary(MyStruct, value, allocator);       // struct → binary
const val = try asun.decodeBinary(MyStruct, bin_data, allocator);    // binary → struct (strings borrow bin_data)
defer asun.freeBinaryDecoded(MyStruct, val, allocator);

// JSON (minimal, for benchmarking)
const json = try asun.jsonEncode(MyStruct, value, allocator);
const from = try asun.jsonDecode(MyStruct, json_str, allocator);
```

Errors: decoding returns `asun.DecodeError` (e.g. `EmptySlot`, `FieldCountMismatch`, `HintMismatch`,
`Overflow`, `InvalidEscape`, `DuplicateKey`, `InvalidMapKey`, `NullNotAllowed`, `TrailingCharacters`,
`MixedColumn`, `MixedKeys`, `UnboundTuple`),
encoding returns `asun.EncodeError` (`NonFiniteFloat`, `Utf8Error`, `TopLevelMap`, `InconsistentShape`, `MixedColumn`, `NoBinding`, `DepthLimit`, ...),
binary returns `asun.BinaryError`.

## Wire Format

### Text Format (ASUN 1.7)

```
{id,label,tags@[],addr@{city,zip},attrs@[:],shape}:(7,_,[x,y z],("San Jose, CA",95112),["a:b":2,views:10],[circle,1.5])
```

- Schema header in `{}`: field names (bare when they match `[A-Za-z0-9_]+`, e.g. `65`, `true`, `_`; otherwise quoted),
  structural bindings and (with `encodeTyped`) scalar hints:
  `addr@{city,zip}` nested struct, `tags@[]` / `tags@[str]` array, `users@[{id,name}]` array of structs,
  `attrs@[:]` / `attrs@[str:int]` map. Plain `encode` writes every structural binding; `encodeTyped` adds `@int` `@float` `@str` `@bool`.
- Data in `()`: exactly one element per field — `_` is null, and empty slots (`(1,)`, `[1,,2]`) are errors.
- `[{schema}]:(row),(row)` for a top-level slice of structs (or `*const` structs, or `std.json.Value` objects); an
  empty slice is written `[]`. A top-level slice whose elements are or contain a struct or map but are not rows
  (`[]?T`, `[][]T`, `[]Map`) has nowhere to put their binding: `error.NoBinding`.
- Maps are `[key:value,...]` and only where the binding is a map type; a plain key ends at its first `:`.
  Keys are always sorted, for every map type (hash maps included): integer keys numerically, string keys by bytes.
- Strings are bare unless they must be quoted: empty, `_`, `true`, `false`, exactly a number (`42`, `-1.5e3`),
  leading/trailing space or tab, a leading U+FEFF, a control character (U+0000–U+001F), one of `, ( ) [ ] { } " \`,
  or `/*`. `@`, `:`, `/`, `#` stay bare, and so do number-like strings that are not numbers (`007`, `+1`, `.5`, `5.`)
  and non-keywords such as `null` and `TRUE`. Quoted strings use exactly the JSON escapes.
- Floats use the shortest digits that round-trip at their own precision (an `f32` prints `0.1`, not
  `0.10000000149011612`): a plain decimal for 1e-5 ≤ |x| < 1e16 (`2.0`, `0.00001`, `123456789.125`), otherwise
  `1e16`, `1.5e-7`, `5e-324`. NaN and ±Infinity are rejected by the encoder.
- Recursive types: the binding is expanded as deep as the value goes (`{v,next@{v,next}}:(1,(2,_))`), so those types
  are walked once before the header is written; all other schemas are comptime strings.
- Nesting limit: a document nests at most 128 brackets `(` `[` `{` (schema and data measured alike; the rows
  header `[` counts). The encoder refuses deeper output with `error.DepthLimit` (e.g. a recursive list of 129
  nodes, or rows of 128-node lists) and the decoder rejects it with `error.MaxDepthExceeded`, also inside skipped values.
- `std.json.Value` fields get a binding derived from their values, merged across all rows (object fields in
  first-seen document order, `_` for a missing field, int + float → `@float`). A column (an object field, or a
  `std.json.Value` struct field, across all rows and elements) whose non-null values mix kinds (number, string,
  boolean, object, array) is `error.MixedColumn`, e.g. `[{zip:90210},{zip:"007"}]`; array elements may mix
  (`[1,"a",true]`). Incompatible shapes at an array-element position (object vs scalar, array vs scalar, ...) are
  `error.InconsistentShape`.
- `encodePretty` keeps groups of up to 100 bytes on one line with `, ` at every depth and puts longer groups one
  element per line; the output has no trailing newline.
- Decoding: hints are authoritative (`@int` needs an integer literal, `@str` reads `42` as `"42"`) and must fit
  the target type (an integer into a float field is fine); integers out of range are `error.Overflow`, and
  `std.json.Value` reads every integer in [-2^63, 2^64-1] exactly (above `maxInt(i64)` as a `.number_string`);
  a leading BOM, `/* comments */` and CR/LF are layout.
- Column types (S12), typed and dynamic: every field declaration of a schema is a column, and its non-null values,
  across every row, every element of `@[{...}]` and every value of `@[K:{...}]`, keep the kind of the first one
  (number, string, boolean, tuple, array; integers and floats mix). `[{zip}]:(90210),(007)` is
  `error.MixedColumn` even into a `[]const u8` field; `[{zip@str}]:(90210),(007)` is fine, and so are array
  elements and map values of mixed kinds. A typed decoder only keeps state for targets that accept more than
  one kind (strings, enums, unions, `std.json.Value`), per decode call; a single object costs nothing.
- Map keys (S11): without a key type (`@[:]`, `@[:V]`) every key must have the type of the first, integer or
  string: `[1:x,"1":y]` and `[a:1,1:2]` are `error.MixedKeys` (typed string-keyed maps included).
- Tuples need a schema (S13): decoding into `std.json.Value`, a tuple without a schema (`[(1,a)]`, `{t}:((1,a))`,
  `{t@[]}:([(1)])`) is `error.UnboundTuple`. Typed decoders keep accepting a struct written without its binding.
- Enum values are their tag name, and so are `union(enum)` values when every variant is void. A `union(enum)`
  with at least one data variant writes every variant as an array, `[Tag]` for a void variant and
  `[Tag,payload...]` for the others (chosen from the type, so a column never mixes the two forms), the same as
  asun-rs: a tuple payload or a struct declared inline in the union (`rect: struct { w: f64, h: f64 }`, a struct
  variant) is flattened. Decoders accept a void variant as `Tag` or `[Tag]`. A payload or tuple element that is or
  contains a named struct or a map has no binding form: encoding such a type is `error.NoBinding`, whatever the variant.

### Binary Format

| Type                     | Encoding                                      |
| ------------------------ | --------------------------------------------- |
| `bool`                   | 1 byte (0/1)                                  |
| `i8`/`u8`                | 1 byte                                        |
| `i16`/`i32`/`i64`        | zigzag + LEB128 varint                        |
| `u16`/`u32`/`u64`        | LEB128 varint                                 |
| `f32` / `f64`            | 4 / 8 bytes LE (IEEE 754 bitcast)             |
| `[]const u8`             | uvarint length + UTF-8 bytes                  |
| `?T`                     | u8 tag (0=null, 1=some) + payload             |
| `[]T`                    | uvarint count + T × count                     |
| `struct`                 | fields in declaration order                   |
| `enum` / `union(enum)`   | uvarint variant index (+ payload for unions)  |
| std hash map             | uvarint count + (key, value) × count          |

## Performance

Apple M-series (arm64), Zig 0.17.1, ReleaseFast — one run of `zig build bench -Doptimize=ReleaseFast`
(totals over 100 iterations; expect a few percent of run-to-run variation):

### Serialize Speed (ASUN vs JSON)

| Workload           | JSON    | ASUN Text          | ASUN Binary        |
| ------------------ | ------- | ------------------ | ------------------ |
| Flat struct × 100  | 3.24ms  | 1.56ms (**2.1x**)  | 0.84ms (**3.8x**)  |
| Flat struct × 1000 | 11.19ms | 6.74ms (**1.7x**)  | 2.78ms (**4.0x**)  |
| Flat struct × 5000 | 51.37ms | 32.03ms (**1.6x**) | 13.54ms (**3.8x**) |
| Deep 5-level × 100 | 35.94ms | 15.35ms (**2.3x**) | 7.01ms (**5.1x**)  |

### Deserialize Speed

| Workload           | JSON     | ASUN Text          | ASUN Binary        |
| ------------------ | -------- | ------------------ | ------------------ |
| Flat struct × 100  | 6.45ms   | 1.91ms (**3.4x**)  | 0.94ms (**6.8x**)  |
| Flat struct × 1000 | 28.23ms  | 7.20ms (**3.9x**)  | 3.19ms (**8.9x**)  |
| Flat struct × 5000 | 140.79ms | 35.90ms (**3.9x**) | 15.91ms (**8.9x**) |
| Deep 5-level × 100 | 93.66ms  | 29.35ms (**3.2x**) | 5.82ms (**16.1x**) |

### Single Struct Roundtrip (encode + decode)

| Struct                | JSON   | ASUN Text        | ASUN Binary      |
| --------------------- | ------ | ---------------- | ---------------- |
| Flat (8 fields)       | 345ns  | 130ns (**2.7x**) | 44ns (**7.8x**)  |
| Deep (5-level nested) | 1443ns | 718ns (**2.0x**) | 175ns (**8.3x**) |

### Size Savings

| Workload    | JSON        | ASUN Text                   | ASUN Binary                 |
| ----------- | ----------- | --------------------------- | --------------------------- |
| Flat × 1000 | 121,675 B   | 56,718 B (**53% smaller**)  | 49,413 B (**59% smaller**)  |
| Deep × 100  | 438,011 B   | 187,311 B (**57% smaller**) | 130,347 B (**70% smaller**) |
| 10k records | 1,226,725 B | 576,768 B (**53% smaller**) | 496,496 B (**60% smaller**) |

### Throughput (1000 records × 100 iterations)

| Operation   | JSON                        | ASUN                                   |
| ----------- | --------------------------- | -------------------------------------- |
| Serialize   | 10.5M records/s (1221 MB/s) | 16.0M records/s (863 MB/s) — **1.52x** |
| Deserialize | 3.7M records/s              | 14.0M records/s — **3.84x**            |

## Supported Types

| Zig Type                       | ASUN Text                                   | ASUN Binary             |
| ------------------------------ | ------------------------------------------- | ----------------------- |
| `bool`                         | `true` / `false`                            | 1 byte                  |
| `i8`..`i64`, `u8`..`u64`       | decimal integer (range-checked on decode)   | varint                  |
| `f32`, `f64`                   | shortest round-trip number                  | IEEE 754 bitcast        |
| `[]const u8`                   | plain or `"quoted"` string                  | uvarint len + bytes     |
| `?T`                           | value or `_`                                | u8 tag + payload        |
| `[]const T`                    | `[v1,v2,...]`                               | uvarint count + values  |
| `struct`                       | `(f1,f2,...)` + `{schema}`                  | fields in order         |
| tuple `struct { A, B }`        | `[a,b]`                                     | fields in order         |
| `enum`                         | tag name                                    | uvarint index           |
| `union(enum)`                  | `Tag` (all void) or `[Tag]` / `[Tag,payload...]` | uvarint index + payload |
| `std.StringHashMap`, `std.AutoHashMap`, `std.array_hash_map.*` (string or int keys) | `[k:v,...]` (sorted keys) with `@[K:V]` | uvarint count + pairs |
| `*T` / `*const T`              | as `T`                                      | as `T`                  |
| `std.json.Value`               | dynamic (text only)                         | not supported           |

## Build & Run

```bash
# Build all examples
zig build

# Run examples
zig build basic
zig build complex
zig build cross_compat

# Run with optimizations (for benchmarking)
zig build bench -Doptimize=ReleaseFast

# Run tests (unit, cross-compat, v1.6 grammar and v1.7 semantic rule tests)
zig build test

# Conformance suite (from the repository root)
cd conformance/runners/zig && zig build run -Doptimize=ReleaseSafe
```

## Examples

### Basic

```zig
const User = struct { id: i64, name: []const u8, active: bool };

// Encode
const s = try asun.encode(User, .{ .id = 1, .name = "Alice", .active = true }, alloc);
// → "{id,name,active}:(1,Alice,true)"

// Decode
const u = try asun.decode(User, s, alloc);
defer asun.freeDecoded(User, u, alloc);

// Binary (zero-copy)
const bin = try asun.encodeBinary(User, user, alloc);  // 8 bytes
const u2 = try asun.decodeBinary(User, bin, alloc);    // zero-copy strings
```

### Maps, Enums and Unions

```zig
const Shape = union(enum) { none, circle: f64, rect: struct { w: f64, h: f64 } };
const Item = struct {
    id: i64,
    label: ?[]const u8,
    attrs: std.array_hash_map.String(i64),
    shape: Shape,
};

// encodeTyped →
// {id@int,label@str,attrs@[str:int],shape}:(7,_,["a:b":2,views:10],[circle,1.5])
```

### Deep Nesting and Recursion

```zig
const Country = struct {
    name: []const u8,
    regions: []const Region,
};
const Region = struct {
    name: []const u8,
    cities: []const City,
};
// ... nests freely up to the 128-bracket document limit (deeper output is error.DepthLimit)

const Node = struct { name: []const u8, kids: []const Node };
// recursive types expand their binding as deep as the data: {name,kids@[{name,kids@[]}]}:(root,[(leaf,[])])
```

## License

Same as the parent ASUN project.

## Contributors

- [Athan](https://github.com/athxx)

## Latest Benchmarks

Measured on this machine with Zig `0.17.1` (ReleaseFast, see the Performance section for the full tables):

- Flat 1,000-record dataset: ASUN text serialize `6.74ms` vs JSON `11.19ms`, deserialize `7.20ms` vs JSON `28.23ms`
- Flat 10,000-record dataset: ASUN text serialize `6.01ms` vs JSON `9.76ms`, deserialize `7.19ms` vs JSON `27.55ms`
- Deep 100-record company dataset: ASUN text serialize `15.35ms` vs JSON `35.94ms`, deserialize `29.35ms` vs JSON `93.66ms`
- Throughput summary on 1,000 records: ASUN text was `1.52x` faster than JSON for serialize and `3.84x` faster for deserialize
- Binary path: on 10,000 flat records, BIN serialize `2.55ms` vs JSON `9.76ms`, BIN deserialize `2.69ms` vs JSON `27.55ms`
