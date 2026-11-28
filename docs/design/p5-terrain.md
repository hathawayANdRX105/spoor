# P5 · 二维事实地图

## 目标

以标签区域为一维、时间桶为另一维，高程表示事实密度；远看峰值，放大看区域和事实。新增事实不应移动已有区域。

## 核心结构

```zig
pub const DensityCell = struct { tag_id: u64, time_bucket: i64, elevation: u32 };
pub const CellFacts = struct { fact_ids: []u64 }; // 按 cell 放大时延迟查询，不塞进宏观响应
pub const RegionLayout = struct { tag_id: u64, x: f32, y: f32 };
pub const TerrainQuery = struct {
    tag_ids: []const u64 = &.{},
    window: truth.TimeRange, // 必填、有限的半开故事时间窗
    peaks_only: bool = true,
    peak_delta: u32 = 1,
};
pub const Peak = struct { tag_id: u64, time_bucket: i64, elevation: u32 };
pub const Terrain = struct { regions: []RegionLayout, cells: []DensityCell, peaks: []Peak };
```

密度与布局均为可重建派生数据。普通增量只更新受影响 tag 的密度与坐标；已有 tag 坐标持久固定，新增 tag 才分配坐标。重排必须是显式操作。`queryTerrain` 只读，不分配坐标；坐标由 `updateDensity` / `rebuildAll` 在同一事务内写入。地图密度表示当前系统版本中的事实断言发生量：只统计当前系统版本 `tx_to IS NULL AND retracted=false` 且 `valid_from IS NOT NULL` 的事实，每条按 `valid_from` 落入一个时间桶；`valid_to` 只表示事实结束，不把同一事实重复计入之后的桶。`window` 必须有限，避免无界扫描。

## 核心功能

```zig
pub fn updateDensity(db: *Database, dirty_tags: []const u64, bucket_width: i64) !void;
pub fn placeNewRegions(db: *Database, tag_ids: []const u64) !void;
pub fn queryTerrain(db: *Database, query: TerrainQuery, allocator: Allocator) !Terrain;
pub fn factsInCell(db: *Database, tag_id: u64, time_bucket: i64, allocator: Allocator) !CellFacts; // 当前快照，仅 tx_to IS NULL 且非 tombstone
```

峰值规则：只比较实际存在的相邻桶，不把缺失桶当成 0；单个正密度桶视为峰。等高连续平台只取最早桶，且平台必须比平台外的现有相邻桶高至少 `peak_delta`。`peaks_only=true` 时 `cells` 为空并返回峰值/区域；false 时返回完整 cells，并仍计算 peaks。规则必须保持确定性。

## 关键测试 / 完成标准

- 密度按 `valid_from` 单桶计数；历史系统版本、撤回 tombstone、未知世界时间事实不进入当前地图；缺少或无界时间窗拒绝查询；只更新 dirty tags。
- 首桶/末桶、单桶、等高平台、非峰值都有确定测试。
- 加事实后其他区域坐标不变；密度/布局可由真值重建。
- 地图支持峰值概览 → 标签区域 → 事实细节三层浏览。
