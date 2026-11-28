# P4 · 增量重算

## 目标

新增/修订事实、重设标签或关联边时，只重算受影响的派生数据；增量结果与全量重建一致。

## 核心结构

```zig
pub const DirtyReason = enum { insert, revise, retract, relabel, edge_change, event_change };
pub const DirtyFact = struct { fact_id: u64, reason: DirtyReason };
pub const DirtyEvent = struct { event_id: u64 };
pub const DirtyRegion = struct { tag_id: u64 };
pub const ExtractedFact = struct { source_key: []const u8, fact: NewFact }; // reconcile 后链接到稳定 fact_id
pub const EventUpdate = NewEventVersion; // 由 P1 定义
pub const AffectedSet = struct { event_ids: []u64, fact_ids: []u64, tag_ids: []u64 };
pub const RecomputeReport = struct { facts: usize, tags: usize, edges: usize };
```

持久化 `dirty_fact`、`dirty_event` 与 `dirty_region`。事件修订时调用 `reconcileEvent`：每条抽取以来源文档内稳定 `source_key` 标识；输入类型为 `ExtractedFact { source_key, fact: NewFact }`，返回/更新 event_fact_source 到稳定 fact_id 的映射。只有 source_key、规范化命题和世界有效区间均相同才复用稳定 fact_id；相同 key 但命题/时间变化时创建新的 FactVersion、关闭旧 tx 区间，fact_id 不变。未再出现的 key 标记为撤回候选，自动关闭事实前须由抽取策略明确确认；没有稳定 source_key 的匹配保留待审，不能自动覆盖。`event_fact_source` 是不可变来源证据：每个 event version 写入该版本的抽取映射，旧链接不改写。事件内容、事实版本、来源映射与 dirty 标记同一事务提交。事件版本被 retract 时保留来源映射与事实，来源事实是否仍成立由明确的 fact 操作决定。不建立 tag-to-tag 共现图：标签是纵向索引，横向关系属于事实图。

## 核心功能

```zig
pub fn markFactDirty(db: *Database, fact_id: u64, reason: DirtyReason, marked_at: i64) !void;
pub fn markEventDirty(db: *Database, event_id: u64, marked_at: i64) !void;
/// 同一事务更新事件版本并对账抽取事实：复用相同事实，新增事实，修订/失效撤回的事实。
pub fn reconcileEvent(db: *Database, event_id: u64, replacement: EventUpdate, extracted: []const ExtractedFact, recorded_at: i64) !void;
pub fn retractEvent(db: *Database, event_id: u64, recorded_at: i64) !u64; // 保留来源事实
pub fn setFactTag(db: *Database, fact_id: u64, tag_id: u64, source: FactTagSource, weight: f64) !void;
pub fn create(db: *Database, edge: NewEdge, recorded_at: i64) !u64; // fact_graph.create，dirty 两端点
pub fn revise(db: *Database, edge_id: u64, patch: EdgePatch, recorded_at: i64) !u64; // 返回新 version_id，并 dirty 两端点
pub fn retract(db: *Database, edge_id: u64, recorded_at: i64) !u64; // 返回 tombstone version_id，并 dirty 两端点
pub fn reconcileAuto(db: *Database, fact_id: u64, edges: []const NewEdge, recorded_at: i64) !void; // 仅版本化替换 auto 边
pub fn affectedClosure(db: *Database, allocator: Allocator) !AffectedSet;
pub fn recomputeDirty(db: *Database, allocator: Allocator) !RecomputeReport;
pub fn rebuildAll(db: *Database, allocator: Allocator) !RecomputeReport;
```

`setFactTag` 在同一事务中更新单个 fact/tag 关联：manual 覆盖 auto、auto 不覆盖 manual，并把旧/新 tag 标入 `dirty_region`、标脏事实。事实边 create/revise/retract 都标脏两个端点。`fact_graph.reconcileAuto` 按稳定 edge identity 对账：相同边不变，消失的 auto 边版本化撤回，重新出现的 auto 边追加复活版本；manual 边保留。`recomputeDirty` 在同一事务内把脏事实所属标签与脏区域合并后调用 `terrain.updateDensityInTransaction` 与 `terrain.placeNewRegionsInTransaction`，再清空 dirty 表；失败则派生更新和 dirty 清除一起回滚。全量重建调用 `terrain.rebuildAll` 作为恢复/对账路径。

## 关键测试 / 完成标准

- relabel A→B 后 A、B 都重算，旧区域不残留；auto 不能覆盖 manual。
- 重算 auto 标签时移除不再满足阈值的 auto 行，同时保留 manual 行。
- 事件重抽相同 source_key 且命题/有效时间未变时复用 id；修改时建立新 tx 版本；撤回须显式确认后才关闭旧版本；新增 source_key 建新事实。
- 事件版本、新 event_fact_source 映射、事实版本与 dirty 标记要么同事务提交，要么全部回滚；撤回事件版本保留该版本来源映射，不隐式撤回事实。
- 重算失败保留 dirty；重复重算幂等；进程重启可继续。
- 随机操作序列下，增量结果与另一份库的 `rebuildAll` 逐项一致；edge retract/revise 后两端点及其标签区域都进入 dirty 集合。
- 写入不触发全库重建；局部变更只处理受影响事实/标签。
