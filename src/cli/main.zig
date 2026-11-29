const std = @import("std");
const spoor = @import("spoor");
const truth = spoor.store.truth;
const fact_graph = spoor.store.fact_graph;
const multi_tag = spoor.store.multi_tag;
const incremental = spoor.store.incremental;
const terrain = spoor.store.terrain;
const domain = spoor.store.domain;
const temporal_adapter = spoor.store.temporal_adapter;

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        reportError(init.io, err) catch {};
        std.process.exit(1);
    };
}

const default_db_path = ".spoor/spoor.db";

fn run(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len < 2) {
        try printHelp(init.io);
        return;
    }

    // 显式帮助/版本入口；避免把 --help 当成数据库路径。
    if (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "help")) {
        try printHelp(init.io);
        return;
    }
    if (std.mem.eql(u8, args[1], "--version")) {
        var buffer: [256]u8 = undefined;
        var writer = std.Io.File.stdout().writer(init.io, &buffer);
        try writer.interface.print("spoor {s}\n", .{spoor.version});
        try writer.interface.flush();
        return;
    }

    // 项目优先：不带 db 路径时使用当前目录下的 .spoor/spoor.db。
    if (std.mem.eql(u8, args[1], "seed")) {
        var db = if (args.len >= 3)
            try spoor.store.openDatabase(allocator, args[2])
        else
            try openDefaultDatabase(allocator, init.io);
        defer db.deinit();
        try seed(&db, init.io);
        return;
    }

    if (std.mem.eql(u8, args[1], "ask")) {
        if (args.len < 3) return error.MissingQuestion;
        const question = try std.mem.join(allocator, " ", args[2..]);
        defer allocator.free(question);
        var db = try openDefaultDatabase(allocator, init.io);
        defer db.deinit();
        try ask(&db, question, init);
        return;
    }

    if (isResource(args[1])) {
        if (args.len < 3) return error.MissingVerb;
        var db = try openDefaultDatabase(allocator, init.io);
        defer db.deinit();
        return runResource(&db, args[1], args[2], args[3..], allocator, init.io);
    }

    if (args.len < 3) {
        var db = try spoor.store.openDatabase(allocator, args[1]);
        defer db.deinit();
        var buffer: [4096]u8 = undefined;
        var writer = std.Io.File.stdout().writer(init.io, &buffer);
        try writer.interface.print("spoor: opened {s}（无问题，退出）\n", .{args[1]});
        try writer.interface.flush();
        return;
    }

    const path = args[1];
    if (std.mem.eql(u8, args[2], "ask")) {
        if (args.len < 4) return error.MissingQuestion;
        const question = try std.mem.join(allocator, " ", args[3..]);
        defer allocator.free(question);
        var db = try spoor.store.openDatabase(allocator, path);
        defer db.deinit();
        try ask(&db, question, init);
        return;
    }

    if (isResource(args[2])) {
        if (args.len < 4) return error.MissingVerb;
        var db = try spoor.store.openDatabase(allocator, path);
        defer db.deinit();
        return runResource(&db, args[2], args[3], args[4..], allocator, init.io);
    }

    // 兼容 `spoor <db> <问题>` 形式，仍然走 ask 路径。
    var db = try spoor.store.openDatabase(allocator, path);
    defer db.deinit();
    try ask(&db, args[2], init);
}

fn openDefaultDatabase(allocator: std.mem.Allocator, io: std.Io) !spoor.store.Database {
    try std.Io.Dir.cwd().createDirPath(io, ".spoor");
    return try spoor.store.openDatabase(allocator, default_db_path);
}

fn runResource(
    db: *spoor.store.Database,
    resource: []const u8,
    verb: []const u8,
    args: []const []const u8,
    allocator: std.mem.Allocator,
    io: std.Io,
) !void {
    if (std.mem.eql(u8, resource, "event")) return runEvent(db, verb, args, allocator, io);
    if (std.mem.eql(u8, resource, "fact")) return runFact(db, verb, args, allocator, io);
    if (std.mem.eql(u8, resource, "tag")) return runTag(db, verb, args, allocator, io);
    if (std.mem.eql(u8, resource, "edge")) return runEdge(db, verb, args, allocator, io);
    if (std.mem.eql(u8, resource, "multi")) return runMulti(db, verb, args, allocator, io);
    if (std.mem.eql(u8, resource, "incremental")) return runIncremental(db, verb, args, allocator, io);
    if (std.mem.eql(u8, resource, "terrain")) return runTerrain(db, verb, args, allocator, io);
    if (std.mem.eql(u8, resource, "novel")) return runNovel(db, verb, args, allocator, io);
    if (std.mem.eql(u8, resource, "temporal")) return runTemporal(db, verb, args, allocator, io);
    return error.UnknownVerb;
}

fn ask(db: *spoor.store.Database, question: []const u8, init: std.process.Init) !void {
    if (question.len == 0) return error.MissingQuestion;
    var indexes = spoor.store.Indexes.init(db);
    const report = try spoor.harness.agent.investigate(db, &indexes, question, init.gpa, init.io, init.environ_map);
    defer {
        for (report.rounds) |*round| {
            init.gpa.free(round.query);
            init.gpa.free(round.chunk_ids);
        }
        init.gpa.free(report.rounds);
    }

    var buffer: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    try writer.interface.print("调查报告：{d} 轮，judge 降级={s}，web 结果 {d} 条\n", .{
        report.rounds.len,
        if (report.judge_degraded) "是" else "否",
        report.web_count,
    });
    writer.interface.flush() catch {};
}

fn runEvent(db: *spoor.store.Database, verb: []const u8, args: []const []const u8, allocator: std.mem.Allocator, io: std.Io) !void {
    if (std.mem.eql(u8, verb, "create")) {
        const values = &.{ "--content", "--kind", "--occurred-at", "--source-ref" };
        try validateOptions(args, values, &.{});
        try requirePositionals(args, values, &.{}, 0);
        const content = (try optionValue(args, "--content")) orelse return error.MissingContent;
        const kind = (try optionValue(args, "--kind")) orelse "observation";
        const occurred_at = try optionalInt(i64, args, "--occurred-at");
        const source_ref = try optionValue(args, "--source-ref");
        const event_id = try truth.insertEvent(db, .{ .occurred_at = occurred_at, .kind = kind, .content = content, .source_ref = source_ref }, recordedAt(io));
        return emitJson(io, allocator, .{ .event_id = event_id });
    }

    if (std.mem.eql(u8, verb, "show")) {
        const values = &.{"--known-at"};
        const flags = &.{"--include-retracted"};
        try validateOptions(args, values, flags);
        try requirePositionals(args, values, flags, 1);
        const event_id = try positionalInt(u64, args, 0, values, flags);
        const scope: truth.TemporalScope = .{ .known_at = try optionalInt(i64, args, "--known-at") };
        var version = (try truth.getEvent(db, event_id, scope, hasFlag(args, "--include-retracted"), allocator)) orelse return error.EventNotFound;
        defer freeEventVersion(allocator, &version);
        return emitJson(io, allocator, version);
    }

    if (std.mem.eql(u8, verb, "list")) {
        const values = &.{ "--known-at", "--limit" };
        const flags = &.{"--include-retracted"};
        try validateOptions(args, values, flags);
        try requirePositionals(args, values, flags, 0);
        const scope: truth.TemporalScope = .{ .known_at = try optionalInt(i64, args, "--known-at") };
        const include_retracted = hasFlag(args, "--include-retracted");
        const versions = try truth.listEvents(db, scope, include_retracted, allocator);
        defer truth.freeEventVersions(allocator, versions);
        const limit = (try optionalInt(usize, args, "--limit")) orelse versions.len;
        return emitJson(io, allocator, versions[0..@min(limit, versions.len)]);
    }

    if (std.mem.eql(u8, verb, "revise")) {
        const values = &.{ "--content", "--kind", "--occurred-at", "--source-ref" };
        try validateOptions(args, values, &.{});
        try requirePositionals(args, values, &.{}, 1);
        const event_id = try positionalInt(u64, args, 0, values, &.{});
        const old = (try truth.getEvent(db, event_id, .{}, true, allocator)) orelse return error.EventNotFound;
        defer freeEventVersion(allocator, @constCast(&old));
        const content = (try optionValue(args, "--content")) orelse old.content;
        const kind = (try optionValue(args, "--kind")) orelse old.kind;
        const occurred_at = (try optionalInt(i64, args, "--occurred-at")) orelse old.occurred_at;
        const source_ref = (try optionValue(args, "--source-ref")) orelse old.source_ref;
        if (!hasOption(args, "--content") and !hasOption(args, "--kind") and
            !hasOption(args, "--occurred-at") and !hasOption(args, "--source-ref")) return error.NoChangesSpecified;
        const version_id = try truth.reviseEvent(db, event_id, .{ .occurred_at = occurred_at, .kind = kind, .content = content, .source_ref = source_ref }, try recordedAfter(io, old.tx_from));
        return emitJson(io, allocator, .{ .event_id = event_id, .version_id = version_id });
    }

    if (std.mem.eql(u8, verb, "retract")) {
        const no_values = &.{};
        try validateOptions(args, no_values, &.{});
        try requirePositionals(args, no_values, &.{}, 1);
        const event_id = try positionalInt(u64, args, 0, no_values, &.{});
        const old = (try truth.getEvent(db, event_id, .{}, true, allocator)) orelse return error.EventNotFound;
        defer freeEventVersion(allocator, @constCast(&old));
        const version_id = try truth.retractEvent(db, event_id, try recordedAfter(io, old.tx_from));
        return emitJson(io, allocator, .{ .event_id = event_id, .version_id = version_id, .retracted = true });
    }

    if (std.mem.eql(u8, verb, "retract-version")) {
        const no_values = &.{};
        try validateOptions(args, no_values, &.{});
        try requirePositionals(args, no_values, &.{}, 1);
        const version_id = try positionalInt(u64, args, 0, no_values, &.{});
        const new_version = try truth.retractEventVersion(db, version_id, recordedAt(io));
        return emitJson(io, allocator, .{ .event_version_id = version_id, .version_id = new_version, .retracted = true });
    }

    if (std.mem.eql(u8, verb, "retract-fact")) {
        const values = &.{"--source-key"};
        try validateOptions(args, values, &.{});
        try requirePositionals(args, values, &.{}, 1);
        const event_id = try positionalInt(u64, args, 0, values, &.{});
        const source_key = (try optionValue(args, "--source-key")) orelse return error.MissingSourceKey;
        var event = (try truth.getEvent(db, event_id, .{}, false, allocator)) orelse return error.EventNotFound;
        defer freeEventVersion(allocator, @constCast(&event));
        const result = try truth.retractEventFact(db, event.version_id, source_key, recordedAt(io));
        return emitJson(io, allocator, .{ .event_id = event_id, .source_key = source_key, .fact_id = result.fact_id, .fact_retracted = result.fact_retracted, .retracted = true });
    }

    if (std.mem.eql(u8, verb, "link-fact")) {
        const values = &.{"--source-key"};
        try validateOptions(args, values, &.{});
        try requirePositionals(args, values, &.{}, 2);
        const event_id = try positionalInt(u64, args, 0, values, &.{});
        const fact_id = try positionalInt(u64, args, 1, values, &.{});
        const source_key = (try optionValue(args, "--source-key")) orelse return error.MissingSourceKey;
        if ((try truth.getFact(db, fact_id)) == null) return error.FactNotFound;
        var event = (try truth.getEvent(db, event_id, .{}, false, allocator)) orelse return error.EventNotFound;
        defer freeEventVersion(allocator, @constCast(&event));
        try truth.linkEventFact(db, event.version_id, source_key, fact_id);
        return emitJson(io, allocator, .{ .event_id = event_id, .event_version_id = event.version_id, .source_key = source_key, .fact_id = fact_id });
    }

    return error.UnknownVerb;
}

fn runFact(db: *spoor.store.Database, verb: []const u8, args: []const []const u8, allocator: std.mem.Allocator, io: std.Io) !void {
    if (std.mem.eql(u8, verb, "create")) {
        const values = &.{ "--subject", "--relation", "--object", "--valid-from", "--valid-to", "--confidence" };
        try validateOptions(args, values, &.{});
        try requirePositionals(args, values, &.{}, 0);
        const subject = (try optionValue(args, "--subject")) orelse return error.MissingSubject;
        const relation = (try optionValue(args, "--relation")) orelse return error.MissingRelation;
        const object = (try optionValue(args, "--object")) orelse return error.MissingObject;
        const fact_id = try truth.createFact(db, .{
            .subject = subject,
            .relation = relation,
            .object = object,
            .valid_from = try optionalInt(i64, args, "--valid-from"),
            .valid_to = try optionalInt(i64, args, "--valid-to"),
            .confidence = (try optionalFloat(args, "--confidence")) orelse 1.0,
        }, recordedAt(io));
        return emitJson(io, allocator, .{ .fact_id = fact_id });
    }

    if (std.mem.eql(u8, verb, "versions")) {
        const no_values = &.{};
        try validateOptions(args, no_values, &.{});
        try requirePositionals(args, no_values, &.{}, 1);
        const fact_id = try positionalInt(u64, args, 0, no_values, &.{});
        const versions = try truth.listFactVersions(db, fact_id, allocator);
        defer {
            for (versions) |*version| truth.freeFactVersion(allocator, version);
            allocator.free(versions);
        }
        return emitJson(io, allocator, versions);
    }

    if (std.mem.eql(u8, verb, "show")) {
        const values = &.{ "--valid-at", "--known-at" };
        const flags = &.{"--include-retracted"};
        try validateOptions(args, values, flags);
        try requirePositionals(args, values, flags, 1);
        const fact_id = try positionalInt(u64, args, 0, values, flags);
        if ((try truth.getFact(db, fact_id)) == null) return error.FactNotFound;
        const scope: truth.TemporalScope = .{ .valid_at = try optionalInt(i64, args, "--valid-at"), .known_at = try optionalInt(i64, args, "--known-at") };
        var version = (try truth.getFactVersion(db, fact_id, scope, hasFlag(args, "--include-retracted"), allocator)) orelse return error.FactVersionNotFound;
        defer truth.freeFactVersion(allocator, &version);
        return emitJson(io, allocator, .{ .fact_id = fact_id, .version = version });
    }

    if (std.mem.eql(u8, verb, "list")) {
        const values = &.{ "--tag", "--subject", "--relation", "--valid-at", "--known-at", "--limit" };
        const flags = &.{"--include-retracted"};
        try validateOptions(args, values, flags);
        try requirePositionals(args, values, flags, 0);
        const views = try truth.listFacts(db, .{
            .scope = .{ .valid_at = try optionalInt(i64, args, "--valid-at"), .known_at = try optionalInt(i64, args, "--known-at") },
            .subject = try optionValue(args, "--subject"),
            .relation = try optionValue(args, "--relation"),
            .tag_id = try optionalInt(u64, args, "--tag"),
            .include_retracted = hasFlag(args, "--include-retracted"),
            .limit = (try optionalInt(usize, args, "--limit")) orelse 200,
        }, allocator);
        defer truth.freeFactViews(allocator, views);
        return emitJson(io, allocator, views);
    }

    if (std.mem.eql(u8, verb, "correct")) {
        const values = &.{ "--subject", "--relation", "--object", "--valid-from", "--valid-to", "--confidence" };
        try validateOptions(args, values, &.{});
        try requirePositionals(args, values, &.{}, 1);
        const fact_id = try positionalInt(u64, args, 0, values, &.{});
        if (!hasOption(args, "--subject") and !hasOption(args, "--relation") and
            !hasOption(args, "--object") and !hasOption(args, "--valid-from") and
            !hasOption(args, "--valid-to") and !hasOption(args, "--confidence")) return error.NoChangesSpecified;
        const old = (try truth.getFactVersion(db, fact_id, .{}, true, allocator)) orelse return error.FactNotFound;
        defer {
            var owned = old;
            truth.freeFactVersion(allocator, &owned);
        }
        const version_id = try truth.correctFact(db, fact_id, .{
            .subject = (try optionValue(args, "--subject")) orelse old.subject,
            .relation = (try optionValue(args, "--relation")) orelse old.relation,
            .object = (try optionValue(args, "--object")) orelse old.object,
            .valid_from = (try optionalInt(i64, args, "--valid-from")) orelse old.valid_from,
            .valid_to = (try optionalInt(i64, args, "--valid-to")) orelse old.valid_to,
            .confidence = (try optionalFloat(args, "--confidence")) orelse old.confidence,
        }, try recordedAfter(io, old.tx_from));
        return emitJson(io, allocator, .{ .fact_id = fact_id, .version_id = version_id });
    }

    if (std.mem.eql(u8, verb, "end")) {
        const values = &.{"--valid-to"};
        try validateOptions(args, values, &.{});
        try requirePositionals(args, values, &.{}, 1);
        const fact_id = try positionalInt(u64, args, 0, values, &.{});
        const valid_to = (try optionalInt(i64, args, "--valid-to")) orelse return error.MissingValidTo;
        const old = (try truth.getFactVersion(db, fact_id, .{}, true, allocator)) orelse return error.FactNotFound;
        defer {
            var owned = old;
            truth.freeFactVersion(allocator, &owned);
        }
        const version_id = try truth.endFact(db, fact_id, valid_to, try recordedAfter(io, old.tx_from));
        return emitJson(io, allocator, .{ .fact_id = fact_id, .version_id = version_id, .valid_to = valid_to });
    }

    if (std.mem.eql(u8, verb, "retract") or std.mem.eql(u8, verb, "delete")) {
        const no_values = &.{};
        try validateOptions(args, no_values, &.{});
        try requirePositionals(args, no_values, &.{}, 1);
        const fact_id = try positionalInt(u64, args, 0, no_values, &.{});
        const old = (try truth.getFactVersion(db, fact_id, .{}, true, allocator)) orelse return error.FactNotFound;
        defer {
            var owned = old;
            truth.freeFactVersion(allocator, &owned);
        }
        const version_id = try truth.retractFact(db, fact_id, try recordedAfter(io, old.tx_from));
        return emitJson(io, allocator, .{ .fact_id = fact_id, .version_id = version_id, .retracted = true });
    }

    if (std.mem.eql(u8, verb, "tag")) return runFactTag(db, args, allocator, io, false);
    if (std.mem.eql(u8, verb, "untag")) return runFactTag(db, args, allocator, io, true);
    return error.UnknownVerb;
}

fn runFactTag(db: *spoor.store.Database, args: []const []const u8, allocator: std.mem.Allocator, io: std.Io, remove: bool) !void {
    const values = &.{ "--source", "--weight" };
    try validateOptions(args, values, &.{});
    try requirePositionals(args, values, &.{}, 2);
    const fact_id = try positionalInt(u64, args, 0, values, &.{});
    const tag_id = try positionalInt(u64, args, 1, values, &.{});
    if ((try truth.getFact(db, fact_id)) == null) return error.FactNotFound;
    try ensureTagExists(db, allocator, tag_id);
    const source_text = (try optionValue(args, "--source")) orelse "manual";
    const source = std.meta.stringToEnum(truth.FactTagSource, source_text) orelse return error.InvalidTagSource;
    if (remove) {
        if ((try optionValue(args, "--weight")) != null) return error.InvalidArguments;
        if (source != .manual) return error.AutoUntagUnavailable;
        const removed = try truth.removeManualFactTag(db, fact_id, tag_id);
        return emitJson(io, allocator, .{ .fact_id = fact_id, .tag_id = tag_id, .removed = removed });
    }
    const weight = (try optionalFloat(args, "--weight")) orelse 1.0;
    const applied = try truth.setFactTagApplied(db, fact_id, tag_id, source, weight);
    return emitJson(io, allocator, .{ .fact_id = fact_id, .tag_id = tag_id, .source = source, .weight = weight, .applied = applied });
}

fn runTag(db: *spoor.store.Database, verb: []const u8, args: []const []const u8, allocator: std.mem.Allocator, io: std.Io) !void {
    if (std.mem.eql(u8, verb, "create")) {
        const values = &.{ "--label", "--description" };
        try validateOptions(args, values, &.{});
        try requirePositionals(args, values, &.{}, 0);
        const label = (try optionValue(args, "--label")) orelse return error.MissingLabel;
        const tag_id = try truth.createTag(db, .{ .label = label, .description = (try optionValue(args, "--description")) orelse "" });
        return emitJson(io, allocator, .{ .tag_id = tag_id });
    }

    if (std.mem.eql(u8, verb, "show")) {
        const no_values = &.{};
        try validateOptions(args, no_values, &.{});
        try requirePositionals(args, no_values, &.{}, 1);
        const tag_id = try positionalInt(u64, args, 0, no_values, &.{});
        const tag = (try truth.getTag(db, allocator, tag_id)) orelse return error.TagNotFound;
        defer freeTag(allocator, tag);
        return emitJson(io, allocator, tag);
    }

    if (std.mem.eql(u8, verb, "list")) {
        const values = &.{ "--text", "--limit" };
        const flags = &.{"--include-archived"};
        try validateOptions(args, values, flags);
        try requirePositionals(args, values, flags, 0);
        const tags = try truth.listTags(db, .{
            .text = try optionValue(args, "--text"),
            .include_archived = hasFlag(args, "--include-archived"),
            .limit = (try optionalInt(usize, args, "--limit")) orelse 100,
        }, allocator);
        defer truth.freeTags(allocator, tags);
        return emitJson(io, allocator, tags);
    }

    if (std.mem.eql(u8, verb, "update")) {
        const values = &.{ "--label", "--description" };
        try validateOptions(args, values, &.{});
        try requirePositionals(args, values, &.{}, 1);
        const tag_id = try positionalInt(u64, args, 0, values, &.{});
        try ensureTagExists(db, allocator, tag_id);
        const label = try optionValue(args, "--label");
        const description = try optionValue(args, "--description");
        if (label == null and description == null) return error.NoChangesSpecified;
        try truth.updateTag(db, tag_id, .{ .label = label, .description = description });
        return emitJson(io, allocator, .{ .tag_id = tag_id, .updated = true });
    }

    if (std.mem.eql(u8, verb, "archive")) {
        const no_values = &.{};
        try validateOptions(args, no_values, &.{});
        try requirePositionals(args, no_values, &.{}, 1);
        const tag_id = try positionalInt(u64, args, 0, no_values, &.{});
        try ensureTagExists(db, allocator, tag_id);
        try truth.archiveTag(db, tag_id);
        return emitJson(io, allocator, .{ .tag_id = tag_id, .archived = true });
    }

    if (std.mem.eql(u8, verb, "merge")) {
        const no_values = &.{};
        try validateOptions(args, no_values, &.{});
        try requirePositionals(args, no_values, &.{}, 2);
        const source_id = try positionalInt(u64, args, 0, no_values, &.{});
        const target_id = try positionalInt(u64, args, 1, no_values, &.{});
        try ensureTagExists(db, allocator, source_id);
        try ensureTagExists(db, allocator, target_id);
        try truth.mergeTags(db, source_id, target_id);
        return emitJson(io, allocator, .{ .source_tag_id = source_id, .target_tag_id = target_id, .merged = true });
    }

    if (std.mem.eql(u8, verb, "delete")) {
        const no_values = &.{};
        try validateOptions(args, no_values, &.{});
        try requirePositionals(args, no_values, &.{}, 1);
        const tag_id = try positionalInt(u64, args, 0, no_values, &.{});
        try ensureTagExists(db, allocator, tag_id);
        try truth.deleteUnusedTag(db, tag_id);
        return emitJson(io, allocator, .{ .tag_id = tag_id, .deleted = true });
    }

    return error.UnknownVerb;
}

fn runEdge(db: *spoor.store.Database, verb: []const u8, args: []const []const u8, allocator: std.mem.Allocator, io: std.Io) !void {
    if (std.mem.eql(u8, verb, "create")) {
        const values = &.{ "--from", "--to", "--kind", "--weight", "--valid-from", "--valid-to", "--source" };
        try validateOptions(args, values, &.{});
        try requirePositionals(args, values, &.{}, 0);
        const from_id = (try optionalInt(u64, args, "--from")) orelse return error.MissingFrom;
        const to_id = (try optionalInt(u64, args, "--to")) orelse return error.MissingTo;
        const kind_text = (try optionValue(args, "--kind")) orelse return error.MissingKind;
        const kind = std.meta.stringToEnum(fact_graph.EdgeKind, kind_text) orelse return error.InvalidEdgeKind;
        const source_text = (try optionValue(args, "--source")) orelse "manual";
        const source = std.meta.stringToEnum(fact_graph.EdgeSource, source_text) orelse return error.InvalidEdgeSource;
        const edge_id = try fact_graph.create(db, .{
            .from_id = from_id,
            .to_id = to_id,
            .kind = kind,
            .source = source,
            .weight = (try optionalFloat(args, "--weight")) orelse 1.0,
            .valid_from = try optionalInt(i64, args, "--valid-from"),
            .valid_to = try optionalInt(i64, args, "--valid-to"),
        }, recordedAt(io));
        return emitJson(io, allocator, .{ .edge_id = edge_id });
    }

    if (std.mem.eql(u8, verb, "show")) {
        const values = &.{ "--valid-at", "--known-at" };
        const flags = &.{"--include-retracted"};
        try validateOptions(args, values, flags);
        try requirePositionals(args, values, flags, 1);
        const edge_id = try positionalInt(u64, args, 0, values, flags);
        const scope: truth.TemporalScope = .{ .valid_at = try optionalInt(i64, args, "--valid-at"), .known_at = try optionalInt(i64, args, "--known-at") };
        const edge = (try fact_graph.get(db, edge_id, scope, hasFlag(args, "--include-retracted"), allocator)) orelse return error.EdgeNotFound;
        return emitJson(io, allocator, edge);
    }

    if (std.mem.eql(u8, verb, "list")) {
        const values = &.{ "--fact", "--kind", "--valid-at", "--known-at", "--limit" };
        const flags = &.{"--include-retracted"};
        try validateOptions(args, values, flags);
        try requirePositionals(args, values, flags, 0);
        const kind_text = try optionValue(args, "--kind");
        const kind = if (kind_text) |text| std.meta.stringToEnum(fact_graph.EdgeKind, text) orelse return error.InvalidEdgeKind else null;
        const edges = try fact_graph.list(db, .{
            .fact_id = try optionalInt(u64, args, "--fact"),
            .kind = kind,
            .scope = .{ .valid_at = try optionalInt(i64, args, "--valid-at"), .known_at = try optionalInt(i64, args, "--known-at") },
            .include_retracted = hasFlag(args, "--include-retracted"),
            .limit = (try optionalInt(usize, args, "--limit")) orelse 200,
        }, allocator);
        defer allocator.free(edges);
        return emitJson(io, allocator, edges);
    }

    if (std.mem.eql(u8, verb, "update")) {
        const values = &.{ "--weight", "--valid-from", "--valid-to" };
        try validateOptions(args, values, &.{});
        try requirePositionals(args, values, &.{}, 1);
        const edge_id = try positionalInt(u64, args, 0, values, &.{});
        const weight = try optionalFloat(args, "--weight");
        const valid_from = try optionalInt(i64, args, "--valid-from");
        const valid_to = try optionalInt(i64, args, "--valid-to");
        if (weight == null and valid_from == null and valid_to == null) return error.NoChangesSpecified;
        const old = (try fact_graph.get(db, edge_id, .{}, true, allocator)) orelse return error.EdgeNotFound;
        const version_id = try fact_graph.revise(db, edge_id, .{ .weight = weight, .valid_from = valid_from, .valid_to = valid_to }, try recordedAfter(io, old.version.tx_from));
        return emitJson(io, allocator, .{ .edge_id = edge_id, .version_id = version_id });
    }

    if (std.mem.eql(u8, verb, "delete")) {
        const no_values = &.{};
        try validateOptions(args, no_values, &.{});
        try requirePositionals(args, no_values, &.{}, 1);
        const edge_id = try positionalInt(u64, args, 0, no_values, &.{});
        const old = (try fact_graph.get(db, edge_id, .{}, true, allocator)) orelse return error.EdgeNotFound;
        const version_id = try fact_graph.retract(db, edge_id, try recordedAfter(io, old.version.tx_from));
        return emitJson(io, allocator, .{ .edge_id = edge_id, .version_id = version_id, .retracted = true });
    }

    if (std.mem.eql(u8, verb, "versions")) {
        const no_values = &.{};
        try validateOptions(args, no_values, &.{});
        try requirePositionals(args, no_values, &.{}, 1);
        const edge_id = try positionalInt(u64, args, 0, no_values, &.{});
        const versions = try fact_graph.listVersions(db, edge_id, allocator);
        defer allocator.free(versions);
        return emitJson(io, allocator, versions);
    }

    if (std.mem.eql(u8, verb, "expand")) {
        const values = &.{ "--seed", "--depth", "--max-nodes", "--min-weight", "--valid-at", "--known-at" };
        try validateOptions(args, values, &.{});
        try requirePositionals(args, values, &.{}, 0);
        const seed_id = (try optionalInt(u64, args, "--seed")) orelse return error.MissingSeed;
        const seeds = [_]u64{seed_id};
        const result = try fact_graph.expand(db, .{
            .seeds = &seeds,
            .max_depth = (try optionalInt(u32, args, "--depth")) orelse 2,
            .max_nodes = (try optionalInt(usize, args, "--max-nodes")) orelse 500,
            .min_weight = (try optionalFloat(args, "--min-weight")) orelse 0,
            .scope = .{ .valid_at = try optionalInt(i64, args, "--valid-at"), .known_at = try optionalInt(i64, args, "--known-at") },
        }, allocator);
        defer freeExpanded(allocator, result.facts);
        return emitJson(io, allocator, result);
    }

    return error.UnknownVerb;
}

fn runTerrain(db: *spoor.store.Database, verb: []const u8, args: []const []const u8, allocator: std.mem.Allocator, io: std.Io) !void {
    if (std.mem.eql(u8, verb, "refresh")) {
        const values = &.{"--bucket-width"};
        try validateOptions(args, values, &.{});
        try requirePositionals(args, values, &.{}, 0);
        const width = (try optionalInt(i64, args, "--bucket-width")) orelse 10;
        const count = try terrain.rebuildAll(db, width, allocator);
        return emitJson(io, allocator, .{ .tags = count, .bucket_width = width });
    }
    if (std.mem.eql(u8, verb, "update")) {
        const values = &.{ "--tag", "--bucket-width" };
        try validateOptions(args, values, &.{});
        try requirePositionals(args, values, &.{}, 0);
        const tags = try collectInts(args, "--tag", allocator);
        defer allocator.free(tags);
        const width = (try optionalInt(i64, args, "--bucket-width")) orelse 10;
        try terrain.updateDensity(db, tags, width);
        return emitJson(io, allocator, .{ .tags = tags.len, .bucket_width = width });
    }
    if (std.mem.eql(u8, verb, "query")) {
        const values = &.{ "--tag", "--from", "--to", "--delta" };
        const flags = &.{"--full"};
        try validateOptions(args, values, flags);
        try requirePositionals(args, values, flags, 0);
        const tags = if (hasOption(args, "--tag")) try collectInts(args, "--tag", allocator) else try allocator.alloc(u64, 0);
        defer allocator.free(tags);
        const from = (try optionalInt(i64, args, "--from")) orelse return error.MissingTimeWindow;
        const to = (try optionalInt(i64, args, "--to")) orelse return error.MissingTimeWindow;
        const result = try terrain.queryTerrain(db, .{
            .tag_ids = tags,
            .window = .{ .from = from, .to = to },
            .peaks_only = !hasFlag(args, "--full"),
            .peak_delta = (try optionalInt(u32, args, "--delta")) orelse 1,
        }, allocator);
        defer terrain.freeTerrain(allocator, result);
        return emitJson(io, allocator, result);
    }
    if (std.mem.eql(u8, verb, "cell")) {
        const no_values = &.{};
        try validateOptions(args, no_values, &.{});
        try requirePositionals(args, no_values, &.{}, 2);
        const tag_id = try positionalInt(u64, args, 0, no_values, &.{});
        const bucket = try positionalInt(i64, args, 1, no_values, &.{});
        const cell = try terrain.factsInCell(db, tag_id, bucket, allocator);
        defer terrain.freeCellFacts(allocator, cell);
        return emitJson(io, allocator, cell);
    }
    return error.UnknownVerb;
}

fn runNovel(db: *spoor.store.Database, verb: []const u8, args: []const []const u8, allocator: std.mem.Allocator, io: std.Io) !void {
    if (std.mem.eql(u8, verb, "narrative")) {
        if (args.len == 0) return error.MissingVerb;
        if (std.mem.eql(u8, args[0], "set")) {
            const no_values = &.{};
            const rest = args[1..];
            try validateOptions(rest, no_values, &.{});
            try requirePositionals(rest, no_values, &.{}, 2);
            const event_id = try positionalInt(u64, rest, 0, no_values, &.{});
            const order = try positionalInt(i64, rest, 1, no_values, &.{});
            try domain.setNarrativeOrder(db, event_id, order);
            return emitJson(io, allocator, .{ .event_id = event_id, .narrative_order = order });
        }
        if (std.mem.eql(u8, args[0], "facts")) {
            const no_values = &.{};
            const rest = args[1..];
            try validateOptions(rest, no_values, &.{});
            try requirePositionals(rest, no_values, &.{}, 1);
            const order = try positionalInt(i64, rest, 0, no_values, &.{});
            const views = try domain.factsByNarrative(db, order, allocator);
            defer truth.freeFactViews(allocator, views);
            return emitJson(io, allocator, views);
        }
        return error.UnknownVerb;
    }
    if (std.mem.eql(u8, verb, "knowledge")) {
        if (args.len == 0) return error.MissingVerb;
        if (std.mem.eql(u8, args[0], "set")) {
            const values = &.{ "--valid-from", "--valid-to" };
            const rest = args[1..];
            try validateOptions(rest, values, &.{});
            try requirePositionals(rest, values, &.{}, 2);
            const entity_id = positional(rest, 0, values, &.{}) orelse return error.MissingArgument;
            const fact_id = try positionalInt(u64, rest, 1, values, &.{});
            const valid_from = (try optionalInt(i64, rest, "--valid-from")) orelse return error.MissingValidFrom;
            try domain.setKnowledge(db, .{ .entity_id = entity_id, .fact_id = fact_id, .valid_from = valid_from, .valid_to = try optionalInt(i64, rest, "--valid-to") });
            return emitJson(io, allocator, .{ .entity_id = entity_id, .fact_id = fact_id, .valid_from = valid_from });
        }
        if (std.mem.eql(u8, args[0], "known")) {
            const values = &.{"--at"};
            const rest = args[1..];
            try validateOptions(rest, values, &.{});
            try requirePositionals(rest, values, &.{}, 1);
            const entity_id = positional(rest, 0, values, &.{}) orelse return error.MissingArgument;
            const at = (try optionalInt(i64, rest, "--at")) orelse return error.MissingTimeWindow;
            const views = try domain.knownFacts(db, entity_id, at, allocator);
            defer truth.freeFactViews(allocator, views);
            return emitJson(io, allocator, views);
        }
        return error.UnknownVerb;
    }
    if (std.mem.eql(u8, verb, "faction")) {
        if (args.len == 0 or !std.mem.eql(u8, args[0], "set")) return error.UnknownVerb;
        const values = &.{ "--valid-from", "--valid-to" };
        const rest = args[1..];
        try validateOptions(rest, values, &.{});
        try requirePositionals(rest, values, &.{}, 2);
        const entity_id = positional(rest, 0, values, &.{}) orelse return error.MissingArgument;
        const faction_id = try positionalInt(u64, rest, 1, values, &.{});
        const valid_from = (try optionalInt(i64, rest, "--valid-from")) orelse return error.MissingValidFrom;
        try domain.setFactionMembership(db, .{ .entity_id = entity_id, .faction_id = faction_id, .valid_from = valid_from, .valid_to = try optionalInt(i64, rest, "--valid-to") });
        return emitJson(io, allocator, .{ .entity_id = entity_id, .faction_id = faction_id, .valid_from = valid_from });
    }
    if (std.mem.eql(u8, verb, "exclusive")) {
        if (args.len == 0 or !std.mem.eql(u8, args[0], "set")) return error.UnknownVerb;
        const no_values = &.{};
        const rest = args[1..];
        try validateOptions(rest, no_values, &.{});
        try requirePositionals(rest, no_values, &.{}, 1);
        const relation = positional(rest, 0, no_values, &.{}) orelse return error.MissingArgument;
        try domain.setExclusiveRelation(db, relation);
        return emitJson(io, allocator, .{ .relation = relation });
    }
    if (std.mem.eql(u8, verb, "conflicts")) {
        const values = &.{ "--from", "--to" };
        try validateOptions(args, values, &.{});
        try requirePositionals(args, values, &.{}, 0);
        const from = try optionalInt(i64, args, "--from");
        const to = try optionalInt(i64, args, "--to");
        const window: ?truth.TimeRange = if (from != null and to != null) blk: {
            if (to.? <= from.?) return error.InvalidTimeWindow;
            break :blk .{ .from = from.?, .to = to.? };
        } else if (from == null and to == null) null else return error.InvalidTimeWindow;
        const conflicts = try domain.continuityConflicts(db, window, allocator);
        defer allocator.free(conflicts);
        return emitJson(io, allocator, conflicts);
    }
    return error.UnknownVerb;
}

fn runTemporal(db: *spoor.store.Database, verb: []const u8, args: []const []const u8, allocator: std.mem.Allocator, io: std.Io) !void {
    if (std.mem.eql(u8, verb, "link") or std.mem.eql(u8, verb, "unlink")) {
        const no_values = &.{};
        try validateOptions(args, no_values, &.{});
        try requirePositionals(args, no_values, &.{}, 2);
        const fact_id = try positionalInt(u64, args, 0, no_values, &.{});
        const chunk_id = try positionalInt(u64, args, 1, no_values, &.{});
        if (std.mem.eql(u8, verb, "link")) try temporal_adapter.linkFactChunk(db, fact_id, chunk_id) else try temporal_adapter.unlinkFactChunk(db, fact_id, chunk_id);
        return emitJson(io, allocator, .{ .fact_id = fact_id, .chunk_id = chunk_id, .linked = std.mem.eql(u8, verb, "link") });
    }
    if (std.mem.eql(u8, verb, "search")) {
        const values = &.{ "--subject", "--relation", "--valid-at", "--known-at", "--limit" };
        try validateOptions(args, values, &.{});
        try requirePositionals(args, values, &.{}, 0);
        const chunks = try temporal_adapter.searchTemporalChunks(db, .{
            .subject = try optionValue(args, "--subject"),
            .relation = try optionValue(args, "--relation"),
            .scope = .{ .valid_at = try optionalInt(i64, args, "--valid-at"), .known_at = try optionalInt(i64, args, "--known-at") },
            .limit = (try optionalInt(usize, args, "--limit")) orelse 20,
        }, allocator);
        defer allocator.free(chunks);
        return emitJson(io, allocator, chunks);
    }
    if (std.mem.eql(u8, verb, "filter")) {
        const values = &.{ "--subject", "--relation", "--valid-at", "--known-at" };
        try validateOptions(args, values, &.{});
        const count = positionalCount(args, values, &.{});
        var candidates = try allocator.alloc(u64, count);
        defer allocator.free(candidates);
        for (0..count) |i| candidates[i] = try positionalInt(u64, args, i, values, &.{});
        const kept = try temporal_adapter.filterChunksByTemporalQuery(db, candidates, .{
            .subject = try optionValue(args, "--subject"),
            .relation = try optionValue(args, "--relation"),
            .scope = .{ .valid_at = try optionalInt(i64, args, "--valid-at"), .known_at = try optionalInt(i64, args, "--known-at") },
        }, allocator);
        defer allocator.free(kept);
        return emitJson(io, allocator, kept);
    }
    return error.UnknownVerb;
}

fn isResource(value: []const u8) bool {
    return std.mem.eql(u8, value, "event") or std.mem.eql(u8, value, "fact") or std.mem.eql(u8, value, "tag") or
        std.mem.eql(u8, value, "edge") or std.mem.eql(u8, value, "multi") or std.mem.eql(u8, value, "incremental") or
        std.mem.eql(u8, value, "terrain") or std.mem.eql(u8, value, "novel") or std.mem.eql(u8, value, "temporal");
}

fn runMulti(db: *spoor.store.Database, verb: []const u8, args: []const []const u8, allocator: std.mem.Allocator, io: std.Io) !void {
    if (!std.mem.eql(u8, verb, "query")) return error.UnknownVerb;
    const values = &.{ "--tag", "--valid-at", "--known-at", "--top-k", "--per-tag-nodes", "--max-total-nodes", "--vertical-limit", "--depth", "--min-weight" };
    try validateOptions(args, values, &.{});
    try requirePositionals(args, values, &.{}, 0);
    const tag_ids = if (hasOption(args, "--tag")) try collectInts(args, "--tag", allocator) else try allocator.alloc(u64, 0);
    defer allocator.free(tag_ids);
    const result = try multi_tag.query(db, .{
        .tag_ids = tag_ids,
        .scope = .{ .valid_at = try optionalInt(i64, args, "--valid-at"), .known_at = try optionalInt(i64, args, "--known-at") },
        .vertical_limit = (try optionalInt(usize, args, "--vertical-limit")) orelse 100,
        .per_tag_nodes = (try optionalInt(usize, args, "--per-tag-nodes")) orelse 500,
        .max_total_nodes = (try optionalInt(usize, args, "--max-total-nodes")) orelse 1000,
        .max_depth = (try optionalInt(u32, args, "--depth")) orelse 2,
        .min_weight = (try optionalFloat(args, "--min-weight")) orelse 0,
        .top_k = (try optionalInt(usize, args, "--top-k")) orelse 50,
    }, allocator);
    defer multi_tag.free(allocator, result);
    return emitJson(io, allocator, result);
}

fn runIncremental(db: *spoor.store.Database, verb: []const u8, args: []const []const u8, allocator: std.mem.Allocator, io: std.Io) !void {
    if (std.mem.eql(u8, verb, "mark-fact")) {
        const values = &.{ "--reason" };
        try validateOptions(args, values, &.{});
        try requirePositionals(args, values, &.{}, 1);
        const fact_id = try positionalInt(u64, args, 0, values, &.{});
        const reason_text = try optionValue(args, "--reason") orelse "insert";
        const reason = std.meta.stringToEnum(incremental.DirtyReason, reason_text) orelse return error.InvalidDirtyReason;
        try incremental.markFactDirty(db, fact_id, reason, recordedAt(io));
        return emitJson(io, allocator, .{ .fact_id = fact_id, .reason = reason_text });
    }
    if (std.mem.eql(u8, verb, "mark-event")) {
        const no_values = &.{};
        try validateOptions(args, no_values, &.{});
        try requirePositionals(args, no_values, &.{}, 1);
        const event_id = try positionalInt(u64, args, 0, no_values, &.{});
        try incremental.markEventDirty(db, event_id, recordedAt(io));
        return emitJson(io, allocator, .{ .event_id = event_id });
    }
    if (std.mem.eql(u8, verb, "dirty")) {
        const no_values = &.{};
        try validateOptions(args, no_values, &.{});
        try requirePositionals(args, no_values, &.{}, 0);
        const affected = try incremental.affectedClosure(db, allocator);
        defer {
            allocator.free(affected.event_ids);
            allocator.free(affected.fact_ids);
            allocator.free(affected.tag_ids);
        }
        return emitJson(io, allocator, affected);
    }
    if (std.mem.eql(u8, verb, "recompute")) {
        const no_values = &.{};
        try validateOptions(args, no_values, &.{});
        try requirePositionals(args, no_values, &.{}, 0);
        const report = try incremental.recomputeDirty(db, allocator);
        return emitJson(io, allocator, report);
    }
    if (std.mem.eql(u8, verb, "rebuild")) {
        const no_values = &.{};
        try validateOptions(args, no_values, &.{});
        try requirePositionals(args, no_values, &.{}, 0);
        const report = try incremental.rebuildAll(db, allocator);
        return emitJson(io, allocator, report);
    }
    return error.UnknownVerb;
}

fn collectInts(args: []const []const u8, name: []const u8, allocator: std.mem.Allocator) ![]u64 {
    var values: std.ArrayList(u64) = .empty;
    errdefer values.deinit(allocator);
    for (args, 0..) |token, index| {
        if (std.mem.eql(u8, token, name)) {
            if (index + 1 >= args.len) return error.MissingOptionValue;
            try values.append(allocator, try std.fmt.parseInt(u64, args[index + 1], 10));
        }
    }
    if (values.items.len == 0) return error.MissingTag;
    return try values.toOwnedSlice(allocator);
}

fn validateOptions(args: []const []const u8, comptime value_options: anytype, comptime bool_options: anytype) !void {
    var index: usize = 0;
    while (index < args.len) {
        const token = args[index];
        if (!std.mem.startsWith(u8, token, "--")) {
            index += 1;
            continue;
        }
        if (contains(value_options, token)) {
            if (index + 1 >= args.len or std.mem.startsWith(u8, args[index + 1], "--")) return error.MissingOptionValue;
            index += 2;
        } else if (contains(bool_options, token)) {
            index += 1;
        } else return error.UnknownOption;
    }
}

fn contains(comptime options: anytype, value: []const u8) bool {
    inline for (options) |option| if (std.mem.eql(u8, option, value)) return true;
    return false;
}

fn optionValue(args: []const []const u8, name: []const u8) !?[]const u8 {
    for (args, 0..) |token, index| {
        if (std.mem.eql(u8, token, name)) {
            if (index + 1 >= args.len) return error.MissingOptionValue;
            return args[index + 1];
        }
    }
    return null;
}

fn hasFlag(args: []const []const u8, name: []const u8) bool {
    for (args) |token| if (std.mem.eql(u8, token, name)) return true;
    return false;
}

fn hasOption(args: []const []const u8, name: []const u8) bool {
    for (args) |token| if (std.mem.eql(u8, token, name)) return true;
    return false;
}

fn positional(args: []const []const u8, wanted: usize, comptime value_options: anytype, comptime bool_options: anytype) ?[]const u8 {
    var position: usize = 0;
    var index: usize = 0;
    while (index < args.len) {
        if (contains(value_options, args[index])) {
            index += 2;
            continue;
        }
        if (contains(bool_options, args[index])) {
            index += 1;
            continue;
        }
        if (position == wanted) return args[index];
        position += 1;
        index += 1;
    }
    return null;
}

fn positionalCount(args: []const []const u8, comptime value_options: anytype, comptime bool_options: anytype) usize {
    var count: usize = 0;
    var index: usize = 0;
    while (index < args.len) {
        if (contains(value_options, args[index])) {
            index += 2;
        } else if (contains(bool_options, args[index])) {
            index += 1;
        } else {
            count += 1;
            index += 1;
        }
    }
    return count;
}

fn requirePositionals(args: []const []const u8, comptime value_options: anytype, comptime bool_options: anytype, expected: usize) !void {
    if (positionalCount(args, value_options, bool_options) != expected) return error.InvalidArguments;
}

fn positionalInt(comptime T: type, args: []const []const u8, index: usize, comptime value_options: anytype, comptime bool_options: anytype) !T {
    const value = positional(args, index, value_options, bool_options) orelse return error.MissingArgument;
    return try std.fmt.parseInt(T, value, 10);
}

fn optionalInt(comptime T: type, args: []const []const u8, name: []const u8) !?T {
    const value = try optionValue(args, name) orelse return null;
    return try std.fmt.parseInt(T, value, 10);
}

fn optionalFloat(args: []const []const u8, name: []const u8) !?f64 {
    const value = try optionValue(args, name) orelse return null;
    return try std.fmt.parseFloat(f64, value);
}

fn recordedAt(io: std.Io) i64 {
    const timestamp = std.Io.Clock.real.now(io);
    return @intCast(@divTrunc(timestamp.nanoseconds, 1_000_000));
}

fn recordedAfter(io: std.Io, previous: i64) !i64 {
    const now = recordedAt(io);
    if (now > previous) return now;
    return try std.math.add(i64, previous, 1);
}

fn emitJson(io: std.Io, allocator: std.mem.Allocator, value: anytype) !void {
    const json = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(json);
    var writer = std.Io.File.stdout().writerStreaming(io, &.{});
    try writer.interface.writeAll(json);
    try writer.interface.writeAll("\n");
    try writer.interface.flush();
}

fn reportError(io: std.Io, err: anyerror) !void {
    var writer = std.Io.File.stderr().writerStreaming(io, &.{});
    try writer.interface.print("spoor: {s}（{s}）\n", .{ errorText(err), @errorName(err) });
    try writer.interface.flush();
}

/// 用户可读的中文错误描述；错误码仍保留英文，便于脚本和测试断言。
fn errorText(err: anyerror) []const u8 {
    return switch (err) {
        error.ValueOutOfRange => "数值过大，超出支持范围",
        error.OutOfMemory => "内存不足",
        error.SqliteError => "SQLite 操作失败",
        error.Corrupt => "数据损坏",
        error.FactNotFound => "事实不存在",
        error.FactVersionNotFound => "事实版本不存在",
        error.FactRetracted => "事实已被撤回",
        error.EventNotFound => "事件不存在",
        error.EventRetracted => "事件已被撤回",
        error.EventVersionNotFound => "事件版本不存在",
        error.NotCurrentVersion => "不是当前事件版本",
        error.TagNotFound => "标签不存在",
        error.TagInUse => "标签仍被引用，不能删除",
        error.EdgeNotFound => "边不存在",
        error.EdgeRetracted => "边已被撤回",
        error.SourceKeyNotFound => "来源键不存在",
        error.SourceKeyConflict => "来源键已映射到其它事实",
        error.Conflict => "相同稳定身份已存在",
        error.NonMonotonicSystemTime => "系统时间必须单调递增",
        error.InvalidTimeRange => "时间区间无效",
        error.InvalidTimeWindow => "时间窗无效，要求 from < to",
        error.InvalidBucketWidth => "桶宽必须大于 0",
        error.BucketWidthMismatch => "桶宽与现有地形不一致",
        error.InvalidWeight => "权重无效",
        error.InvalidConfidence => "置信度无效",
        error.InvalidArguments => "参数无效",
        error.InvalidEdgeKind => "边类型无效",
        error.InvalidEdgeSource => "边来源无效",
        error.InvalidTagSource => "标签来源无效",
        error.InvalidDirtyReason => "dirty 原因无效",
        error.NoChangesSpecified => "未指定任何修改",
        error.UnknownVerb => "未知命令",
        error.UnknownOption => "未知选项",
        error.AutoUntagUnavailable => "auto 标签不能通过该命令移除",
        error.MissingDbPath => "缺少数据库路径",
        error.MissingQuestion => "缺少问题",
        error.MissingVerb => "缺少命令",
        error.MissingArgument => "缺少参数",
        error.MissingOptionValue => "选项缺少值",
        error.MissingSubject => "缺少 --subject",
        error.MissingRelation => "缺少 --relation",
        error.MissingObject => "缺少 --object",
        error.MissingLabel => "缺少 --label",
        error.MissingContent => "缺少 --content",
        error.MissingKind => "缺少 --kind",
        error.MissingFrom => "缺少 --from",
        error.MissingTo => "缺少 --to",
        error.MissingSeed => "缺少 --seed",
        error.MissingTag => "缺少 --tag",
        error.MissingSourceKey => "缺少 --source-key",
        error.MissingValidFrom => "缺少 --valid-from",
        error.MissingValidTo => "缺少 --valid-to",
        error.MissingTimeWindow => "缺少时间窗",
        else => "操作失败",
    };
}

fn freeEventVersion(allocator: std.mem.Allocator, version: *truth.EventVersion) void {
    allocator.free(version.kind);
    allocator.free(version.content);
    if (version.source_ref) |source_ref| allocator.free(source_ref);
}

fn freeTag(allocator: std.mem.Allocator, tag: truth.Tag) void {
    allocator.free(tag.label);
    allocator.free(tag.description);
}

fn ensureTagExists(db: *spoor.store.Database, allocator: std.mem.Allocator, tag_id: u64) !void {
    const tag = (try truth.getTag(db, allocator, tag_id)) orelse return error.TagNotFound;
    freeTag(allocator, tag);
}


fn freeExpanded(allocator: std.mem.Allocator, facts: []fact_graph.ExpandedFact) void {
    for (facts) |*item| truth.freeFactVersion(allocator, &item.fact.version);
    allocator.free(facts);
}

fn printHelp(io: std.Io) !void {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writer(io, &buffer);
    try writer.interface.print(
        \\spoor v{s} — 简化 RAG + 调查任务 harness
        \\用法：
        \\  （省略 db 路径时使用项目内 .spoor/spoor.db）
        \\  spoor [db路径] [问题]          打开库并对问题跑一轮调查
        \\  spoor [db路径] ask <问题>       显式问答入口
        \\  spoor [db路径] <event|fact|tag|edge|multi|incremental|terrain|novel|temporal> <命令> ...
        \\  spoor multi query --tag ID [--tag ID ...] [选项]
        \\  spoor incremental <dirty|recompute|rebuild|mark-fact|mark-event>
        \\  spoor terrain <refresh|update|query|cell> ...
        \\  spoor novel <narrative|knowledge|faction|exclusive|conflicts> ...
        \\  spoor temporal <link|unlink|search|filter> ...
        \\  spoor seed [db路径]             写入演示数据
        \\\
        \\
    , .{spoor.version});
    try writer.interface.flush();
}

fn seed(db: *spoor.store.Database, io: std.Io) !void {
    const t = spoor.store.truth;
    const g = spoor.store.graph;

    const d1 = try t.insertDocument(db, "rag-intro");
    const c1 = try t.insertChunk(db, d1, "retrieval augmented generation combines search with language models");
    const c2 = try t.insertChunk(db, d1, "vector search uses embeddings to find similar text");

    // 图：c1 -> c2 通过 links 边（演示图扩展）
    _ = try g.insertNode(db, "chunk");
    _ = try g.insertEdge(db, c1, c2, "links");

    var stdout = std.Io.File.stdout().writerStreaming(io, &.{});
    try stdout.interface.print("已写入演示数据：doc={d} chunks={d},{d}\n", .{ d1, c1, c2 });
}

const CliOutput = struct {
    stdout: []u8,
    stderr: []u8,
    code: u8,

    fn deinit(self: *CliOutput, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

/// 启动真实 CLI 二进制；db 为空表示不传数据库路径。
fn runCli(allocator: std.mem.Allocator, db: []const u8, tail: []const []const u8) !CliOutput {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, "zig-out/bin/spoor");
    if (db.len > 0) try argv.append(allocator, db);
    try argv.appendSlice(allocator, tail);
    const result = try std.process.run(allocator, std.testing.io, .{
        .exe = .{ .path = std.Io.Dir.cwd() },
        .argv = argv.items,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    return .{
        .stdout = result.stdout,
        .stderr = result.stderr,
        .code = switch (result.term) {
            .exited => |code| code,
            else => 255,
        },
    };
}

/// 为子进程准备独立的临时数据库路径。
fn tempDbPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    return try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/db.sqlite", .{tmp.sub_path});
}

fn expectCode(output: CliOutput, expected: u8) !void {
    try std.testing.expectEqual(expected, output.code);
}

fn hasText(text: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, text, needle) != null;
}

test "CLI 测试：帮助、空库打开、seed 与单参数问答兼容" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db = try tempDbPath(allocator, &tmp);
    defer allocator.free(db);

    var help = try runCli(allocator, "", &.{});
    defer help.deinit(allocator);
    try expectCode(help, 0);
    try std.testing.expect(hasText(help.stdout, "用法："));

    var help_flag = try runCli(allocator, "", &.{"--help"});
    defer help_flag.deinit(allocator);
    try expectCode(help_flag, 0);
    try std.testing.expect(hasText(help_flag.stdout, "用法："));

    var version = try runCli(allocator, "", &.{"--version"});
    defer version.deinit(allocator);
    try expectCode(version, 0);
    try std.testing.expect(hasText(version.stdout, "spoor "));

    var opened = try runCli(allocator, db, &.{});
    defer opened.deinit(allocator);
    try expectCode(opened, 0);
    try std.testing.expect(hasText(opened.stdout, "无问题"));

    // seed 的语法是 `spoor seed <db>`，数据库路径跟在 seed 后面。
    var seeded = try runCli(allocator, "", &.{ "seed", db });
    defer seeded.deinit(allocator);
    try expectCode(seeded, 0);
    try std.testing.expect(hasText(seeded.stdout, "已写入演示数据"));

    // 旧式 `spoor <db> <问题>` 必须仍然走 ask 路径。
    var legacy = try runCli(allocator, db, &.{"transformer"});
    defer legacy.deinit(allocator);
    try expectCode(legacy, 0);
    try std.testing.expect(hasText(legacy.stdout, "调查报告"));

    var explicit_ask = try runCli(allocator, db, &.{ "ask", "transformer" });
    defer explicit_ask.deinit(allocator);
    try expectCode(explicit_ask, 0);
    try std.testing.expect(hasText(explicit_ask.stdout, "调查报告"));
}

test "CLI 测试：事实与标签的创建、关联、修订、查询和解除关联 JSON" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db = try tempDbPath(allocator, &tmp);
    defer allocator.free(db);

    var created = try runCli(allocator, db, &.{ "fact", "create", "--subject", "Mira", "--relation", "at", "--object", "Harbor", "--valid-from", "10" });
    defer created.deinit(allocator);
    try expectCode(created, 0);
    try std.testing.expectEqualStrings("{\"fact_id\":1}\n", created.stdout);

    var tagged = try runCli(allocator, db, &.{ "tag", "create", "--label", "harbor" });
    defer tagged.deinit(allocator);
    try expectCode(tagged, 0);
    try std.testing.expectEqualStrings("{\"tag_id\":1}\n", tagged.stdout);

    var linked = try runCli(allocator, db, &.{ "fact", "tag", "1", "1", "--source", "manual", "--weight", "0.9" });
    defer linked.deinit(allocator);
    try expectCode(linked, 0);
    try std.testing.expect(hasText(linked.stdout, "\"applied\":true"));

    var revised = try runCli(allocator, db, &.{ "fact", "correct", "1", "--object", "Inland" });
    defer revised.deinit(allocator);
    try expectCode(revised, 0);
    try std.testing.expect(hasText(revised.stdout, "\"version_id\":2"));

    var versions = try runCli(allocator, db, &.{ "fact", "versions", "1" });
    defer versions.deinit(allocator);
    try expectCode(versions, 0);
    try std.testing.expect(hasText(versions.stdout, "\"object\":\"Harbor\""));
    try std.testing.expect(hasText(versions.stdout, "\"object\":\"Inland\""));

    var listed = try runCli(allocator, db, &.{ "fact", "list", "--tag", "1", "--valid-at", "15" });
    defer listed.deinit(allocator);
    try expectCode(listed, 0);
    try std.testing.expect(hasText(listed.stdout, "Inland"));

    var untagged = try runCli(allocator, db, &.{ "fact", "untag", "1", "1" });
    defer untagged.deinit(allocator);
    try expectCode(untagged, 0);
    try std.testing.expect(hasText(untagged.stdout, "\"removed\":true"));
    var untagged_again = try runCli(allocator, db, &.{ "fact", "untag", "1", "1" });
    defer untagged_again.deinit(allocator);
    try expectCode(untagged_again, 0);
    try std.testing.expect(hasText(untagged_again.stdout, "\"removed\":false"));
}

test "CLI 测试：超大参数、空标签、倒序窗口与撤回后修订的错误码" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db = try tempDbPath(allocator, &tmp);
    defer allocator.free(db);

    var big_id = try runCli(allocator, db, &.{ "fact", "show", "18446744073709551615" });
    defer big_id.deinit(allocator);
    try expectCode(big_id, 1);
    try std.testing.expect(hasText(big_id.stderr, "数值过大，超出支持范围（ValueOutOfRange）"));

    var big_delta = try runCli(allocator, db, &.{ "terrain", "query", "--from", "0", "--to", "10", "--delta", "4294967296" });
    defer big_delta.deinit(allocator);
    try expectCode(big_delta, 1);

    var empty_multi = try runCli(allocator, db, &.{ "multi", "query" });
    defer empty_multi.deinit(allocator);
    try expectCode(empty_multi, 0);
    try std.testing.expectEqualStrings("{\"facts\":[],\"accepted_nodes\":0,\"truncated\":false}\n", empty_multi.stdout);

    var bad_window = try runCli(allocator, db, &.{ "novel", "conflicts", "--from", "50", "--to", "40" });
    defer bad_window.deinit(allocator);
    try expectCode(bad_window, 1);
    try std.testing.expect(hasText(bad_window.stderr, "InvalidTimeWindow"));

    var created = try runCli(allocator, db, &.{ "fact", "create", "--subject", "A", "--relation", "r", "--object", "B" });
    defer created.deinit(allocator);
    try expectCode(created, 0);
    var retracted = try runCli(allocator, db, &.{ "fact", "retract", "1" });
    defer retracted.deinit(allocator);
    try expectCode(retracted, 0);
    var revise_dead = try runCli(allocator, db, &.{ "fact", "correct", "1", "--object", "C" });
    defer revise_dead.deinit(allocator);
    try expectCode(revise_dead, 1);
    try std.testing.expect(hasText(revise_dead.stderr, "FactRetracted"));
}

test "CLI 测试：事件来源映射与叙事事实查询" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db = try tempDbPath(allocator, &tmp);
    defer allocator.free(db);

    var fact = try runCli(allocator, db, &.{ "fact", "create", "--subject", "hero", "--relation", "at", "--object", "tower", "--valid-from", "10" });
    defer fact.deinit(allocator);
    try expectCode(fact, 0);
    var event = try runCli(allocator, db, &.{ "event", "create", "--kind", "scene", "--content", "hero arrives" });
    defer event.deinit(allocator);
    try expectCode(event, 0);
    var linked = try runCli(allocator, db, &.{ "event", "link-fact", "1", "1", "--source-key", "hero" });
    defer linked.deinit(allocator);
    try expectCode(linked, 0);
    try std.testing.expect(hasText(linked.stdout, "\"source_key\":\"hero\""));
    var order = try runCli(allocator, db, &.{ "novel", "narrative", "set", "1", "1" });
    defer order.deinit(allocator);
    try expectCode(order, 0);
    var facts = try runCli(allocator, db, &.{ "novel", "narrative", "facts", "1" });
    defer facts.deinit(allocator);
    try expectCode(facts, 0);
    try std.testing.expect(hasText(facts.stdout, "\"object\":\"tower\""));
}
