//! 事实图真值关系：稳定 edge identity + 追加 edge versions。
//! 与 graph.zig 的 chunk 派生检索图分开，节点 id 是 truth.fact_id。

const std = @import("std");
const Database = @import("sqlite.zig").Database;
const truth = @import("truth.zig");

pub const EdgeKind = enum(u8) { causes, shares_entity, precedes, contradicts };
pub const EdgeSource = enum(u8) { manual, auto };

pub const Edge = struct { id: u64, from_id: u64, to_id: u64, kind: EdgeKind, source: EdgeSource };
pub const NewEdge = struct {
    from_id: u64,
    to_id: u64,
    kind: EdgeKind,
    source: EdgeSource = .manual,
    weight: f64 = 1.0,
    valid_from: ?i64 = null,
    valid_to: ?i64 = null,
};
pub const EdgePatch = struct { weight: ?f64 = null, valid_from: ?i64 = null, valid_to: ?i64 = null };
pub const EdgeVersion = struct {
    version_id: u64,
    edge_id: u64,
    weight: f64,
    valid_from: ?i64,
    valid_to: ?i64,
    tx_from: i64,
    tx_to: ?i64,
    retracted: bool,
};
pub const EdgeView = struct { edge: Edge, version: EdgeVersion };
pub const Query = struct {
    fact_id: ?u64 = null,
    kind: ?EdgeKind = null,
    scope: truth.TemporalScope = .{},
    include_retracted: bool = false,
    limit: usize = 200,
};
pub const ExpandQuery = struct {
    seeds: []const u64,
    max_depth: u32 = 2,
    max_nodes: usize = 500,
    scope: truth.TemporalScope = .{},
    min_weight: f64 = 0,
};
pub const ExpandedFact = struct { fact: truth.FactView, depth: u32, path_strength: f64 };
pub const ExpandResult = struct { facts: []ExpandedFact, accepted_nodes: usize, truncated: bool };

const FlatEdge = struct {
    edge_id: u64,
    from_id: u64,
    to_id: u64,
    kind: u8,
    source: u8,
    version_id: u64,
    weight: f64,
    valid_from: ?i64,
    valid_to: ?i64,
    tx_from: i64,
    tx_to: ?i64,
    retracted: bool,
};
const NeighborRow = struct { id: u64, weight: f64 };
const Seed = struct { id: u64, depth: u32, strength: f64 };

/// 创建事实图相关表与索引。
pub fn migrate(db: *Database) !void {
    try db.execDynamic("CREATE TABLE IF NOT EXISTS fact_edges (edge_id INTEGER PRIMARY KEY, from_id INTEGER NOT NULL, to_id INTEGER NOT NULL, kind INTEGER NOT NULL, source INTEGER NOT NULL, UNIQUE(from_id, to_id, kind, source));", .{}, .{});
    try db.execDynamic("CREATE TABLE IF NOT EXISTS fact_edge_versions (version_id INTEGER PRIMARY KEY, edge_id INTEGER NOT NULL, weight REAL NOT NULL, valid_from INTEGER, valid_to INTEGER, tx_from INTEGER NOT NULL, tx_to INTEGER, retracted INTEGER NOT NULL DEFAULT 0);", .{}, .{});
    try db.execDynamic("CREATE INDEX IF NOT EXISTS idx_fact_edge_from ON fact_edges(from_id, kind, to_id);", .{}, .{});
    try db.execDynamic("CREATE INDEX IF NOT EXISTS idx_fact_edge_to ON fact_edges(to_id, kind, from_id);", .{}, .{});
    try db.execDynamic("CREATE INDEX IF NOT EXISTS idx_fact_edge_versions_scope ON fact_edge_versions(edge_id, tx_from, tx_to);", .{}, .{});
    try db.execDynamic("CREATE UNIQUE INDEX IF NOT EXISTS idx_fact_edge_versions_current ON fact_edge_versions(edge_id) WHERE tx_to IS NULL;", .{}, .{});
}

/// 创建稳定边身份并追加首个版本；重复身份返回 Conflict。
pub fn create(db: *Database, draft: NewEdge, recorded_at: i64) !u64 {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    const edge_id = try createInTransaction(db, draft, recorded_at);
    try tx.commit();
    return edge_id;
}

fn createInTransaction(db: *Database, draft: NewEdge, recorded_at: i64) !u64 {
    try validateDraft(draft);
    if ((try truth.getFact(db, draft.from_id)) == null or (try truth.getFact(db, draft.to_id)) == null) return error.FactNotFound;
    if (try hasIdentity(db, draft)) return error.Conflict;
    try db.execDynamic("INSERT INTO fact_edges(from_id, to_id, kind, source) VALUES (?, ?, ?, ?)", .{}, .{ draft.from_id, draft.to_id, @intFromEnum(draft.kind), @intFromEnum(draft.source) });
    const edge_id: u64 = @intCast(db.getLastInsertRowID());
    _ = try appendVersion(db, edge_id, draft.weight, draft.valid_from, draft.valid_to, recorded_at, false);
    try markEndpointsDirty(db, draft.from_id, draft.to_id, recorded_at);
    return edge_id;
}

/// 按 scope 读取边当前版本；include_retracted 决定是否返回 tombstone。
pub fn get(db: *Database, edge_id: u64, scope: truth.TemporalScope, include_retracted: bool, allocator: std.mem.Allocator) !?EdgeView {
    const row = try db.oneDynamicAlloc(struct { edge_id: u64, from_id: u64, to_id: u64, kind: u8, source: u8 }, allocator,
        "SELECT edge_id, from_id, to_id, kind, source FROM fact_edges WHERE edge_id=?", .{}, .{edge_id}) orelse return null;
    const version = try selectVersion(db, edge_id, scope, include_retracted, allocator) orelse return null;
    return .{ .edge = .{
        .id = row.edge_id,
        .from_id = row.from_id,
        .to_id = row.to_id,
        .kind = edgeKindFromInt(row.kind) orelse return error.Corrupt,
        .source = edgeSourceFromInt(row.source) orelse return error.Corrupt,
    }, .version = version };
}

/// 按端点/类型/scope 列出边视图，limit 控制返回条数。
pub fn list(db: *Database, query: Query, allocator: std.mem.Allocator) ![]EdgeView {
    const rows = try selectEdges(db, query, allocator);
    defer allocator.free(rows);
    const views = try allocator.alloc(EdgeView, rows.len);
    errdefer allocator.free(views);
    for (rows, 0..) |row, i| {
        views[i] = .{ .edge = .{
            .id = row.edge_id,
            .from_id = row.from_id,
            .to_id = row.to_id,
            .kind = edgeKindFromInt(row.kind) orelse return error.Corrupt,
            .source = edgeSourceFromInt(row.source) orelse return error.Corrupt,
        }, .version = .{
            .version_id = row.version_id,
            .edge_id = row.edge_id,
            .weight = row.weight,
            .valid_from = row.valid_from,
            .valid_to = row.valid_to,
            .tx_from = row.tx_from,
            .tx_to = row.tx_to,
            .retracted = row.retracted,
        } };
    }
    return views;
}

/// 追加新边版本并关闭旧 tx 区间，返回新 version_id。
pub fn revise(db: *Database, edge_id: u64, patch: EdgePatch, recorded_at: i64) !u64 {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    const version_id = try reviseInTransaction(db, edge_id, patch, recorded_at);
    try tx.commit();
    return version_id;
}

fn reviseInTransaction(db: *Database, edge_id: u64, patch: EdgePatch, recorded_at: i64) !u64 {
    const old = try get(db, edge_id, .{}, true, std.heap.page_allocator) orelse return error.EdgeNotFound;
    defer freeEdgeView(std.heap.page_allocator, old);
    if (old.version.retracted) return error.EdgeRetracted;
    if (recorded_at <= old.version.tx_from) return error.NonMonotonicSystemTime;
    const weight = patch.weight orelse old.version.weight;
    const valid_from = if (patch.valid_from != null) patch.valid_from else old.version.valid_from;
    const valid_to = if (patch.valid_to != null) patch.valid_to else old.version.valid_to;
    try validateRange(valid_from, valid_to);
    if (!std.math.isFinite(weight) or weight < 0) return error.InvalidWeight;
    try db.execDynamic("UPDATE fact_edge_versions SET tx_to=? WHERE edge_id=? AND tx_to IS NULL", .{}, .{ recorded_at, edge_id });
    const version_id = try appendVersion(db, edge_id, weight, valid_from, valid_to, recorded_at, false);
    try markEndpointsDirty(db, old.edge.from_id, old.edge.to_id, recorded_at);
    return version_id;
}

/// 追加 tombstone 版本，边从当前视图隐藏。
pub fn retract(db: *Database, edge_id: u64, recorded_at: i64) !u64 {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    const version_id = try retractInTransaction(db, edge_id, recorded_at);
    try tx.commit();
    return version_id;
}

fn retractInTransaction(db: *Database, edge_id: u64, recorded_at: i64) !u64 {
    const old = try get(db, edge_id, .{}, true, std.heap.page_allocator) orelse return error.EdgeNotFound;
    defer freeEdgeView(std.heap.page_allocator, old);
    if (old.version.retracted) return error.EdgeRetracted;
    if (recorded_at <= old.version.tx_from) return error.NonMonotonicSystemTime;
    try db.execDynamic("UPDATE fact_edge_versions SET tx_to=? WHERE edge_id=? AND tx_to IS NULL", .{}, .{ recorded_at, edge_id });
    const version_id = try appendVersion(db, edge_id, old.version.weight, old.version.valid_from, old.version.valid_to, recorded_at, true);
    try markEndpointsDirty(db, old.edge.from_id, old.edge.to_id, recorded_at);
    return version_id;
}

/// 按稳定身份对账 auto 边：消失的撤回，重新出现的复活，manual 不动。
pub fn reconcileAuto(db: *Database, fact_id: u64, drafts: []const NewEdge, recorded_at: i64) !void {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    const existing = try selectAutoForFact(db, fact_id, std.heap.page_allocator);
    defer std.heap.page_allocator.free(existing);
    for (drafts) |draft| if (draft.source != .auto or draft.from_id != fact_id) return error.InvalidArgument;
    for (existing) |edge_id| {
        var found = false;
        for (drafts) |draft| {
            if (try identityMatches(db, edge_id, draft)) found = true;
        }
        if (!found) _ = try retractInTransaction(db, edge_id, recorded_at);
    }
    for (drafts) |draft| {
        if (try findRetractedIdentity(db, draft)) |edge_id| {
            try reviveInTransaction(db, edge_id, draft, recorded_at);
        } else if (!try hasIdentity(db, draft)) {
            _ = try createInTransaction(db, draft, recorded_at);
        }
    }
    try tx.commit();
}

/// 从种子沿有效边做有界 BFS，返回新发现事实、深度与路径强度。
pub fn expand(db: *Database, query: ExpandQuery, allocator: std.mem.Allocator) !ExpandResult {
    if (query.max_nodes == 0) return error.InvalidArgument;
    var visited = std.AutoHashMap(u64, void).init(allocator);
    defer visited.deinit();
    var frontier: std.ArrayList(Seed) = .empty;
    defer frontier.deinit(allocator);
    var result: std.ArrayList(ExpandedFact) = .empty;
    errdefer {
        for (result.items) |*item| truth.freeFactVersion(allocator, &item.fact.version);
        result.deinit(allocator);
    }
    var accepted: usize = 0;
    const seeds = try uniqueSorted(query.seeds, allocator);
    defer allocator.free(seeds);
    for (seeds) |id| {
        var fact = try truth.getFactVersion(db, id, query.scope, false, allocator) orelse continue;
        truth.freeFactVersion(allocator, &fact);
        if (accepted == query.max_nodes) return error.SeedBudgetExceeded;
        try visited.put(id, {});
        accepted += 1;
        try frontier.append(allocator, .{ .id = id, .depth = 0, .strength = 1.0 });
    }
    var truncated = false;
    while (frontier.items.len > 0) {
        const current = frontier.orderedRemove(0);
        if (current.depth >= query.max_depth) continue;
        const neighbors = try selectNeighbors(db, current.id, query.scope, query.min_weight, allocator);
        defer allocator.free(neighbors);
        for (neighbors) |neighbor| {
            if (visited.contains(neighbor.id)) continue;
            var fact = try truth.getFactVersion(db, neighbor.id, query.scope, false, allocator) orelse continue;
            if (accepted >= query.max_nodes) {
                truth.freeFactVersion(allocator, &fact);
                truncated = true;
                break;
            }
            const strength = @min(current.strength, neighbor.weight);
            try acceptNeighbor(allocator, &visited, &result, &accepted, neighbor.id, fact, current.depth + 1, strength);
            try frontier.append(allocator, .{ .id = neighbor.id, .depth = current.depth + 1, .strength = strength });
        }
        if (truncated) break;
    }
    return .{ .facts = try result.toOwnedSlice(allocator), .accepted_nodes = accepted, .truncated = truncated };
}

/// 接管 fact 的字符串所有权；任何一步失败都由 errdefer 释放，避免 OOM 路径泄漏。
fn acceptNeighbor(
    allocator: std.mem.Allocator,
    visited: *std.AutoHashMap(u64, void),
    result: *std.ArrayList(ExpandedFact),
    accepted: *usize,
    id: u64,
    fact: truth.FactVersion,
    depth: u32,
    strength: f64,
) !void {
    var owned = fact;
    errdefer truth.freeFactVersion(allocator, &owned);
    try visited.put(id, {});
    try result.append(allocator, .{ .fact = .{ .fact_id = id, .version = owned }, .depth = depth, .path_strength = strength });
    accepted.* += 1;
}

fn selectEdges(db: *Database, query: Query, allocator: std.mem.Allocator) ![]FlatEdge {
    const tx_filter = if (query.scope.known_at == null) "v.tx_to IS NULL" else "v.tx_from<=? AND (v.tx_to IS NULL OR ?<v.tx_to)";
    const sql = try std.fmt.allocPrint(allocator,
        "SELECT e.edge_id, e.from_id, e.to_id, e.kind, e.source, v.version_id, v.weight, v.valid_from, v.valid_to, v.tx_from, v.tx_to, v.retracted FROM fact_edges e JOIN fact_edge_versions v ON v.edge_id=e.edge_id WHERE (? IS NULL OR e.from_id=? OR e.to_id=?) AND (? IS NULL OR e.kind=?) AND {s} AND (? IS NULL OR (v.valid_from IS NOT NULL AND v.valid_from<=?)) AND (? IS NULL OR v.valid_to IS NULL OR ?<v.valid_to) AND (? OR v.retracted=0) ORDER BY e.to_id, e.kind, e.source, e.edge_id",
        .{tx_filter});
    defer allocator.free(sql);
    if (query.scope.known_at) |at| {
        const kind: ?u8 = if (query.kind) |k| @intFromEnum(k) else null;
        return try db.allDynamicAlloc(FlatEdge, allocator, sql, .{}, .{ query.fact_id, query.fact_id, query.fact_id, kind, kind, at, at, query.scope.valid_at, query.scope.valid_at, query.scope.valid_at, query.scope.valid_at, query.include_retracted });
    }
    const kind: ?u8 = if (query.kind) |k| @intFromEnum(k) else null;
    return try db.allDynamicAlloc(FlatEdge, allocator, sql, .{}, .{ query.fact_id, query.fact_id, query.fact_id, kind, kind, query.scope.valid_at, query.scope.valid_at, query.scope.valid_at, query.scope.valid_at, query.include_retracted });
}

fn selectNeighbors(db: *Database, from_id: u64, scope: truth.TemporalScope, min_weight: f64, allocator: std.mem.Allocator) ![]NeighborRow {
    const tx_filter = if (scope.known_at == null) "v.tx_to IS NULL" else "v.tx_from<=? AND (v.tx_to IS NULL OR ?<v.tx_to)";
    const sql = try std.fmt.allocPrint(allocator,
        "SELECT e.to_id AS id, v.weight FROM fact_edges e JOIN fact_edge_versions v ON v.edge_id=e.edge_id WHERE e.from_id=? AND {s} AND v.weight>=? AND v.retracted=0 AND (? IS NULL OR (v.valid_from IS NOT NULL AND v.valid_from<=?)) AND (? IS NULL OR v.valid_to IS NULL OR ?<v.valid_to) ORDER BY e.to_id,e.kind,e.source,e.edge_id",
        .{tx_filter});
    defer allocator.free(sql);
    if (scope.known_at) |at| return try db.allDynamicAlloc(NeighborRow, allocator, sql, .{}, .{ from_id, at, at, min_weight, scope.valid_at, scope.valid_at, scope.valid_at, scope.valid_at });
    return try db.allDynamicAlloc(NeighborRow, allocator, sql, .{}, .{ from_id, min_weight, scope.valid_at, scope.valid_at, scope.valid_at, scope.valid_at });
}

fn reviveInTransaction(db: *Database, edge_id: u64, draft: NewEdge, recorded_at: i64) !void {
    const old = (try get(db, edge_id, .{}, true, std.heap.page_allocator)) orelse return error.EdgeNotFound;
    if (!old.version.retracted) return;
    if (recorded_at <= old.version.tx_from) return error.NonMonotonicSystemTime;
    try validateDraft(draft);
    try db.execDynamic("UPDATE fact_edge_versions SET tx_to=? WHERE edge_id=? AND tx_to IS NULL", .{}, .{ recorded_at, edge_id });
    _ = try appendVersion(db, edge_id, draft.weight, draft.valid_from, draft.valid_to, recorded_at, false);
    try markEndpointsDirty(db, old.edge.from_id, old.edge.to_id, recorded_at);
}

fn findRetractedIdentity(db: *Database, draft: NewEdge) !?u64 {
    const row = try db.oneDynamicAlloc(struct { edge_id: u64 }, std.heap.page_allocator,
        "SELECT e.edge_id FROM fact_edges e JOIN fact_edge_versions v ON v.edge_id=e.edge_id " ++
            "WHERE e.from_id=? AND e.to_id=? AND e.kind=? AND e.source=? AND v.tx_to IS NULL AND v.retracted=1",
        .{}, .{ draft.from_id, draft.to_id, @intFromEnum(draft.kind), @intFromEnum(draft.source) });
    return if (row) |r| r.edge_id else null;
}

fn selectAutoForFact(db: *Database, fact_id: u64, allocator: std.mem.Allocator) ![]u64 {
    var stmt = try db.prepareDynamic("SELECT e.edge_id FROM fact_edges e JOIN fact_edge_versions v ON v.edge_id=e.edge_id " ++
        "WHERE e.from_id=? AND e.source=? AND v.tx_to IS NULL AND v.retracted=0 ORDER BY e.edge_id");
    defer stmt.deinit();
    const rows = try stmt.all(struct { edge_id: u64 }, allocator, .{}, .{ fact_id, @intFromEnum(EdgeSource.auto) });
    defer allocator.free(rows);
    const ids = try allocator.alloc(u64, rows.len);
    for (rows, 0..) |row, i| ids[i] = row.edge_id;
    return ids;
}

fn hasIdentity(db: *Database, draft: NewEdge) !bool {
    const row = try db.oneDynamicAlloc(struct { id: u64 }, std.heap.page_allocator,
        "SELECT edge_id AS id FROM fact_edges WHERE from_id=? AND to_id=? AND kind=? AND source=?", .{}, .{ draft.from_id, draft.to_id, @intFromEnum(draft.kind), @intFromEnum(draft.source) });
    return row != null;
}

fn identityMatches(db: *Database, edge_id: u64, draft: NewEdge) !bool {
    const row = try db.oneDynamicAlloc(struct { from_id: u64, to_id: u64, kind: u8, source: u8 }, std.heap.page_allocator,
        "SELECT from_id, to_id, kind, source FROM fact_edges WHERE edge_id=?", .{}, .{edge_id}) orelse return false;
    return row.from_id == draft.from_id and row.to_id == draft.to_id and row.kind == @intFromEnum(draft.kind) and row.source == @intFromEnum(draft.source);
}

/// 按 tx_from 返回边的完整版本历史。
pub fn listVersions(db: *Database, edge_id: u64, allocator: std.mem.Allocator) ![]EdgeVersion {
    var stmt = try db.prepareDynamic("SELECT version_id, edge_id, weight, valid_from, valid_to, tx_from, tx_to, retracted FROM fact_edge_versions WHERE edge_id=? ORDER BY tx_from, version_id");
    defer stmt.deinit();
    return try stmt.all(EdgeVersion, allocator, .{}, .{edge_id});
}

fn selectVersion(db: *Database, edge_id: u64, scope: truth.TemporalScope, include_retracted: bool, allocator: std.mem.Allocator) !?EdgeVersion {
    const tx_filter = if (scope.known_at == null) "tx_to IS NULL" else "tx_from<=? AND (tx_to IS NULL OR ?<tx_to)";
    const sql = try std.fmt.allocPrint(allocator,
        "SELECT version_id, edge_id, weight, valid_from, valid_to, tx_from, tx_to, retracted FROM fact_edge_versions WHERE edge_id=? AND {s} AND (? IS NULL OR (valid_from IS NOT NULL AND valid_from<=?)) AND (? IS NULL OR valid_to IS NULL OR ?<valid_to) AND (? OR retracted=0) ORDER BY tx_from DESC LIMIT 1",
        .{tx_filter});
    defer allocator.free(sql);
    if (scope.known_at) |known_at| return try db.oneDynamicAlloc(EdgeVersion, allocator, sql, .{}, .{ edge_id, known_at, known_at, scope.valid_at, scope.valid_at, scope.valid_at, scope.valid_at, include_retracted });
    return try db.oneDynamicAlloc(EdgeVersion, allocator, sql, .{}, .{ edge_id, scope.valid_at, scope.valid_at, scope.valid_at, scope.valid_at, include_retracted });
}

fn selectIdentity(db: *Database, edge_id: u64, allocator: std.mem.Allocator) !?Edge {
    const row = try db.oneDynamicAlloc(struct { id: u64, from_id: u64, to_id: u64, kind: u8, source: u8 }, allocator,
        "SELECT edge_id, from_id, to_id, kind, source FROM fact_edges WHERE edge_id=?", .{}, .{edge_id}) orelse return null;
    return .{ .id = row.id, .from_id = row.from_id, .to_id = row.to_id, .kind = edgeKindFromInt(row.kind) orelse return error.Corrupt, .source = edgeSourceFromInt(row.source) orelse return error.Corrupt };
}

fn appendVersion(db: *Database, edge_id: u64, weight: f64, valid_from: ?i64, valid_to: ?i64, recorded_at: i64, retracted: bool) !u64 {
    try validateRange(valid_from, valid_to);
    try db.execDynamic("INSERT INTO fact_edge_versions(edge_id, weight, valid_from, valid_to, tx_from, tx_to, retracted) VALUES (?, ?, ?, ?, ?, NULL, ?)", .{}, .{ edge_id, weight, valid_from, valid_to, recorded_at, retracted });
    return @intCast(db.getLastInsertRowID());
}

fn validateDraft(draft: NewEdge) !void {
    try validateRange(draft.valid_from, draft.valid_to);
    if (!std.math.isFinite(draft.weight) or draft.weight < 0) return error.InvalidWeight;
}

fn validateRange(from: ?i64, to: ?i64) !void {
    if (from) |start| if (to) |end| if (end <= start) return error.InvalidTimeRange;
    if (from == null and to != null) return error.InvalidTimeRange;
}

fn markEndpointsDirty(db: *Database, from_id: u64, to_id: u64, marked_at: i64) !void {
    for ([_]u64{ from_id, to_id }) |id| {
        try db.execDynamic("INSERT INTO dirty_fact(fact_id, reason, marked_at) VALUES (?, 'edge_change', ?) ON CONFLICT(fact_id) DO UPDATE SET reason='edge_change', marked_at=excluded.marked_at", .{}, .{ id, marked_at });
    }
}

fn freeEdgeView(allocator: std.mem.Allocator, view: EdgeView) void { _ = allocator; _ = view; }

fn uniqueSorted(values: []const u64, allocator: std.mem.Allocator) ![]u64 {
    const sorted = try allocator.dupe(u64, values);
    defer allocator.free(sorted);
    std.mem.sort(u64, sorted, {}, struct { fn lessThan(_: void, a: u64, b: u64) bool { return a < b; } }.lessThan);
    const result = try allocator.alloc(u64, sorted.len);
    var len: usize = 0;
    for (sorted) |value| {
        if (len == 0 or result[len - 1] != value) { result[len] = value; len += 1; }
    }
    return try allocator.realloc(result, len);
}

fn edgeKindFromInt(value: u8) ?EdgeKind {
    return switch (value) {
        0 => .causes,
        1 => .shares_entity,
        2 => .precedes,
        3 => .contradicts,
        else => null,
    };
}

fn edgeSourceFromInt(value: u8) ?EdgeSource {
    return switch (value) {
        0 => .manual,
        1 => .auto,
        else => null,
    };
}

fn freeExpanded(allocator: std.mem.Allocator, expanded: []ExpandedFact) void {
    for (expanded) |*item| truth.freeFactVersion(allocator, &item.fact.version);
    allocator.free(expanded);
}

test "存储测试：事实图 CRUD 与有界时间扩散" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try truth.migrate(&db);
    try migrate(&db);

    const f1 = try truth.createFact(&db, .{ .subject = "A", .relation = "knows", .object = "B", .valid_from = 10 }, 10);
    const f2 = try truth.createFact(&db, .{ .subject = "B", .relation = "knows", .object = "C", .valid_from = 10 }, 10);
    const f3 = try truth.createFact(&db, .{ .subject = "C", .relation = "knows", .object = "D", .valid_from = 10 }, 10);

    const e1 = try create(&db, .{ .from_id = f1, .to_id = f2, .kind = .causes, .weight = 0.8, .valid_from = 10 }, 20);
    _ = try create(&db, .{ .from_id = f2, .to_id = f3, .kind = .causes, .weight = 0.6, .valid_from = 10 }, 20);

    const one = try expand(&db, .{ .seeds = &.{f1}, .max_depth = 1, .scope = .{ .valid_at = 15 } }, allocator);
    defer freeExpanded(allocator, one.facts);
    try std.testing.expectEqual(@as(usize, 1), one.facts.len);
    try std.testing.expectEqual(f2, one.facts[0].fact.fact_id);
    try std.testing.expectEqual(@as(f64, 0.8), one.facts[0].path_strength);

    const two = try expand(&db, .{ .seeds = &.{ f1, f1 }, .max_depth = 2, .scope = .{ .valid_at = 15 }, .max_nodes = 3 }, allocator);
    defer freeExpanded(allocator, two.facts);
    try std.testing.expectEqual(@as(usize, 2), two.facts.len);
    try std.testing.expectEqual(f3, two.facts[1].fact.fact_id);
    try std.testing.expectEqual(@as(f64, 0.6), two.facts[1].path_strength);

    const revised = try revise(&db, e1, .{ .weight = 0.4 }, 30);
    try std.testing.expect(revised > 0);
    const historic = (try get(&db, e1, .{ .known_at = 25, .valid_at = 15 }, false, allocator)).?;
    try std.testing.expectEqual(@as(f64, 0.8), historic.version.weight);
    const current = (try get(&db, e1, .{ .known_at = 35, .valid_at = 15 }, false, allocator)).?;
    try std.testing.expectEqual(@as(f64, 0.4), current.version.weight);

    _ = try retract(&db, e1, 40);
    const gone = try expand(&db, .{ .seeds = &.{f1}, .max_depth = 2, .scope = .{ .valid_at = 15 } }, allocator);
    defer freeExpanded(allocator, gone.facts);
    try std.testing.expectEqual(@as(usize, 0), gone.facts.len);
}

test "存储测试：重复稳定边身份返回 Conflict" {
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try truth.migrate(&db);
    try migrate(&db);
    const a = try truth.createFact(&db, .{ .subject = "A", .relation = "r", .object = "B" }, 1);
    const b = try truth.createFact(&db, .{ .subject = "B", .relation = "r", .object = "C" }, 1);
    _ = try create(&db, .{ .from_id = a, .to_id = b, .kind = .causes }, 2);
    try std.testing.expectError(error.Conflict, create(&db, .{ .from_id = a, .to_id = b, .kind = .causes }, 3));
}

test "存储测试：auto 边对账不嵌套事务且不覆盖 manual 边" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try truth.migrate(&db);
    try migrate(&db);
    const a = try truth.createFact(&db, .{ .subject = "A", .relation = "r", .object = "B" }, 1);
    const b = try truth.createFact(&db, .{ .subject = "B", .relation = "r", .object = "C" }, 1);

    _ = try create(&db, .{ .from_id = a, .to_id = b, .kind = .shares_entity, .source = .manual }, 2);
    try reconcileAuto(&db, a, &.{.{ .from_id = a, .to_id = b, .kind = .causes, .source = .auto }}, 3);
    try reconcileAuto(&db, a, &.{}, 4);

    const all = try list(&db, .{ .fact_id = a, .scope = .{}, .include_retracted = true }, allocator);
    defer allocator.free(all);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    var saw_manual = false;
    var saw_auto_retracted = false;
    for (all) |view| {
        if (view.edge.source == .manual and !view.version.retracted) saw_manual = true;
        if (view.edge.source == .auto and view.version.retracted) saw_auto_retracted = true;
    }
    try std.testing.expect(saw_manual);
    try std.testing.expect(saw_auto_retracted);

    // 已撤回的 auto 边：重复对账不报错，重新出现时复活为当前版本。
    try reconcileAuto(&db, a, &.{}, 5);
    try reconcileAuto(&db, a, &.{.{ .from_id = a, .to_id = b, .kind = .causes, .source = .auto, .weight = 0.7 }}, 6);
    const active = try list(&db, .{ .fact_id = a, .scope = .{}, .include_retracted = false }, allocator);
    defer allocator.free(active);
    try std.testing.expectEqual(@as(usize, 2), active.len);
    var revived = false;
    for (active) |view| {
        if (view.edge.source == .auto and view.version.weight == 0.7 and !view.version.retracted) revived = true;
    }
    try std.testing.expect(revived);
}
