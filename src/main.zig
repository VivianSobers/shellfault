const std = @import("std");
const build_options = @import("build_options");
pub const cli = @import("cli.zig");
pub const lua = @import("lua.zig");
pub const session = @import("session.zig");
pub const engine = @import("engine.zig");
pub const replay = @import("replay.zig");
pub const report = @import("report.zig");
pub const scenario = @import("scenario.zig");

test {
    _ = cli;
    _ = lua;
    _ = @import("manifest.zig");
    _ = @import("workspace.zig");
    _ = @import("trace.zig");
    _ = @import("points.zig");
    _ = @import("supervise.zig");
    _ = session;
    _ = @import("verdict.zig");
    _ = @import("diverge.zig");
    _ = @import("trial.zig");
    _ = engine;
    _ = @import("case.zig");
    _ = @import("textdiff.zig");
    _ = replay;
    _ = report;
    _ = scenario;
    _ = @import("state.zig");
    _ = @import("stubs.zig");
    _ = @import("contain.zig");
    _ = @import("formats.zig");
}

/// Loads `-f FILE`, or `./shellfault.lua` when it exists, and fills in the script from it. Returns null
/// when there is no scenario. Prints the error and returns error.Usage on a bad scenario.
fn loadScenario(gpa: std.mem.Allocator, io: std.Io, opts: *cli.RunOptions) !?*scenario.Scenario {
    const path: ?[]const u8 = opts.scenario orelse blk: {
        std.Io.Dir.cwd().access(io, "shellfault.lua", .{}) catch break :blk null;
        break :blk "shellfault.lua";
    };
    var sc: ?*scenario.Scenario = null;
    if (path) |p| {
        sc = scenario.load(gpa, io, p) catch |err| {
            const line = std.fmt.allocPrint(gpa, "shellfault: scenario {s}: {s}\n", .{
                p,
                if (scenario.err_msg.len > 0) scenario.err_msg else @errorName(err),
            }) catch return error.Usage;
            defer gpa.free(line);
            std.Io.File.stderr().writeStreamingAll(io, line) catch {};
            return error.Usage;
        };
    }
    if (opts.script.len == 0) {
        if (sc) |s| if (s.script) |script| {
            opts.script = script;
        };
    }
    if (opts.script.len == 0) {
        if (sc) |s| s.deinit(gpa);
        std.Io.File.stderr().writeStreamingAll(io, "missing script argument\n") catch {};
        return error.Usage;
    }
    return sc;
}

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 2;
    if (args.len < 2) {
        std.Io.File.stderr().writeStreamingAll(init.io, "missing command\n") catch {};
        return 2;
    }

    const opts = cli.parse(init.gpa, args[1..]) catch |err| {
        if (err == error.Usage) {
            if (cli.err_msg.len > 0) {
                std.Io.File.stderr().writeStreamingAll(init.io, cli.err_msg) catch {};
                std.Io.File.stderr().writeStreamingAll(init.io, "\n") catch {};
            }
            return 2;
        }
        return 2;
    };

    switch (opts) {
        .replay => |r| return runReplay(init.gpa, init.io, r),
        .report => |r| {
            return report.run(init.gpa, init.io, r.dir, r.format) catch |err| {
                const line = std.fmt.allocPrint(init.gpa, "shellfault: report failed: {s}{s}{s}\n", .{
                    @errorName(err),
                    if (report.err_detail.len > 0) ": " else "",
                    report.err_detail,
                }) catch return 2;
                defer init.gpa.free(line);
                std.Io.File.stderr().writeStreamingAll(init.io, line) catch {};
                return 2;
            };
        },
        .version => {
            std.Io.File.stdout().writeStreamingAll(init.io, "shellfault " ++ build_options.version ++ " (Lua 5.4.8)\n") catch {};
            return 0;
        },
        .points => |opts_in| {
            var run_opts = opts_in;
            const sc = loadScenario(init.gpa, init.io, &run_opts) catch return 2;
            defer if (sc) |x| x.deinit(init.gpa);
            defer session.deinitErrors(init.gpa);
            var b = session.baseline(init.gpa, init.io, run_opts, sc) catch |err| {
                if (err == error.Scenario) {
                    const line = std.fmt.allocPrint(init.gpa, "shellfault: scenario: {s}\n", .{scenario.err_msg}) catch return 2;
                    defer init.gpa.free(line);
                    std.Io.File.stderr().writeStreamingAll(init.io, line) catch {};
                    return 2;
                }
                if (err == error.ReferenceFailed) {
                    session.printReferenceFailed(init.io, run_opts);
                    return 2;
                } else if (err == error.Nondeterministic) {
                    session.printNondeterministic(init.io);
                    return 2;
                } else if (err == error.TraceUnreadable) {
                    std.Io.File.stderr().writeStreamingAll(init.io, "shellfault: cannot read the trace: TraceUnreadable\n") catch {};
                    return 2;
                } else if (err == error.OutputInsideFixture) {
                    std.Io.File.stderr().writeStreamingAll(init.io, "shellfault: output directory is inside the fixture: OutputInsideFixture\n") catch {};
                    return 2;
                }
                reportSetupError(init.gpa, init.io, err, run_opts);
                return 2;
            };
            defer b.deinit(init.gpa);

            if (b.ctx.contain_warning) |w| std.Io.File.stdout().writeStreamingAll(init.io, w) catch {};
            session.printPoints(init.gpa, init.io, b) catch return 2;
            return 0;
        },
        .run => |opts_in| {
            var run_opts = opts_in;
            const sc = loadScenario(init.gpa, init.io, &run_opts) catch return 2;
            defer if (sc) |x| x.deinit(init.gpa);
            defer session.deinitErrors(init.gpa);
            var b = session.baseline(init.gpa, init.io, run_opts, sc) catch |err| {
                if (err == error.Scenario) {
                    const line = std.fmt.allocPrint(init.gpa, "shellfault: scenario: {s}\n", .{scenario.err_msg}) catch return 2;
                    defer init.gpa.free(line);
                    std.Io.File.stderr().writeStreamingAll(init.io, line) catch {};
                    return 2;
                }
                if (err == error.ReferenceFailed) {
                    session.printReferenceFailed(init.io, run_opts);
                    return 2;
                } else if (err == error.Nondeterministic) {
                    session.printNondeterministic(init.io);
                    return 2;
                } else if (err == error.TraceUnreadable) {
                    std.Io.File.stderr().writeStreamingAll(init.io, "shellfault: cannot read the trace: TraceUnreadable\n") catch {};
                    return 2;
                } else if (err == error.OutputInsideFixture) {
                    std.Io.File.stderr().writeStreamingAll(init.io, "shellfault: output directory is inside the fixture: OutputInsideFixture\n") catch {};
                    return 2;
                }
                reportSetupError(init.gpa, init.io, err, run_opts);
                return 2;
            };
            defer b.deinit(init.gpa);

            return engine.run(init.gpa, init.io, run_opts, &b) catch |err| {
                reportSetupError(init.gpa, init.io, err, run_opts);
                return 2;
            };
        },
    }
}

fn runReplay(gpa: std.mem.Allocator, io: std.Io, r: cli.ReplayOptions) u8 {
    const shell: replay.ShellAt = switch (r.shell) {
        .none => .none,
        .crash => .crash,
        .recovery => .recovery,
    };
    const res = replay.run(gpa, io, .{ .case_dir = r.case_dir, .shell = shell }) catch |err| {
        const line = std.fmt.allocPrint(gpa, "shellfault: replay failed: {s}{s}{s}\n", .{
            @errorName(err),
            if (replay.err_detail.len > 0) ": " else "",
            replay.err_detail,
        }) catch return 2;
        defer gpa.free(line);
        std.Io.File.stderr().writeStreamingAll(io, line) catch {};
        return 2;
    };
    defer gpa.free(res.recorded);
    const line = if (res.reproduced)
        std.fmt.allocPrint(gpa, "REPRODUCED: {s}\n", .{res.recorded})
    else
        std.fmt.allocPrint(gpa, "FLAKY: recorded {s}, got {s} ({d} recorded changes not seen, {d} new)\n", .{ res.recorded, @tagName(res.got), res.missing, res.extra });
    const text = line catch return 2;
    defer gpa.free(text);
    std.Io.File.stdout().writeStreamingAll(io, text) catch {};
    return if (res.reproduced) 0 else 1;
}

/// Prints one line saying what failed for errors that have no dedicated message.
fn reportSetupError(gpa: std.mem.Allocator, io: std.Io, err: anyerror, opts: cli.RunOptions) void {
    if (err == error.RootWithoutContainment) {
        std.Io.File.stderr().writeStreamingAll(io, "shellfault: refusing to run as root without containment; pass --unsafe to run anyway\n") catch {};
        return;
    }
    if (err == error.MissingImage) {
        std.Io.File.stderr().writeStreamingAll(io, "shellfault: --contain container needs --image\n") catch {};
        return;
    }
    if (err == error.Scenario) {
        const msg = std.fmt.allocPrint(gpa, "shellfault: scenario: {s}\n", .{scenario.err_msg}) catch return;
        defer gpa.free(msg);
        std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
        return;
    }
    const what: []const u8 = switch (err) {
        error.BadTrace => "cannot parse the trace",
        error.FileNotFound, error.ExecutableNotFound, error.AccessDenied => "cannot start the run",
        else => "setup failed",
    };
    const line = std.fmt.allocPrint(gpa, "shellfault: {s}: {s} (script {s}, bash {s}, fixture {s})\n", .{
        what,
        @errorName(err),
        opts.script,
        opts.bash orelse "from shebang",
        opts.fixture orelse "none",
    }) catch {
        std.Io.File.stderr().writeStreamingAll(io, "shellfault: setup failed\n") catch {};
        return;
    };
    defer gpa.free(line);
    std.Io.File.stderr().writeStreamingAll(io, line) catch {};
}
