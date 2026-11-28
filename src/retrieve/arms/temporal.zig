//! temporal 检索臂：查询有效事实，经 fact_chunk 映射成 chunk id。

const std = @import("std");
const spoor = @import("spoor");

pub fn search(db: *spoor.store.Database, query: spoor.store.temporal_adapter.TemporalQuery, allocator: std.mem.Allocator) ![]u64 {
    return try spoor.store.temporal_adapter.searchTemporalChunks(db, query, allocator);
}

test {
    _ = std;
    _ = spoor;
}
