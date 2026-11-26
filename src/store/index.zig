//! 检索索引接口层：向量索引与图索引的能力契约。
//!
//! 分层（单向依赖）：
//!   cli → harness → retrieve → store
//!                         ↳ index（本文件：能力面）
//!   store/{vector,graph}.zig ← index 的具体实现（当前 = SQLite 派生索引）
//!
//! 为什么要有这一层：retrieve 层只依赖这里的接口签名，不依赖具体后端。
//! 将来换实现（ANN / 独立图库 / 内存索引）只需新增一个实现文件并改注入点，
//! retrieve 与 harness 零改动。当前实现走 SQLite（真值层的派生索引，可重建）。

const std = @import("std");

/// 检索索引统一错误集。后端实现把自身错误归一到这些语义上，
/// 让调用方（retrieve/harness）只需处理与后端无关的失败类别。
pub const Error = error{
    /// 分配失败。
    OutOfMemory,
    /// 后端不可用 / 连接失败 / 存储层故障。
    Backend,
    /// 索引未初始化（例如未建 schema）。
    NotInitialized,
    /// 调用参数不合法（空查询、空 key、k = 0 等）。
    InvalidArgument,
    /// 后端返回的数据无法解析（例如 embedding 维度不一致）。
    Corrupt,
};

/// 向量相似度检索结果：命中项 + 分数。
/// 与 store.vector.Scored 同形，此处独立声明以保持接口层不依赖实现层。
pub const VectorHit = struct {
    chunk_id: u64,
    score: f32,
};

/// 图多跳遍历结果：可达节点 + 距起点深度。
/// 与 store.graph.WalkNode 同形，理由同上。
pub const GraphHit = struct {
    id: u64,
    depth: u32,
};

/// 向量索引能力面：写入 embedding + top-k 相似度检索。
///
/// 实现约定：
/// - `insert` 幂等于「同 chunk_id 重复写入」（覆盖语义），因为派生索引可重建。
/// - `search` 返回的结果按 score 降序；同分次序由实现决定（不承诺稳定）。
/// - 返回的 slice 由调用方用同一 allocator 释放。
pub const VectorIndex = struct {
    /// 实现上下文（后端私有数据）。`anyopaque` 让接口不绑定具体类型。
    ctx: *anyopaque,
    /// 写入 / 覆盖某 chunk 的 embedding。dim 由实现约定，超限时实现可报 Error.Corrupt。
    insertFn: *const fn (ctx: *anyopaque, chunk_id: u64, embedding: []const f32) Error!void,
    /// top-k 相似度检索，返回降序结果（调用方 free）。
    searchFn: *const fn (ctx: *anyopaque, query: []align(1) const f32, k: usize, allocator: std.mem.Allocator) Error![]VectorHit,

    pub fn insert(self: VectorIndex, chunk_id: u64, embedding: []const f32) Error!void {
        return self.insertFn(self.ctx, chunk_id, embedding);
    }

    pub fn search(self: VectorIndex, query: []align(1) const f32, k: usize, allocator: std.mem.Allocator) Error![]VectorHit {
        return self.searchFn(self.ctx, query, k, allocator);
    }
};

/// 图索引能力面：节点/边写入 + 一跳邻居 + 多跳遍历。
///
/// 实现约定：
/// - `walk` 包含起点自身（depth = 0）；depth 上限由 `max_depth` 约束。
/// - `neighbors` 只走 `etype` 指定的边类型。
/// - 返回的 slice 由调用方用同一 allocator 释放。
pub const GraphIndex = struct {
    ctx: *anyopaque,
    insertNodeFn: *const fn (ctx: *anyopaque, label: []const u8) Error!u64,
    insertEdgeFn: *const fn (ctx: *anyopaque, from_id: u64, to_id: u64, etype: []const u8) Error!void,
    neighborsFn: *const fn (ctx: *anyopaque, node_id: u64, etype: []const u8, allocator: std.mem.Allocator) Error![]u64,
    walkFn: *const fn (ctx: *anyopaque, start_id: u64, max_depth: u32, etype: []const u8, allocator: std.mem.Allocator) Error![]GraphHit,

    pub fn insertNode(self: GraphIndex, label: []const u8) Error!u64 {
        return self.insertNodeFn(self.ctx, label);
    }

    pub fn insertEdge(self: GraphIndex, from_id: u64, to_id: u64, etype: []const u8) Error!void {
        return self.insertEdgeFn(self.ctx, from_id, to_id, etype);
    }

    pub fn neighbors(self: GraphIndex, node_id: u64, etype: []const u8, allocator: std.mem.Allocator) Error![]u64 {
        return self.neighborsFn(self.ctx, node_id, etype, allocator);
    }

    pub fn walk(self: GraphIndex, start_id: u64, max_depth: u32, etype: []const u8, allocator: std.mem.Allocator) Error![]GraphHit {
        return self.walkFn(self.ctx, start_id, max_depth, etype, allocator);
    }
};

test {
    std.testing.refAllDecls(@This());
}
