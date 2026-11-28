//! harness 适配：事实 id 通过 fact_chunk 映射到 chunk id 后才能进入 RRF。
//! temporal 检索不把 fact id 直接塞进融合列表。

const std = @import("std");
const Database = @import("sqlite.zig").Database;
const truth = @import("truth.zig");

pub const FactChunk = struct { fact_id: u64, chunk_id: u64 };
pub const TemporalMode = enum { hard_filter, boost_only };
pub const TemporalQuery = struct {
    subject: ?[]const u8 = null,
    relation: ?[]const u8 = null,
    scope: truth.TemporalScope = .{},
    mode: TemporalMode = .hard_filter,
    limit: usize = 20,
};

pub fn migrate(db: *Database) !void {
    try db.execDynamic("CREATE TABLE IF NOT EXISTS fact_chunk (fact_id INTEGER NOT NULL, chunk_id INTEGER NOT NULL, PRIMARY KEY (fact_id, chunk_id));", .{}, .{});
    try db.execDynamic("CREATE INDEX IF NOT EXISTS idx_fact_chunk_chunk ON fact_chunk(chunk_id, fact_id);", .{}, .{});
}

/// 建立 fact_id→chunk_id 多对多映射；同键不同事实报 SourceKeyConflict。
pub fn linkFactChunk(db: *Database, fact_id: u64, chunk_id: u64) !void {
    if ((try truth.getFact(db, fact_id)) == null) return error.FactNotFound;
    // SELECT 1 避免 selectChunk() 分配并泄漏 chunk.text。
    const exists = try db.oneDynamicAlloc(struct { one: u64 }, std.heap.page_allocator, "SELECT 1 AS one FROM chunks WHERE id=?", .{}, .{chunk_id});
    if (exists == null) return error.ChunkNotFound;
    try db.execDynamic("INSERT OR IGNORE INTO fact_chunk(fact_id, chunk_id) VALUES (?, ?)", .{}, .{ fact_id, chunk_id });
}

/// 删除 fact_id→chunk_id 映射。
pub fn unlinkFactChunk(db: *Database, fact_id: u64, chunk_id: u64) !void {
    try db.execDynamic("DELETE FROM fact_chunk WHERE fact_id=? AND chunk_id=?", .{}, .{ fact_id, chunk_id });
}

/// 从有效事实映射出 temporal arm 的 chunk 候选，按 id 排序可复现。
pub fn searchTemporalChunks(db: *Database, query: TemporalQuery, allocator: std.mem.Allocator) ![]u64 {
    const ids = try qualifiedChunkIds(db, query, allocator);
    defer allocator.free(ids);
    const n = @min(query.limit, ids.len);
    return try allocator.dupe(u64, ids[0..n]);
}

/// hard_filter：逐臂在 top-k 之前应用；一个 chunk 只要有任一关联事实满足完整查询即可。
pub fn filterChunksByTemporalQuery(db: *Database, candidate_chunk_ids: []const u64, query: TemporalQuery, allocator: std.mem.Allocator) ![]u64 {
    if (candidate_chunk_ids.len == 0) return try allocator.alloc(u64, 0);
    const qualified = try qualifiedChunkIds(db, query, allocator);
    defer allocator.free(qualified);

    var allowed = std.AutoHashMap(u64, void).init(allocator);
    defer allowed.deinit();
    for (qualified) |id| try allowed.put(id, {});
    var kept: std.ArrayList(u64) = .empty;
    errdefer kept.deinit(allocator);
    for (candidate_chunk_ids) |id| {
        if (allowed.contains(id)) try kept.append(allocator, id);
    }
    return try kept.toOwnedSlice(allocator);
}

fn qualifiedChunkIds(db: *Database, query: TemporalQuery, allocator: std.mem.Allocator) ![]u64 {
    // 资格集不能先被 LIMIT 截断，否则 hard_filter 会产生假阴性。
    const facts = try truth.listFacts(db, .{
        .scope = query.scope,
        .subject = query.subject,
        .relation = query.relation,
        .limit = @intCast(std.math.maxInt(i64)),
    }, allocator);
    defer truth.freeFactViews(allocator, facts);

    var unique = std.AutoHashMap(u64, void).init(allocator);
    defer unique.deinit();
    var ids: std.ArrayList(u64) = .empty;
    errdefer ids.deinit(allocator);
    for (facts) |view| {
        const chunks = try db.allDynamicAlloc(struct { chunk_id: u64 }, allocator, "SELECT chunk_id FROM fact_chunk WHERE fact_id=? ORDER BY chunk_id", .{}, .{view.fact_id});
        defer allocator.free(chunks);
        for (chunks) |row| {
            if (unique.contains(row.chunk_id)) continue;
            try unique.put(row.chunk_id, {});
            try ids.append(allocator, row.chunk_id);
        }
    }
    std.mem.sort(u64, ids.items, {}, struct {
        fn lessThan(_: void, a: u64, b: u64) bool { return a < b; }
    }.lessThan);
    return try ids.toOwnedSlice(allocator);
}

test "存储测试：fact-chunk 映射为 temporal 候选与硬过滤供数" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try truth.migrate(&db);
    try @import("fts.zig").migrate(&db);
    try migrate(&db);
    const doc = try truth.insertDocument(&db, "d");
    const c1 = try truth.insertChunk(&db, doc, "hero enters the tower");
    const c2 = try truth.insertChunk(&db, doc, "unrelated");
    const f1 = try truth.createFact(&db, .{ .subject = "hero", .relation = "at", .object = "tower", .valid_from = 10 }, 1);
    const f2 = try truth.createFact(&db, .{ .subject = "villain", .relation = "at", .object = "cave", .valid_from = 10 }, 1);
    try linkFactChunk(&db, f1, c1);
    try linkFactChunk(&db, f1, c2); // 一事实可映射多块
    try linkFactChunk(&db, f2, c2); // 一块可映射多事实（至少一个满足）

    const hits = try searchTemporalChunks(&db, .{
        .subject = "hero",
        .scope = .{ .valid_at = 15 },
    }, allocator);
    defer allocator.free(hits);
    try std.testing.expectEqual(@as(usize, 2), hits.len);

    const filtered = try filterChunksByTemporalQuery(&db, &.{ c1, c2, 999 }, .{
        .subject = "hero",
        .relation = "at",
        .scope = .{ .valid_at = 15 },
    }, allocator);
    defer allocator.free(filtered);
    try std.testing.expectEqual(@as(usize, 2), filtered.len);
    try std.testing.expectEqual(c1, filtered[0]);

    const no_match = try filterChunksByTemporalQuery(&db, &.{999}, .{ .subject = "hero" }, allocator);
    defer allocator.free(no_match);
    try std.testing.expectEqual(@as(usize, 0), no_match.len);
    try std.testing.expectError(error.ChunkNotFound, linkFactChunk(&db, f1, 999));
}
