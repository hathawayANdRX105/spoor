# P1 · 纵向查询（含 P0 schema）

## 目标

建立事件、事实、标签的可编辑真值模型，支持双时间查询、来源追踪和手动/自动分类。

## 核心身份模型

**事实节点身份与事实版本分开。** `fact_id` 是稳定节点 ID，供标签、关系边、来源映射引用；每次创建、更正、结束或撤回都追加 `FactVersion`，不复用版本 ID。

```zig
pub const TimeRange = struct { from: i64, to: i64 }; // 半开区间 [from,to)
pub const TemporalScope = struct {
    valid_at: ?i64 = null, // null = 不限世界时间
    known_at: ?i64 = null, // null = 当前系统快照（tx_to IS NULL）
};

pub const Event = struct { id: u64 }; // 稳定身份
pub const NewEvent = struct { occurred_at: ?i64, kind: []const u8, content: []const u8, source_ref: ?[]const u8 };
pub const NewEventVersion = NewEvent;
pub const EventUpdate = NewEventVersion;
pub const EventQuery = struct { scope: TemporalScope = .{}, include_retracted: bool = false, limit: usize = 100 };
pub const EventVersion = struct {
    version_id: u64,
    event_id: u64,
    tx_from: i64, tx_to: ?i64,
    occurred_at: ?i64,
    kind: []const u8,
    content: []const u8,
    source_ref: ?[]const u8,
    retracted: bool,
};

pub const Fact = struct { id: u64 }; // 稳定事实节点，图边与标签引用此 id
pub const NewFact = struct {
    subject: []const u8, relation: []const u8, object: []const u8,
    valid_from: ?i64 = null, valid_to: ?i64 = null, confidence: f64 = 1.0,
};
pub const FactQuery = struct {
    scope: TemporalScope = .{},
    subject: ?[]const u8 = null,
    relation: ?[]const u8 = null,
    tag_id: ?u64 = null,
    include_retracted: bool = false,
    limit: usize = 200,
};
pub const FactVersion = struct {
    version_id: u64,
    fact_id: u64,
    subject: []const u8,
    relation: []const u8,
    object: []const u8,
    valid_from: ?i64, valid_to: ?i64, // 世界时间；未知时间允许 NULL
    tx_from: i64, tx_to: ?i64,       // 系统认知版本时间
    supersedes_version_id: ?u64,
    retracted: bool,
    confidence: f64,
};

pub const EventFactSource = struct {
    event_version_id: u64,
    source_key: []const u8,
    fact_id: u64,
}; // immutable provenance row; event-version tombstone does not erase it

pub const Tag = struct { id: u64, label: []const u8, description: []const u8, archived: bool };
pub const NewTag = struct { label: []const u8, description: []const u8 = "" };
pub const TagPatch = struct { label: ?[]const u8 = null, description: ?[]const u8 = null };
pub const TagQuery = struct { text: ?[]const u8 = null, include_archived: bool = false, limit: usize = 100 };
pub const FactView = struct { fact_id: u64, version: FactVersion };
pub const FactTag = struct { fact_id: u64, tag_id: u64, source: FactTagSource, weight: f64 };
pub const FactTagSource = enum { manual, auto };
pub const TagSuggestion = struct { tag_id: u64, score: f64 };
pub const VerticalQuery = struct {
    tag_id: u64,
    scope: TemporalScope = .{},
    include_retracted: bool = false,
    limit: usize = 200,
};
```

SQLite 表：`events`、`event_versions`、`facts`（稳定身份）、`fact_versions`（追加版本）、`event_fact_source`、`tags`、`fact_tag`。事实版本被更正时 `fact_id` 不变，因此标签、关系边和其他来源映射不需要搬迁。`event_fact_source` 主键 `(event_version_id, source_key)`，同一稳定事实可由多个事件/版本支持。该表是不可变来源证据，不含独立 tx 区间；撤回 event version 不删除来源行。

`fact_tag` 主键 `(fact_id, tag_id)`，每对只有一行：manual 写入可覆盖 auto；auto 写入遇到 manual 时 no-op；刷新 auto 时只替换 auto 行。撤销 manual 后不隐式恢复旧 auto 标签，须重新分类。

**SQLite 映射约定：** 当前 row parser 按列序号映射。查询必须显式列出字段并保持与 Zig struct 顺序一致，禁止 `SELECT *`。P1 前置工作要为 row decoder 增加 `?i64` 等 nullable scalar 支持并测试 NULL/non-NULL。

## 核心 service API

```zig
pub fn migrate(db: *Database) !void;

// Event CRUD：内容修订追加 event_version，不覆盖原内容。
pub fn insertEvent(db: *Database, input: NewEvent, recorded_at: i64) !u64;
pub fn reviseEvent(db: *Database, event_id: u64, input: EventUpdate, recorded_at: i64) !u64; // returns event_version_id
pub fn retractEvent(db: *Database, event_id: u64, recorded_at: i64) !u64;
pub fn getEvent(db: *Database, event_id: u64, scope: TemporalScope, include_retracted: bool, allocator: Allocator) !?EventVersion;
pub fn listEventVersions(db: *Database, event_id: u64, allocator: Allocator) ![]EventVersion;
pub fn listEvents(db: *Database, scope: TemporalScope, include_retracted: bool, allocator: Allocator) ![]EventVersion;

// Fact CRUD：创建稳定事实节点 + 首个版本；correct/end/retract 都追加 FactVersion。
pub fn createFact(db: *Database, input: NewFact, recorded_at: i64) !u64; // returns fact_id
pub fn correctFact(db: *Database, fact_id: u64, replacement: NewFact, recorded_at: i64) !u64; // returns new version_id; fact_id stable
pub fn endFact(db: *Database, fact_id: u64, valid_to: i64, recorded_at: i64) !u64;
pub fn retractFact(db: *Database, fact_id: u64, recorded_at: i64) !u64;
pub fn getFact(db: *Database, fact_id: u64) !?Fact; // stable node
pub fn getFactVersion(db: *Database, fact_id: u64, scope: TemporalScope, include_retracted: bool, allocator: Allocator) !?FactVersion;
pub fn listFactVersions(db: *Database, fact_id: u64, allocator: Allocator) ![]FactVersion;
pub fn listFacts(db: *Database, query: FactQuery, allocator: Allocator) ![]FactView;

// Tag CRUD 与事实分类。
pub fn createTag(db: *Database, draft: TagDraft) !u64;
pub fn getTag(db: *Database, tag_id: u64, allocator: Allocator) !?Tag;
pub fn listTags(db: *Database, query: TagQuery, allocator: Allocator) ![]Tag;
pub fn updateTag(db: *Database, tag_id: u64, patch: TagPatch) !void;
pub fn archiveTag(db: *Database, tag_id: u64) !void;
pub fn mergeTags(db: *Database, source_id: u64, target_id: u64) !void;
pub fn deleteUnusedTag(db: *Database, tag_id: u64) !void;
pub fn setFactTag(db: *Database, fact_id: u64, tag_id: u64, source: FactTagSource, weight: f64) !void;
pub fn removeManualFactTag(db: *Database, fact_id: u64, tag_id: u64) !bool;
pub fn factsByTag(db: *Database, query: FactQuery, allocator: Allocator) ![]FactView;

// 自动分类在事实写入时始终运行（auto 不覆盖 manual）；suggestTags 仅用于预览/人工确认。
pub fn suggestTags(db: *Database, fact_id: u64, allocator: Allocator) ![]TagSuggestion;
pub fn applyAutoTags(db: *Database, fact_id: u64, suggestions: []const TagSuggestion, threshold: f64) !void;
```

### 时间操作语义

- `correctFact`：系统后来发现旧断言不准确。稳定 fact_id 不变；旧版本只关闭 `tx_to`，新版本获得新 version_id。查询旧 `known_at` 仍返回旧版本。
- `endFact`：世界里的事实在 `valid_to` 结束。追加版本保留系统历史；不等价于系统发现错误。
- `retractFact`：追加 tombstone 版本，当前查询隐藏，历史快照仍可检查；不物理删除稳定 fact 节点或历史版本。
- 世界时间未知时 `valid_from = NULL`；带 `valid_at` 的查询不把未知时间事实假装成命中。
- retract event 只撤回事件版本/来源关联，不自动 retract 它支持的事实；事实可能还有其他来源。

### 自动分类语义

`Tagger` 对**已有标签目录**逐个评分；事实写入时自动归类始终运行，只写超过阈值的 auto 建议，不覆盖 manual。`suggestTags` 仅用于预览/人工确认，`tag auto` 可显式重跑。它不负责发现新类别。撤销 manual 后显式重跑分类。自动发现新类别属于未来的 cluster/group 能力，不混入本阶段。

## CLI 接口

所有写命令调用同一 service API，CLI 不直接拼 SQL。格式为 `spoor <db> <resource> <verb> ...`；问答入口统一为 `spoor <db> ask <question>`，旧的 `spoor <db> <question>` 保留兼容。

```text
spoor <db> event create --content TEXT [--occurred-at T]
spoor <db> event show|list|revise|retract ...
spoor <db> event link-fact <event-id> <fact-id> --source-key K
spoor <db> event retract-fact <event-id> --source-key K
spoor <db> event retract-version <event-version-id>
spoor <db> fact create --subject S --relation R --object O [--valid-from T] [--valid-to T]
spoor <db> fact show|versions|list|correct|end|retract ...
spoor <db> tag create --label L [--description D]
spoor <db> tag show|list|update|archive|merge|delete ...
spoor <db> tag suggest|auto <fact-id>
spoor <db> fact tag|untag <fact-id> <tag-id> [--source manual|auto]
spoor <db> fact list --tag T [--valid-at T] [--known-at T] [--limit N]
```

时间参数缺省表示未知，不得伪造为 0。`fact delete` 是 retract 别名；有引用标签只能 archive/merge，delete 仅限无引用标签。默认输出 JSON；错误写 stderr 并返回非零 exit code。

## 关键测试 / 完成标准

- 事件/事实/标签 CRUD round-trip；retract 不物理删除；历史 `known_at` 能复现旧版本。
- 同一 fact_id 更正后稳定不变；标签与事实边仍指向它；每次更正产生新 version_id；返回版本 API 同时携带 fact_id。
- 时间世界变化、系统纠错、tombstone 三种操作分别测试，边界遵守半开区间。
- `event_fact_source` 对 event_version/source_key 唯一；一个 fact_id 可有多个来源；撤回一个来源不误撤回仍被其他来源支持的事实。
- auto 不能覆盖 manual；manual 覆盖 auto；撤销 manual 后需显式重跑分类。
- CLI golden tests 覆盖每种资源命令、JSON、错误 exit code 和旧 ask 兼容。
- 查询显式投影与 row decoder 字段顺序相符；nullable scalar 测 NULL/non-NULL。
