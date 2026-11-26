//! spoor — 简化 RAG 与调查任务 harness 的库入口（facade）。
//!
//! 分层（单向依赖）：
//!   cli → harness → retrieve → store
//!              ↳ websearch ↗
//!
//! store/ 是唯一 commit point（SQLite 真值 + 派生索引），
//! retrieve/ 做多臂检索与融合，harness/ 编排调查，eval/ 评测。
//!
//! 派生索引（vector / graph）经 store/index.zig 能力面暴露给 retrieve，
//! 上层不依赖具体实现——换 ANN / 图库只改 store/ 内的注入点。

pub const version = "0.1.0";

pub const store = @import("store/store.zig");
pub const retrieve = @import("retrieve/retrieve.zig");
pub const websearch = @import("websearch/websearch.zig");
pub const harness = @import("harness/harness.zig");
pub const eval = @import("eval/eval.zig");
pub const judge_mod = @import("judge/judge.zig");

test "facade re-exports every layer" {
    _ = store;
    _ = retrieve;
    _ = websearch;
    _ = harness;
    _ = eval;
    _ = judge_mod;
}
