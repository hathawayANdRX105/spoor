//! P6 小说领域扩展：叙事顺序 / 角色知识 / 阵营 / 连续性冲突。
//! 领域数据放在独立扩展表，不污染 P1–P5 的通用事实 schema。
//! narrative_order 与故事内 valid_time 完全独立（支持倒叙）。

const std = @import("std");
const Database = @import("sqlite.zig").Database;
const truth = @import("truth.zig");

pub const ConflictKind = enum { value_overlap, location_overlap, knowledge_gap };
pub const Conflict = struct {
    fact_id_a: u64,
    version_id_a: u64,
    fact_id_b: u64,
    version_id_b: u64,
    kind: ConflictKind,
};
pub const NarrativeRef = struct { event_id: u64, narrative_order: i64 };
pub const Knowledge = struct {
    entity_id: []const u8,
    fact_id: u64,
    valid_from: i64,
    valid_to: ?i64 = null,
};
pub const FactionMembership = struct {
    entity_id: []const u8,
    faction_id: u64,
    valid_from: i64,
    valid_to: ?i64 = null,
};

pub fn migrate(db: *Database) !void {
    try db.execDynamic("CREATE TABLE IF NOT EXISTS narrative_ref (event_id INTEGER PRIMARY KEY, narrative_order INTEGER NOT NULL);", .{}, .{});
    try db.execDynamic("CREATE INDEX IF NOT EXISTS idx_narrative_ref_order ON narrative_ref(narrative_order, event_id);", .{}, .{});
    try db.execDynamic("CREATE TABLE IF NOT EXISTS knowledge (entity_id TEXT NOT NULL, fact_id INTEGER NOT NULL, valid_from INTEGER NOT NULL, valid_to INTEGER, PRIMARY KEY (entity_id, fact_id));", .{}, .{});
    try db.execDynamic("CREATE INDEX IF NOT EXISTS idx_knowledge_entity_time ON knowledge(entity_id, valid_from, valid_to);", .{}, .{});
    try db.execDynamic("CREATE TABLE IF NOT EXISTS faction_membership (entity_id TEXT NOT NULL, faction_id INTEGER NOT NULL, valid_from INTEGER NOT NULL, valid_to INTEGER, PRIMARY KEY (entity_id, faction_id));", .{}, .{});
    try db.execDynamic("CREATE TABLE IF NOT EXISTS exclusive_relation (relation TEXT PRIMARY KEY);", .{}, .{});
}

pub fn setNarrativeOrder(db: *Database, event_id: u64, order: i64) !void {
    try db.execDynamic("INSERT INTO narrative_ref(event_id, narrative_order) VALUES (?, ?) ON CONFLICT(event_id) DO UPDATE SET narrative_order=excluded.narrative_order", .{}, .{ event_id, order });
}

pub fn getNarrativeOrder(db: *Database, event_id: u64, allocator: std.mem.Allocator) !?NarrativeRef {
    return try db.oneDynamicAlloc(NarrativeRef, allocator, "SELECT event_id, narrative_order FROM narrative_ref WHERE event_id=?", .{}, .{event_id});
}

pub fn setKnowledge(db: *Database, knowledge: Knowledge) !void {
    if ((try truth.getFact(db, knowledge.fact_id)) == null) return error.FactNotFound;
    try db.execDynamic("INSERT INTO knowledge(entity_id, fact_id, valid_from, valid_to) VALUES (?, ?, ?, ?) " ++
        "ON CONFLICT(entity_id, fact_id) DO UPDATE SET valid_from=excluded.valid_from, valid_to=excluded.valid_to", .{}, .{
        knowledge.entity_id, knowledge.fact_id, knowledge.valid_from, knowledge.valid_to,
    });
}

pub fn setFactionMembership(db: *Database, membership: FactionMembership) !void {
    try db.execDynamic("INSERT INTO faction_membership(entity_id, faction_id, valid_from, valid_to) VALUES (?, ?, ?, ?) " ++
        "ON CONFLICT(entity_id, faction_id) DO UPDATE SET valid_from=excluded.valid_from, valid_to=excluded.valid_to", .{}, .{
        membership.entity_id, membership.faction_id, membership.valid_from, membership.valid_to,
    });
}

/// 配置「互斥值」关系：同主体同关系、对象不同、valid 区间重叠即冲突。
pub fn setExclusiveRelation(db: *Database, relation: []const u8) !void {
    try db.execDynamic("INSERT OR IGNORE INTO exclusive_relation(relation) VALUES (?)", .{}, .{relation});
}

/// 叙事顺序 → 事件当前版本的来源事实；与故事的 valid_time 无关。
pub fn factsByNarrative(db: *Database, order: i64, allocator: std.mem.Allocator) ![]truth.FactView {
    const ids = try db.allDynamicAlloc(
        FactIdRow,
        allocator,
        "SELECT DISTINCT src.fact_id FROM narrative_ref nr " ++
            "JOIN memory_event_versions ev ON ev.event_id=nr.event_id " ++
            "JOIN event_fact_source src ON src.event_version_id=ev.version_id " ++
            "WHERE nr.narrative_order=? ORDER BY src.fact_id",
        .{}, .{order},
    );
    defer allocator.free(ids);
    return try collectFactViews(db, ids, allocator);
}

/// 角色在 at 时刻已经知道的事实（按 knowledge 的生效区间过滤）。
pub fn knownFacts(db: *Database, entity_id: []const u8, at: i64, allocator: std.mem.Allocator) ![]truth.FactView {
    const ids = try db.allDynamicAlloc(
        FactIdRow,
        allocator,
        "SELECT k.fact_id FROM knowledge k WHERE k.entity_id=? AND k.valid_from<=? " ++
            "AND (k.valid_to IS NULL OR ?<k.valid_to) ORDER BY k.fact_id",
        .{}, .{ entity_id, at, at },
    );
    defer allocator.free(ids);
    return try collectFactViews(db, ids, allocator);
}

/// 第一版只报告 value_overlap；knowledge_gap 由 knownFacts 单独查询。
pub fn continuityConflicts(db: *Database, window: ?truth.TimeRange, allocator: std.mem.Allocator) ![]Conflict {
    if (window) |w| if (w.to <= w.from) return error.InvalidTimeWindow;
    const relations = try db.allDynamicAlloc(
        struct { relation: []const u8 },
        allocator,
        "SELECT relation FROM exclusive_relation ORDER BY relation",
        .{}, .{},
    );
    defer {
        for (relations) |*row| allocator.free(row.relation);
        allocator.free(relations);
    }
    var conflicts: std.ArrayList(Conflict) = .empty;
    errdefer conflicts.deinit(allocator);
    const base_sql = "SELECT v.fact_id, v.version_id, v.subject, v.object, v.valid_from, v.valid_to " ++
        "FROM fact_versions v WHERE v.relation=? AND v.tx_to IS NULL AND v.retracted=0 ";
    const order_sql = " ORDER BY v.subject, v.fact_id, v.version_id";
    const window_sql = " AND ((v.valid_to IS NULL OR v.valid_to>?) AND (v.valid_from IS NULL OR v.valid_from<?))";
    for (relations) |row| {
        const facts = if (window) |w|
            try db.allDynamicAlloc(ConflictRow, allocator, base_sql ++ window_sql ++ order_sql, .{}, .{ row.relation, w.from, w.to })
        else
            try db.allDynamicAlloc(ConflictRow, allocator, base_sql ++ order_sql, .{}, .{row.relation});
        defer {
            for (facts) |*fact| {
                allocator.free(fact.subject);
                allocator.free(fact.object);
            }
            allocator.free(facts);
        }
        for (facts, 0..) |a, i| {
            for (facts[i + 1 ..]) |b| {
                if (!std.mem.eql(u8, a.subject, b.subject)) break;
                if (std.mem.eql(u8, a.object, b.object)) continue;
                if (!overlaps(a.valid_from, a.valid_to, b.valid_from, b.valid_to)) continue;
                try conflicts.append(allocator, .{
                    .fact_id_a = a.fact_id,
                    .version_id_a = a.version_id,
                    .fact_id_b = b.fact_id,
                    .version_id_b = b.version_id,
                    .kind = .value_overlap,
                });
            }
        }
    }
    return try conflicts.toOwnedSlice(allocator);
}

pub fn freeFactViews(allocator: std.mem.Allocator, views: []truth.FactView) void {
    truth.freeFactViews(allocator, views);
}

const ConflictRow = struct {
    fact_id: u64,
    version_id: u64,
    subject: []const u8,
    object: []const u8,
    valid_from: ?i64,
    valid_to: ?i64,
};

fn overlaps(a_from: ?i64, a_to: ?i64, b_from: ?i64, b_to: ?i64) bool {
    if (a_to != null and b_from != null and a_to.? <= b_from.?) return false;
    if (b_to != null and a_from != null and b_to.? <= a_from.?) return false;
    return true;
}

const FactIdRow = struct { fact_id: u64 };

fn collectFactViews(db: *Database, ids: []const FactIdRow, allocator: std.mem.Allocator) ![]truth.FactView {
    var views: std.ArrayList(truth.FactView) = .empty;
    errdefer truth.freeFactViews(allocator, views.items);
    for (ids) |entry| {
        var version = (try truth.getFactVersion(db, entry.fact_id, .{}, false, allocator)) orelse continue;
        errdefer truth.freeFactVersion(allocator, &version);
        try views.append(allocator, .{ .fact_id = entry.fact_id, .version = version });
    }
    return try views.toOwnedSlice(allocator);
}

fn createEventWithFact(db: *Database, valid_from: ?i64) !struct { event_id: u64, fact_id: u64 } {
    const event_id = try truth.insertEvent(db, .{ .kind = "scene", .content = "a scene" }, 1);
    const fact_id = try truth.createFact(db, .{ .subject = "hero", .relation = "at", .object = "tower", .valid_from = valid_from }, 1);
    // 事件版本 → 来源事实的映射是 P1 真实写入路径；这里直接写既有表，
    // 仅作为测试 fixture（事件抽取本身不在本仓库范围内）。
    const row = (try db.oneDynamicAlloc(struct { version_id: u64 }, std.heap.page_allocator, "SELECT version_id FROM memory_event_versions WHERE event_id=? ORDER BY version_id DESC LIMIT 1", .{}, .{event_id})).?;
    const source_key: []const u8 = "f1";
    try db.execDynamic("INSERT INTO event_fact_source(event_version_id, source_key, fact_id) VALUES (?, ?, ?)", .{}, .{ row.version_id, source_key, fact_id });
    return .{ .event_id = event_id, .fact_id = fact_id };
}

test "narrative order is independent of story time" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try truth.migrate(&db);
    try migrate(&db);
    const fixture = try createEventWithFact(&db, 100);
    // 倒叙：叙事顺序 1 对应更晚的故事时间。
    try setNarrativeOrder(&db, fixture.event_id, 1);
    const ref = (try getNarrativeOrder(&db, fixture.event_id, allocator)).?;
    try std.testing.expectEqual(@as(i64, 1), ref.narrative_order);
    const views = try factsByNarrative(&db, 1, allocator);
    defer truth.freeFactViews(allocator, views);
    try std.testing.expectEqual(@as(usize, 1), views.len);
    try std.testing.expectEqual(fixture.fact_id, views[0].fact_id);
    const none = try factsByNarrative(&db, 2, allocator);
    defer truth.freeFactViews(allocator, none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "knowledge filters by learning time" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try truth.migrate(&db);
    try migrate(&db);
    const fact_id = try truth.createFact(&db, .{ .subject = "villain", .relation = "is", .object = "spy", .valid_from = 1 }, 1);
    try setKnowledge(&db, .{ .entity_id = "hero", .fact_id = fact_id, .valid_from = 20 });
    const before = try knownFacts(&db, "hero", 19, allocator);
    defer truth.freeFactViews(allocator, before);
    try std.testing.expectEqual(@as(usize, 0), before.len);
    const after = try knownFacts(&db, "hero", 20, allocator);
    defer truth.freeFactViews(allocator, after);
    try std.testing.expectEqual(@as(usize, 1), after.len);
}

test "exclusive relations report overlapping values only" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try truth.migrate(&db);
    try migrate(&db);
    const f1 = try truth.createFact(&db, .{ .subject = "hero", .relation = "located_at", .object = "tower", .valid_from = 10, .valid_to = 30 }, 1);
    const f2 = try truth.createFact(&db, .{ .subject = "hero", .relation = "located_at", .object = "cave", .valid_from = 20 }, 1);
    const f3 = try truth.createFact(&db, .{ .subject = "hero", .relation = "knows", .object = "mira", .valid_from = 20 }, 1);
    try setExclusiveRelation(&db, "located_at");

    const all = try continuityConflicts(&db, null, allocator);
    defer allocator.free(all);
    try std.testing.expectEqual(@as(usize, 1), all.len);
    try std.testing.expectEqual(f1, all[0].fact_id_a);
    try std.testing.expectEqual(f2, all[0].fact_id_b);
    try std.testing.expectEqual(ConflictKind.value_overlap, all[0].kind);

    const outside = try continuityConflicts(&db, .{ .from = 40, .to = 50 }, allocator);
    defer allocator.free(outside);
    try std.testing.expectEqual(@as(usize, 0), outside.len);
    _ = f3; // 非互斥关系不报冲突
}
