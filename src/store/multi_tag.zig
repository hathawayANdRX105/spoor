//! P3 多标签并发查询：每个标签纵向取事实，再沿事实图横向扩散，按 coverage 合并。
//! 第一版只实现 coverage；排序稳定、预算可复现。

const std = @import("std");
const Database = @import("sqlite.zig").Database;
const truth = @import("truth.zig");
const fact_graph = @import("fact_graph.zig");

pub const Query = struct {
    tag_ids: []const u64,
    scope: truth.TemporalScope = .{},
    vertical_limit: usize = 100,
    per_tag_nodes: usize = 500,
    max_total_nodes: usize = 1000,
    max_depth: u32 = 2,
    min_weight: f64 = 0,
    top_k: usize = 50,
};

pub const ScoredFact = struct {
    fact: truth.FactView,
    hit_tags: []u64,
    coverage: usize,
    best_path_strength: f64,
};

pub const Result = struct {
    facts: []ScoredFact,
    accepted_nodes: usize,
    truncated: bool,
};

const Entry = struct {
    fact: truth.FactView,
    hit_tags: std.ArrayList(u64) = .empty,
    best_strength: f64 = 1.0,
};

pub fn query(db: *Database, q: Query, allocator: std.mem.Allocator) !Result {
    if (q.per_tag_nodes == 0) return error.InvalidArgument;
    const tags = try uniqueSorted(q.tag_ids, allocator);
    defer allocator.free(tags);

    var entries = std.AutoHashMap(u64, Entry).init(allocator);
    defer {
        var it = entries.valueIterator();
        while (it.next()) |entry| {
            truth.freeFactVersion(allocator, &entry.fact.version);
            entry.hit_tags.deinit(allocator);
        }
        entries.deinit();
    }

    var total: usize = 0;
    var truncated = false;
    for (tags) |tag_id| {
        const vertical = try truth.factsByTag(db, .{
            .tag_id = tag_id,
            .scope = q.scope,
            .limit = @min(q.vertical_limit, q.per_tag_nodes),
        }, allocator);
        defer truth.freeFactViews(allocator, vertical);

        var seeds = try allocator.alloc(u64, vertical.len);
        defer allocator.free(seeds);
        for (vertical, 0..) |view, i| seeds[i] = view.fact_id;

        for (vertical) |view| {
            if (try insertEntry(&entries, &total, q.max_total_nodes, view, tag_id, 1.0, allocator) == .rejected) truncated = true;
        }
        if (total >= q.max_total_nodes) {
            truncated = true;
            continue;
        }

        const expanded = try fact_graph.expand(db, .{
            .seeds = seeds,
            .max_depth = q.max_depth,
            .max_nodes = q.per_tag_nodes,
            .scope = q.scope,
            .min_weight = q.min_weight,
        }, allocator);
        defer freeExpanded(allocator, expanded.facts);
        truncated = truncated or expanded.truncated;
        for (expanded.facts) |item| {
            if (try insertEntry(&entries, &total, q.max_total_nodes, item.fact, tag_id, item.path_strength, allocator) == .rejected) truncated = true;
        }
    }

    var scored: std.ArrayList(ScoredFact) = .empty;
    errdefer {
        for (scored.items) |*item| {
            truth.freeFactVersion(allocator, &item.fact.version);
            allocator.free(item.hit_tags);
        }
        scored.deinit(allocator);
    }
    var it = entries.valueIterator();
    while (it.next()) |entry| {
        const hits = try allocator.dupe(u64, entry.hit_tags.items);
        errdefer allocator.free(hits);
        std.mem.sort(u64, hits, {}, struct {
            fn lessThan(_: void, a: u64, b: u64) bool { return a < b; }
        }.lessThan);
        var version: truth.FactVersion = undefined;
        try dupeFactVersion(allocator, &entry.fact.version, &version);
        errdefer truth.freeFactVersion(allocator, &version);
        try scored.append(allocator, .{
            .fact = .{ .fact_id = entry.fact.fact_id, .version = version },
            .hit_tags = hits,
            .coverage = hits.len,
            .best_path_strength = entry.best_strength,
        });
    }

    std.mem.sort(ScoredFact, scored.items, {}, struct {
        fn lessThan(_: void, a: ScoredFact, b: ScoredFact) bool {
            if (a.coverage != b.coverage) return a.coverage > b.coverage;
            if (a.best_path_strength != b.best_path_strength) return a.best_path_strength > b.best_path_strength;
            const av = a.fact.version.valid_from orelse std.math.maxInt(i64);
            const bv = b.fact.version.valid_from orelse std.math.maxInt(i64);
            if (av != bv) return av < bv;
            return a.fact.fact_id < b.fact.fact_id;
        }
    }.lessThan);

    const n = @min(q.top_k, scored.items.len);
    for (scored.items[n..]) |*item| {
        truth.freeFactVersion(allocator, &item.fact.version);
        allocator.free(item.hit_tags);
    }
    // free() 必须收到与分配长度一致的 slice：先缩容再返回。
    const owned = try scored.toOwnedSlice(allocator);
    const kept = try allocator.realloc(owned, n);
    return .{ .facts = kept, .accepted_nodes = total, .truncated = truncated };
}

fn dupeFactVersion(allocator: std.mem.Allocator, src: *const truth.FactVersion, out: *truth.FactVersion) !void {
    out.* = src.*;
    out.subject = try allocator.dupe(u8, src.subject);
    errdefer allocator.free(out.subject);
    out.relation = try allocator.dupe(u8, src.relation);
    errdefer allocator.free(out.relation);
    out.object = try allocator.dupe(u8, src.object);
}

const InsertOutcome = enum { inserted, merged, rejected };

/// `entries` 持有事实字符串的独立副本；调用方始终保留自己的副本，
/// 并由自己的清理路径释放。
fn insertEntry(
    entries: *std.AutoHashMap(u64, Entry),
    total: *usize,
    max_total: usize,
    fact: truth.FactView,
    tag_id: u64,
    strength: f64,
    allocator: std.mem.Allocator,
) !InsertOutcome {
    if (entries.getPtr(fact.fact_id)) |entry| {
        for (entry.hit_tags.items) |existing| if (existing == tag_id) return .merged;
        try entry.hit_tags.append(allocator, tag_id);
        if (strength > entry.best_strength) entry.best_strength = strength;
        return .merged;
    }
    if (total.* >= max_total) return .rejected;
    var hit_tags: std.ArrayList(u64) = .empty;
    errdefer hit_tags.deinit(allocator);
    try hit_tags.append(allocator, tag_id);
    var version: truth.FactVersion = undefined;
    try dupeFactVersion(allocator, &fact.version, &version);
    entries.put(fact.fact_id, .{
        .fact = .{ .fact_id = fact.fact_id, .version = version },
        .hit_tags = hit_tags,
        .best_strength = strength,
    }) catch {
        truth.freeFactVersion(allocator, &version);
        return error.OutOfMemory;
    };
    total.* += 1;
    return .inserted;
}

pub fn free(allocator: std.mem.Allocator, result: Result) void {
    for (result.facts) |*item| {
        truth.freeFactVersion(allocator, &item.fact.version);
        allocator.free(item.hit_tags);
    }
    allocator.free(result.facts);
}

fn freeExpanded(allocator: std.mem.Allocator, facts: []fact_graph.ExpandedFact) void {
    for (facts) |*item| truth.freeFactVersion(allocator, &item.fact.version);
    allocator.free(facts);
}

fn uniqueSorted(values: []const u64, allocator: std.mem.Allocator) ![]u64 {
    const sorted = try allocator.dupe(u64, values);
    defer allocator.free(sorted);
    std.mem.sort(u64, sorted, {}, struct {
        fn lessThan(_: void, a: u64, b: u64) bool { return a < b; }
    }.lessThan);
    const result = try allocator.alloc(u64, sorted.len);
    var len: usize = 0;
    for (sorted) |value| {
        if (len == 0 or result[len - 1] != value) {
            result[len] = value;
            len += 1;
        }
    }
    return try allocator.realloc(result, len);
}

test "multi-tag coverage merges vertical and graph results without double counting" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try truth.migrate(&db);
    try fact_graph.migrate(&db);

    const f1 = try truth.createFact(&db, .{ .subject = "A", .relation = "knows", .object = "B", .valid_from = 10 }, 10);
    const f2 = try truth.createFact(&db, .{ .subject = "B", .relation = "knows", .object = "C", .valid_from = 10 }, 10);
    const f3 = try truth.createFact(&db, .{ .subject = "C", .relation = "knows", .object = "D", .valid_from = 10 }, 10);
    const tag_a = try truth.createTag(&db, .{ .label = "tag-a" });
    const tag_b = try truth.createTag(&db, .{ .label = "tag-b" });
    try truth.setFactTag(&db, f1, tag_a, .manual, 1);
    try truth.setFactTag(&db, f2, tag_a, .manual, 1);
    try truth.setFactTag(&db, f2, tag_b, .manual, 1);
    try truth.setFactTag(&db, f3, tag_b, .manual, 1);
    _ = try fact_graph.create(&db, .{ .from_id = f1, .to_id = f2, .kind = .causes, .weight = 0.8, .valid_from = 10 }, 20);
    _ = try fact_graph.create(&db, .{ .from_id = f2, .to_id = f3, .kind = .causes, .weight = 0.6, .valid_from = 10 }, 20);

    const result = try query(&db, .{
        .tag_ids = &.{ tag_a, tag_b, tag_a },
        .scope = .{ .valid_at = 15 },
        .vertical_limit = 10,
        .per_tag_nodes = 10,
        .max_total_nodes = 10,
        .max_depth = 2,
        .top_k = 10,
    }, allocator);
    defer free(allocator, result);

    try std.testing.expectEqual(@as(usize, 3), result.facts.len);
    // f3 既从 f1->f2->f3 的图扩散命中 tag_a，又纵向命中 tag_b。
    try std.testing.expectEqual(@as(usize, 2), result.facts[0].coverage);
    try std.testing.expectEqual(f2, result.facts[0].fact.fact_id);
    try std.testing.expectEqual(@as(usize, 2), result.facts[1].coverage);
    try std.testing.expectEqual(f3, result.facts[1].fact.fact_id);
    try std.testing.expectEqual(@as(usize, 1), result.facts[2].coverage);
    try std.testing.expectEqual(f1, result.facts[2].fact.fact_id);
    for (result.facts) |item| {
        try std.testing.expect(item.hit_tags.len == item.coverage);
    }
    try std.testing.expect(!result.truncated);
}

test "multi-tag top_k returns a slice whose length matches its allocation" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try truth.migrate(&db);
    try fact_graph.migrate(&db);
    const f1 = try truth.createFact(&db, .{ .subject = "A", .relation = "r", .object = "B" }, 1);
    const f2 = try truth.createFact(&db, .{ .subject = "B", .relation = "r", .object = "C" }, 1);
    const tag_a = try truth.createTag(&db, .{ .label = "a" });
    const tag_b = try truth.createTag(&db, .{ .label = "b" });
    try truth.setFactTag(&db, f1, tag_a, .manual, 1);
    try truth.setFactTag(&db, f2, tag_b, .manual, 1);

    const result = try query(&db, .{ .tag_ids = &.{ tag_a, tag_b }, .top_k = 1 }, allocator);
    try std.testing.expectEqual(@as(usize, 1), result.facts.len);
    try std.testing.expect(!result.truncated);
    free(allocator, result);
}

test "multi-tag budget exhausts with truncated marker" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try truth.migrate(&db);
    try fact_graph.migrate(&db);

    const f1 = try truth.createFact(&db, .{ .subject = "A", .relation = "r", .object = "B" }, 1);
    const f2 = try truth.createFact(&db, .{ .subject = "B", .relation = "r", .object = "C" }, 1);
    const tag_a = try truth.createTag(&db, .{ .label = "a" });
    const tag_b = try truth.createTag(&db, .{ .label = "b" });
    try truth.setFactTag(&db, f1, tag_a, .manual, 1);
    try truth.setFactTag(&db, f2, tag_b, .manual, 1);
    _ = try fact_graph.create(&db, .{ .from_id = f1, .to_id = f2, .kind = .causes }, 2);

    const result = try query(&db, .{
        .tag_ids = &.{ tag_a, tag_b },
        .vertical_limit = 10,
        .per_tag_nodes = 1,
        .max_total_nodes = 1,
        .max_depth = 1,
        .top_k = 10,
    }, allocator);
    defer free(allocator, result);

    try std.testing.expectEqual(@as(usize, 1), result.facts.len);
    try std.testing.expectEqual(f1, result.facts[0].fact.fact_id);
    try std.testing.expect(result.truncated);
    try std.testing.expectEqual(@as(usize, 1), result.accepted_nodes);
}
