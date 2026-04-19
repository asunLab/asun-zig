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

- **ASUN 文本格式** — 人类可读，带 schema 头和位置化元组数据
- **ASUN 二进制格式** — 超紧凑线缆格式，字符串零拷贝解码
- **JSON** — 内建极简 JSON 编解码，用于性能对比
- **SIMD 加速** — `@Vector(16, u8)` 加速字符串扫描、空白跳过、批量拷贝
- **编译期** — 所有类型派发通过 `@typeInfo` 在编译期完成，运行时零反射开销
- **零拷贝** — 二进制字符串解码直接返回输入缓冲区切片，无需分配内存

## API

```zig
const asun = @import("asun");

// 文本格式
const encoded = try asun.encode(MyStruct, value, allocator);         // struct → ASUN 文本
const decoded = try asun.decode(MyStruct, asun_str, allocator);      // ASUN 文本 → struct
const vec_str = try asun.encode([]const MyStruct, slice, allocator); // []struct → ASUN 文本
const vec     = try asun.decode([]MyStruct, asun_str, allocator);    // ASUN 文本 → []struct

// 带基本类型提示的文本格式
const typed = try asun.encodeTyped(MyStruct, value, allocator);
const typed_vec = try asun.encodeTyped([]const MyStruct, slice, allocator);

// 二进制格式（零拷贝解码）
const bin = try asun.encodeBinary(MyStruct, value, allocator);       // struct → 二进制
const val = try asun.decodeBinary(MyStruct, bin_data, allocator);    // 二进制 → struct（字符串零拷贝）
const bin_vec = try asun.encodeBinary([]const MyStruct, slice, allocator);
const vec2    = try asun.decodeBinary([]MyStruct, bin_data, allocator);

// JSON（极简实现，用于性能对比）
const json = try asun.jsonEncode(MyStruct, value, allocator);
const from = try asun.jsonDecode(MyStruct, json_str, allocator);
```

## 线缆格式

### 文本格式

```
{字段1,字段2,嵌套@{a,b},列表}:(值1,值2,(a值,b值),[项1,项2])
```

- `{}` 中为 schema 头 — 字段名、`@` 字段绑定，以及可选的 `@type` 基本类型提示
- `()` 中为数据 — 位置化值，与 schema 顺序对应
- `[]` 中为数组
- 嵌套结构体用 `()`
- 含特殊字符的字符串自动加引号
- 支持 `/* 块注释 */`

### 二进制格式

| 类型         | 编码                            |
| ------------ | ------------------------------- |
| `bool`       | 1 字节 (0/1)                    |
| `i8`/`u8`    | 1 字节                          |
| `i16`/`u16`  | 2 字节小端                      |
| `i32`/`u32`  | 4 字节小端                      |
| `i64`/`u64`  | 8 字节小端                      |
| `f32`        | 4 字节小端 (IEEE 754 bitcast)   |
| `f64`        | 8 字节小端 (IEEE 754 bitcast)   |
| `[]const u8` | u32 小端长度 + UTF-8 字节       |
| `?T`         | u8 标签 (0=null, 1=some) + 载荷 |
| `[]T`        | u32 小端计数 + T × count        |
| `struct`     | 按声明顺序的字段                |

## 性能

测试环境：Apple M 系列 (arm64)，Zig 0.15.2 ReleaseFast 编译：

### 序列化速度（ASUN 对比 JSON）

| 负载            | JSON     | ASUN 文本           | ASUN 二进制         |
| --------------- | -------- | ------------------- | ------------------- |
| 扁平结构 × 100  | 5.15ms   | 2.49ms (**2.1倍**)  | 0.75ms (**6.8倍**)  |
| 扁平结构 × 1000 | 20.99ms  | 11.05ms (**1.9倍**) | 2.98ms (**7.1倍**)  |
| 扁平结构 × 5000 | 101.64ms | 53.24ms (**1.9倍**) | 16.52ms (**6.2倍**) |
| 5层嵌套 × 100   | 63.76ms  | 40.41ms (**1.6倍**) | 8.90ms (**7.2倍**)  |

### 反序列化速度

| 负载            | JSON     | ASUN 文本           | ASUN 二进制         |
| --------------- | -------- | ------------------- | ------------------- |
| 扁平结构 × 100  | 5.70ms   | 2.53ms (**2.3倍**)  | 0.32ms (**17.7倍**) |
| 扁平结构 × 1000 | 25.38ms  | 16.86ms (**1.5倍**) | 1.08ms (**23.5倍**) |
| 扁平结构 × 5000 | 131.29ms | 65.78ms (**2.0倍**) | 5.34ms (**24.6倍**) |
| 5层嵌套 × 100   | 81.00ms  | 45.07ms (**1.8倍**) | 3.93ms (**20.6倍**) |

### 单结构体往返（编码 + 解码）

| 结构体         | JSON   | ASUN 文本          | ASUN 二进制        |
| -------------- | ------ | ------------------ | ------------------ |
| 扁平 (8字段)   | 441ns  | 233ns (**1.9倍**)  | 32ns (**14.0倍**)  |
| 深层嵌套 (5层) | 1601ns | 1267ns (**1.3倍**) | 152ns (**10.5倍**) |

### 体积缩减

| 负载        | JSON        | ASUN 文本               | ASUN 二进制             |
| ----------- | ----------- | ----------------------- | ----------------------- |
| 扁平 × 1000 | 121,675 B   | 56,716 B (**缩小53%**)  | 74,454 B (**缩小39%**)  |
| 5层 × 100   | 438,011 B   | 195,711 B (**缩小55%**) | 225,434 B (**缩小49%**) |
| 10k 记录    | 1,226,725 B | 576,766 B (**缩小53%**) | 744,504 B (**缩小39%**) |

### 吞吐量（1000 条记录 × 100 次迭代）

| 操作     | JSON                   | ASUN                                |
| -------- | ---------------------- | ----------------------------------- |
| 序列化   | 510万 条/秒 (592 MB/s) | 950万 条/秒 (515 MB/s) — **1.86倍** |
| 反序列化 | 410万 条/秒            | 970万 条/秒 — **2.35倍**            |

## 支持的类型

| Zig 类型     | ASUN 文本              | ASUN 二进制      |
| ------------ | ---------------------- | ---------------- |
| `bool`       | `true` / `false`       | 1 字节           |
| `i8`..`i64`  | 十进制整数             | 小端定宽         |
| `u8`..`u64`  | 十进制整数             | 小端定宽         |
| `f32`, `f64` | 十进制浮点             | IEEE 754 bitcast |
| `[]const u8` | 普通或 `"引号"` 字符串 | u32 长度 + 字节  |
| `?T`         | 值或空                 | u8 标签 + 载荷   |
| `[]const T`  | `[v1,v2,...]`          | u32 计数 + 元素  |
| `struct`     | `(f1,f2,...)`          | 按顺序字段       |

## 构建和运行

```bash
# 构建所有示例
zig build -Doptimize=ReleaseSmall

# 运行示例
./zig-out/bin/basic
./zig-out/bin/complex
./zig-out/bin/bench

# 优化编译（用于性能测试）
zig build -Doptimize=ReleaseFast
./zig-out/bin/bench

# 运行测试
zig build test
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

// 二进制（零拷贝）
const bin = try asun.encodeBinary(User, user, alloc);  // 22 字节
const u2 = try asun.decodeBinary(User, bin, alloc);    // 字符串零拷贝
```

### 键值集合

```zig
const Person = struct { name: []const u8, age: i64 };
const GroupEntry = struct {
    key: []const u8,
    value: []const Person,
};
const Directory = struct { groups: []const GroupEntry };

// 带类型文本
// {groups@[{key@str,value@[{name@str,age@int}]}]}:([(teamA,[(Alice,30),(Bob,28)])])
```

### 深层嵌套

```zig
const Country = struct {
    name: []const u8,
    regions: []const Region,
};
const Region = struct {
    name: []const u8,
    cities: []const City,
};
// ... 支持任意嵌套深度
```

## 许可证

与上级 ASUN 项目相同。

## Contributors

- [Athan](https://github.com/athxx)

## Latest Benchmarks

在当前机器上使用 Zig `0.15.2` 实测：

- 扁平 1,000 条记录：ASUN 文本序列化 `19.33ms`，JSON `44.37ms`；反序列化 ASUN `51.20ms`，JSON `84.57ms`
- 扁平 10,000 条记录：ASUN 文本序列化 `32.15ms`，JSON `76.36ms`；反序列化 ASUN `53.05ms`，JSON `106.99ms`
- 深层 100 条 company 数据：ASUN 文本序列化 `73.93ms`，JSON `152.48ms`；反序列化 ASUN `187.64ms`，JSON `345.06ms`
- 1,000 条记录吞吐总结：ASUN 文本序列化比 JSON 快 `1.84x`，反序列化快 `2.47x`
- 二进制路径优势更明显：在 10,000 条扁平记录上，BIN 序列化 `12.11ms`，JSON `76.36ms`；BIN 反序列化 `4.95ms`，JSON `106.99ms`
