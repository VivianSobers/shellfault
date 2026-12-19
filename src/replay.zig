//! `shellfault replay CASE`: rebuild the fixture, run the recorded trial again, and check that it gives
//! the same verdict and the same difference from the reference.
const std = @import("std");
const Allocator = std.mem.Allocator;
const session = @import("session.zig");
const trial = @import("trial.zig");
const scenario = @import("scenario.zig");
const stubs = @import("stubs.zig");
const state = @import("state.zig");
const contain = @import("contain.zig");
const engine = @import("engine.zig");
const trace = @import("trace.zig");
const manifest = @import("manifest.zig");
const case = @import("case.zig");
const verdict = @import("verdict.zig");
const supervise = @import("supervise.zig");

const preload_bash = @embedFile("preload.bash");

pub const ShellAt = enum {
    none,
    crash,
    recovery,
};

pub const Options = struct {
    case_dir: []const u8,
    shell: ShellAt = .none,
};

pub const Error = error{ ScenarioChanged, CaseUnreadable, FixtureChanged, BadCase };

pub var err_detail: []const u8 = "";
var err_detail_buf: [512]u8 = undefined;

fn fail(comptime fmt: []const u8, args: anytype, e: Error) Error {
    err_detail = std.fmt.bufPrint(&err_detail_buf, fmt, args) catch "";
    return e;
}

fn readCaseFile(gpa: Allocator, io: std.Io, dir: []const u8, name: []const u8) ![]u8 {
    const path = try std.Io.Dir.path.join(gpa, &.{ dir, name });
    defer gpa.free(path);
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256 * 1024 * 1024)) catch
        return fail("cannot read {s} in the case", .{name}, error.CaseUnreadable);
}

/// Opens `$SHELL` (or bash) in `ws`, connected to the terminal, and waits for it to exit.
pub fn openShell(gpa: Allocator, ws: []const u8, label: []const u8, io: std.Io) void {
    const shell_env = std.c.getenv("SHELL");
    const shell: []const u8 = if (shell_env) |p| std.mem.span(p) else "/bin/sh";
    const msg = std.fmt.allocPrint(gpa, "shellfault: opening {s} in the workspace {s} ({s}); exit it to continue\n", .{ shell, label, ws }) catch return;
    defer gpa.free(msg);
    std.Io.File.stderr().writeStreamingAll(io, msg) catch {};

    const shell_z = gpa.dupeSentinel(u8, shell, 0) catch return;
    defer gpa.free(shell_z);
    const ws_z = gpa.dupeSentinel(u8, ws, 0) catch return;
    defer gpa.free(ws_z);
    const argv = [_:null]?[*:0]const u8{ shell_z.ptr, null };

    const pid = std.c.fork();
    if (pid < 0) return;
    if (pid == 0) {
        if (std.c.chdir(ws_z.ptr) != 0) std.c.exit(127);
        _ = std.c.execve(shell_z.ptr, &argv, std.c.environ);
        std.c.exit(127);
    }
    var status: c_int = 0;
    while (true) {
        const waited = std.c.waitpid(pid, &status, 0);
        if (waited == pid or waited < 0) break;
    }
}

pub const Result = struct {
    reproduced: bool,
    recorded: []const u8,
    got: verdict.Verdict,
    /// Changes the replay found that the case did not record, and the other way round.
    extra: usize,
    missing: usize,
};

fn changeKey(gpa: Allocator, what: []const u8, path: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}\x00{s}", .{ what, path });
}

pub fn run(gpa: Allocator, io: std.Io, opts: Options) !Result {
    const parsed = case.readRecord(gpa, io, opts.case_dir) catch
        return fail("cannot read case.json in {s}", .{opts.case_dir}, error.CaseUnreadable);
    defer parsed.deinit();
    const rec = parsed.value;

    // The fixture must still be the one the case was recorded with.
    const recorded_sha = try readCaseFile(gpa, io, opts.case_dir, "fixture.sha256");
    defer gpa.free(recorded_sha);
    const now_sha = try case.fixtureHash(gpa, io, rec.fixture);
    if (!std.mem.eql(u8, std.mem.trim(u8, recorded_sha, " \r\n"), &now_sha)) {
        return fail("the fixture {s} changed since the case was recorded", .{rec.fixture orelse "(empty)"}, error.FixtureChanged);
    }

    const ref_manifest_text = try readCaseFile(gpa, io, opts.case_dir, "reference.manifest");
    defer gpa.free(ref_manifest_text);
    const ref_manifest = manifest.parse(gpa, ref_manifest_text) catch return fail("bad reference.manifest", .{}, error.BadCase);
    defer ref_manifest.deinit(gpa);
    const ref_trace_text = try readCaseFile(gpa, io, opts.case_dir, "reference.trace");
    defer gpa.free(ref_trace_text);
    const ref_trace = trace.parse(gpa, ref_trace_text) catch return fail("bad reference.trace", .{}, error.BadCase);
    defer ref_trace.deinit(gpa);
    const stable_text = try readCaseFile(gpa, io, opts.case_dir, "reference.stable");
    defer gpa.free(stable_text);

    var stable_ids = std.StringHashMap(void).init(gpa);
    defer stable_ids.deinit();
    var it = std.mem.tokenizeScalar(u8, stable_text, '\n');
    while (it.next()) |id| try stable_ids.put(id, {});
    var stable: std.ArrayList(trace.Boundary) = .empty;
    defer stable.deinit(gpa);
    for (ref_trace.boundaries) |bd| {
        if (stable_ids.contains(bd.id)) try stable.append(gpa, bd);
    }

    // A fresh session directory inside the case, removed afterwards.
    const replay_dir = try std.Io.Dir.path.join(gpa, &.{ opts.case_dir, "replay" });
    defer gpa.free(replay_dir);
    std.Io.Dir.cwd().deleteTree(io, replay_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, replay_dir);
    defer std.Io.Dir.cwd().deleteTree(io, replay_dir) catch {};
    const abs_replay = blk: {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var d = try std.Io.Dir.cwd().openDir(io, replay_dir, .{});
        defer d.close(io);
        const n = try d.realPath(io, &buf);
        break :blk try gpa.dupe(u8, buf[0..n]);
    };

    const preload_path = try std.Io.Dir.path.join(gpa, &.{ abs_replay, "preload.bash" });
    {
        var file = try std.Io.Dir.cwd().createFile(io, preload_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, preload_bash);
    }

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(gpa, try gpa.dupe(u8, rec.bash_path));
    try argv.append(gpa, try gpa.dupe(u8, rec.script));
    for (rec.args) |a| try argv.append(gpa, try gpa.dupe(u8, a));
    const argv_owned = try argv.toOwnedSlice(gpa);

    // The scenario must still be the one the case was recorded with.
    var sc: ?*scenario.Scenario = null;
    defer if (sc) |x| x.deinit(gpa);
    if (rec.scenario) |path| {
        sc = scenario.load(gpa, io, path) catch return fail("cannot load the scenario {s}: {s}", .{ path, scenario.err_msg }, error.ScenarioChanged);
        if (rec.scenario_sha256) |want| {
            if (!std.mem.eql(u8, want, &sc.?.sha256)) return fail("the scenario {s} changed since the case was recorded", .{path}, error.ScenarioChanged);
        }
    }
    var base_env = try session.getSystemEnvMap(gpa);
    errdefer base_env.deinit();
    try stubs.setup(gpa, io, abs_replay, sc, rec.allow, &base_env);
    const ignores = try state.ignoreList(gpa, sc);

    // The same containment backend, and the paths the reference run wrote outside its workspace.
    const backend = std.meta.stringToEnum(contain.Backend, rec.contain) orelse return fail("bad containment backend in case.json", .{}, error.BadCase);
    const cs = contain.setup(gpa, io, abs_replay, .{ .backend = backend, .image = rec.image, .unsafe = true }) catch return fail("cannot set up containment {s}", .{rec.contain}, error.BadCase);
    if (cs.decision.fell_back) return fail("containment {s} is not available here: {s}", .{ rec.contain, contain.warning }, error.BadCase);
    const ref_escapes = blk: {
        const path = try std.Io.Dir.path.join(gpa, &.{ opts.case_dir, "reference.escaped" });
        defer gpa.free(path);
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 * 1024 * 1024)) catch break :blk try gpa.alloc(contain.Escape, 0);
        defer gpa.free(text);
        break :blk try engine.parseEscapes(gpa, text);
    };

    var ctx: session.Context = .{
        .session_dir = abs_replay,
        .preload_path = preload_path,
        .abs_script = try gpa.dupe(u8, rec.script),
        .abs_fixture = if (rec.fixture) |f| try gpa.dupe(u8, f) else null,
        .bash_exe = try gpa.dupe(u8, rec.bash_path),
        .argv = argv_owned,
        .base_env = base_env,
        .ref_ws = try gpa.dupe(u8, ""),
        .timeout_s = rec.timeout_s,
        .state = .{ .ignores = ignores, .scenario = sc, .bash_exe = rec.bash_path, .timeout_s = rec.timeout_s },
        .scenario = sc,
        .contain = cs.plan,
        .ref_escapes = ref_escapes,
    };
    defer ctx.deinit(gpa);
    // Runs before ctx.deinit frees the slice that holds them.
    defer for (argv_owned) |a| gpa.free(a);

    const ref: trial.Reference = .{
        .ctx = &ctx,
        .manifest = ref_manifest,
        .boundaries = ref_trace.boundaries,
        .main_end = ref_trace.main_end,
        .stable = stable.items,
    };

    const fault: trial.Fault = if (std.mem.eql(u8, rec.mode, "crash")) .{ .crash = .{
        .point = rec.boundary_id,
        .signal = trial.Signal.parse(rec.signal orelse "") orelse return fail("bad signal in case.json", .{}, error.BadCase),
    } } else blk: {
        const f = rec.failure orelse return fail("case.json has no failure", .{}, error.BadCase);
        break :blk .{ .fail = .{
            .name = f.command,
            .call = f.call,
            .kind = trial.FailKind.parse(f.kind) orelse return fail("bad failure kind in case.json", .{}, error.BadCase),
            .status = f.status,
            .paths = f.paths,
            .expected_id = f.expected_id,
        } };
    };

    var shell_hook = ShellHook{ .gpa = gpa, .io = io };
    var outcome = try trial.run(gpa, io, ref, "replay", fault, .{
        .grace_ms = rec.grace_ms,
        .seed = rec.seed,
        .after_faulted = if (opts.shell == .crash) shell_hook.hook() else null,
        .point = if (rec.file) |file| .{
            .id = rec.boundary_id,
            .file = file,
            .line = rec.line orelse 0,
            .funcs = rec.functions orelse "",
            .command = rec.command orelse "",
        } else null,
    });
    defer outcome.deinit(gpa);
    if (opts.shell == .recovery) openShell(gpa, outcome.ws, "at the end of recovery", io);

    // Same verdict and the same changed paths, as the case recorded them.
    var recorded = std.StringHashMap(void).init(gpa);
    defer {
        var kit = recorded.keyIterator();
        while (kit.next()) |k| gpa.free(k.*);
        recorded.deinit();
    }
    for (rec.changes) |c| try recorded.put(try changeKey(gpa, c.what, c.path), {});
    var extra: usize = 0;
    var matched: usize = 0;
    for (outcome.recovered_changes) |c| {
        const key = try changeKey(gpa, @tagName(c.what), c.path);
        defer gpa.free(key);
        if (recorded.contains(key)) matched += 1 else extra += 1;
    }
    const missing = recorded.count() - matched;
    const same_verdict = std.mem.eql(u8, rec.verdict, @tagName(outcome.verdict));

    return .{
        .reproduced = same_verdict and extra == 0 and missing == 0,
        .recorded = try gpa.dupe(u8, rec.verdict),
        .got = outcome.verdict,
        .extra = extra,
        .missing = missing,
    };
}

const ShellHook = struct {
    gpa: Allocator,
    io: std.Io,

    fn call(ptr: *anyopaque, ws: []const u8) void {
        const self: *ShellHook = @ptrCast(@alignCast(ptr));
        openShell(self.gpa, ws, "at the crash point", self.io);
    }

    fn hook(self: *ShellHook) trial.Hook {
        return .{ .ptr = self, .call = call };
    }
};
