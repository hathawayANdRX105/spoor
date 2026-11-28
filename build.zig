//! 构建入口。
//!
//! 分层（单向依赖）：
//!   工具链/目标 → 原生依赖（SQLite 静态库）→ 核心库模块 → CLI → 安装/运行 → 测试目标。
//! 上层只依赖下层；SQLite 只编译一次，由所有产物复用。

const std = @import("std");

pub fn build(b: *std.Build) void {
    // ---------------------------------------------------------------------
    // 1. 工具链与目标
    // ---------------------------------------------------------------------
    // 默认 musl 静态链接，部署简单。
    const target = b.standardTargetOptions(.{
        .default_target = .{ .abi = .musl },
    });
    const optimize = b.standardOptimizeOption(.{});

    // ---------------------------------------------------------------------
    // 2. 原生依赖：SQLite 只编译一次
    // ---------------------------------------------------------------------
    // 作为静态库供库模块、lib 测试、exe 测试和安装产物复用，避免每个
    // 构建产物重复编译约 20 万行 sqlite3.c。
    const sqlite_lib = b.addLibrary(.{
        .name = "spoor_sqlite",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    sqlite_lib.root_module.addIncludePath(b.path("vendor"));
    sqlite_lib.root_module.addCSourceFile(.{
        .file = b.path("vendor/sqlite3.c"),
        .flags = &.{ "-std=c99", "-DSQLITE_ENABLE_FTS5", "-DSQLITE_DQS=0" },
    });
    sqlite_lib.root_module.addCSourceFile(.{
        .file = b.path("vendor/workaround.c"),
        .flags = &.{"-std=c99"},
    });

    // ---------------------------------------------------------------------
    // 3. 核心库模块
    // ---------------------------------------------------------------------
    // self-import 让库内部文件可以用 @import("spoor") 引用根模块。
    const mod = b.addModule("spoor", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("spoor", mod);
    mod.linkLibrary(sqlite_lib);
    mod.link_libc = true;

    // ---------------------------------------------------------------------
    // 4. CLI 可执行文件
    // ---------------------------------------------------------------------
    const exe = b.addExecutable(.{
        .name = "spoor",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "spoor", .module = mod },
            },
        }),
    });

    // ---------------------------------------------------------------------
    // 5. 安装与运行
    // ---------------------------------------------------------------------
    b.installArtifact(exe);

    const run_step = b.step("run", "运行 CLI");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());

    // ---------------------------------------------------------------------
    // 6. 测试目标
    // ---------------------------------------------------------------------
    // lib 测试覆盖库内部；exe 测试覆盖 CLI 子进程黄金测试。
    const mod_tests = b.addTest(.{ .root_module = mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    // CLI 黄金测试会启动真实二进制，先确保它已安装到 zig-out/bin。
    run_exe_tests.step.dependOn(b.getInstallStep());

    // 本地统一入口：一次跑完 lib + exe。
    const test_step = b.step("test", "运行全部测试");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    // CI 矩阵入口：lib 与 exe 分两个 job 并行，缩短墙钟时间。
    const test_lib_step = b.step("test-lib", "运行库测试");
    test_lib_step.dependOn(&run_mod_tests.step);
    const test_exe_step = b.step("test-exe", "运行 CLI 黄金测试");
    test_exe_step.dependOn(&run_exe_tests.step);
}
