//! 真值模型：唯一 commit point。
//! 文档 / 块 / 事实都写在这里；所有派生索引从这里重建。

const std = @import("std");
const Database = @import("sqlite.zig").Database;

pub const Document = struct {
    id: u64,
    title: []const u8,
};

pub const Chunk = struct {
    id: u64,
    document_id: u64,
    text: []const u8,
};

pub const Fact = struct { id: u64 };
pub const Event = struct { id: u64 };
pub const NewEvent = struct {
    occurred_at: ?i64 = null,
    kind: []const u8,
    content: []const u8,
    source_ref: ?[]const u8 = null,
};
pub const EventUpdate = NewEvent;
pub const EventVersion = struct {
    version_id: u64,
    event_id: u64,
    tx_from: i64,
    tx_to: ?i64,
    occurred_at: ?i64,
    kind: []const u8,
    content: []const u8,
    source_ref: ?[]const u8,
    retracted: bool,
};
pub const EventFactSource = struct { event_version_id: u64, source_key: []const u8, fact_id: u64 };

pub const TimeRange = struct { from: i64, to: i64 };
pub const TemporalScope = struct { valid_at: ?i64 = null, known_at: ?i64 = null };
pub const FactDraft = struct {
    subject: []const u8,
    relation: []const u8,
    object: []const u8,
    valid_from: ?i64 = null,
    valid_to: ?i64 = null,
    confidence: f64 = 1.0,
};
pub const NewFact = FactDraft;
pub const ExtractedFact = struct { source_key: []const u8, fact: NewFact };
pub const FactVersion = struct {
    version_id: u64,
    fact_id: u64,
    subject: []const u8,
    relation: []const u8,
    object: []const u8,
    valid_from: ?i64,
    valid_to: ?i64,
    tx_from: i64,
    tx_to: ?i64,
    supersedes_version_id: ?u64,
    retracted: bool,
    confidence: f64,
};
pub const FactView = struct { fact_id: u64, version: FactVersion };
pub const TagSuggestion = struct { tag_id: u64, score: f64 };
pub const FactTagSource = enum { manual, auto };
/// 自动归类的默认阈值：至少命中一个标签词；manual 始终优先且不被覆盖。
pub const DEFAULT_AUTO_TAG_THRESHOLD: f64 = 1.0;
pub const Tag = struct { id: u64, label: []const u8, description: []const u8, archived: bool };
pub const TagDraft = struct { label: []const u8, description: []const u8 = "" };
pub const TagPatch = struct { label: ?[]const u8 = null, description: ?[]const u8 = null };
pub const TagQuery = struct { text: ?[]const u8 = null, include_archived: bool = false, limit: usize = 100 };
pub const EventQuery = struct { scope: TemporalScope = .{}, include_retracted: bool = false, limit: usize = 100 };
pub const FactQuery = struct {
    scope: TemporalScope = .{},
    subject: ?[]const u8 = null,
    relation: ?[]const u8 = null,
    tag_id: ?u64 = null,
    include_retracted: bool = false,
    limit: usize = 200,
};
/// 建立/扩展真值 schema，并为既有 facts 表补建初始版本。
pub fn migrate(db: *Database) !void {
    try db.execDynamic("CREATE TABLE IF NOT EXISTS documents (id INTEGER PRIMARY KEY, title TEXT NOT NULL);", .{}, .{});
    try db.execDynamic("CREATE TABLE IF NOT EXISTS chunks (id INTEGER PRIMARY KEY, document_id INTEGER NOT NULL, text TEXT NOT NULL);", .{}, .{});
    // 记忆事件模型与 timeseries.zig 的旧 `events` 表保持分离。
    try db.execDynamic("CREATE TABLE IF NOT EXISTS memory_events (id INTEGER PRIMARY KEY);", .{}, .{});
    try db.execDynamic("CREATE TABLE IF NOT EXISTS memory_event_versions (version_id INTEGER PRIMARY KEY, event_id INTEGER NOT NULL, tx_from INTEGER NOT NULL, tx_to INTEGER, occurred_at INTEGER, kind TEXT NOT NULL, content TEXT NOT NULL, source_ref TEXT, retracted INTEGER NOT NULL DEFAULT 0);", .{}, .{});
    try db.execDynamic("CREATE UNIQUE INDEX IF NOT EXISTS idx_memory_event_versions_current ON memory_event_versions(event_id) WHERE tx_to IS NULL;", .{}, .{});
    try db.execDynamic("CREATE INDEX IF NOT EXISTS idx_memory_event_versions_tx ON memory_event_versions(event_id, tx_from, tx_to);", .{}, .{});
    try db.execDynamic("CREATE TABLE IF NOT EXISTS facts (id INTEGER PRIMARY KEY, subject TEXT NOT NULL, relation TEXT NOT NULL, object TEXT NOT NULL);", .{}, .{});
    try db.execDynamic(
        "CREATE TABLE IF NOT EXISTS fact_versions (" ++
            "version_id INTEGER PRIMARY KEY, fact_id INTEGER NOT NULL, subject TEXT NOT NULL, relation TEXT NOT NULL, object TEXT NOT NULL, " ++
            "valid_from INTEGER, valid_to INTEGER, tx_from INTEGER NOT NULL, tx_to INTEGER, supersedes_version_id INTEGER, " ++
            "retracted INTEGER NOT NULL DEFAULT 0, confidence REAL NOT NULL DEFAULT 1.0);",
        .{}, .{},
    );
    try db.execDynamic("CREATE INDEX IF NOT EXISTS idx_fact_versions_fact_tx ON fact_versions(fact_id, tx_from, tx_to);", .{}, .{});
    try db.execDynamic("CREATE INDEX IF NOT EXISTS idx_fact_versions_subject_valid ON fact_versions(subject, valid_from, valid_to);", .{}, .{});
    try db.execDynamic(
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_fact_versions_current ON fact_versions(fact_id) WHERE tx_to IS NULL;",
        .{}, .{},
    );
    try db.execDynamic("CREATE TABLE IF NOT EXISTS tags (id INTEGER PRIMARY KEY, label TEXT NOT NULL UNIQUE, description TEXT NOT NULL DEFAULT '', archived INTEGER NOT NULL DEFAULT 0);", .{}, .{});
    try db.execDynamic(
        "CREATE TABLE IF NOT EXISTS fact_tag (fact_id INTEGER NOT NULL, tag_id INTEGER NOT NULL, source TEXT NOT NULL, weight REAL NOT NULL DEFAULT 1.0, PRIMARY KEY (fact_id, tag_id));",
        .{}, .{},
    );
    try db.execDynamic("CREATE INDEX IF NOT EXISTS idx_fact_tag_tag ON fact_tag(tag_id, fact_id);", .{}, .{});
    try db.execDynamic(
        "CREATE TABLE IF NOT EXISTS event_fact_source (event_version_id INTEGER NOT NULL, source_key TEXT NOT NULL, fact_id INTEGER NOT NULL, PRIMARY KEY (event_version_id, source_key));",
        .{}, .{},
    );
    try db.execDynamic("CREATE TABLE IF NOT EXISTS dirty_fact (fact_id INTEGER PRIMARY KEY, reason TEXT NOT NULL, marked_at INTEGER NOT NULL);", .{}, .{});
    try db.execDynamic("CREATE TABLE IF NOT EXISTS dirty_event (event_id INTEGER PRIMARY KEY, marked_at INTEGER NOT NULL);", .{}, .{});
    try db.execDynamic("CREATE TABLE IF NOT EXISTS dirty_region (tag_id INTEGER PRIMARY KEY);", .{}, .{});
    try db.execDynamic("CREATE TABLE IF NOT EXISTS schema_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);", .{}, .{});
    // 保留旧事实 id，并把最初的断言作为第一个系统版本。
    try db.execDynamic(
        "INSERT INTO fact_versions (fact_id, subject, relation, object, valid_from, valid_to, tx_from, tx_to, supersedes_version_id, retracted, confidence) " ++
            "SELECT f.id, f.subject, f.relation, f.object, NULL, NULL, 0, NULL, NULL, 0, 1.0 FROM facts f " ++
            "WHERE NOT EXISTS (SELECT 1 FROM fact_versions v WHERE v.fact_id = f.id)",
        .{}, .{},
    );
    // 初始 dirty 集合只回填一次；没有标记的话，每次重开都会把所有生效事实重新标脏，
    // 使 recomputeDirty 的清空失效。
    try db.execDynamic(
        "INSERT OR IGNORE INTO dirty_fact(fact_id, reason, marked_at) " ++
            "SELECT fact_id, 'migration', 0 FROM fact_versions WHERE tx_to IS NULL " ++
            "AND NOT EXISTS (SELECT 1 FROM schema_meta WHERE key='truth_fact_backfill')",
        .{}, .{},
    );
    try db.execDynamic("INSERT OR REPLACE INTO schema_meta(key, value) VALUES ('truth_fact_backfill', '1')", .{}, .{});
}

/// 写入文档，返回新行的 id。
pub fn insertDocument(db: *Database, title: []const u8) !u64 {
    try db.execDynamic("INSERT INTO documents (title) VALUES (?)", .{}, .{title});
    return @intCast(db.getLastInsertRowID());
}

/// 写入文档块，返回新行的 id。
pub fn insertChunk(db: *Database, document_id: u64, text: []const u8) !u64 {
    try db.execDynamic("INSERT INTO chunks (document_id, text) VALUES (?, ?)", .{}, .{ document_id, text });
    return @intCast(db.getLastInsertRowID());
}

/// 写入事实，返回新行的 id。
pub fn insertFact(db: *Database, subject: []const u8, relation: []const u8, object: []const u8) !u64 {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    try db.execDynamic("INSERT INTO facts (subject, relation, object) VALUES (?, ?, ?)", .{}, .{ subject, relation, object });
    const id: u64 = @intCast(db.getLastInsertRowID());
    _ = try insertFactVersion(db, id, .{ .subject = subject, .relation = relation, .object = object }, 0, null, false);
    try db.execDynamic("INSERT INTO dirty_fact(fact_id, reason, marked_at) VALUES (?, 'insert', 0) ON CONFLICT(fact_id) DO UPDATE SET reason='insert', marked_at=0", .{}, .{id});
    try autoTagFactInTransaction(db, id);
    try tx.commit();
    return id;
}

/// 按 id 查文档，未找到返回 null。
pub fn selectDocument(db: *Database, allocator: std.mem.Allocator, id: u64) !?Document {
    return try db.oneDynamicAlloc(Document, allocator, "SELECT id, title FROM documents WHERE id = ?", .{}, .{id});
}

/// 按 id 查单个 chunk，未找到返回 null。
pub fn selectChunk(db: *Database, allocator: std.mem.Allocator, id: u64) !?Chunk {
    return try db.oneDynamicAlloc(Chunk, allocator, "SELECT id, document_id, text FROM chunks WHERE id = ?", .{}, .{id});
}

/// 按 document_id 查该文档的全部块，按 id 升序。
pub fn selectChunksByDocument(db: *Database, document_id: u64, allocator: std.mem.Allocator) ![]Chunk {
    var stmt = try db.prepareDynamic("SELECT id, document_id, text FROM chunks WHERE document_id = ? ORDER BY id");
    defer stmt.deinit();
    return try stmt.all(Chunk, allocator, .{}, .{document_id});
}

/// 写入事件及首个版本，并标记 dirty_event。
pub fn insertEvent(db: *Database, draft: NewEvent, recorded_at: i64) !u64 {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    try db.execDynamic("INSERT INTO memory_events DEFAULT VALUES", .{}, .{});
    const event_id: u64 = @intCast(db.getLastInsertRowID());
    _ = try insertEventVersion(db, event_id, draft, recorded_at, false);
    try db.execDynamic("INSERT INTO dirty_event(event_id, marked_at) VALUES (?, ?) ON CONFLICT(event_id) DO UPDATE SET marked_at=excluded.marked_at", .{}, .{ event_id, recorded_at });
    try tx.commit();
    return event_id;
}

/// 追加事件新版本并关闭旧 tx 区间，返回 event_version_id。
pub fn reviseEvent(db: *Database, event_id: u64, draft: NewEvent, recorded_at: i64) !u64 {
    return try appendEventVersion(db, event_id, draft, recorded_at, false);
}

/// 追加事件 tombstone 版本；来源事实保留。
pub fn retractEvent(db: *Database, event_id: u64, recorded_at: i64) !u64 {
    var old = (try currentEventVersion(db, std.heap.page_allocator, event_id)) orelse return error.EventNotFound;
    defer freeEventVersion(std.heap.page_allocator, &old);
    return try appendEventVersion(db, event_id, .{
        .occurred_at = old.occurred_at,
        .kind = old.kind,
        .content = old.content,
        .source_ref = old.source_ref,
    }, recorded_at, true);
}

/// 撤回指定事件版本（必须是当前版本）；来源事实保留，是否失效由明确 fact 操作决定。
pub fn retractEventVersion(db: *Database, event_version_id: u64, recorded_at: i64) !u64 {
    const row = (try db.oneDynamicAlloc(struct { event_id: u64, tx_from: i64, tx_to: ?i64 }, std.heap.page_allocator,
        "SELECT event_id, tx_from, tx_to FROM memory_event_versions WHERE version_id=?", .{}, .{event_version_id})) orelse return error.EventVersionNotFound;
    if (row.tx_to != null) return error.NotCurrentVersion;
    const effective = if (recorded_at <= row.tx_from) try std.math.add(i64, row.tx_from, 1) else recorded_at;
    return try retractEvent(db, row.event_id, effective);
}

pub const RetractFactResult = struct { fact_id: u64, fact_retracted: bool };

/// 撤回事件来源映射；仅当该事实不再被其它来源引用时才真正撤回事实。
pub fn retractEventFact(db: *Database, event_version_id: u64, source_key: []const u8, recorded_at: i64) !RetractFactResult {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    const row = (try db.oneDynamicAlloc(struct { fact_id: u64 }, std.heap.page_allocator,
        "SELECT fact_id FROM event_fact_source WHERE event_version_id=? AND source_key=?", .{}, .{ event_version_id, source_key })) orelse return error.SourceKeyNotFound;
    const other = (try db.oneDynamicAlloc(struct { n: u64 }, std.heap.page_allocator,
        "SELECT COUNT(*) AS n FROM event_fact_source WHERE fact_id=? AND NOT (event_version_id=? AND source_key=?)", .{}, .{ row.fact_id, event_version_id, source_key })).?;
    var fact_retracted = false;
    if (other.n == 0) {
        var old = (try currentFactVersion(db, std.heap.page_allocator, row.fact_id)) orelse return error.FactNotFound;
        defer freeFactVersion(std.heap.page_allocator, &old);
        if (!old.retracted) {
            const effective = if (recorded_at <= old.tx_from) try std.math.add(i64, old.tx_from, 1) else recorded_at;
            _ = try retractFactInTransaction(db, row.fact_id, effective);
            fact_retracted = true;
        }
    }
    try db.execDynamic("DELETE FROM event_fact_source WHERE event_version_id=? AND source_key=?", .{}, .{ event_version_id, source_key });
    try tx.commit();
    return .{ .fact_id = row.fact_id, .fact_retracted = fact_retracted };
}

fn appendEventVersion(db: *Database, event_id: u64, draft: NewEvent, recorded_at: i64, retracted: bool) !u64 {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    const old = try currentEventVersion(db, std.heap.page_allocator, event_id);
    defer if (old) |value| {
        var owned = value;
        freeEventVersion(std.heap.page_allocator, &owned);
    };
    if (old == null) return error.EventNotFound;
    if (old.?.retracted) return error.EventRetracted;
    if (recorded_at <= old.?.tx_from) return error.NonMonotonicSystemTime;
    try db.execDynamic("UPDATE memory_event_versions SET tx_to = ? WHERE event_id = ? AND tx_to IS NULL", .{}, .{ recorded_at, event_id });
    const version_id = try insertEventVersion(db, event_id, draft, recorded_at, retracted);
    try db.execDynamic("INSERT INTO dirty_event(event_id, marked_at) VALUES (?, ?) ON CONFLICT(event_id) DO UPDATE SET marked_at=excluded.marked_at", .{}, .{ event_id, recorded_at });
    try tx.commit();
    return version_id;
}

fn insertEventVersion(db: *Database, event_id: u64, draft: NewEvent, recorded_at: i64, retracted: bool) !u64 {
    try db.execDynamic("INSERT INTO memory_event_versions(event_id, tx_from, occurred_at, kind, content, source_ref, retracted) VALUES (?, ?, ?, ?, ?, ?, ?)", .{}, .{ event_id, recorded_at, draft.occurred_at, draft.kind, draft.content, draft.source_ref, retracted });
    return @intCast(db.getLastInsertRowID());
}

fn currentEventVersion(db: *Database, allocator: std.mem.Allocator, event_id: u64) !?EventVersion {
    return try db.oneDynamicAlloc(EventVersion, allocator, "SELECT version_id, event_id, tx_from, tx_to, occurred_at, kind, content, source_ref, retracted FROM memory_event_versions WHERE event_id = ? AND tx_to IS NULL ORDER BY version_id DESC LIMIT 1", .{}, .{event_id});
}

fn freeEventVersion(allocator: std.mem.Allocator, version: *EventVersion) void {
    allocator.free(version.kind);
    allocator.free(version.content);
    if (version.source_ref) |source_ref| allocator.free(source_ref);
}

/// 按 scope 读取事件当前版本；include_retracted 决定是否返回 tombstone。
pub fn getEvent(db: *Database, event_id: u64, scope: TemporalScope, include_retracted: bool, allocator: std.mem.Allocator) !?EventVersion {
    if (scope.known_at) |at| {
        return try db.oneDynamicAlloc(EventVersion, allocator,
            "SELECT version_id, event_id, tx_from, tx_to, occurred_at, kind, content, source_ref, retracted FROM memory_event_versions WHERE event_id = ? AND tx_from <= ? AND (tx_to IS NULL OR ? < tx_to) AND (? OR retracted = 0) ORDER BY tx_from DESC LIMIT 1",
            .{}, .{ event_id, at, at, include_retracted });
    }
    return try db.oneDynamicAlloc(EventVersion, allocator,
        "SELECT version_id, event_id, tx_from, tx_to, occurred_at, kind, content, source_ref, retracted FROM memory_event_versions WHERE event_id = ? AND tx_to IS NULL AND (? OR retracted = 0) ORDER BY tx_from DESC LIMIT 1",
        .{}, .{ event_id, include_retracted });
}

/// 按 tx_from 返回事件完整版本历史。
pub fn listEventVersions(db: *Database, event_id: u64, allocator: std.mem.Allocator) ![]EventVersion {
    var stmt = try db.prepareDynamic("SELECT version_id, event_id, tx_from, tx_to, occurred_at, kind, content, source_ref, retracted FROM memory_event_versions WHERE event_id = ? ORDER BY tx_from, version_id");
    defer stmt.deinit();
    return try stmt.all(EventVersion, allocator, .{}, .{event_id});
}

/// 按 scope 列出事件版本，include_retracted 控制 tombstone。
pub fn listEvents(db: *Database, scope: TemporalScope, include_retracted: bool, allocator: std.mem.Allocator) ![]EventVersion {
    if (scope.known_at) |at| {
        var stmt = try db.prepareDynamic("SELECT version_id, event_id, tx_from, tx_to, occurred_at, kind, content, source_ref, retracted FROM memory_event_versions WHERE tx_from <= ? AND (tx_to IS NULL OR ? < tx_to) AND (? OR retracted = 0) ORDER BY event_id, tx_from DESC");
        defer stmt.deinit();
        return try stmt.all(EventVersion, allocator, .{}, .{ at, at, include_retracted });
    }
    var stmt = try db.prepareDynamic("SELECT version_id, event_id, tx_from, tx_to, occurred_at, kind, content, source_ref, retracted FROM memory_event_versions WHERE tx_to IS NULL AND (? OR retracted = 0) ORDER BY event_id");
    defer stmt.deinit();
    return try stmt.all(EventVersion, allocator, .{}, .{include_retracted});
}

/// 把事件版本与稳定 fact_id 按 source_key 绑定；同键不同事实报 SourceKeyConflict。
pub fn linkEventFact(db: *Database, event_version_id: u64, source_key: []const u8, fact_id: u64) !void {
    const existing = try db.oneDynamicAlloc(struct { fact_id: u64 }, std.heap.page_allocator,
        "SELECT fact_id FROM event_fact_source WHERE event_version_id = ? AND source_key = ?", .{}, .{ event_version_id, source_key });
    if (existing) |row| {
        if (row.fact_id != fact_id) return error.SourceKeyConflict;
        return;
    }
    const event = try db.oneDynamicAlloc(struct { id: u64 }, std.heap.page_allocator,
        "SELECT version_id AS id FROM memory_event_versions WHERE version_id = ?", .{}, .{event_version_id}) orelse return error.EventVersionNotFound;
    _ = event;
    const fact = try db.oneDynamicAlloc(struct { id: u64 }, std.heap.page_allocator, "SELECT id FROM facts WHERE id = ?", .{}, .{fact_id}) orelse return error.FactNotFound;
    _ = fact;
    try db.execDynamic("INSERT INTO event_fact_source(event_version_id, source_key, fact_id) VALUES (?, ?, ?)", .{}, .{ event_version_id, source_key, fact_id });
}

/// 返回事件版本关联的稳定 fact_id 列表。
pub fn sourceFacts(db: *Database, event_version_id: u64, allocator: std.mem.Allocator) ![]u64 {
    var stmt = try db.prepareDynamic("SELECT fact_id AS id FROM event_fact_source WHERE event_version_id = ? ORDER BY source_key");
    defer stmt.deinit();
    const rows = try stmt.all(struct { id: u64 }, allocator, .{}, .{event_version_id});
    defer allocator.free(rows);
    const ids = try allocator.alloc(u64, rows.len);
    for (rows, 0..) |row, i| ids[i] = row.id;
    return ids;
}

/// 创建稳定 fact_id 并追加首个版本；写入后自动归类。
pub fn createFact(db: *Database, draft: FactDraft, recorded_at: i64) !u64 {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    const id = try createFactInTransaction(db, draft, recorded_at);
    try tx.commit();
    return id;
}

fn createFactInTransaction(db: *Database, draft: FactDraft, recorded_at: i64) !u64 {
    try validateFactDraft(draft);
    try db.execDynamic("INSERT INTO facts(subject, relation, object) VALUES (?, ?, ?)", .{}, .{ draft.subject, draft.relation, draft.object });
    const id: u64 = @intCast(db.getLastInsertRowID());
    _ = try insertFactVersion(db, id, draft, recorded_at, null, false);
    try db.execDynamic("INSERT INTO dirty_fact(fact_id, reason, marked_at) VALUES (?, 'insert', ?) ON CONFLICT(fact_id) DO UPDATE SET reason='insert', marked_at=excluded.marked_at", .{}, .{ id, recorded_at });
    try autoTagFactInTransaction(db, id);
    return id;
}

/// 追加新版本并关闭旧 tx 区间，fact_id 不变；写入后自动归类。
pub fn correctFact(db: *Database, fact_id: u64, replacement: FactDraft, recorded_at: i64) !u64 {
    return try appendFactVersion(db, fact_id, replacement, recorded_at, false);
}

/// 设置世界时间 valid_to 并追加版本。
pub fn endFact(db: *Database, fact_id: u64, valid_to: i64, recorded_at: i64) !u64 {
    var old = (try currentFactVersion(db, std.heap.page_allocator, fact_id)) orelse return error.FactNotFound;
    defer freeFactVersion(std.heap.page_allocator, &old);
    if (old.valid_from) |from| {
        if (valid_to <= from) return error.InvalidTimeRange;
    }
    return try appendFactVersion(db, fact_id, .{
        .subject = old.subject,
        .relation = old.relation,
        .object = old.object,
        .valid_from = old.valid_from,
        .valid_to = valid_to,
        .confidence = old.confidence,
    }, recorded_at, false);
}

/// 追加 tombstone 版本；当前查询隐藏，历史仍可查。
pub fn retractFact(db: *Database, fact_id: u64, recorded_at: i64) !u64 {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    const version_id = try retractFactInTransaction(db, fact_id, recorded_at);
    try tx.commit();
    return version_id;
}

fn retractFactInTransaction(db: *Database, fact_id: u64, recorded_at: i64) !u64 {
    var old = (try currentFactVersion(db, std.heap.page_allocator, fact_id)) orelse return error.FactNotFound;
    defer freeFactVersion(std.heap.page_allocator, &old);
    return try appendFactVersionInTransaction(db, fact_id, .{
        .subject = old.subject,
        .relation = old.relation,
        .object = old.object,
        .valid_from = old.valid_from,
        .valid_to = old.valid_to,
        .confidence = old.confidence,
    }, recorded_at, true);
}

fn appendFactVersion(db: *Database, fact_id: u64, draft: FactDraft, recorded_at: i64, retracted: bool) !u64 {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    const version_id = try appendFactVersionInTransaction(db, fact_id, draft, recorded_at, retracted);
    try tx.commit();
    return version_id;
}

fn appendFactVersionInTransaction(db: *Database, fact_id: u64, draft: FactDraft, recorded_at: i64, retracted: bool) !u64 {
    const old = try currentFactVersion(db, std.heap.page_allocator, fact_id);
    defer if (old) |value| {
        var owned = value;
        freeFactVersion(std.heap.page_allocator, &owned);
    };
    if (old == null) return error.FactNotFound;
    if (old.?.retracted) return error.FactRetracted;
    try validateFactDraft(draft);
    if (recorded_at <= old.?.tx_from) return error.NonMonotonicSystemTime;
    try db.execDynamic("UPDATE fact_versions SET tx_to = ? WHERE fact_id = ? AND tx_to IS NULL", .{}, .{ recorded_at, fact_id });
    const version_id = try insertFactVersion(db, fact_id, draft, recorded_at, old.?.version_id, retracted);
    // 旧表保留为兼容投影，供仍在使用它的路径读取。
    try db.execDynamic("UPDATE facts SET subject = ?, relation = ?, object = ? WHERE id = ?", .{}, .{ draft.subject, draft.relation, draft.object, fact_id });
    const reason: []const u8 = if (retracted) "retract" else "revise";
    try db.execDynamic("INSERT INTO dirty_fact(fact_id, reason, marked_at) VALUES (?, ?, ?) ON CONFLICT(fact_id) DO UPDATE SET reason=excluded.reason, marked_at=excluded.marked_at", .{}, .{ fact_id, reason, recorded_at });
    try autoTagFactInTransaction(db, fact_id);
    return version_id;
}

/// 同一事务更新事件版本，并按稳定 source_key 对账抽取事实。
/// 相同 source_key 且命题/世界时间不变则复用 fact_id；变化则追加新版本；
/// 未再出现的 key 保留为撤回候选，不自动撤回。
pub fn reconcileEvent(db: *Database, event_id: u64, replacement: EventUpdate, extracted: []const ExtractedFact, recorded_at: i64) !void {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    const old = try currentEventVersion(db, std.heap.page_allocator, event_id);
    defer if (old) |value| {
        var owned = value;
        freeEventVersion(std.heap.page_allocator, &owned);
    };
    const previous = old orelse return error.EventNotFound;
    if (previous.retracted) return error.EventRetracted;
    if (recorded_at <= previous.tx_from) return error.NonMonotonicSystemTime;
    try db.execDynamic("UPDATE memory_event_versions SET tx_to = ? WHERE event_id = ? AND tx_to IS NULL", .{}, .{ recorded_at, event_id });
    const version_id = try insertEventVersion(db, event_id, replacement, recorded_at, false);
    try db.execDynamic("INSERT INTO dirty_event(event_id, marked_at) VALUES (?, ?) ON CONFLICT(event_id) DO UPDATE SET marked_at=excluded.marked_at", .{}, .{ event_id, recorded_at });

    for (extracted) |item| {
        try validateFactDraft(item.fact);
        const previous_fact = try db.oneDynamicAlloc(struct { fact_id: u64 }, std.heap.page_allocator,
            "SELECT src.fact_id FROM event_fact_source src JOIN memory_event_versions ev ON ev.version_id=src.event_version_id " ++
                "WHERE ev.event_id=? AND src.source_key=? ORDER BY ev.version_id DESC LIMIT 1",
            .{}, .{ event_id, item.source_key });
        if (previous_fact) |row| {
            var current = (try currentFactVersion(db, std.heap.page_allocator, row.fact_id)) orelse return error.FactNotFound;
            defer freeFactVersion(std.heap.page_allocator, &current);
            if (!sameFactContent(current, item.fact)) {
                _ = try appendFactVersionInTransaction(db, row.fact_id, item.fact, recorded_at, false);
            }
            try db.execDynamic("INSERT OR IGNORE INTO event_fact_source(event_version_id, source_key, fact_id) VALUES (?, ?, ?)", .{}, .{ version_id, item.source_key, row.fact_id });
        } else {
            const fact_id = try createFactInTransaction(db, item.fact, recorded_at);
            try db.execDynamic("INSERT INTO event_fact_source(event_version_id, source_key, fact_id) VALUES (?, ?, ?)", .{}, .{ version_id, item.source_key, fact_id });
        }
    }
    try tx.commit();
}

fn sameFactContent(a: FactVersion, b: FactDraft) bool {
    return std.mem.eql(u8, a.subject, b.subject) and
        std.mem.eql(u8, a.relation, b.relation) and
        std.mem.eql(u8, a.object, b.object) and
        a.valid_from == b.valid_from and a.valid_to == b.valid_to;
}

fn validateFactDraft(draft: FactDraft) !void {
    if (draft.valid_from) |from| {
        if (draft.valid_to) |to| if (to <= from) return error.InvalidTimeRange;
    } else if (draft.valid_to != null) return error.InvalidTimeRange;
    if (!std.math.isFinite(draft.confidence) or draft.confidence < 0 or draft.confidence > 1) return error.InvalidConfidence;
}

fn insertFactVersion(db: *Database, fact_id: u64, draft: FactDraft, recorded_at: i64, supersedes: ?u64, retracted: bool) !u64 {
    try db.execDynamic(
        "INSERT INTO fact_versions(fact_id, subject, relation, object, valid_from, valid_to, tx_from, tx_to, supersedes_version_id, retracted, confidence) VALUES (?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?)",
        .{}, .{ fact_id, draft.subject, draft.relation, draft.object, draft.valid_from, draft.valid_to, recorded_at, supersedes, retracted, draft.confidence },
    );
    return @intCast(db.getLastInsertRowID());
}

fn currentFactVersion(db: *Database, allocator: std.mem.Allocator, fact_id: u64) !?FactVersion {
    return try db.oneDynamicAlloc(FactVersion, allocator,
        "SELECT version_id, fact_id, subject, relation, object, valid_from, valid_to, tx_from, tx_to, supersedes_version_id, retracted, confidence FROM fact_versions WHERE fact_id = ? AND tx_to IS NULL ORDER BY version_id DESC LIMIT 1",
        .{}, .{fact_id});
}

/// 按 tx_from 返回事实完整版本历史。
pub fn listFactVersions(db: *Database, fact_id: u64, allocator: std.mem.Allocator) ![]FactVersion {
    var stmt = try db.prepareDynamic("SELECT version_id, fact_id, subject, relation, object, valid_from, valid_to, tx_from, tx_to, supersedes_version_id, retracted, confidence FROM fact_versions WHERE fact_id = ? ORDER BY tx_from, version_id");
    defer stmt.deinit();
    return try stmt.all(FactVersion, allocator, .{}, .{fact_id});
}

pub fn freeFactVersion(allocator: std.mem.Allocator, version: *FactVersion) void {
    allocator.free(version.subject);
    allocator.free(version.relation);
    allocator.free(version.object);
}

pub fn freeFactViews(allocator: std.mem.Allocator, views: []FactView) void {
    for (views) |*view| freeFactVersion(allocator, &view.version);
    allocator.free(views);
}

pub fn freeEventVersions(allocator: std.mem.Allocator, versions: []EventVersion) void {
    for (versions) |*version| freeEventVersion(allocator, version);
    allocator.free(versions);
}

pub fn freeTags(allocator: std.mem.Allocator, tags: []Tag) void {
    for (tags) |*tag| {
        allocator.free(tag.label);
        allocator.free(tag.description);
    }
    allocator.free(tags);
}

fn freeOwnedRow(comptime T: type, allocator: std.mem.Allocator, row: *T) void {
    inline for (@typeInfo(T).@"struct".field_names) |field_name| {
        const Field = @TypeOf(@field(row, field_name));
        switch (@typeInfo(Field)) {
            .pointer => |pointer| if (pointer.size == .slice and pointer.child == u8) allocator.free(@field(row, field_name)),
            else => {},
        }
    }
}

/// 读取稳定事实节点是否存在。
pub fn getFact(db: *Database, fact_id: u64) !?Fact {
    return try db.oneDynamicAlloc(Fact, std.heap.page_allocator, "SELECT id FROM facts WHERE id = ?", .{}, .{fact_id});
}

/// 按 scope 读取事实当前版本；include_retracted 决定是否返回 tombstone。
pub fn getFactVersion(db: *Database, fact_id: u64, scope: TemporalScope, include_retracted: bool, allocator: std.mem.Allocator) !?FactVersion {
    const known_clause = if (scope.known_at == null)
        "tx_to IS NULL"
    else
        "tx_from <= ? AND (tx_to IS NULL OR ? < tx_to)";
    const sql = try std.fmt.allocPrint(allocator,
        "SELECT version_id, fact_id, subject, relation, object, valid_from, valid_to, tx_from, tx_to, supersedes_version_id, retracted, confidence FROM fact_versions WHERE fact_id = ? AND (? IS NULL OR (valid_from IS NOT NULL AND valid_from <= ? AND (valid_to IS NULL OR ? < valid_to))) AND {s} AND (? OR retracted = 0) ORDER BY version_id DESC LIMIT 1",
        .{known_clause});
    defer allocator.free(sql);
    if (scope.known_at) |known_at| {
        return try db.oneDynamicAlloc(FactVersion, allocator, sql, .{}, .{ fact_id, scope.valid_at, scope.valid_at, scope.valid_at, known_at, known_at, include_retracted });
    }
    return try db.oneDynamicAlloc(FactVersion, allocator, sql, .{}, .{ fact_id, scope.valid_at, scope.valid_at, scope.valid_at, include_retracted });
}

const FlatFactView = struct {
    fact_id: u64,
    version_id: u64,
    version_fact_id: u64,
    subject: []const u8,
    relation: []const u8,
    object: []const u8,
    valid_from: ?i64,
    valid_to: ?i64,
    tx_from: i64,
    tx_to: ?i64,
    supersedes_version_id: ?u64,
    retracted: bool,
    confidence: f64,
};

/// 按 subject/relation/tag/scope 列出事实视图。
pub fn listFacts(db: *Database, query: FactQuery, allocator: std.mem.Allocator) ![]FactView {
    const sql =
        "SELECT v.fact_id, v.version_id, v.fact_id, v.subject, v.relation, v.object, v.valid_from, v.valid_to, v.tx_from, v.tx_to, v.supersedes_version_id, v.retracted, v.confidence " ++
        "FROM fact_versions v WHERE (? IS NULL OR v.subject = ?) AND (? IS NULL OR v.relation = ?) " ++
        "AND (? IS NULL OR EXISTS (SELECT 1 FROM fact_tag ft WHERE ft.fact_id = v.fact_id AND ft.tag_id = ?)) " ++
        "AND ((? IS NULL AND v.tx_to IS NULL) OR (? IS NOT NULL AND v.tx_from <= ? AND (v.tx_to IS NULL OR ? < v.tx_to))) " ++
        "AND (? IS NULL OR (v.valid_from IS NOT NULL AND v.valid_from <= ? AND (v.valid_to IS NULL OR ? < v.valid_to))) " ++
        "AND (? OR v.retracted = 0) ORDER BY v.valid_from, v.fact_id, v.version_id LIMIT ?";
    const rows = try db.allDynamicAlloc(FlatFactView, allocator, sql, .{}, .{
        query.subject, query.subject,
        query.relation, query.relation,
        query.tag_id, query.tag_id,
        query.scope.known_at, query.scope.known_at, query.scope.known_at, query.scope.known_at,
        query.scope.valid_at, query.scope.valid_at, query.scope.valid_at,
        query.include_retracted, query.limit,
    });
    errdefer {
        for (rows) |*row| freeOwnedRow(FlatFactView, allocator, row);
        allocator.free(rows);
    }
    const views = try allocator.alloc(FactView, rows.len);
    errdefer allocator.free(views);
    for (rows, 0..) |row, i| {
        views[i] = .{ .fact_id = row.fact_id, .version = .{
            .version_id = row.version_id,
            .fact_id = row.version_fact_id,
            .subject = row.subject,
            .relation = row.relation,
            .object = row.object,
            .valid_from = row.valid_from,
            .valid_to = row.valid_to,
            .tx_from = row.tx_from,
            .tx_to = row.tx_to,
            .supersedes_version_id = row.supersedes_version_id,
            .retracted = row.retracted,
            .confidence = row.confidence,
        } };
    }
    // 文本切片的 ownership 从 FlatFactView 行转移到 FactView 版本。
    allocator.free(rows);
    return views;
}

/// 纵向查询：按标签返回事实视图（等价 listFacts 的 tag 过滤）。
pub fn factsByTag(db: *Database, query: FactQuery, allocator: std.mem.Allocator) ![]FactView {
    return try listFacts(db, query, allocator);
}

fn markTagDirty(db: *Database, tag_id: u64) !void {
    try db.execDynamic("INSERT INTO dirty_region(tag_id) VALUES (?) ON CONFLICT(tag_id) DO NOTHING", .{}, .{tag_id});
}

/// 创建标签，label 唯一。
pub fn createTag(db: *Database, draft: TagDraft) !u64 {
    try db.execDynamic("INSERT INTO tags(label, description, archived) VALUES (?, ?, 0)", .{}, .{ draft.label, draft.description });
    const id: u64 = @intCast(db.getLastInsertRowID());
    try markTagDirty(db, id);
    return id;
}

/// 按 id 读取标签。
pub fn getTag(db: *Database, allocator: std.mem.Allocator, tag_id: u64) !?Tag {
    return try db.oneDynamicAlloc(Tag, allocator, "SELECT id, label, description, archived FROM tags WHERE id = ?", .{}, .{tag_id});
}

/// 按文本/归档状态列出标签。
pub fn listTags(db: *Database, query: TagQuery, allocator: std.mem.Allocator) ![]Tag {
    var stmt = try db.prepareDynamic("SELECT id, label, description, archived FROM tags WHERE (? IS NULL OR label LIKE '%' || ? || '%' OR description LIKE '%' || ? || '%') AND (? OR archived = 0) ORDER BY label, id LIMIT ?");
    defer stmt.deinit();
    return try stmt.all(Tag, allocator, .{}, .{ query.text, query.text, query.text, query.include_archived, query.limit });
}

/// 修改标签名与描述。
pub fn updateTag(db: *Database, tag_id: u64, patch: TagPatch) !void {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    try db.execDynamic("UPDATE tags SET label = COALESCE(?, label), description = COALESCE(?, description) WHERE id = ?", .{}, .{ patch.label, patch.description, tag_id });
    try markTagDirty(db, tag_id);
    try tx.commit();
}

/// 归档标签，保留历史。
pub fn archiveTag(db: *Database, tag_id: u64) !void {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    try db.execDynamic("UPDATE tags SET archived = 1 WHERE id = ?", .{}, .{tag_id});
    try markTagDirty(db, tag_id);
    try tx.commit();
}

fn setFactTagInTransaction(db: *Database, fact_id: u64, tag_id: u64, source: FactTagSource, weight: f64) !bool {
    const source_text: []const u8 = if (source == .manual) "manual" else "auto";
    const Before = struct { source: []const u8, weight: f64 };
    const before = try db.oneDynamicAlloc(Before, std.heap.page_allocator,
        "SELECT source, weight FROM fact_tag WHERE fact_id = ? AND tag_id = ?", .{}, .{ fact_id, tag_id });
    defer if (before) |value| {
        var owned = value;
        freeOwnedRow(Before, std.heap.page_allocator, &owned);
    };
    if (before) |value| {
        if (source == .auto and std.mem.eql(u8, value.source, "manual")) return false;
    }
    try db.execDynamic(
        "INSERT INTO fact_tag(fact_id, tag_id, source, weight) VALUES (?, ?, ?, ?) " ++
            "ON CONFLICT(fact_id, tag_id) DO UPDATE SET source=excluded.source, weight=excluded.weight " ++
            "WHERE fact_tag.source = 'auto' OR excluded.source = 'manual'",
        .{}, .{ fact_id, tag_id, source_text, weight },
    );
    const after = try db.oneDynamicAlloc(Before, std.heap.page_allocator,
        "SELECT source, weight FROM fact_tag WHERE fact_id = ? AND tag_id = ?", .{}, .{ fact_id, tag_id });
    defer if (after) |value| {
        var owned = value;
        freeOwnedRow(Before, std.heap.page_allocator, &owned);
    };
    if (after == null) return before != null;
    if (before == null) return true;
    return !std.mem.eql(u8, before.?.source, after.?.source) or before.?.weight != after.?.weight;
}

fn markFactRelabeled(db: *Database, fact_id: u64, tag_id: u64) !void {
    try markTagDirty(db, tag_id);
    try db.execDynamic("INSERT INTO dirty_fact(fact_id, reason, marked_at) VALUES (?, 'relabel', 0) ON CONFLICT(fact_id) DO UPDATE SET reason='relabel'", .{}, .{fact_id});
}

/// 把 source 标签合并到 target，manual 优先。
pub fn mergeTags(db: *Database, source_id: u64, target_id: u64) !void {
    if (source_id == target_id) return error.InvalidArgument;
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    const Pair = struct { fact_id: u64, source: []const u8, weight: f64 };
    var stmt = try db.prepareDynamic("SELECT fact_id, source, weight FROM fact_tag WHERE tag_id = ? ORDER BY fact_id");
    defer stmt.deinit();
    const rows = try stmt.all(Pair, std.heap.page_allocator, .{}, .{source_id});
    defer {
        for (rows) |*row| freeOwnedRow(Pair, std.heap.page_allocator, row);
        std.heap.page_allocator.free(rows);
    }
    for (rows) |row| {
        const source: FactTagSource = if (std.mem.eql(u8, row.source, "manual")) .manual else .auto;
        if (try setFactTagInTransaction(db, row.fact_id, target_id, source, row.weight))
            try markFactRelabeled(db, row.fact_id, target_id);
        try db.execDynamic("DELETE FROM fact_tag WHERE fact_id = ? AND tag_id = ?", .{}, .{ row.fact_id, source_id });
        try markFactRelabeled(db, row.fact_id, source_id);
    }
    try db.execDynamic("UPDATE tags SET archived = 1 WHERE id = ?", .{}, .{source_id});
    try markTagDirty(db, source_id);
    try markTagDirty(db, target_id);
    try tx.commit();
}

/// 仅当标签无引用时物理删除，并清理地形派生行。
pub fn deleteUnusedTag(db: *Database, tag_id: u64) !void {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    const row = try db.oneDynamicAlloc(struct { n: u64 }, std.heap.page_allocator,
        "SELECT COUNT(*) AS n FROM fact_tag WHERE tag_id = ?", .{}, .{tag_id});
    if (row) |count| if (count.n != 0) return error.TagInUse;
    try db.execDynamic("DELETE FROM tags WHERE id = ?", .{}, .{tag_id});
    try db.execDynamic("DELETE FROM terrain_density WHERE tag_id = ?", .{}, .{tag_id});
    try db.execDynamic("DELETE FROM terrain_region WHERE tag_id = ?", .{}, .{tag_id});
    try markTagDirty(db, tag_id);
    try tx.commit();
}

/// 写入 fact/tag 关联；auto 不覆盖 manual。
pub fn setFactTag(db: *Database, fact_id: u64, tag_id: u64, source: FactTagSource, weight: f64) !void {
    _ = try setFactTagApplied(db, fact_id, tag_id, source, weight);
}

/// 返回本次写入是否真的生效：auto 无法覆盖 manual 时返回 false（不报错）。
pub fn setFactTagApplied(db: *Database, fact_id: u64, tag_id: u64, source: FactTagSource, weight: f64) !bool {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    const applied = try setFactTagInTransaction(db, fact_id, tag_id, source, weight);
    if (applied) try markFactRelabeled(db, fact_id, tag_id);
    try tx.commit();
    return applied;
}

/// 删除 manual 关联，返回是否真的删除了行。
pub fn removeManualFactTag(db: *Database, fact_id: u64, tag_id: u64) !bool {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    try db.execDynamic("DELETE FROM fact_tag WHERE fact_id = ? AND tag_id = ? AND source = 'manual'", .{}, .{ fact_id, tag_id });
    const removed = db.getChanges() > 0;
    if (removed) try markFactRelabeled(db, fact_id, tag_id);
    try tx.commit();
    return removed;
}

/// 基于标签名/描述与事实文本的确定性词重叠，给出自动归类建议（不写库）。
pub fn suggestTags(db: *Database, fact_id: u64, allocator: std.mem.Allocator) ![]TagSuggestion {
    var fact = (try getFactVersion(db, fact_id, .{}, false, allocator)) orelse return error.FactNotFound;
    defer freeFactVersion(allocator, &fact);
    const tags = try listTags(db, .{ .include_archived = false, .limit = @intCast(std.math.maxInt(i64)) }, allocator);
    defer freeTags(allocator, tags);

    var suggestions: std.ArrayList(TagSuggestion) = .empty;
    errdefer suggestions.deinit(allocator);
    for (tags) |tag| {
        const score = tokenOverlap(fact.subject, tag.label) +
            tokenOverlap(fact.relation, tag.label) +
            tokenOverlap(fact.object, tag.label);
        if (score > 0) try suggestions.append(allocator, .{ .tag_id = tag.id, .score = @floatFromInt(score) });
    }
    std.mem.sort(TagSuggestion, suggestions.items, {}, struct {
        fn lessThan(_: void, a: TagSuggestion, b: TagSuggestion) bool {
            if (a.score != b.score) return a.score > b.score;
            return a.tag_id < b.tag_id;
        }
    }.lessThan);
    return try suggestions.toOwnedSlice(allocator);
}

fn tokenOverlap(a: []const u8, b: []const u8) usize {
    var count: usize = 0;
    var left = std.mem.tokenizeAny(u8, a, " \t\r\n,.;:!?()[]{}<>\"'");
    while (left.next()) |token_a| {
        var right = std.mem.tokenizeAny(u8, b, " \t\r\n,.;:!?()[]{}<>\"'");
        while (right.next()) |token_b| {
            if (std.ascii.eqlIgnoreCase(token_a, token_b)) {
                count += 1;
                break;
            }
        }
    }
    return count;
}

/// 用建议批量刷新 auto 标签，manual 优先。
pub fn applyAutoTags(db: *Database, fact_id: u64, suggestions: []const TagSuggestion, threshold: f64) !void {
    var tx = try @import("sqlite.zig").Transaction.begin(db);
    defer tx.deinit();
    try applyAutoTagsInTransaction(db, fact_id, suggestions, threshold);
    try tx.commit();
}

fn applyAutoTagsInTransaction(db: *Database, fact_id: u64, suggestions: []const TagSuggestion, threshold: f64) !void {
    const IdRow = struct { tag_id: u64 };
    var old_stmt = try db.prepareDynamic("SELECT tag_id FROM fact_tag WHERE fact_id = ? AND source = 'auto'");
    defer old_stmt.deinit();
    const old = try old_stmt.all(IdRow, std.heap.page_allocator, .{}, .{fact_id});
    defer std.heap.page_allocator.free(old);
    try db.execDynamic("DELETE FROM fact_tag WHERE fact_id = ? AND source = 'auto'", .{}, .{fact_id});
    var changed = db.getChanges() > 0;
    for (old) |row| try markTagDirty(db, row.tag_id);
    for (suggestions) |suggestion| {
        if (suggestion.score < threshold) continue;
        if (try setFactTagInTransaction(db, fact_id, suggestion.tag_id, .auto, suggestion.score)) {
            changed = true;
            try markTagDirty(db, suggestion.tag_id);
        }
    }
    if (changed) try db.execDynamic("INSERT INTO dirty_fact(fact_id, reason, marked_at) VALUES (?, 'relabel', 0) ON CONFLICT(fact_id) DO UPDATE SET reason='relabel'", .{}, .{fact_id});
}

/// 事实写入后自动归类：始终运行，manual 标签不会被 auto 覆盖。
fn autoTagFactInTransaction(db: *Database, fact_id: u64) !void {
    var fact = (try getFactVersion(db, fact_id, .{}, true, std.heap.page_allocator)) orelse return;
    defer freeFactVersion(std.heap.page_allocator, &fact);
    if (fact.retracted) {
        // 撤回后清除陈旧 auto 标签，manual 标签保留。
        const IdRow = struct { tag_id: u64 };
        var stmt = try db.prepareDynamic("SELECT tag_id FROM fact_tag WHERE fact_id = ? AND source = 'auto'");
        defer stmt.deinit();
        const old = try stmt.all(IdRow, std.heap.page_allocator, .{}, .{fact_id});
        defer std.heap.page_allocator.free(old);
        try db.execDynamic("DELETE FROM fact_tag WHERE fact_id = ? AND source = 'auto'", .{}, .{fact_id});
        for (old) |row| try markTagDirty(db, row.tag_id);
        return;
    }
    const suggestions = try suggestTags(db, fact_id, std.heap.page_allocator);
    defer std.heap.page_allocator.free(suggestions);
    try applyAutoTagsInTransaction(db, fact_id, suggestions, DEFAULT_AUTO_TAG_THRESHOLD);
}

test "存储测试：retractEventFact 只撤回无其它来源的事实" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try migrate(&db);
    const e1 = try insertEvent(&db, .{ .kind = "scene", .content = "one" }, 1);
    const e2 = try insertEvent(&db, .{ .kind = "scene", .content = "two" }, 2);
    const f = try createFact(&db, .{ .subject = "hero", .relation = "at", .object = "tower" }, 3);
    const v1 = (try db.oneDynamicAlloc(struct { version_id: u64 }, allocator, "SELECT version_id FROM memory_event_versions WHERE event_id=?", .{}, .{e1})).?.version_id;
    const v2 = (try db.oneDynamicAlloc(struct { version_id: u64 }, allocator, "SELECT version_id FROM memory_event_versions WHERE event_id=?", .{}, .{e2})).?.version_id;
    try linkEventFact(&db, v1, "hero", f);
    try linkEventFact(&db, v2, "hero", f);

    const first = try retractEventFact(&db, v1, "hero", 4);
    try std.testing.expect(!first.fact_retracted);
    try std.testing.expect((try getFact(&db, f)) != null);
    const second = try retractEventFact(&db, v2, "hero", 5);
    try std.testing.expect(second.fact_retracted);
    try std.testing.expect((try getFactVersion(&db, f, .{}, false, allocator)) == null);
}

test "存储测试：撤回会清理陈旧 auto 标签，retractEventVersion 接受同毫秒时间" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try migrate(&db);
    _ = try createTag(&db, .{ .label = "harbor" });
    const f = try createFact(&db, .{ .subject = "Mira", .relation = "at", .object = "Harbor" }, 1);
    _ = try retractFact(&db, f, 2);
    const count = (try db.oneDynamicAlloc(struct { n: u64 }, allocator, "SELECT COUNT(*) AS n FROM fact_tag WHERE fact_id=? AND source='auto'", .{}, .{f})).?.n;
    try std.testing.expectEqual(@as(u64, 0), count);

    const e = try insertEvent(&db, .{ .kind = "scene", .content = "x" }, 10);
    const version = (try db.oneDynamicAlloc(struct { version_id: u64 }, allocator, "SELECT version_id FROM memory_event_versions WHERE event_id=?", .{}, .{e})).?.version_id;
    _ = try retractEventVersion(&db, version, 10);
}

test "存储测试：reconcileEvent 复用稳定 fact_id 并追加变更版本" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try migrate(&db);
    const event_id = try insertEvent(&db, .{ .kind = "scene", .content = "v1" }, 1);
    const first = [_]ExtractedFact{.{ .source_key = "hero", .fact = .{ .subject = "hero", .relation = "at", .object = "tower", .valid_from = 10 } }};
    try reconcileEvent(&db, event_id, .{ .kind = "scene", .content = "v2" }, &first, 2);
    const fact_id = (try db.oneDynamicAlloc(struct { fact_id: u64 }, allocator, "SELECT fact_id FROM event_fact_source LIMIT 1", .{}, .{})).?.fact_id;

    // 相同 source_key 与相同命题：复用 fact_id，不追加版本。
    try reconcileEvent(&db, event_id, .{ .kind = "scene", .content = "v3" }, &first, 3);
    const versions = try listFactVersions(&db, fact_id, allocator);
    defer {
        for (versions) |*version| freeFactVersion(allocator, version);
        allocator.free(versions);
    }
    try std.testing.expectEqual(@as(usize, 1), versions.len);

    // 命题变化：fact_id 不变，追加新版本并关闭旧 tx 区间。
    const changed = [_]ExtractedFact{.{ .source_key = "hero", .fact = .{ .subject = "hero", .relation = "at", .object = "cave", .valid_from = 10 } }};
    try reconcileEvent(&db, event_id, .{ .kind = "scene", .content = "v4" }, &changed, 4);
    const after = try listFactVersions(&db, fact_id, allocator);
    defer {
        for (after) |*version| freeFactVersion(allocator, version);
        allocator.free(after);
    }
    try std.testing.expectEqual(@as(usize, 2), after.len);
    try std.testing.expect(after[0].tx_to != null);
    try std.testing.expectEqualStrings("cave", after[1].object);
}

test "存储测试：每次写入都自动归类且 manual 不被覆盖" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try migrate(&db);
    const harbor = try createTag(&db, .{ .label = "harbor" });
    _ = try createTag(&db, .{ .label = "desert" });
    const fact_id = try createFact(&db, .{ .subject = "Mira", .relation = "located_at", .object = "Harbor" }, 1);

    const Row = struct { tag_id: u64, source: []const u8, weight: f64 };
    const rows = try db.allDynamicAlloc(Row, allocator, "SELECT tag_id, source, weight FROM fact_tag WHERE fact_id=?", .{}, .{fact_id});
    defer {
        for (rows) |*row| allocator.free(row.source);
        allocator.free(rows);
    }
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqual(harbor, rows[0].tag_id);
    try std.testing.expectEqualStrings("auto", rows[0].source);

    // manual 覆盖 auto 后，后续自动归类不能改回 auto。
    try setFactTag(&db, fact_id, harbor, .manual, 0.9);
    _ = try correctFact(&db, fact_id, .{ .subject = "Mira", .relation = "located_at", .object = "Harbor" }, 2);
    const after = try db.allDynamicAlloc(Row, allocator, "SELECT tag_id, source, weight FROM fact_tag WHERE fact_id=?", .{}, .{fact_id});
    defer {
        for (after) |*row| allocator.free(row.source);
        allocator.free(after);
    }
    try std.testing.expectEqualStrings("manual", after[0].source);
    try std.testing.expectEqual(@as(f64, 0.9), after[0].weight);
}

test "存储测试：retractEventVersion 保留来源事实" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try migrate(&db);
    const event_id = try insertEvent(&db, .{ .kind = "scene", .content = "v1" }, 1);
    const extracted = [_]ExtractedFact{.{ .source_key = "hero", .fact = .{ .subject = "hero", .relation = "at", .object = "tower" } }};
    try reconcileEvent(&db, event_id, .{ .kind = "scene", .content = "v2" }, &extracted, 2);
    const version = (try db.oneDynamicAlloc(struct { version_id: u64 }, allocator, "SELECT version_id FROM memory_event_versions WHERE event_id=? AND tx_to IS NULL", .{}, .{event_id})).?;
    _ = try retractEventVersion(&db, version.version_id, 3);
    var retracted = (try getEvent(&db, event_id, .{}, true, allocator)).?;
    defer freeEventVersion(allocator, &retracted);
    try std.testing.expect(retracted.retracted);
    const fact_id = (try db.oneDynamicAlloc(struct { fact_id: u64 }, allocator, "SELECT fact_id FROM event_fact_source LIMIT 1", .{}, .{})).?.fact_id;
    try std.testing.expect((try getFact(&db, fact_id)) != null);
}

test "存储测试：suggestTags 按确定性 token 重叠排序" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try migrate(&db);
    const fact_id = try createFact(&db, .{ .subject = "Mira", .relation = "located_at", .object = "Harbor" }, 1);
    const harbor = try createTag(&db, .{ .label = "harbor", .description = "海边场景" });
    _ = try createTag(&db, .{ .label = "desert", .description = "沙漠场景" });
    const suggestions = try suggestTags(&db, fact_id, allocator);
    defer allocator.free(suggestions);
    try std.testing.expect(suggestions.len >= 1);
    try std.testing.expectEqual(harbor, suggestions[0].tag_id);
    try std.testing.expect(suggestions[0].score > 0);
}

test "存储测试：事实版本保留系统时间历史与稳定身份" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try migrate(&db);

    const fact_id = try createFact(&db, .{
        .subject = "Mira",
        .relation = "located_at",
        .object = "Harbor",
        .valid_from = 10,
    }, 100);
    const old = (try getFactVersion(&db, fact_id, .{ .valid_at = 20, .known_at = 150 }, false, allocator)).?;
    defer freeFactVersion(allocator, @constCast(&old));

    const new_version_id = try correctFact(&db, fact_id, .{
        .subject = "Mira",
        .relation = "located_at",
        .object = "Inland",
        .valid_from = 10,
    }, 200);
    try std.testing.expect(old.version_id != new_version_id);

    const historical = (try getFactVersion(&db, fact_id, .{ .valid_at = 20, .known_at = 150 }, false, allocator)).?;
    defer freeFactVersion(allocator, @constCast(&historical));
    try std.testing.expectEqualStrings("Harbor", historical.object);

    const current = (try getFactVersion(&db, fact_id, .{ .valid_at = 20 }, false, allocator)).?;
    defer freeFactVersion(allocator, @constCast(&current));
    try std.testing.expectEqualStrings("Inland", current.object);
    try std.testing.expectEqual(fact_id, current.fact_id);

    const hidden = try getFactVersion(&db, fact_id, .{ .valid_at = 5 }, false, allocator);
    try std.testing.expect(hidden == null);
}

test "存储测试：manual 标签覆盖 auto，mergeTags 避免嵌套事务" {
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try migrate(&db);

    const f1 = try createFact(&db, .{ .subject = "A", .relation = "near", .object = "B" }, 10);
    const f2 = try createFact(&db, .{ .subject = "C", .relation = "near", .object = "D" }, 10);
    const auto_tag = try createTag(&db, .{ .label = "place", .description = "auto" });
    const manual_tag = try createTag(&db, .{ .label = "harbor" });
    try setFactTag(&db, f1, auto_tag, .auto, 0.7);
    try setFactTag(&db, f1, auto_tag, .manual, 1.0);
    try setFactTag(&db, f2, auto_tag, .manual, 1.0);
    try setFactTag(&db, f1, manual_tag, .manual, 1.0);

    try mergeTags(&db, auto_tag, manual_tag);
    const tags = try listTags(&db, .{ .include_archived = true }, std.testing.allocator);
    defer freeTags(std.testing.allocator, tags);
    try std.testing.expectEqual(@as(usize, 2), tags.len);
    const source = try getTag(&db, std.testing.allocator, auto_tag);
    if (source) |tag| {
        defer {
            std.testing.allocator.free(tag.label);
            std.testing.allocator.free(tag.description);
        }
        try std.testing.expect(tag.archived);
    } else return error.ExpectedTag;

    const merged = try db.oneDynamicAlloc(struct { n: u64 }, std.testing.allocator,
        "SELECT COUNT(*) AS n FROM fact_tag WHERE tag_id = ?", .{}, .{manual_tag});
    try std.testing.expectEqual(@as(u64, 2), merged.?.n);
    const dirty = try db.oneDynamicAlloc(struct { n: u64 }, std.testing.allocator,
        "SELECT COUNT(*) AS n FROM dirty_region WHERE tag_id IN (?, ?)", .{}, .{ auto_tag, manual_tag });
    try std.testing.expectEqual(@as(u64, 2), dirty.?.n);
}

test "存储测试：事件版本与来源证据仅追加" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try migrate(&db);

    const event_id = try insertEvent(&db, .{ .occurred_at = 10, .kind = "scene", .content = "Mira arrives" }, 100);
    const first = try currentEventVersion(&db, allocator, event_id);
    try std.testing.expect(first != null);
    const first_id = first.?.version_id;
    freeEventVersion(allocator, @constCast(&first.?));

    const next = try reviseEvent(&db, event_id, .{ .occurred_at = 11, .kind = "scene", .content = "Mira leaves" }, 200);
    try std.testing.expect(next != first_id);
    const history = try listEventVersions(&db, event_id, allocator);
    defer freeEventVersions(allocator, history);
    try std.testing.expectEqual(@as(usize, 2), history.len);
    try std.testing.expectEqual(@as(?i64, 200), history[0].tx_to);

    const fact_id = try createFact(&db, .{ .subject = "Mira", .relation = "arrives_at", .object = "Harbor", .valid_from = 10 }, 100);
    try linkEventFact(&db, first_id, "fact-1", fact_id);
    try std.testing.expectError(error.SourceKeyConflict, linkEventFact(&db, first_id, "fact-1", fact_id + 100));
    const source_ids = try sourceFacts(&db, first_id, allocator);
    defer allocator.free(source_ids);
    try std.testing.expectEqual(@as(usize, 1), source_ids.len);
    try std.testing.expectEqual(fact_id, source_ids[0]);
}

test "存储测试：setFactTagApplied 报告 auto 是否输给 manual" {
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try migrate(&db);
    const fact_id = try createFact(&db, .{ .subject = "A", .relation = "near", .object = "B" }, 10);
    const tag_id = try createTag(&db, .{ .label = "place" });
    try std.testing.expect(try setFactTagApplied(&db, fact_id, tag_id, .manual, 0.9));
    try std.testing.expect(!(try setFactTagApplied(&db, fact_id, tag_id, .auto, 0.1)));
}

test "存储测试：factsByTag 同时应用两个时间轴并稳定排序" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try migrate(&db);
    const tag = try createTag(&db, .{ .label = "harbor" });
    const f1 = try createFact(&db, .{ .subject = "Mira", .relation = "at", .object = "Harbor", .valid_from = 10 }, 100);
    const f2 = try createFact(&db, .{ .subject = "Mira", .relation = "at", .object = "Inland", .valid_from = 20 }, 120);
    try setFactTag(&db, f1, tag, .manual, 1);
    try setFactTag(&db, f2, tag, .manual, 1);

    const at_15 = try factsByTag(&db, .{ .tag_id = tag, .scope = .{ .valid_at = 15 } }, allocator);
    defer freeFactViews(allocator, at_15);
    try std.testing.expectEqual(@as(usize, 1), at_15.len);
    try std.testing.expectEqual(f1, at_15[0].fact_id);

    const known_110 = try factsByTag(&db, .{ .tag_id = tag, .scope = .{ .known_at = 110 } }, allocator);
    defer freeFactViews(allocator, known_110);
    try std.testing.expectEqual(@as(usize, 1), known_110.len);
    try std.testing.expectEqual(f1, known_110[0].fact_id);
}

test "存储测试：auto 不覆盖 manual，自动刷新会移除过期建议" {
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try migrate(&db);
    const fact_id = try createFact(&db, .{ .subject = "Mira", .relation = "at", .object = "Harbor" }, 10);
    const manual = try createTag(&db, .{ .label = "manual-harbor" });
    const auto_a = try createTag(&db, .{ .label = "auto-a" });
    const auto_b = try createTag(&db, .{ .label = "auto-b" });
    try setFactTag(&db, fact_id, manual, .manual, 1);
    try applyAutoTags(&db, fact_id, &.{ .{ .tag_id = manual, .score = 0.99 }, .{ .tag_id = auto_a, .score = 0.8 } }, 0.7);
    try applyAutoTags(&db, fact_id, &.{.{ .tag_id = auto_b, .score = 0.9 }}, 0.7);

    const manual_row = try db.oneDynamicAlloc(struct { source: []const u8 }, std.testing.allocator,
        "SELECT source FROM fact_tag WHERE fact_id=? AND tag_id=?", .{}, .{ fact_id, manual });
    defer if (manual_row) |row| std.testing.allocator.free(row.source);
    try std.testing.expectEqualStrings("manual", manual_row.?.source);
    const auto_count = try db.oneDynamicAlloc(struct { n: u64 }, std.testing.allocator,
        "SELECT COUNT(*) AS n FROM fact_tag WHERE fact_id=? AND source='auto'", .{}, .{fact_id});
    try std.testing.expectEqual(@as(u64, 1), auto_count.?.n);
    const auto_b_row = try db.oneDynamicAlloc(struct { n: u64 }, std.testing.allocator,
        "SELECT COUNT(*) AS n FROM fact_tag WHERE fact_id=? AND tag_id=?", .{}, .{ fact_id, auto_b });
    try std.testing.expectEqual(@as(u64, 1), auto_b_row.?.n);
}

test "存储测试：插入并查询文档/块/事实" {
    const allocator = std.testing.allocator;
    var db = try @import("sqlite.zig").openMemory();
    defer db.deinit();
    try migrate(&db);

    const doc_id = try insertDocument(&db, "title-1");
    _ = try insertChunk(&db, doc_id, "chunk text a");
    _ = try insertChunk(&db, doc_id, "chunk text b");
    const fact_id = try insertFact(&db, "subject-1", "relation-1", "object-1");
    try std.testing.expect(fact_id > 0);

    const doc = try selectDocument(&db, allocator, doc_id);
    if (doc) |d| {
        defer allocator.free(d.title);
        try std.testing.expect(d.id == doc_id);
        try std.testing.expect(std.mem.eql(u8, d.title, "title-1"));
    } else {
        @panic("expected document");
    }

    const doc_missing = try selectDocument(&db, allocator, 999999);
    try std.testing.expect(doc_missing == null);

    const chunks = try selectChunksByDocument(&db, doc_id, allocator);
    defer {
        for (chunks) |c| allocator.free(c.text);
        allocator.free(chunks);
    }
    try std.testing.expectEqual(2, chunks.len);
    try std.testing.expect(chunks[0].id < chunks[1].id);
    try std.testing.expect(std.mem.eql(u8, chunks[0].text, "chunk text a"));
    try std.testing.expect(std.mem.eql(u8, chunks[1].text, "chunk text b"));
    for (chunks) |c| {
        try std.testing.expect(c.document_id == doc_id);
    }
}
