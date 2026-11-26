//! 图检索臂：从 seed 节点出发多跳遍历，返回可达节点 id 列表（按 depth 升序）。
//!
//! 只依赖 store/index.zig 的 GraphIndex 能力面——不知道后端是 SQLite 邻接表还是图库。

const std = @import("std");
const spoor = @import("spoor");

pub fn search(graph_index: spoor.store.index.GraphIndex, seed_id: u64, etype: []const u8, max_depth: u32, allocator: std.mem.Allocator) ![]u64 {
    const walked = try graph_index.walk(seed_id, max_depth, etype, allocator);
    defer allocator.free(walked);
    const ids = try allocator.alloc(u64, walked.len);
    for (walked, 0..) |w, i| ids[i] = w.id;
    return ids;
}

test "graph arm maps index hits to node ids" {
    const allocator = std.testing.allocator;
    var db = try spoor.store.sqlite.openMemory();
    defer db.deinit();
    try spoor.store.graph.migrate(&db);

    var impl = spoor.store.graph.Impl{ .db = &db };
    const gi = impl.index();
    const a = try gi.insertNode("A");
    const b = try gi.insertNode("B");
    const c = try gi.insertNode("C");
    try gi.insertEdge(a, b, "links");
    try gi.insertEdge(b, c, "links");

    const ids = try search(gi, a, "links", 2, allocator);
    defer allocator.free(ids);
    try std.testing.expectEqual(3, ids.len);
    // depth 升序：A(0) → B(1) → C(2)
    try std.testing.expect(ids[0] == a);
    try std.testing.expect(ids[1] == b);
    try std.testing.expect(ids[2] == c);
}
