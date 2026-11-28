//! 混合检索：单轮编排「三臂 → RRF 融合 → judge rerank」。
//! harness 的多步循环只负责轮次控制，单轮内的检索编排下沉到这里。
//!
//! 两个派生索引臂（vector / graph）经 store/index.zig 能力面注入，
//! 本文件不关心后端实现。

const std = @import("std");
const spoor = @import("spoor");

/// 单轮混合检索的输入。
pub const Query = struct {
    /// 查询文本。
    text: []const u8,
    /// 图扩展的种子（通常是上一轮首个命中；0 = 不做图扩展）。
    graph_seed: u64 = 0,
    /// 图扩展的边类型（空 = 默认 links）。
    edge_type: []const u8 = "links",
    /// 图扩展跳数。
    graph_depth: u32 = 1,
    /// 向量检索用（空 = 不走向量臂）。
    query_embedding: ?[]align(1) const f32 = null,
    /// 可选 temporal 臂；不设置时 P1–P5 检索行为不变。
    temporal: ?spoor.store.temporal_adapter.TemporalQuery = null,
};

/// 单轮混合检索的产出。
pub const Result = struct {
    /// 融合 + rerank 后的 chunk id（降序）。
    chunk_ids: []const u64,
    /// judge 是否降级（失败/禁用 → 保留融合顺序）。
    judge_degraded: bool,
    /// 是否走了 judge rerank。
    judge_used: bool,
    /// boost_only 模式下命中 temporal 臂的 chunk id；由调用方释放（用 freeResult）。
    temporal_hits: []const u64 = &.{},
};

/// 释放 hybridSearch 返回的两个 slice（未使用 temporal 时 temporal_hits 为空切片）。
pub fn freeResult(allocator: std.mem.Allocator, result: Result) void {
    allocator.free(result.chunk_ids);
    if (result.temporal_hits.len > 0) allocator.free(result.temporal_hits);
}

/// 注入的检索索引（能力面）。
pub const Indexes = struct {
    vector: spoor.store.index.VectorIndex,
    graph: spoor.store.index.GraphIndex,
};

/// 单轮混合检索：lexical + vector + graph 三臂 → RRF → judge rerank。
pub fn hybridSearch(
    db: *spoor.store.Database,
    indexes: Indexes,
    allocator: std.mem.Allocator,
    io: std.Io,
    judge_config: spoor.judge_mod.Config,
    query: Query,
    top_k: usize,
) !Result {
    const temporal = query.temporal;
    if (temporal != null) try spoor.store.temporal_adapter.migrate(db);
    const hard_filter = temporal != null and temporal.?.mode == .hard_filter;

    // --- 词法臂（FTS5 BM25）---
    var lexical_ids = try spoor.retrieve.arms.lexical.search(db, query.text, allocator);
    defer allocator.free(lexical_ids);
    if (hard_filter) {
        const kept = try spoor.store.temporal_adapter.filterChunksByTemporalQuery(db, lexical_ids, temporal.?, allocator);
        allocator.free(lexical_ids);
        lexical_ids = kept;
    }

    // --- 向量臂（可选）---
    // hard_filter 必须取回全部向量候选，资格过滤后才能按 top_k 截断；
    // 固定倍数的 over-fetch 只是概率性缓解，不保证正确性。
    const vector_budget = if (hard_filter) std.math.maxInt(usize) else top_k;
    var vector_ids = if (query.query_embedding) |emb|
        try spoor.retrieve.arms.vector.search(indexes.vector, emb, vector_budget, allocator)
    else
        try allocator.alloc(u64, 0);
    defer allocator.free(vector_ids);
    if (hard_filter) {
        const kept = try spoor.store.temporal_adapter.filterChunksByTemporalQuery(db, vector_ids, temporal.?, allocator);
        allocator.free(vector_ids);
        vector_ids = kept;
        if (vector_ids.len > top_k) vector_ids = try allocator.realloc(vector_ids, top_k);
    }

    // --- 图臂（可选，从 seed 扩展）---
    var graph_ids = if (query.graph_seed != 0)
        try spoor.retrieve.arms.graph.search(indexes.graph, query.graph_seed, query.edge_type, query.graph_depth, allocator)
    else
        try allocator.alloc(u64, 0);
    defer allocator.free(graph_ids);
    if (hard_filter and graph_ids.len > 0) {
        const kept = try spoor.store.temporal_adapter.filterChunksByTemporalQuery(db, graph_ids, temporal.?, allocator);
        allocator.free(graph_ids);
        graph_ids = kept;
    }

    // --- temporal 臂（可选）---
    const temporal_ids = if (temporal) |tc|
        try spoor.retrieve.arms.temporal.search(db, tc, allocator)
    else
        try allocator.alloc(u64, 0);
    defer allocator.free(temporal_ids);

    // --- RRF 融合（lexical + vector + graph + temporal）---
    var ranked_buf: [4][]const u64 = undefined;
    var ranked_len: usize = 0;
    ranked_buf[ranked_len] = lexical_ids;
    ranked_len += 1;
    ranked_buf[ranked_len] = vector_ids;
    ranked_len += 1;
    ranked_buf[ranked_len] = graph_ids;
    ranked_len += 1;
    if (temporal != null) {
        ranked_buf[ranked_len] = temporal_ids;
        ranked_len += 1;
    }
    const fused_all = try spoor.retrieve.fusion.reciprocalRankFusion(allocator, ranked_buf[0..ranked_len], 60);
    defer allocator.free(fused_all);

    const n = @min(top_k, fused_all.len);
    const fused_final = try allocator.dupe(u64, fused_all[0..n]);
    errdefer allocator.free(fused_final);

    var temporal_hits: []const u64 = &.{};
    var handed_off = false;
    defer if (!handed_off and temporal_hits.len > 0) allocator.free(temporal_hits);
    if (temporal != null and temporal.?.mode == .boost_only) {
        var hits_list: std.ArrayList(u64) = .empty;
        errdefer hits_list.deinit(allocator);
        for (fused_final) |id| {
            var hit = false;
            for (temporal_ids) |tid| if (tid == id) { hit = true; break; };
            if (hit) try hits_list.append(allocator, id);
        }
        temporal_hits = try hits_list.toOwnedSlice(allocator);
    }
    if (fused_final.len == 0) {
        handed_off = true;
        return .{ .chunk_ids = fused_final, .judge_degraded = false, .judge_used = false, .temporal_hits = temporal_hits };
    }

    // --- judge rerank ---
    const judge_on = spoor.judge_mod.isEnabled(judge_config);
    if (!judge_on) {
        handed_off = true;
        return .{ .chunk_ids = fused_final, .judge_degraded = false, .judge_used = false, .temporal_hits = temporal_hits };
    }

    var candidates = try allocator.alloc(spoor.judge_mod.Candidate, fused_final.len);
    defer allocator.free(candidates);
    var owned_ids: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_ids.items) |s| allocator.free(s);
        owned_ids.deinit(allocator);
    }

    for (fused_final, 0..) |id, i| {
        var text_buf: []u8 = undefined;
        if (try spoor.store.truth.selectChunk(db, allocator, id)) |chunk| {
            defer allocator.free(chunk.text);
            text_buf = try allocator.dupe(u8, chunk.text);
        } else {
            text_buf = try allocator.dupe(u8, "");
        }
        var id_buf: [32]u8 = undefined;
        const id_str = try std.fmt.bufPrint(&id_buf, "chunk_{d}", .{id});
        const owned_id = try allocator.dupe(u8, id_str);
        errdefer allocator.free(owned_id);
        try owned_ids.append(allocator, owned_id);
        candidates[i] = .{ .id = owned_id, .text = text_buf };
        defer allocator.free(text_buf);
    }

    const hits = spoor.judge_mod.rerank(allocator, io, judge_config, query.text, candidates) catch {
        handed_off = true;
        return .{ .chunk_ids = fused_final, .judge_degraded = true, .judge_used = false, .temporal_hits = temporal_hits };
    };
    defer {
        for (hits) |h| allocator.free(h.id);
        allocator.free(hits);
    }

    if (spoor.judge_mod.isNearZeroMiss(hits)) {
        // 整列 near-zero → 视为 miss：清空结果
        allocator.free(fused_final);
        if (temporal_hits.len > 0) allocator.free(temporal_hits);
        temporal_hits = &.{};
        handed_off = true;
        return .{ .chunk_ids = &.{}, .judge_degraded = false, .judge_used = true, .temporal_hits = temporal_hits };
    }

    // 按 judge 顺序重排 fused_final（chunk_<id> 匹配 hits[].id）
    var reordered = try allocator.alloc(u64, fused_final.len);
    errdefer allocator.free(reordered);
    var pos: usize = 0;
    for (hits) |h| {
        // 从 h.id 提取 chunk_id
        if (!std.mem.startsWith(u8, h.id, "chunk_")) continue;
        const id = std.fmt.parseInt(u64, h.id["chunk_".len..], 10) catch continue;
        for (fused_final) |fid| {
            if (fid == id) {
                reordered[pos] = fid;
                pos += 1;
                break;
            }
        }
    }
    // hits 未覆盖的 id（理论上都有）补在后面
    for (fused_final) |fid| {
        if (pos >= reordered.len) break;
        var found = false;
        for (reordered[0..pos]) |rid| {
            if (rid == fid) found = true;
        }
        if (!found) {
            reordered[pos] = fid;
            pos += 1;
        }
    }
    allocator.free(fused_final);
    handed_off = true;
    return .{ .chunk_ids = reordered[0..pos], .judge_degraded = false, .judge_used = true, .temporal_hits = temporal_hits };
}

test "hybridSearch lexical arm with no judge" {
    const allocator = std.testing.allocator;
    var db = try @import("spoor").store.sqlite.openMemory();
    defer db.deinit();
    try @import("spoor").store.truth.migrate(&db);
    try @import("spoor").store.fts.migrate(&db);
    const doc = try @import("spoor").store.truth.insertDocument(&db, "d1");
    _ = try @import("spoor").store.truth.insertChunk(&db, doc, "transformer architecture");
    _ = try @import("spoor").store.truth.insertChunk(&db, doc, "log structured merge trees");

    var idxs = @import("spoor").store.Indexes.init(&db);
    const r = try hybridSearch(&db, .{
        .vector = idxs.vectorIndex(),
        .graph = idxs.graphIndex(),
    }, allocator, undefined_io, .{}, .{ .text = "transformer" }, 5);
    defer allocator.free(r.chunk_ids);
    try std.testing.expect(r.chunk_ids.len >= 1);
    try std.testing.expect(!r.judge_degraded);
    try std.testing.expect(!r.judge_used);
}

test "hybridSearch temporal arm: boost_only keeps others, hard_filter drops unqualified chunks" {
    const allocator = std.testing.allocator;
    var db = try @import("spoor").store.sqlite.openMemory();
    defer db.deinit();
    const store = @import("spoor").store;
    try store.truth.migrate(&db);
    try store.fts.migrate(&db);
    try store.temporal_adapter.migrate(&db);
    const doc = try store.truth.insertDocument(&db, "d");
    const c1 = try store.truth.insertChunk(&db, doc, "hero enters the tower");
    _ = try store.truth.insertChunk(&db, doc, "hero leaves the cave");
    const f1 = try store.truth.createFact(&db, .{ .subject = "hero", .relation = "at", .object = "tower", .valid_from = 10 }, 1);
    try store.temporal_adapter.linkFactChunk(&db, f1, c1);

    var idxs = store.Indexes.init(&db);
    const indexes: Indexes = .{ .vector = idxs.vectorIndex(), .graph = idxs.graphIndex() };
    const boosted = try hybridSearch(&db, indexes, allocator, undefined_io, .{}, .{
        .text = "hero",
        .temporal = .{ .subject = "hero", .scope = .{ .valid_at = 15 }, .mode = .boost_only },
    }, 10);
    defer freeResult(allocator, boosted);
    try std.testing.expect(boosted.chunk_ids.len >= 2);
    try std.testing.expectEqual(@as(usize, 1), boosted.temporal_hits.len);
    try std.testing.expectEqual(c1, boosted.temporal_hits[0]);

    const filtered = try hybridSearch(&db, indexes, allocator, undefined_io, .{}, .{
        .text = "hero",
        .temporal = .{ .subject = "hero", .scope = .{ .valid_at = 15 }, .mode = .hard_filter },
    }, 10);
    defer freeResult(allocator, filtered);
    try std.testing.expectEqual(@as(usize, 1), filtered.chunk_ids.len);
    try std.testing.expectEqual(c1, filtered.chunk_ids[0]);
}

const undefined_io: std.Io = undefined;
