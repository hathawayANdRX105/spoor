//! 向量检索臂：flat cosine，返回 top-k chunk_id 列表（按相似度降序）。
//!
//! 只依赖 store/index.zig 的 VectorIndex 能力面——不知道后端是 SQLite 还是 ANN。

const std = @import("std");
const spoor = @import("spoor");

pub fn search(vector_index: spoor.store.index.VectorIndex, query: []align(1) const f32, k: usize, allocator: std.mem.Allocator) ![]u64 {
    const scored = try vector_index.search(query, k, allocator);
    defer allocator.free(scored);
    const ids = try allocator.alloc(u64, scored.len);
    for (scored, 0..) |s, i| ids[i] = s.chunk_id;
    return ids;
}

test "vector arm maps index hits to chunk ids" {
    const allocator = std.testing.allocator;
    var db = try spoor.store.sqlite.openMemory();
    defer db.deinit();
    try spoor.store.vector.migrate(&db);
    try spoor.store.vector.insertVector(&db, 7, &[_]f32{ 1, 0, 0 });
    try spoor.store.vector.insertVector(&db, 9, &[_]f32{ 0, 1, 0 });

    var impl = spoor.store.vector.Impl{ .db = &db };
    const ids = try search(impl.index(), &[_]f32{ 1, 0, 0 }, 5, allocator);
    defer allocator.free(ids);
    try std.testing.expectEqual(2, ids.len);
    try std.testing.expect(ids[0] == 7);
}
