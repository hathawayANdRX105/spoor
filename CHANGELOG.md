# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/),
and this project uses [Semantic Versioning](https://semver.org/). During `0.x`,
incompatible changes may occur and are recorded under `Breaking Changes`.

## [0.8.1] - 2026-11-28

Initial version is computed from full commit history: 8 `feat` + 1 `fix` + 0 `perf`.

### Added

- 时间/事件增量记忆模型：事实、事件、标签、边的双时间版本与稳定 id。
- 事实图横向扩散：有界 BFS、边版本、auto 边对账与撤回后复活。
- 多标签并发查询：按 coverage、强度、时间稳定排序，带预算与截断标记。
- 二维事实地图：标签区域 × 时间桶密度、稳定区域坐标、峰值概览与 cell 下钻。
- 增量重算：脏事实/事件/区域闭包、地形密度重算、全量重建路径。
- 小说领域扩展：叙事顺序、角色知识、阵营归属、互斥值冲突检测。
- temporal 适配：`fact_chunk` 映射、`hard_filter`、`boost_only` 检索臂。
- CLI 增删改查：`event`、`fact`、`tag`、`edge`、`multi`、`incremental`、`terrain`、`novel`、`temporal`。
- CLI golden 测试：真实子进程断言 JSON、退出码、错误码与旧式问答兼容。
- GitHub Actions：lib 测试与 CLI 黄金测试并行、Zig 构建缓存、SQLite 静态库复用。

### Changed

- CLI 错误输出统一为“中文描述 + 英文错误码”，便于人读且保留可脚本化的错误码。
- 错误输出不再暴露底层 SQLite 细节；缺少参数、时间窗、撤回状态等改为明确中文提示。

### Fixed

- 修复事实图、标签、增量与 temporal 边界问题：重复边身份返回 `Conflict`、撤回后错误码不再误报 `NotFound`、共享事实不会被事件级撤回误删。
- 修复 CLI 与检索链路的资源所有权/泄漏路径：`multi_tag.top_k` 释放长度不一致、judge hit id 所有权等导致的内存安全问题。
