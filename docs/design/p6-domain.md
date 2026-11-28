# P6 · 领域适配（小说 / harness）

## 目标

共用 P1–P5 的时间事实、标签导航和事实关系图；领域特有信息放扩展表与 adapter，不污染通用 schema。

## 小说扩展

```zig
pub const ConflictKind = enum { value_overlap, location_overlap, knowledge_gap };
pub const Conflict = struct { fact_id_a: u64, version_id_a: u64, fact_id_b: u64, version_id_b: u64, kind: ConflictKind };
pub const NarrativeRef = struct { event_id: u64, narrative_order: i64 };
pub const Knowledge = struct {
    entity_id: []const u8, fact_id: u64,
    valid_from: i64, valid_to: ?i64,
}; // effective when the character learns the stable fact_id
pub const FactionMembership = struct {
    entity_id: []const u8, faction_id: u64,
    valid_from: i64, valid_to: ?i64,
};

pub fn factsByNarrative(db: *Database, order: i64, allocator: Allocator) ![]FactView;
pub fn knownFacts(db: *Database, entity_id: []const u8, at: i64, allocator: Allocator) ![]FactView;
pub fn continuityConflicts(db: *Database, window: ?truth.TimeRange, allocator: Allocator) ![]Conflict;
```

`narrative_order` 与故事内 `valid_time` 独立。扩展表建议为 `narrative_ref`、`knowledge`、`faction_membership`。冲突检测第一版只查配置为「互斥值」的关系：同主体/关系、对象不同、valid 区间重叠；角色知识缺口由 `knowledge` 单独查询。

## harness 扩展

```zig
pub const FactChunk = struct { fact_id: u64, chunk_id: u64 }; // SQLite fact_chunk 多对多映射
pub const TemporalMode = enum { hard_filter, boost_only };
pub const TemporalQuery = struct {
    subject: ?[]const u8 = null,
    relation: ?[]const u8 = null,
    scope: TemporalScope,
    mode: TemporalMode = .hard_filter,
    limit: usize = 20,
};
/// 映射 facts → fact_chunk → chunk，返回可直接进入 hybrid RRF 的 chunk_id。
pub fn linkFactChunk(db: *Database, fact_id: u64, chunk_id: u64) !void;
/// 从有效事实映射出 temporal arm 的 chunk 候选。
pub fn searchTemporalChunks(db: *Database, query: TemporalQuery, allocator: Allocator) ![]u64;
/// hard_filter 模式下，对每条检索臂候选应用 subject/relation/time 全部资格条件。
pub fn filterChunksByTemporalQuery(db: *Database, candidate_chunk_ids: []const u64, query: TemporalQuery, allocator: Allocator) ![]u64;
```

当前 hybrid 检索臂交换的是 chunk id，而 temporal 检索基于 fact id；必须用 `fact_chunk(fact_id, chunk_id)` 映射后再进入 RRF，禁止把 fact id 当 chunk id。`hard_filter` 必须在每条 lexical/vector/graph/temporal 臂各自截取 top-k **之前**应用完整 subject/relation/scope 资格，再做 RRF，避免无效候选占满臂内名额；`boost_only` 保留各臂原始候选，只把 temporal 命中作为额外排序信号，不排除其他臂结果。

## 关键测试 / 完成标准

- 倒叙时 narrative order 与故事时间互不覆盖。
- 只对配置为互斥的关系报告重叠冲突；不重叠或已修正版本不误报。
- `knownFacts` 按角色知识有效时间过滤。
- temporal 结果经 fact-chunk adapter 进入融合；hard_filter 下所有臂的最终候选均满足 scope；boost_only 下非 temporal 候选仍保留且可与 temporal 命中区分。
- 一个 chunk 映射多事实时，hard_filter 采用「至少一个关联 fact 满足完整查询条件」；无 fact 映射的 chunk 在 hard_filter 下排除，在 boost_only 下可保留。
- 不启用领域扩展时，P1–P5 行为不变。
