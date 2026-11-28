//! 增量重算：dirty facts/regions/events 与局部重建。
//! 增量结果与 rebuildAll 一致；重算与清 dirty 在同一事务中。

const std = @import("std");
const Database = @import("sqlite.zig").Database;
const truth = @import("truth.zig");
const terrain = @import("terrain.zig");

pub const DirtyReason = enum { insert, revise, retract, relabel, edge_change, event_change };
pub const DirtyFact = struct { fact_id: u64, reason: DirtyReason };
pub const DirtyRegion = struct { tag_id: u64 };
pub const DirtyEvent = struct { event_id: u64 };
pub const AffectedSet = struct { event_ids: []u64, fact_ids: []u64, tag_ids: []u64 };
pub const RecomputeReport = struct { facts: usize, tags: usize, edges: usize };

/// 把事实标记为脏；reason 用于诊断，marked_at 是系统时间。
pub fn markFactDirty(db: *Database, fact_id: u64, reason: DirtyReason, marked_at: i64) !void {
    try db.execDynamic(
        "INSERT INTO dirty_fact(fact_id, reason, marked_at) VALUES (?, ?, ?) " ++
            "ON CONFLICT(fact_id) DO UPDATE SET reason=excluded.reason, marked_at=excluded.marked_at",
        .{}, .{ fact_id, reasonText(reason), marked_at },
    );
}

/// 把事件标记为脏，供增量闭包与重算使用。
pub fn markEventDirty(db: *Database, event_id: u64, marked_at: i64) !void {
    try db.execDynamic(
        "INSERT INTO dirty_event(event_id, marked_at) VALUES (?, ?) ON CONFLICT(event_id) DO UPDATE SET marked_at=excluded.marked_at",
        .{}, .{ event_id, marked_at },
    );
}

fn reasonText(reason: DirtyReason) []const u8 {
    return switch (reason) {
        .insert => "insert",
        .revise => "revise",
        .retract => "retract",
        .relabel => "relabel",
        .edge_change => "edge_change",
        .event_change => "event_change",
    };
}

/// 读取当前 dirty_fact/dirty_event/dirty_region 的受影响集合。
pub fn affectedClosure(db: *Database, allocator: std.mem.Allocator) !AffectedSet {
    const facts = try idList(db, "SELECT fact_id AS id FROM dirty_fact ORDER BY fact_id", allocator);
    const events = try idList(db, "SELECT event_id AS id FROM dirty_event ORDER BY event_id", allocator);
    const tags = try idList(db, "SELECT tag_id AS id FROM dirty_region ORDER BY tag_id", allocator);
    return .{ .event_ids = events, .fact_ids = facts, .tag_ids = tags };
}

/// 在同一事务内重算脏标签密度/坐标并清空 dirty 表。
pub fn recomputeDirty(db: *Database, allocator: std.mem.Allocator) !RecomputeReport {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    const affected = try affectedClosure(db, allocator);
    defer {
        allocator.free(affected.fact_ids);
        allocator.free(affected.event_ids);
        allocator.free(affected.tag_ids);
    }

    // 脏事实可能没有 dirty_region（例如事实修订），要把它当前所属的标签一起纳入重算。
    var tag_set = std.AutoHashMap(u64, void).init(allocator);
    defer tag_set.deinit();
    for (affected.tag_ids) |tag_id| try tag_set.put(tag_id, {});
    // 一条查询批量取脏事实所属标签，避免逐事实 N+1。
    const fact_tags = try db.allDynamicAlloc(struct { tag_id: u64 }, allocator,
        "SELECT DISTINCT tag_id FROM fact_tag WHERE fact_id IN (SELECT fact_id FROM dirty_fact)", .{}, .{});
    defer allocator.free(fact_tags);
    for (fact_tags) |row| try tag_set.put(row.tag_id, {});
    const tag_ids = try allocator.alloc(u64, tag_set.count());
    defer allocator.free(tag_ids);
    var tag_iter = tag_set.keyIterator();
    var tag_len: usize = 0;
    while (tag_iter.next()) |tag_id| : (tag_len += 1) tag_ids[tag_len] = tag_id.*;

    const width = try terrain.currentBucketWidth(db, allocator);
    if (tag_ids.len > 0) {
        try terrain.updateDensityInTransaction(db, tag_ids, width, false);
        try terrain.placeNewRegionsInTransaction(db, tag_ids);
    }

    const edge_count = try countEdges(db, allocator,
        "SELECT COUNT(*) AS n FROM fact_edges WHERE from_id IN (SELECT fact_id FROM dirty_fact) OR to_id IN (SELECT fact_id FROM dirty_fact)");
    const report = RecomputeReport{ .facts = affected.fact_ids.len, .tags = tag_ids.len, .edges = edge_count };
    try db.execDynamic("DELETE FROM dirty_fact", .{}, .{});
    try db.execDynamic("DELETE FROM dirty_event", .{}, .{});
    try db.execDynamic("DELETE FROM dirty_region", .{}, .{});
    try tx.commit();
    return report;
}

/// 从真值全量重建地形密度与区域，并清空 dirty 表。
pub fn rebuildAll(db: *Database, allocator: std.mem.Allocator) !RecomputeReport {
    const width = try terrain.currentBucketWidth(db, allocator);
    const tag_count = try terrain.rebuildAll(db, width, allocator);
    const facts = try idList(db, "SELECT id FROM facts ORDER BY id", allocator);
    defer allocator.free(facts);
    const edge_count = try countEdges(db, allocator, "SELECT COUNT(*) AS n FROM fact_edges");

    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    try db.execDynamic("DELETE FROM dirty_fact", .{}, .{});
    try db.execDynamic("DELETE FROM dirty_event", .{}, .{});
    try db.execDynamic("DELETE FROM dirty_region", .{}, .{});
    try tx.commit();
    return RecomputeReport{ .facts = facts.len, .tags = tag_count, .edges = edge_count };
}

fn countEdges(db: *Database, allocator: std.mem.Allocator, sql: []const u8) !usize {
    const row = try db.oneDynamicAlloc(struct { n: u64 }, allocator, sql, .{}, .{});
    return if (row) |value| @intCast(value.n) else 0;
}

fn idList(db: *Database, sql: []const u8, allocator: std.mem.Allocator) ![]u64 {
    var stmt = try db.prepareDynamic(sql);
    defer stmt.deinit();
    const rows = try stmt.all(struct { id: u64 }, allocator, .{}, .{});
    defer allocator.free(rows);
    const ids = try allocator.alloc(u64, rows.len);
    for (rows, 0..) |row, i| ids[i] = row.id;
    return ids;
}

test "存储测试：recomputeDirty 为脏事实刷新地形密度" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try truth.migrate(&db);
    try @import("terrain.zig").migrate(&db);
    try @import("fact_graph.zig").migrate(&db);

    const fact_id = try truth.createFact(&db, .{ .subject = "A", .relation = "at", .object = "B", .valid_from = 10 }, 10);
    const tag_id = try truth.createTag(&db, .{ .label = "scene" });
    try truth.setFactTag(&db, fact_id, tag_id, .manual, 1);
    try @import("terrain.zig").updateDensity(&db, &.{tag_id}, 10);

    _ = try truth.correctFact(&db, fact_id, .{ .subject = "A", .relation = "at", .object = "B", .valid_from = 20 }, 20);
    const report = try recomputeDirty(&db, allocator);
    try std.testing.expectEqual(@as(usize, 1), report.facts);
    try std.testing.expectEqual(@as(usize, 1), report.tags);

    const map = try @import("terrain.zig").queryTerrain(&db, .{ .window = .{ .from = 0, .to = 40 }, .peaks_only = false }, allocator);
    defer @import("terrain.zig").freeTerrain(allocator, map);
    try std.testing.expectEqual(@as(usize, 1), map.cells.len);
    try std.testing.expectEqual(@as(i64, 20), map.cells[0].time_bucket);
    const cell = try @import("terrain.zig").factsInCell(&db, tag_id, 20, allocator);
    defer @import("terrain.zig").freeCellFacts(allocator, cell);
    try std.testing.expectEqual(@as(usize, 1), cell.fact_ids.len);
    try std.testing.expectEqual(fact_id, cell.fact_ids[0]);
}

test "存储测试：affectedClosure 与 recomputeDirty 在同一事务中清空" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try truth.migrate(&db);
    try @import("terrain.zig").migrate(&db);
    try @import("fact_graph.zig").migrate(&db);

    const fact_id = try truth.createFact(&db, .{ .subject = "A", .relation = "at", .object = "B" }, 10);
    const tag_id = try truth.createTag(&db, .{ .label = "t" });
    try truth.setFactTag(&db, fact_id, tag_id, .manual, 1);
    try markEventDirty(&db, 1, 10);

    const affected = try affectedClosure(&db, allocator);
    defer {
        allocator.free(affected.fact_ids);
        allocator.free(affected.event_ids);
        allocator.free(affected.tag_ids);
    }
    try std.testing.expectEqual(@as(usize, 1), affected.fact_ids.len);
    try std.testing.expectEqual(@as(usize, 1), affected.event_ids.len);
    try std.testing.expectEqual(@as(usize, 1), affected.tag_ids.len);

    const report = try recomputeDirty(&db, allocator);
    try std.testing.expectEqual(@as(usize, 1), report.facts);
    const dirty_count = try (&db).oneDynamicAlloc(struct { n: u64 }, std.testing.allocator,
        "SELECT (SELECT COUNT(*) FROM dirty_fact) + (SELECT COUNT(*) FROM dirty_event) + (SELECT COUNT(*) FROM dirty_region) AS n", .{}, .{});
    try std.testing.expectEqual(@as(u64, 0), dirty_count.?.n);
    const still_exists = try truth.getFact(&db, fact_id);
    try std.testing.expect(still_exists != null);

    // 重新打开数据库不能让已清空的 dirty 集合复活。
    try truth.migrate(&db);
    const after_reopen = try affectedClosure(&db, allocator);
    defer {
        allocator.free(after_reopen.fact_ids);
        allocator.free(after_reopen.event_ids);
        allocator.free(after_reopen.tag_ids);
    }
    try std.testing.expectEqual(@as(usize, 0), after_reopen.fact_ids.len);
}
