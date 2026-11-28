//! 存储层入口：SQLite 真值 + 派生索引。
//!
//! 真值（truth）是唯一 commit point；fts/vector/graph 是派生索引，可重建。
//!
//! 派生索引通过 store/index.zig 的能力面暴露给上层（retrieve/harness），
//! 上层不引用具体实现文件——将来换 ANN / 图库只需替换这里的默认实现。

const std = @import("std");

pub const sqlite = @import("sqlite.zig");
pub const truth = @import("truth.zig");
pub const fts = @import("fts.zig");
pub const vector = @import("vector.zig");
pub const graph = @import("graph.zig");
pub const fact_graph = @import("fact_graph.zig");
pub const multi_tag = @import("multi_tag.zig");
pub const incremental = @import("incremental.zig");
pub const terrain = @import("terrain.zig");
pub const domain = @import("domain.zig");
pub const temporal_adapter = @import("temporal_adapter.zig");
pub const timeseries = @import("timeseries.zig");

/// 检索索引能力面（接口层）。
pub const index = @import("index.zig");

pub const Database = sqlite.Database;

/// 打开（不存在则创建）位于 `path` 的真值数据库并完成 schema 迁移。
///
/// 迁移整体包在一个事务里：要么全部建好，要么什么都不留——避免中途失败时
/// 留下「chunks 有、chunks_fts 没有」的半成品库。
pub fn openDatabase(allocator: std.mem.Allocator, path: []const u8) !Database {
    var db = try sqlite.open(allocator, path);
    errdefer db.deinit();

    var tx = try sqlite.Transaction.begin(&db);
    defer tx.deinit();
    try truth.migrate(&db);
    try fts.migrate(&db);
    try graph.migrate(&db);
    try fact_graph.migrate(&db);
    try vector.migrate(&db);
    try timeseries.migrate(&db);
    try terrain.migrate(&db);
    try domain.migrate(&db);
    try temporal_adapter.migrate(&db);
    try tx.commit();

    return db;
}

/// 默认检索索引：当前实现为 SQLite 派生索引。
///
/// 持有本结构体的栈帧必须比取出的 index 能力面活得更久（ctx 指向内部字段）。
pub const Indexes = struct {
    vector_impl: vector.Impl,
    graph_impl: graph.Impl,

    pub fn init(db: *Database) Indexes {
        return .{
            .vector_impl = .{ .db = db },
            .graph_impl = .{ .db = db },
        };
    }

    pub fn vectorIndex(self: *Indexes) index.VectorIndex {
        return self.vector_impl.index();
    }

    pub fn graphIndex(self: *Indexes) index.GraphIndex {
        return self.graph_impl.index();
    }
};

test {
    _ = sqlite;
    _ = truth;
    _ = fts;
    _ = graph;
    _ = fact_graph;
    _ = multi_tag;
    _ = incremental;
    _ = terrain;
    _ = domain;
    _ = temporal_adapter;
    _ = vector;
    _ = timeseries;
    _ = index;
}

test "Indexes.init exposes both capability surfaces" {
    const allocator = std.testing.allocator;
    var db = try openDatabase(allocator, ":memory:");
    defer db.deinit();

    var idxs = Indexes.init(&db);
    const vec = idxs.vectorIndex();
    const graph_idx = idxs.graphIndex();

    try vec.insert(1, &[_]f32{ 1, 0, 0 });
    const hits = try vec.search(&[_]f32{ 1, 0, 0 }, 5, allocator);
    defer allocator.free(hits);
    try std.testing.expect(hits.len == 1);

    const a = try graph_idx.insertNode("A");
    const b = try graph_idx.insertNode("B");
    try graph_idx.insertEdge(a, b, "links");
    const walked = try graph_idx.walk(a, 2, "links", allocator);
    defer allocator.free(walked);
    try std.testing.expect(walked.len == 2);
}
