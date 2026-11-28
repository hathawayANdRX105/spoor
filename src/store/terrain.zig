//! P5 二维事实地图：标签区域 × 时间桶，高程 = 当前事实密度。
//! 密度和布局都是可重建派生数据；已有区域坐标持久固定，新增标签才分配坐标。

const std = @import("std");
const Database = @import("sqlite.zig").Database;
const truth = @import("truth.zig");

pub const DensityCell = struct { tag_id: u64, time_bucket: i64, elevation: u32 };
pub const CellFacts = struct { fact_ids: []u64 };
pub const RegionLayout = struct { tag_id: u64, x: f32, y: f32 };
pub const TerrainQuery = struct {
    tag_ids: []const u64 = &.{},
    window: truth.TimeRange,
    peaks_only: bool = true,
    peak_delta: u32 = 1,
};
pub const Peak = struct { tag_id: u64, time_bucket: i64, elevation: u32 };
pub const Terrain = struct {
    regions: []RegionLayout,
    cells: []DensityCell,
    peaks: []Peak,
};

pub fn migrate(db: *Database) !void {
    try db.execDynamic("CREATE TABLE IF NOT EXISTS terrain_density (tag_id INTEGER NOT NULL, time_bucket INTEGER NOT NULL, elevation INTEGER NOT NULL, PRIMARY KEY (tag_id, time_bucket));", .{}, .{});
    try db.execDynamic("CREATE TABLE IF NOT EXISTS terrain_region (tag_id INTEGER PRIMARY KEY, x REAL NOT NULL, y REAL NOT NULL);", .{}, .{});
    try db.execDynamic("CREATE TABLE IF NOT EXISTS terrain_meta (key TEXT PRIMARY KEY, value INTEGER NOT NULL);", .{}, .{});
}

/// 只重算给定标签的密度；条数按当前系统版本事实的 valid_from 落入单个桶。
pub fn updateDensity(db: *Database, dirty_tags: []const u64, bucket_width: i64) !void {
    if (bucket_width <= 0) return error.InvalidBucketWidth;
    if (try storedBucketWidth(db, std.heap.page_allocator)) |old| {
        if (old != bucket_width) return error.BucketWidthMismatch;
    }
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    try updateDensityInTransaction(db, dirty_tags, bucket_width, true);
    try placeNewRegionsInTransaction(db, dirty_tags);
    try tx.commit();
}

/// 在调用方已开启的事务内更新密度；供增量重算复用，避免嵌套事务。
/// write_width=false 时只重算密度，不把默认宽度写进 terrain_meta。
pub fn updateDensityInTransaction(db: *Database, dirty_tags: []const u64, bucket_width: i64, write_width: bool) !void {
    if (bucket_width <= 0) return error.InvalidBucketWidth;
    if (write_width) try setBucketWidth(db, bucket_width);

    const tags = try uniqueSorted(dirty_tags, std.heap.page_allocator);
    defer std.heap.page_allocator.free(tags);
    for (tags) |tag_id| {
        try db.execDynamic("DELETE FROM terrain_density WHERE tag_id=?", .{}, .{tag_id});
        const rows = try db.allDynamicAlloc(
            struct { valid_from: ?i64 },
            std.heap.page_allocator,
            "SELECT v.valid_from FROM fact_versions v JOIN fact_tag ft ON ft.fact_id=v.fact_id " ++
                "WHERE ft.tag_id=? AND v.tx_to IS NULL AND v.retracted=0 AND v.valid_from IS NOT NULL",
            .{}, .{tag_id},
        );
        defer std.heap.page_allocator.free(rows);

        var counts = std.AutoHashMap(i64, u32).init(std.heap.page_allocator);
        defer counts.deinit();
        for (rows) |row| {
            const bucket = try bucketStart(row.valid_from.?, bucket_width);
            const gop = try counts.getOrPut(bucket);
            if (!gop.found_existing) {
                gop.value_ptr.* = 0;
                gop.key_ptr.* = bucket;
            }
            gop.value_ptr.* += 1;
        }
        var buckets = try std.heap.page_allocator.alloc(i64, counts.count());
        defer std.heap.page_allocator.free(buckets);
        var it = counts.keyIterator();
        var i: usize = 0;
        while (it.next()) |key| : (i += 1) buckets[i] = key.*;
        std.mem.sort(i64, buckets, {}, struct {
            fn lessThan(_: void, a: i64, b: i64) bool { return a < b; }
        }.lessThan);
        for (buckets) |bucket| {
            try db.execDynamic("INSERT INTO terrain_density(tag_id, time_bucket, elevation) VALUES (?, ?, ?)", .{}, .{ tag_id, bucket, counts.get(bucket).? });
        }
    }
}

/// 当前地形桶宽；未初始化时默认 1。
pub fn currentBucketWidth(db: *Database, allocator: std.mem.Allocator) !i64 {
    return (try storedBucketWidth(db, allocator)) orelse 1;
}

/// 坐标只在首次出现标签时分配，之后不再移动；按 tag_id 排序保证确定性。
pub fn placeNewRegions(db: *Database, tag_ids: []const u64) !void {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    try placeNewRegionsInTransaction(db, tag_ids);
    try tx.commit();
}

/// 在调用方事务内分配新标签坐标；已有坐标不移动。
pub fn placeNewRegionsInTransaction(db: *Database, tag_ids: []const u64) !void {
    const allocator = std.heap.page_allocator;
    const tags = try uniqueSorted(tag_ids, allocator);
    defer allocator.free(tags);
    if (tags.len == 0) return;

    var known = std.AutoHashMap(u64, void).init(allocator);
    defer known.deinit();
    const existing = try db.allDynamicAlloc(struct { tag_id: u64 }, allocator, "SELECT tag_id FROM terrain_region", .{}, .{});
    defer allocator.free(existing);
    for (existing) |row| try known.put(row.tag_id, {});
    var index: u64 = existing.len;
    for (tags) |tag_id| {
        if (known.contains(tag_id)) continue;
        const angle = @as(f64, @floatFromInt(index)) * 2.399963229728653;
        try db.execDynamic("INSERT INTO terrain_region(tag_id, x, y) VALUES (?, ?, ?)", .{}, .{ tag_id, @as(f32, @floatCast(@cos(angle))), @as(f32, @floatCast(@sin(angle))) });
        try known.put(tag_id, {});
        index += 1;
    }
}

/// window 为半开故事时间窗 [from, to)；缺界/空窗/倒序都拒绝。
pub fn queryTerrain(db: *Database, query: TerrainQuery, allocator: std.mem.Allocator) !Terrain {
    if (query.window.to <= query.window.from) return error.InvalidTimeWindow;
    const width = try bucketWidth(db, allocator);
    var wanted: ?std.AutoHashMap(u64, void) = if (query.tag_ids.len == 0) null else blk: {
        var set = std.AutoHashMap(u64, void).init(allocator);
        errdefer set.deinit();
        for (query.tag_ids) |tag_id| try set.put(tag_id, {});
        break :blk set;
    };
    defer if (wanted) |*set| set.deinit();

    const rows = try db.allDynamicAlloc(
        DensityCellRow,
        allocator,
        // 半开故事时间窗与桶区间相交即入选，不要求桶起点恰好落在窗内。
        "SELECT tag_id, time_bucket, elevation FROM terrain_density WHERE time_bucket + ?>? AND time_bucket<? ORDER BY tag_id, time_bucket",
        .{}, .{ width, query.window.from, query.window.to },
    );
    defer {
        allocator.free(rows);
    }
    var cells: std.ArrayList(DensityCell) = .empty;
    errdefer cells.deinit(allocator);
    var tags: std.ArrayList(u64) = .empty;
    defer tags.deinit(allocator);
    for (rows) |row| {
        if (wanted) |set| if (!set.contains(row.tag_id)) continue;
        const cell: DensityCell = .{ .tag_id = row.tag_id, .time_bucket = row.time_bucket, .elevation = @intCast(row.elevation) };
        if (!query.peaks_only) try cells.append(allocator, cell);
        var exists = false;
        for (tags.items) |tag_id| if (tag_id == row.tag_id) { exists = true; break; };
        if (!exists) try tags.append(allocator, row.tag_id);
    }
    // 查询只读：新标签的坐标由 terrain update/refresh 显式分配。
    const region_rows = try db.allDynamicAlloc(RegionLayout, allocator, "SELECT tag_id, x, y FROM terrain_region ORDER BY tag_id", .{}, .{});
    defer allocator.free(region_rows);
    var regions: std.ArrayList(RegionLayout) = .empty;
    errdefer regions.deinit(allocator);
    for (region_rows) |region| {
        if (wanted) |set| if (!set.contains(region.tag_id)) continue;
        var visible = false;
        for (tags.items) |tag_id| if (tag_id == region.tag_id) { visible = true; break; };
        if (visible) try regions.append(allocator, region);
    }

    const peaks = try computePeaks(rows, tags.items, width, query.peak_delta, allocator);
    errdefer allocator.free(peaks);
    const regions_owned = try regions.toOwnedSlice(allocator);
    errdefer allocator.free(regions_owned);
    const cells_owned = if (query.peaks_only) try allocator.alloc(DensityCell, 0) else try cells.toOwnedSlice(allocator);
    errdefer allocator.free(cells_owned);
    return .{ .regions = regions_owned, .cells = cells_owned, .peaks = peaks };
}

const DensityCellRow = struct { tag_id: u64, time_bucket: i64, elevation: i64 };

/// 峰值只看真实存在的相邻桶；缺桶不等于 0。等高平台取最早桶。
fn computePeaks(
    rows: []const DensityCellRow,
    tags: []const u64,
    width: i64,
    delta: u32,
    allocator: std.mem.Allocator,
) ![]Peak {
    var peaks: std.ArrayList(Peak) = .empty;
    errdefer peaks.deinit(allocator);
    for (tags) |tag_id| {
        var cells: std.ArrayList(DensityCell) = .empty;
        defer cells.deinit(allocator);
        for (rows) |row| {
            if (row.tag_id != tag_id) continue;
            try cells.append(allocator, .{ .tag_id = tag_id, .time_bucket = row.time_bucket, .elevation = @intCast(row.elevation) });
        }
        var i: usize = 0;
        while (i < cells.items.len) {
            const elevation = cells.items[i].elevation;
            var j = i + 1;
            while (j < cells.items.len and cells.items[j].elevation == elevation and
                cells.items[j].time_bucket - cells.items[j - 1].time_bucket == width) : (j += 1) {}
            if (elevation > 0) {
                var is_peak = j == i + 1;
                if (!is_peak) {
                    is_peak = true;
                    if (i > 0 and cells.items[i - 1].time_bucket + width == cells.items[i].time_bucket and
                        @as(u64, cells.items[i - 1].elevation) + delta > elevation) is_peak = false;
                    if (j < cells.items.len and cells.items[j - 1].time_bucket + width == cells.items[j].time_bucket and
                        @as(u64, cells.items[j].elevation) + delta > elevation) is_peak = false;
                }
                if (is_peak) try peaks.append(allocator, .{ .tag_id = tag_id, .time_bucket = cells.items[i].time_bucket, .elevation = elevation });
            }
            i = j;
        }
    }
    return try peaks.toOwnedSlice(allocator);
}

/// 放大到某个 cell：只返回当前系统版本、非撤回、valid_from 落在该桶内的事实。
pub fn factsInCell(db: *Database, tag_id: u64, time_bucket: i64, allocator: std.mem.Allocator) !CellFacts {
    const width = try bucketWidth(db, allocator);
    if (width <= 0) return error.InvalidBucketWidth;
    const end = std.math.add(i64, time_bucket, width) catch std.math.maxInt(i64);
    const rows = try db.allDynamicAlloc(
        struct { fact_id: u64 },
        allocator,
        "SELECT v.fact_id FROM fact_versions v JOIN fact_tag ft ON ft.fact_id=v.fact_id " ++
            "WHERE ft.tag_id=? AND v.tx_to IS NULL AND v.retracted=0 AND v.valid_from IS NOT NULL " ++
            "AND v.valid_from>=? AND v.valid_from<? ORDER BY v.fact_id",
        .{}, .{ tag_id, time_bucket, end },
    );
    defer allocator.free(rows);
    const ids = try allocator.alloc(u64, rows.len);
    for (rows, 0..) |row, i| ids[i] = row.fact_id;
    return .{ .fact_ids = ids };
}

pub fn freeTerrain(allocator: std.mem.Allocator, terrain: Terrain) void {
    allocator.free(terrain.regions);
    allocator.free(terrain.cells);
    allocator.free(terrain.peaks);
}

pub fn freeCellFacts(allocator: std.mem.Allocator, cell: CellFacts) void {
    allocator.free(cell.fact_ids);
}

/// 从真值重建全部密度与布局，返回参与重建的标签数。
pub fn rebuildAll(db: *Database, bucket_width: i64, allocator: std.mem.Allocator) !usize {
    if (bucket_width <= 0) return error.InvalidBucketWidth;
    // 全量重建是显式操作：允许换桶宽，并清掉已失联标签的陈旧密度与区域。
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    try db.execDynamic("DELETE FROM terrain_density", .{}, .{});
    try db.execDynamic("DELETE FROM terrain_region WHERE tag_id NOT IN (SELECT DISTINCT tag_id FROM fact_tag)", .{}, .{});
    try setBucketWidth(db, bucket_width);
    try tx.commit();

    const rows = try db.allDynamicAlloc(struct { tag_id: u64 }, allocator, "SELECT DISTINCT tag_id FROM fact_tag ORDER BY tag_id", .{}, .{});
    defer allocator.free(rows);
    const tags = try allocator.alloc(u64, rows.len);
    defer allocator.free(tags);
    for (rows, 0..) |row, i| tags[i] = row.tag_id;
    if (tags.len > 0) try updateDensity(db, tags, bucket_width);
    return tags.len;
}

fn bucketStart(value: i64, width: i64) !i64 {
    return try std.math.mul(i64, @divFloor(value, width), width);
}

fn setBucketWidth(db: *Database, width: i64) !void {
    try db.execDynamic("INSERT INTO terrain_meta(key, value) VALUES ('bucket_width', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", .{}, .{width});
}

fn storedBucketWidth(db: *Database, allocator: std.mem.Allocator) !?i64 {
    const row = try db.oneDynamicAlloc(struct { value: i64 }, allocator, "SELECT value FROM terrain_meta WHERE key='bucket_width'", .{}, .{});
    return if (row) |r| r.value else null;
}

fn bucketWidth(db: *Database, allocator: std.mem.Allocator) !i64 {
    return (try storedBucketWidth(db, allocator)) orelse 1;
}

fn uniqueSorted(values: []const u64, allocator: std.mem.Allocator) ![]u64 {
    const copy = try allocator.dupe(u64, values);
    defer allocator.free(copy);
    std.mem.sort(u64, copy, {}, struct {
        fn lessThan(_: void, a: u64, b: u64) bool { return a < b; }
    }.lessThan);
    const out = try allocator.alloc(u64, copy.len);
    var n: usize = 0;
    for (copy) |value| {
        if (n == 0 or out[n - 1] != value) {
            out[n] = value;
            n += 1;
        }
    }
    return try allocator.realloc(out, n);
}

test "density counts current facts by valid_from bucket only" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try truth.migrate(&db);
    try migrate(&db);

    const f1 = try truth.createFact(&db, .{ .subject = "A", .relation = "at", .object = "B", .valid_from = 5 }, 10);
    const f2 = try truth.createFact(&db, .{ .subject = "C", .relation = "at", .object = "D", .valid_from = 6 }, 10);
    _ = try truth.createFact(&db, .{ .subject = "E", .relation = "at", .object = "F" }, 10); // 未知世界时间不入图
    const tag = try truth.createTag(&db, .{ .label = "scene" });
    try truth.setFactTag(&db, f1, tag, .manual, 1);
    try truth.setFactTag(&db, f2, tag, .manual, 1);
    _ = try truth.correctFact(&db, f1, .{ .subject = "A", .relation = "at", .object = "B", .valid_from = 5 }, 20); // 旧版本不入图
    _ = try truth.retractFact(&db, f2, 30); // tombstone 不入图

    try updateDensity(&db, &.{tag}, 10);
    const terrain = try queryTerrain(&db, .{ .window = .{ .from = 0, .to = 100 }, .peaks_only = false }, allocator);
    defer freeTerrain(allocator, terrain);
    try std.testing.expectEqual(@as(usize, 1), terrain.cells.len);
    try std.testing.expectEqual(@as(i64, 0), terrain.cells[0].time_bucket);
    try std.testing.expectEqual(@as(u32, 1), terrain.cells[0].elevation);
    try std.testing.expectEqual(@as(usize, 1), terrain.regions.len);

    const cell = try factsInCell(&db, tag, 0, allocator);
    defer freeCellFacts(allocator, cell);
    try std.testing.expectEqual(@as(usize, 1), cell.fact_ids.len);
    try std.testing.expectEqual(f1, cell.fact_ids[0]);

    try std.testing.expectError(error.InvalidTimeWindow, queryTerrain(&db, .{ .window = .{ .from = 10, .to = 10 } }, allocator));
}

test "plateau peak compares the real right neighbour and rebuild clears stale regions" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try truth.migrate(&db);
    try migrate(&db);
    const tag = try truth.createTag(&db, .{ .label = "plateau" });
    const f1 = try truth.createFact(&db, .{ .subject = "A", .relation = "at", .object = "B", .valid_from = 0 }, 1);
    const f2 = try truth.createFact(&db, .{ .subject = "C", .relation = "at", .object = "D", .valid_from = 5 }, 1);
    const f3 = try truth.createFact(&db, .{ .subject = "E", .relation = "at", .object = "F", .valid_from = 10 }, 1);
    try truth.setFactTag(&db, f1, tag, .manual, 1);
    try truth.setFactTag(&db, f2, tag, .manual, 1);
    try truth.setFactTag(&db, f3, tag, .manual, 1);
    try updateDensity(&db, &.{tag}, 10);

    const peaks = try queryTerrain(&db, .{ .window = .{ .from = 0, .to = 30 }, .tag_ids = &.{tag} }, allocator);
    defer freeTerrain(allocator, peaks);
    try std.testing.expectEqual(@as(usize, 2), peaks.peaks.len);
    try std.testing.expectEqual(@as(i64, 0), peaks.peaks[0].time_bucket);
    try std.testing.expectEqual(@as(u32, 2), peaks.peaks[0].elevation);

    // 桶起点未落在窗口内、但桶区间与窗口相交的事实仍应可见。
    const misaligned = try queryTerrain(&db, .{ .window = .{ .from = 5, .to = 25 }, .peaks_only = false }, allocator);
    defer freeTerrain(allocator, misaligned);
    try std.testing.expectEqual(@as(usize, 2), misaligned.cells.len);
    try std.testing.expectError(error.BucketWidthMismatch, updateDensity(&db, &.{tag}, 5));

    // 最后一个标签关联移除后，重建必须清掉陈旧密度和坐标。
    _ = try truth.removeManualFactTag(&db, f1, tag);
    _ = try truth.removeManualFactTag(&db, f2, tag);
    _ = try truth.removeManualFactTag(&db, f3, tag);
    try std.testing.expectEqual(@as(usize, 0), try rebuildAll(&db, 10, allocator));
    const empty = try queryTerrain(&db, .{ .window = .{ .from = 0, .to = 30 } }, allocator);
    defer freeTerrain(allocator, empty);
    try std.testing.expectEqual(@as(usize, 0), empty.peaks.len);
    try std.testing.expectEqual(@as(usize, 0), empty.regions.len);
}

test "queryTerrain is read-only and updateDensity assigns regions" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try truth.migrate(&db);
    try migrate(&db);
    const tag = try truth.createTag(&db, .{ .label = "scene" });
    const fact_id = try truth.createFact(&db, .{ .subject = "A", .relation = "at", .object = "B", .valid_from = 10 }, 1);
    try truth.setFactTag(&db, fact_id, tag, .manual, 1);

    // 尚未 update：查询只读，不分配坐标。
    const before = try queryTerrain(&db, .{ .window = .{ .from = 0, .to = 20 } }, allocator);
    defer freeTerrain(allocator, before);
    try std.testing.expectEqual(@as(usize, 0), before.regions.len);

    try updateDensity(&db, &.{tag}, 10);
    const after = try queryTerrain(&db, .{ .window = .{ .from = 0, .to = 20 } }, allocator);
    defer freeTerrain(allocator, after);
    try std.testing.expectEqual(@as(usize, 1), after.regions.len);
    try std.testing.expectEqual(tag, after.regions[0].tag_id);
}

test "regions stay stable and peaks use only adjacent existing buckets" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try truth.migrate(&db);
    try migrate(&db);

    const tag = try truth.createTag(&db, .{ .label = "scene" });
    const f1 = try truth.createFact(&db, .{ .subject = "A", .relation = "at", .object = "B", .valid_from = 10 }, 1);
    const f2 = try truth.createFact(&db, .{ .subject = "C", .relation = "at", .object = "D", .valid_from = 12 }, 1);
    const f3 = try truth.createFact(&db, .{ .subject = "E", .relation = "at", .object = "F", .valid_from = 30 }, 1);
    try truth.setFactTag(&db, f1, tag, .manual, 1);
    try truth.setFactTag(&db, f2, tag, .manual, 1);
    try truth.setFactTag(&db, f3, tag, .manual, 1);
    try updateDensity(&db, &.{tag}, 10);

    const before = try queryTerrain(&db, .{ .window = .{ .from = 0, .to = 40 } }, allocator);
    defer freeTerrain(allocator, before);
    try std.testing.expectEqual(@as(usize, 2), before.peaks.len); // 10/12 平台 + 孤立 30
    try std.testing.expectEqual(@as(i64, 10), before.peaks[0].time_bucket);
    try std.testing.expectEqual(@as(u32, 2), before.peaks[0].elevation);
    try std.testing.expectEqual(@as(i64, 30), before.peaks[1].time_bucket);
    const old_x = before.regions[0].x;

    const other = try truth.createTag(&db, .{ .label = "other" });
    try updateDensity(&db, &.{other}, 10);
    const after = try queryTerrain(&db, .{ .window = .{ .from = 0, .to = 40 } }, allocator);
    defer freeTerrain(allocator, after);
    try std.testing.expectEqual(old_x, after.regions[0].x);
}
