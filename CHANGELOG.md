# Changelog

## Unreleased

ASUN text grammar 1.7: new semantic rules (`conformance/GRAMMAR.abnf` S3, S4,
S11–S14) and the matching canonical encoder rules (`CANONICAL.md` C7, C11).
The syntax is unchanged. Some documents and values that were accepted before
are now errors, and `union(enum)` types with data variants write their void
variants differently. The binary format is unchanged.

### Decoding

- **Column types (S12).** Every field declaration of a schema is a column:
  its non-null values, across every row, every element of `@[{...}]` and
  every value of `@[K:{...}]`, at any depth, must keep the kind of the first
  one (number, string, boolean, tuple or array; integers and floats mix and
  keep their own type). `[{zip}]:(90210),(007)` is now `error.MixedColumn`,
  for `std.json.Value` and for typed targets alike (a `[]const u8` field
  takes both tokens' text, but the column still changes kind). Hinted fields
  (`@str`, ...) are unaffected, and so are array elements and map values
  (`[{t}]:([1,a]),([b])` is valid); `{a@{v},b@{v}}` has two columns. Typed
  decoding keeps state only for targets that accept more than one kind
  (strings, enums, unions, `std.json.Value` fields); fields the target lacks
  are not checked. The state belongs to the decode call: on the schema parsed
  from the document, or, when the header is the type's own schema text, in a
  stack array laid out from the type, so that header is still not parsed
  (recursive types included: their schema text has no binding at a
  recursive position, hence no columns there). A single object pays nothing
  for it.
- **Map keys (S11).** With the key type omitted (`@[:]`, `@[:V]`), all keys of
  one map must have the type of the first: `[1:x,"1":y]`, `[a:1,1:2]` and
  `[1:x,a:y]` are now `error.MixedKeys`, also into a typed string-keyed map.
  `@[str:...]` still reads every key as text.
- **Tuples need a schema (S13).** Decoding into `std.json.Value`, a tuple that
  no schema gives fields to is now `error.UnboundTuple`: `[(1,a)]`,
  `{t}:((1,a))`, `{t@[]}:([(1)])`, `{m@[str:]}:([a:(1)])`, `[[(1)]]`. These
  used to decode to arrays of the positional values. Typed decoding keeps the
  S8 leniency: a struct target (or a skipped field) may hold a tuple written
  without its binding.
- **Enums (C11).** A unit variant decodes from `Name` or `[Name]`, for plain
  enums and `union(enum)` alike (S12 still rejects a column mixing the two).
- Dynamic integers (S4) were already exact in [-2^63, 2^64-1]
  (`.number_string` above `maxInt(i64)`) and integers into float targets (S3)
  were already accepted; both are now covered by tests. The nesting limit
  (S14, formerly CANONICAL C13: depth 128) is unchanged.
- New `DecodeError` values: `MixedColumn`, `MixedKeys`, `UnboundTuple`.

### Encoding

- **Enums (C11).** A `union(enum)` with at least one data variant now writes
  every variant as an array: `[none]` for a void variant (was `none`),
  `[circle,1.5]` as before. A plain `enum`, or a `union(enum)` whose variants
  are all void, is still written as the bare name. The form follows the
  type, never the value.
- **Mixed dynamic columns (C7).** A `std.json.Value` column (an object field,
  or a `std.json.Value` struct field, across all rows and elements) whose
  non-null values mix kinds is now `error.MixedColumn` (it used to be written
  without a hint, or was `error.InconsistentShape` for object / array versus
  scalar), e.g. `[{"zip":90210},{"zip":"007"}]`. Array elements may still mix
  kinds. C9 `mixed-keys` cannot occur: `std.json.Value` objects are written as
  ASUN objects and typed maps have one key type.
- **Out-of-range numbers (S4).** A `std.json.Value` `.number_string` is no
  longer written as it is. An integer outside [-2^63, 2^64-1] (e.g.
  `99999999999999999999999`) is `error.IntegerOutOfRange`, and a float is
  parsed and written by C3, so one that overflows (`1e400`) is
  `error.NonFiniteFloat`. Previously both produced text no decoder accepts.
- **Pretty, zero rows (C12).** ``prettyFormat`` of a rows document with no rows
  (`[{a}]:`, an empty array) no longer ends with a newline; it used to
  return `[{a}]:\n`. Encoders never write zero rows, so encoded output is
  unchanged.
- New `EncodeError` values: `MixedColumn`, `IntegerOutOfRange`.

### Tests

- `tests/v17_test.zig` covers S3, S4, S11, S12, S13, C7 and C11 (typed and
  dynamic, ok and error cases); `tests/v16_test.zig` is updated where 1.7
  changed the expected result. The conformance runner passes 468/468 decode
  and 162/162 encode cases.
