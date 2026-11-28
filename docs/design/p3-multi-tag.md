# P3 · 多标签并发查询

## 目标

多个标签分别做纵向查询，再以各自结果为种子做事实图横向扩散；根据多标签命中覆盖度合并，扩大单标签探索空间。

## 核心结构

```zig
pub const Query = struct {
    tag_ids: []const u64,
    scope: TemporalScope = .{},
    max_depth: u32 = 2,
    vertical_limit: usize = 100, // 每标签最多纵向种子
    per_tag_nodes: usize = 500, // 每标签纵向 + 横向的唯一节点上限，必须 >= 1
    max_total_nodes: usize = 1000, // 跨标签唯一 fact_id 总预算
    min_weight: f64 = 0,
    top_k: usize = 50,
};
pub const ScoredFact = struct {
    fact: FactView, // stable fact_id + scope-selected FactVersion
    hit_tags: []u64,       // 去重后的查询标签
    coverage: usize,
    best_path_strength: f64,
};
pub const Result = struct { facts: []ScoredFact, accepted_nodes: usize, truncated: bool };
```

## 核心功能

```zig
pub fn query(db: *Database, query: Query, allocator: Allocator) !Result;
```

第一版只实现 coverage：相同 fact_id 合并；一个标签内部因多条路径重复命中只记一次；按 `(coverage DESC, best_path_strength DESC, fact.version.valid_from ASC NULLS LAST, fact.fact_id ASC)` 稳定排序。输入标签先去重并按 tag_id 升序处理。每标签先按 `(version.valid_from, fact_id)` 取最多 `min(vertical_limit, per_tag_nodes)` 个纵向种子，再在该标签预算内扩散。多标签使用 round-robin 轮流扩展各标签 frontier，避免先处理的标签独占全局预算；全局 `max_total_nodes` 计算跨标签的唯一 fact_id 数，包含种子与扩散结果。预算耗尽且仍有合格候选时置 `truncated`。

N=1 契约：返回事实集合必须与 P1+P2 相同；排序采用本 API 的 coverage 排序，不声称与 P1+P2 原始顺序相同。两边必须使用相同时间 scope、最大节点预算和边权阈值。

## 关键测试 / 完成标准

- 多标签命中数准确；同标签多条路径不重复增加 coverage。
- N=1 集合与 P1+P2 一致；coverage、tie-break 顺序稳定。
- 空标签、重复标签、每标签/总预算、top_k 有测试；拒绝 `per_tag_nodes=0`；预算耗尽且仍有候选时返回 `truncated=true`，唯一接纳数不超限。
- round-robin 下标签顺序改变不应让首个标签独占总预算；同输入重复执行结果稳定。
- N=1 与 P1+P2 使用相同 scope/预算时返回相同事实集合。
- 每条结果都能解释命中了哪些标签；第一版不实现 union/intersect。
