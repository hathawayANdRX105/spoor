//! SQLite 连接入口。所有存储都走这一层。
//! 底层绑定是本项目自带的 sqlite_c.zig（原 zig-sqlite 在 0.17 的 @cImport 被移除后替换）。
//!
//! 本层只负责「打开 + 连接级设置 + 事务 helper」。schema 迁移散在各存储模块
//! （truth/graph/vector/fts/timeseries 各自的 migrate）。

const std = @import("std");
const binding = @import("sqlite_c.zig");

/// 真值库连接句柄。
pub const Database = binding.Db;

/// 打开（不存在则创建）位于 `path` 的数据库。
pub fn open(allocator: std.mem.Allocator, path: []const u8) !Database {
    const path_z = try allocator.allocSentinel(u8, path.len, 0);
    defer allocator.free(path_z);
    @memcpy(path_z[0..path.len], path);
    var db = try binding.Db.init(.{
        .mode = .{ .file = path_z },
        .open_flags = .{ .write = true, .create = true },
    });
    errdefer db.deinit();
    try applyConnectionPragmas(&db);
    return db;
}

/// 打开一个内存数据库（测试 / 评测用：确定性、无磁盘）。
///
/// 每个连接独立：同一进程内两个内存库互不可见。
pub fn openMemory() !Database {
    var db = try binding.Db.init(.{
        .mode = .memory,
        .open_flags = .{ .write = true, .create = true },
    });
    errdefer db.deinit();
    try applyConnectionPragmas(&db);
    return db;
}

/// 连接级 PRAGMA。
///
/// `busy_timeout`：并发写入时等待而非立即 SQLITE_BUSY，避免只差几毫秒的写冲突
/// 直接失败。内存库无并发，设了也无害。
///
/// `foreign_keys` 目前**没有作用**：schema（truth/graph/vector）没有任何
/// REFERENCES 声明，pragma 开了也没有约束可执行。真正启用需要在建表时补
/// REFERENCES 子句——那会改变数据契约（例如 seed 现在会把 chunk id 当 node id
/// 传给 insertEdge，见 cli/main.zig），需单独立项，不在此处顺手改。
fn applyConnectionPragmas(db: *Database) !void {
    try db.execDynamic("PRAGMA busy_timeout = 5000;", .{}, .{});
}

// ---------------------------------------------------------------------------
// 事务
// ---------------------------------------------------------------------------

/// 显式事务：BEGIN IMMEDIATE → COMMIT / ROLLBACK。
///
/// - 忘记 commit 时 `deinit` 自动 ROLLBACK（fail-safe，不留半开事务）。
/// - 不自行 ROLLBACK 的 COMMIT 失败也算失败：commit 内部会先回滚再向上传播错误，
///   避免调用方以为事务已关闭而继续写。
/// - 非线程安全：一个连接同一时刻只有一个事务。
pub const Transaction = struct {
    db: *Database,
    done: bool = false,

    /// 开始事务。BEGIN IMMEDIATE 立即取写锁，避免「先读后写」的升级死锁。
    pub fn begin(db: *Database) !Transaction {
        try db.execDynamic("BEGIN IMMEDIATE;", .{}, .{});
        return .{ .db = db };
    }

    pub fn commit(self: *Transaction) !void {
        if (self.done) return;
        self.db.execDynamic("COMMIT;", .{}, .{}) catch |err| {
            // COMMIT 失败（如磁盘满）时事务可能仍开着，先收回再报错
            self.rollback();
            return err;
        };
        self.done = true;
    }

    pub fn rollback(self: *Transaction) void {
        if (self.done) return;
        // 先置位：即使 ROLLBACK 本身失败，也不再重试（deinit 会走到这里）
        self.done = true;
        self.db.execDynamic("ROLLBACK;", .{}, .{}) catch {};
    }

    /// 未 commit 的事务自动回滚。吞掉回滚错误——此时已无处可报。
    pub fn deinit(self: *Transaction) void {
        if (!self.done) self.rollback();
    }
};

test "openMemory creates an isolated empty database" {
    var db = try openMemory();
    defer db.deinit();
    // 空库：documents 表尚不存在，查询应失败（证明库是空的、独立的）
    try std.testing.expectError(error.SqliteError, db.execDynamic("SELECT count(*) FROM documents", .{}, .{}));

    // 两个内存库互不可见
    var other = try openMemory();
    defer other.deinit();
    try db.execDynamic("CREATE TABLE t (x INTEGER)", .{}, .{});
    try std.testing.expectError(error.SqliteError, other.execDynamic("SELECT count(*) FROM t", .{}, .{}));
}

test "transaction commit persists changes" {
    var db = try openMemory();
    defer db.deinit();
    try db.execDynamic("CREATE TABLE t (x INTEGER)", .{}, .{});

    {
        var tx = try Transaction.begin(&db);
        defer tx.deinit();
        try db.execDynamic("INSERT INTO t (x) VALUES (1)", .{}, .{});
        try db.execDynamic("INSERT INTO t (x) VALUES (2)", .{}, .{});
        try tx.commit();
    }

    var stmt = try db.prepareDynamic("SELECT count(*) AS n FROM t");
    defer stmt.deinit();
    const row = try stmt.oneAlloc(struct { n: u64 }, std.testing.allocator, .{}, .{});
    try std.testing.expectEqual(@as(u64, 2), row.?.n);
}

test "transaction rollback discards changes" {
    var db = try openMemory();
    defer db.deinit();
    try db.execDynamic("CREATE TABLE t (x INTEGER)", .{}, .{});

    {
        var tx = try Transaction.begin(&db);
        defer tx.deinit();
        try db.execDynamic("INSERT INTO t (x) VALUES (1)", .{}, .{});
        tx.rollback();
    }

    var stmt = try db.prepareDynamic("SELECT count(*) AS n FROM t");
    defer stmt.deinit();
    const row = try stmt.oneAlloc(struct { n: u64 }, std.testing.allocator, .{}, .{});
    try std.testing.expectEqual(@as(u64, 0), row.?.n);
}

test "transaction deinit auto-rollbacks uncommitted work" {
    var db = try openMemory();
    defer db.deinit();
    try db.execDynamic("CREATE TABLE t (x INTEGER)", .{}, .{});

    {
        var tx = try Transaction.begin(&db);
        defer tx.deinit();
        try db.execDynamic("INSERT INTO t (x) VALUES (1)", .{}, .{});
        // 故意不 commit：defer 应自动回滚
    }

    var stmt = try db.prepareDynamic("SELECT count(*) AS n FROM t");
    defer stmt.deinit();
    const row = try stmt.oneAlloc(struct { n: u64 }, std.testing.allocator, .{}, .{});
    try std.testing.expectEqual(@as(u64, 0), row.?.n);
}

test "busy_timeout pragma is applied on connect" {
    var db = try openMemory();
    defer db.deinit();

    var stmt = try db.prepareDynamic("PRAGMA busy_timeout");
    defer stmt.deinit();
    const row = try stmt.oneAlloc(struct { timeout: i64 }, std.testing.allocator, .{}, .{});
    try std.testing.expectEqual(@as(i64, 5000), row.?.timeout);
}

test "rollback is idempotent after done" {
    var db = try openMemory();
    defer db.deinit();
    try db.execDynamic("CREATE TABLE t (x INTEGER)", .{}, .{});

    var tx = try Transaction.begin(&db);
    defer tx.deinit();
    try db.execDynamic("INSERT INTO t (x) VALUES (1)", .{}, .{});
    tx.rollback();
    // 重复 rollback 应为 no-op（done 已置位，不会重复发 ROLLBACK 报错）
    tx.rollback();

    var stmt = try db.prepareDynamic("SELECT count(*) AS n FROM t");
    defer stmt.deinit();
    const row = try stmt.oneAlloc(struct { n: u64 }, std.testing.allocator, .{}, .{});
    try std.testing.expectEqual(@as(u64, 0), row.?.n);
}

test "commit after rollback is a no-op" {
    var db = try openMemory();
    defer db.deinit();
    try db.execDynamic("CREATE TABLE t (x INTEGER)", .{}, .{});

    var tx = try Transaction.begin(&db);
    defer tx.deinit();
    try db.execDynamic("INSERT INTO t (x) VALUES (1)", .{}, .{});
    tx.rollback();
    // 已回滚后 commit 应直接返回，不对已关闭的事务发 COMMIT
    try tx.commit();

    var stmt = try db.prepareDynamic("SELECT count(*) AS n FROM t");
    defer stmt.deinit();
    const row = try stmt.oneAlloc(struct { n: u64 }, std.testing.allocator, .{}, .{});
    try std.testing.expectEqual(@as(u64, 0), row.?.n);
}

test "nested begin fails loudly instead of corrupting state" {
    var db = try openMemory();
    defer db.deinit();
    try db.execDynamic("CREATE TABLE t (x INTEGER)", .{}, .{});

    var outer = try Transaction.begin(&db);
    defer outer.deinit();
    try db.execDynamic("INSERT INTO t (x) VALUES (1)", .{}, .{});

    // SQLite 不支持嵌套事务：第二次 BEGIN 必须报错，且不能影响外层事务
    try std.testing.expectError(error.SqliteError, Transaction.begin(&db));

    // 外层事务仍然可用：commit 后数据在
    try outer.commit();
    var stmt = try db.prepareDynamic("SELECT count(*) AS n FROM t");
    defer stmt.deinit();
    const row = try stmt.oneAlloc(struct { n: u64 }, std.testing.allocator, .{}, .{});
    try std.testing.expectEqual(@as(u64, 1), row.?.n);
}

test "failed statement inside transaction rolls back the whole batch" {
    var db = try openMemory();
    defer db.deinit();
    try db.execDynamic("CREATE TABLE t (x INTEGER NOT NULL)", .{}, .{});

    {
        var tx = try Transaction.begin(&db);
        defer tx.deinit();
        try db.execDynamic("INSERT INTO t (x) VALUES (1)", .{}, .{});
        // 违反 NOT NULL：整批应随 deinit 自动回滚，第一条也不该留下
        try std.testing.expectError(error.SqliteError, db.execDynamic("INSERT INTO t (x) VALUES (NULL)", .{}, .{}));
    }

    var stmt = try db.prepareDynamic("SELECT count(*) AS n FROM t");
    defer stmt.deinit();
    const row = try stmt.oneAlloc(struct { n: u64 }, std.testing.allocator, .{}, .{});
    try std.testing.expectEqual(@as(u64, 0), row.?.n);
}
