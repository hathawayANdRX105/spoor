# P2 · 横向扩散（事实图遍历 + 关系边 CRUD）

## 目标

标签只负责纵向导航；横向探索只沿事实图的关系边。关系边、事实节点都支持带历史的 CRUD。

## 核心结构

```zig
pub const EdgeKind = enum { causes, shares_entity, precedes, contradicts };
pub const EdgeSource = enum { manual, auto };

// 稳定边身份；唯一键 (from_id, to_id, kind, source)
pub const Edge = struct {
    id: u64, from_id: u64, to_id: u64, kind: EdgeKind, source: EdgeSource,
};
pub const NewEdge = struct {
    from_id: u64, to_id: u64, kind: EdgeKind,
    source: EdgeSource = .manual,
    weight: f64 = 1.0,
    valid_from: ?i64 = null, valid_to: ?i64 = null,
};
pub const EdgePatch = struct {
    weight: ?f64 = null,
    valid_from: ?i64 = null, valid_to: ?i64 = null,
};

// 可变属性与时间保存在追加版本中；source 属于稳定身份，不在版本表重复保存。
pub const EdgeVersion = struct {
    version_id: u64, edge_id: u64,
    weight: f64,
    valid_from: ?i64, valid_to: ?i64,
    tx_from: i64, tx_to: ?i64,
    retracted: bool,
};
pub const EdgeView = struct { edge: Edge, version: EdgeVersion };
pub const Query = struct {
    fact_id: ?u64 = null, // 匹配 from_id 或 to_id
    kind: ?EdgeKind = null,
    scope: TemporalScope = .{},
    include_retracted: bool = false,
    limit: usize = 200,
};

pub const ExpandQuery = struct {
    seeds: []const u64, max_depth: u32 = 2,
    max_nodes: usize = 500, // 唯一有效节点数，包含种子
    scope: TemporalScope = .{}, min_weight: f64 = 0,
};
pub const ExpandedFact = struct { fact: FactView, depth: u32, path_strength: f64 };
pub const ExpandResult = struct { facts: []ExpandedFact, accepted_nodes: usize, truncated: bool };
```

SQLite 两表：

- `fact_edges(edge_id, from_id, to_id, kind, source)`；稳定身份唯一键 `(from_id,to_id,kind,source)`。
- `fact_edge_versions(version_id, edge_id, weight, valid_from, valid_to, tx_from, tx_to, retracted)`；当前边版本最多一条。

`manual` 与 `auto` 可对同一端点关系各有一条身份；自动刷新不得覆盖人工边。重复创建相同稳定身份返回 `Conflict`，修改应走 update。

## 核心 service API

```zig
pub fn create(db: *Database, edge: NewEdge, recorded_at: i64) !u64; // stable edge_id
pub fn get(db: *Database, edge_id: u64, scope: TemporalScope, include_retracted: bool, allocator: Allocator) !?EdgeView;
pub fn list(db: *Database, query: Query, allocator: Allocator) ![]EdgeView;
pub fn revise(db: *Database, edge_id: u64, patch: EdgePatch, recorded_at: i64) !u64; // new version_id
pub fn retract(db: *Database, edge_id: u64, recorded_at: i64) !u64; // tombstone version_id
pub fn expand(db: *Database, query: ExpandQuery, allocator: Allocator) !ExpandResult;
pub fn listVersions(db: *Database, edge_id: u64, allocator: Allocator) ![]EdgeVersion;
pub fn reconcileAuto(db: *Database, fact_id: u64, edges: []const NewEdge, recorded_at: i64) !void;
```

`edge_id` 的端点/kind/source 不可原地变更；要改变身份，创建新边并撤回旧边。revise 关闭旧版本 `tx_to`，追加新版本；retract 追加 tombstone。扩散默认只使用当前 scope 下有效且未撤回的 edge/fact。

## 遍历规则

- 沿有向边 `from_id → to_id` BFS；需要双向关系时显式存反向边。
- 种子先去重、按 `fact_id` 排序，并过滤到 scope 下有效且未撤回的事实；有效种子超 `max_nodes` 报错。
- 邻边按 `(to_id, kind, edge_id)` 稳定排序；edge/fact 任一不符合 `valid_at/known_at`、已撤回或版本缺失，则不入队、不能作为中间跳板。
- `visited` 按稳定 `fact_id` 去重；预算计唯一有效节点（含种子）。预算耗尽且仍有合格候选时 `truncated=true`。
- 结果不含种子，包含 scope 选中的 `FactView`、深度及路径强度；路径强度取最弱边权，避免多跳连乘下溢。

## CLI

```text
spoor <db> edge create --from F --to F --kind causes [--weight W] [--valid-from T] [--valid-to T] [--source manual|auto]
spoor <db> edge show <edge-id> [--known-at T] [--include-retracted]
spoor <db> edge versions <edge-id>
spoor <db> edge list [--fact F] [--kind K] [--known-at T] [--include-retracted]
spoor <db> edge update <edge-id> [--weight W] [--valid-from T] [--valid-to T]
spoor <db> edge delete <edge-id>  # retract alias; no physical delete
spoor <db> edge expand --seed F [--depth N] [--max-nodes N] [--valid-at T] [--known-at T]
```

CLI 只调用 service API，不直接写 SQL；成功输出 JSON，错误写 stderr 并返回非零 exit code。

## 关键测试 / 完成标准

- 边 create/get/list/update/retract round-trip；重复 create 冲突；历史 `known_at` 可查到旧版本。
- 更改端点/kind/source 必须创建新身份，不允许更新原身份。
- 手动边不被自动重算覆盖；auto 重算仅替换 auto identity。
- BFS 的时间过滤、撤回过滤、深度、预算、有向性及稳定排序均有测试。
- 有环图终止；有效种子与扩散节点总数不超过预算；过期/撤回节点不能做中间跳板。
- CLI 的所有 edge 命令走 service API；扩散查询可返回被截断标记。
