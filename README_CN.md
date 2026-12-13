# ASUN-Zig

高性能 [ASUN](https://github.com/asunLab/asun)（Array-Schema Unified Notation）Zig 实现。

---

## 为什么选择 ASUN

**json**

标准 JSON 会在每条记录里重复所有字段名。无论是发给 LLM、通过 API 传输，还是服务之间交换数据，这种重复都会浪费 Token、带宽和阅读成本：

```json
[
  { "id": 1, "name": "Alice", "active": true },
  { "id": 2, "name": "Bob", "active": false },
  { "id": 3, "name": "Carol", "active": true }
]
```

**asun**

ASUN 只声明 **一次** Schema，后续每一行只保留值：

```asun
[{id, name, active}]:
  (1,Alice,true),
  (2,Bob,false),
  (3,Carol,true)
```

**这通常意味着更少的 token、更小的体积，更清晰的结构, 以及比重复键名 JSON 更快的解析。**

---

## 特性

- **ASUN 文本格式（语法 v1.7）** — 解码与编码均遵循 `conformance/GRAMMAR.abnf`（语义规则 S1–S14）；conformance runner 通过全部 468 个解码用例和 162 个编码往返用例
- **规范编码** — `encode` / `encodeTyped` / `encodePretty*` 输出 `conformance/canonical/CANONICAL.md`（C1–C13）规定的唯一规范文本，与 asun-rs、asun-go、asun-js 逐字节一致（`python3 conformance/canonical/run.py --only zig`）
- **强类型与动态解码** — 可解码到 Zig struct、切片、可选值、enum、带标签 union、元组、std 哈希表和指针；结构只在运行时可知时可解码到 `std.json.Value`
- **ASUN 二进制格式** — 紧凑的位置化线缆格式（LEB128 变长整数），字符串零拷贝解码
- **JSON** — 内建极简 JSON 编解码，用于性能对比
- **SIMD 加速** — `@Vector(16, u8)` 加速普通 token 扫描、字符串转义和批量拷贝
- **编译期** — 类型派发与 schema 文本均通过 `@typeInfo` 在编译期确定

需要 **Zig 0.17.1** 或更新版本（见 `build.zig.zon` 中的 `minimum_zig_version`）。

## API

```zig
const asun = @import("asun");

// 文本格式
const encoded = try asun.encode(MyStruct, value, allocator);         // struct → ASUN 文本
const vec_str = try asun.encode([]const MyStruct, slice, allocator); // []struct → [{schema}]:(row),...
const typed   = try asun.encodeTyped(MyStruct, value, allocator);    // schema 带 @int/@float/@str/@bool 提示
const pretty  = try asun.encodePretty(MyStruct, value, allocator);   // 缩进输出（另有 encodePrettyTyped）

// 解码：结果归调用方所有，用 freeDecoded 释放
const decoded = try asun.decode(MyStruct, asun_str, allocator);
defer asun.freeDecoded(MyStruct, decoded, allocator);

// 解码：全部分配在 arena 中；无转义的字符串直接借用输入
var zc = try asun.decodeZerocopy([]MyStruct, asun_str, allocator);
defer zc.deinit();

// 动态解码：任意文档 → std.json.Value
const dyn = try asun.decode(std.json.Value, asun_str, allocator);
defer asun.freeDecoded(std.json.Value, dyn, allocator);

// 二进制格式（零拷贝解码）
const bin = try asun.encodeBinary(MyStruct, value, allocator);       // struct → 二进制
const val = try asun.decodeBinary(MyStruct, bin_data, allocator);    // 二进制 → struct（字符串借用 bin_data）
defer asun.freeBinaryDecoded(MyStruct, val, allocator);

// JSON（极简实现，用于性能对比）
const json = try asun.jsonEncode(MyStruct, value, allocator);
const from = try asun.jsonDecode(MyStruct, json_str, allocator);
```

错误：解码返回 `asun.DecodeError`（如 `EmptySlot`、`FieldCountMismatch`、`HintMismatch`、`Overflow`、
`InvalidEscape`、`DuplicateKey`、`InvalidMapKey`、`NullNotAllowed`、`TrailingCharacters`、
`MixedColumn`、`MixedKeys`、`UnboundTuple`），
编码返回 `asun.EncodeError`（`NonFiniteFloat`、`Utf8Error`、`TopLevelMap`、`InconsistentShape`、`MixedColumn`、`NoBinding`、`DepthLimit` 等），
二进制返回 `asun.BinaryError`。

## 线缆格式

### 文本格式（ASUN 1.7）

```
{id,label,tags@[],addr@{city,zip},attrs@[:],shape}:(7,_,[x,y z],("San Jose, CA",95112),["a:b":2,views:10],[circle,1.5])
```

- `{}` 中为 schema 头：字段名（匹配 `[A-Za-z0-9_]+` 时不加引号，如 `65`、`true`、`_`，否则加引号）、结构绑定，
  以及（`encodeTyped` 时）基本类型提示：
  `addr@{city,zip}` 嵌套结构体，`tags@[]` / `tags@[str]` 数组，`users@[{id,name}]` 结构体数组，
  `attrs@[:]` / `attrs@[str:int]` 映射。普通 `encode` 会写出所有结构绑定；`encodeTyped` 另加 `@int` `@float` `@str` `@bool`。
- `()` 中为数据：每个字段恰好一个元素 —— `_` 表示 null，空位（`(1,)`、`[1,,2]`）是错误。
- 顶层结构体切片（或 `*const` 结构体、`std.json.Value` 对象的切片）写作 `[{schema}]:(row),(row)`；空切片写作 `[]`。
  元素是或包含结构体/映射、却不能写成行的顶层切片（`[]?T`、`[][]T`、`[]Map`）没有放绑定的位置：返回 `error.NoBinding`。
- 映射写作 `[key:value,...]`，只出现在绑定为映射类型的位置；普通（无引号）键在第一个 `:` 处结束。
  所有映射类型（包括哈希表）的键总是排序输出：整数键按数值，字符串键按字节序。
- 字符串默认不加引号，以下情况必须加引号：空串、`_`、`true`、`false`、恰好是数字（`42`、`-1.5e3`）、
  首尾有空格或制表符、以 U+FEFF 开头、含控制字符（U+0000–U+001F）、包含 `, ( ) [ ] { } " \` 之一或 `/*`。
  `@`、`:`、`/`、`#` 保持原样，形似数字但不是数字的字符串（`007`、`+1`、`.5`、`5.`）以及 `null`、`TRUE`
  这类非关键字也不加引号。引号字符串使用 JSON 转义。
- 浮点数使用按自身精度往返的最短数字（`f32` 输出 `0.1` 而不是 `0.10000000149011612`）：1e-5 ≤ |x| < 1e16 时写作普通小数
  （`2.0`、`0.00001`、`123456789.125`），否则写作 `1e16`、`1.5e-7`、`5e-324`；编码器拒绝 NaN 和 ±Infinity。
- 递归类型：绑定按数据实际深度展开（`{v,next@{v,next}}:(1,(2,_))`），因此这类类型在写 schema 头之前会先遍历一次值；
  其他类型的 schema 仍是 comptime 字符串。
- 嵌套上限：文档中同时打开的括号 `(` `[` `{` 最多 128 层（schema 与数据按同一规则计算，行格式头部的 `[` 也计入）。
  更深的输出编码器返回 `error.DepthLimit`（例如 129 个节点的递归链表，或由 128 节点链表组成的行），
  解码器返回 `error.MaxDepthExceeded`（被跳过的值同样适用）。
- `std.json.Value` 字段的绑定由值推导，并在所有行之间合并（对象字段按在文档中首次出现的顺序取并集，缺失字段写 `_`，
  整数与浮点混合为 `@float`）。一列（对象字段，或结构体中的 `std.json.Value` 字段，跨所有行和元素）的非 null 值
  种类不一致（数字、字符串、布尔、对象、数组）时返回 `error.MixedColumn`，例如 `[{zip:90210},{zip:"007"}]`；
  数组元素可以混合（`[1,"a",true]`）。数组元素位置上形状不兼容（对象与标量、数组与标量等）返回 `error.InconsistentShape`。
- `encodePretty` 把不超过 100 字节的分组放在一行，每一层都在 `,` 后加空格，更长的分组每个元素一行；输出末尾没有换行。
- 解码：类型提示具有权威性（`@int` 要求整数字面量，`@str` 把 `42` 读成 `"42"`），且必须与目标类型兼容（整数写入浮点字段没有问题）；
  整数越界返回 `error.Overflow`，`std.json.Value` 精确读取 [-2^63, 2^64-1] 内的所有整数（大于 `maxInt(i64)` 的为 `.number_string`）；
  开头的 BOM、`/* 注释 */` 与 CR/LF 都是布局。
- 列类型（S12，类型化与动态解码均适用）：schema 中每个字段声明是一列，它在所有行、`@[{...}]` 的所有元素、`@[K:{...}]`
  的所有值中的非 null 值必须与第一个非 null 值种类相同（数字、字符串、布尔、元组、数组；整数与浮点可以混合）。
  `[{zip}]:(90210),(007)` 即使解码到 `[]const u8` 字段也返回 `error.MixedColumn`；`[{zip@str}]:(90210),(007)` 合法，
  数组元素和映射值的种类也可以混合。类型化解码器只为能接受多种种类的目标（字符串、enum、union、`std.json.Value`）保存状态，
  状态只属于本次解码调用；单个对象没有额外开销。
- 映射键（S11）：省略键类型（`@[:]`、`@[:V]`）时，所有键必须与第一个键类型相同（整数或字符串）：
  `[1:x,"1":y]` 和 `[a:1,1:2]` 返回 `error.MixedKeys`（类型化的字符串键映射同样适用）。
- 元组需要 schema（S13）：解码到 `std.json.Value` 时，没有 schema 的元组（`[(1,a)]`、`{t}:((1,a))`、`{t@[]}:([(1)])`）
  返回 `error.UnboundTuple`。类型化解码器仍接受省略了绑定的结构体。
- enum 值写作其标签名，所有变体都是 void 的 `union(enum)` 也是如此。至少有一个数据变体的 `union(enum)` 把每个变体都写成数组：
  void 变体为 `[Tag]`，其他为 `[Tag,载荷...]`（由类型决定，因此一列不会混用两种形式），与 asun-rs 一致：元组载荷和在 union
  内联声明的 struct（如 `rect: struct { w: f64, h: f64 }`，即 struct 变体）会被展平。解码器接受 `Tag` 和 `[Tag]` 两种 void 变体写法。
  载荷或元组元素是/包含具名 struct 或映射时没有绑定形式：编码此类类型返回 `error.NoBinding`（与实际变体无关）。

### 二进制格式

| 类型                   | 编码                                     |
| ---------------------- | ---------------------------------------- |
| `bool`                 | 1 字节 (0/1)                             |
| `i8`/`u8`              | 1 字节                                   |
| `i16`/`i32`/`i64`      | zigzag + LEB128 变长整数                 |
| `u16`/`u32`/`u64`      | LEB128 变长整数                          |
| `f32` / `f64`          | 4 / 8 字节小端 (IEEE 754 bitcast)        |
| `[]const u8`           | uvarint 长度 + UTF-8 字节                |
| `?T`                   | u8 标签 (0=null, 1=some) + 载荷          |
| `[]T`                  | uvarint 计数 + T × count                 |
| `struct`               | 按声明顺序的字段                         |
| `enum` / `union(enum)` | uvarint 变体序号（union 另加载荷）       |
| std 哈希表             | uvarint 计数 + (键, 值) × count          |

## 性能

测试环境：Apple M 系列 (arm64)，Zig 0.17.1 ReleaseFast，单次运行 `zig build bench -Doptimize=ReleaseFast`
（100 次迭代的总耗时；不同运行之间会有几个百分点的波动）：

### 序列化速度（ASUN 对比 JSON）

| 负载            | JSON    | ASUN 文本           | ASUN 二进制         |
| --------------- | ------- | ------------------- | ------------------- |
| 扁平结构 × 100  | 3.24ms  | 1.56ms (**2.1倍**)  | 0.84ms (**3.8倍**)  |
| 扁平结构 × 1000 | 11.19ms | 6.74ms (**1.7倍**)  | 2.78ms (**4.0倍**)  |
| 扁平结构 × 5000 | 51.37ms | 32.03ms (**1.6倍**) | 13.54ms (**3.8倍**) |
| 5层嵌套 × 100   | 35.94ms | 15.35ms (**2.3倍**) | 7.01ms (**5.1倍**)  |

### 反序列化速度

| 负载            | JSON     | ASUN 文本           | ASUN 二进制         |
| --------------- | -------- | ------------------- | ------------------- |
| 扁平结构 × 100  | 6.45ms   | 1.91ms (**3.4倍**)  | 0.94ms (**6.8倍**)  |
| 扁平结构 × 1000 | 28.23ms  | 7.20ms (**3.9倍**)  | 3.19ms (**8.9倍**)  |
| 扁平结构 × 5000 | 140.79ms | 35.90ms (**3.9倍**) | 15.91ms (**8.9倍**) |
| 5层嵌套 × 100   | 93.66ms  | 29.35ms (**3.2倍**) | 5.82ms (**16.1倍**) |

### 单结构体往返（编码 + 解码）

| 结构体         | JSON   | ASUN 文本         | ASUN 二进制       |
| -------------- | ------ | ----------------- | ----------------- |
| 扁平 (8字段)   | 345ns  | 130ns (**2.7倍**) | 44ns (**7.8倍**)  |
| 深层嵌套 (5层) | 1443ns | 718ns (**2.0倍**) | 175ns (**8.3倍**) |

### 体积缩减

| 负载        | JSON        | ASUN 文本               | ASUN 二进制             |
| ----------- | ----------- | ----------------------- | ----------------------- |
| 扁平 × 1000 | 121,675 B   | 56,718 B (**缩小53%**)  | 49,413 B (**缩小59%**)  |
| 5层 × 100   | 438,011 B   | 187,311 B (**缩小57%**) | 130,347 B (**缩小70%**) |
| 10k 记录    | 1,226,725 B | 576,768 B (**缩小53%**) | 496,496 B (**缩小60%**) |

### 吞吐量（1000 条记录 × 100 次迭代）

| 操作     | JSON                      | ASUN                                  |
| -------- | ------------------------- | ------------------------------------- |
| 序列化   | 1050万 条/秒 (1221 MB/s)  | 1600万 条/秒 (863 MB/s) — **1.52倍** |
| 反序列化 | 370万 条/秒               | 1400万 条/秒 — **3.84倍**             |

## 支持的类型

| Zig 类型                       | ASUN 文本                         | ASUN 二进制            |
| ------------------------------ | --------------------------------- | ---------------------- |
| `bool`                         | `true` / `false`                  | 1 字节                 |
| `i8`..`i64`、`u8`..`u64`       | 十进制整数（解码时检查范围）      | 变长整数               |
| `f32`, `f64`                   | 最短往返数字                      | IEEE 754 bitcast       |
| `[]const u8`                   | 普通或 `"引号"` 字符串            | uvarint 长度 + 字节    |
| `?T`                           | 值或 `_`                          | u8 标签 + 载荷         |
| `[]const T`                    | `[v1,v2,...]`                     | uvarint 计数 + 元素    |
| `struct`                       | `(f1,f2,...)` + `{schema}`        | 按顺序字段             |
| 元组 `struct { A, B }`         | `[a,b]`                           | 按顺序字段             |
| `enum`                         | 标签名                            | uvarint 序号           |
| `union(enum)`                  | `Tag`（全为 void）或 `[Tag]` / `[Tag,载荷...]` | uvarint 序号 + 载荷    |
| `std.StringHashMap`、`std.AutoHashMap`、`std.array_hash_map.*`（字符串或整数键） | `[k:v,...]`（键排序），绑定 `@[K:V]` | uvarint 计数 + 键值对 |
| `*T` / `*const T`              | 同 `T`                            | 同 `T`                 |
| `std.json.Value`               | 动态（仅文本）                    | 不支持                 |

## 构建和运行

```bash
# 构建所有示例
zig build

# 运行示例
zig build basic
zig build complex
zig build cross_compat

# 优化编译（用于性能测试）
zig build bench -Doptimize=ReleaseFast

# 运行测试（单元测试、跨语言兼容测试、v1.6 语法测试和 v1.7 语义规则测试）
zig build test

# conformance 测试集（在仓库根目录下）
cd conformance/runners/zig && zig build run -Doptimize=ReleaseSafe
```

## 示例

### 基础用法

```zig
const User = struct { id: i64, name: []const u8, active: bool };

// 编码
const s = try asun.encode(User, .{ .id = 1, .name = "Alice", .active = true }, alloc);
// → "{id,name,active}:(1,Alice,true)"

// 解码
const u = try asun.decode(User, s, alloc);
defer asun.freeDecoded(User, u, alloc);

// 二进制（零拷贝）
const bin = try asun.encodeBinary(User, user, alloc);  // 8 字节
const u2 = try asun.decodeBinary(User, bin, alloc);    // 字符串零拷贝
```

### 映射、enum 与 union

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

### 深层嵌套与递归

```zig
const Country = struct {
    name: []const u8,
    regions: []const Region,
};
const Region = struct {
    name: []const u8,
    cities: []const City,
};
// ... 可自由嵌套，上限为文档的 128 层括号（更深的输出返回 error.DepthLimit）

const Node = struct { name: []const u8, kids: []const Node };
// 递归类型的绑定按数据深度展开：{name,kids@[{name,kids@[]}]}:(root,[(leaf,[])])
```

## 许可证

与上级 ASUN 项目相同。

## Contributors

- [Athan](https://github.com/athxx)

## Latest Benchmarks

在当前机器上使用 Zig `0.17.1`（ReleaseFast，完整表格见“性能”一节）实测：

- 扁平 1,000 条记录：ASUN 文本序列化 `6.74ms`，JSON `11.19ms`；反序列化 ASUN `7.20ms`，JSON `28.23ms`
- 扁平 10,000 条记录：ASUN 文本序列化 `6.01ms`，JSON `9.76ms`；反序列化 ASUN `7.19ms`，JSON `27.55ms`
- 深层 100 条 company 数据：ASUN 文本序列化 `15.35ms`，JSON `35.94ms`；反序列化 ASUN `29.35ms`，JSON `93.66ms`
- 1,000 条记录吞吐总结：ASUN 文本序列化比 JSON 快 `1.52x`，反序列化快 `3.84x`
- 二进制路径：在 10,000 条扁平记录上，BIN 序列化 `2.55ms`，JSON `9.76ms`；BIN 反序列化 `2.69ms`，JSON `27.55ms`
