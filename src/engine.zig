//! `shellfault run`: the baseline, then the trials, then the summary.
const std = @import("std");
const Allocator = std.mem.Allocator;
const cli = @import("cli.zig");
const session = @import("session.zig");
const trial = @import("trial.zig");
const trace = @import("trace.zig");
const points = @import("points.zig");
const verdict = @import("verdict.zig");
const supervise = @import("supervise.zig");

pub const Out = struct {
    gpa: Allocator,
    io: std.Io,

    pub fn print(self: Out, comptime fmt: []const u8, args: anytype) void {
        const line = std.fmt.allocPrint(self.gpa, fmt, args) catch return;
        defer self.gpa.free(line);
        std.Io.File.stdout().writeStreamingAll(self.io, line) catch {};
    }
};

/// One planned trial.
pub const Planned = struct {
    fault: trial.Fault,
    /// Where it fires, for display: the boundary, or the call's boundary in the reference.
    boundary: ?trace.Boundary,
};

/// One finished trial, as the summary and the session record need it.
pub const Record = struct {
    number: usize,
    mode: verdict.Mode,
    verdict: verdict.Verdict,
    /// Signal for crash trials, "<name>#<call>:<kind>" for failure trials.
    what: []const u8,
    point: []const u8,
    location: []const u8,
    command: []const u8,
};

/// The source path shown to users: relative to the script's directory when it is inside it.
pub fn displaySource(script: []const u8, source: []const u8) []const u8 {
    const dir = std.fs.path.dirname(script) orelse return source;
    if (source.len > dir.len + 1 and std.mem.startsWith(u8, source, dir) and source[dir.len] == '/') {
        return source[dir.len + 1 ..];
    }
    return source;
}

/// First line of a command, cut to `max` bytes, for one-line output.
pub fn shortCommand(cmd: []const u8, max: usize) []const u8 {
    const nl = std.mem.indexOfScalar(u8, cmd, '\n') orelse cmd.len;
    return cmd[0..@min(nl, max)];
}

fn toTrialSignal(s: cli.Signal) trial.Signal {
    return switch (s) {
        .KILL => .KILL,
        .TERM => .TERM,
        .INT => .INT,
        .HUP => .HUP,
    };
}

/// Crash points to try, with how many stable boundaries the selection left out.
pub const Selection = struct {
    boundaries: []const trace.Boundary,
    skipped: usize,
};

pub fn selectCrashPoints(gpa: Allocator, b: *const session.Baseline, opts: cli.RunOptions) !Selection {
    const chosen = switch (opts.selection) {
        .default => try points.firstAndLastPerLine(gpa, b.stable),
        .exhaustive => try gpa.dupe(trace.Boundary, b.stable),
        .sample => try points.sample(gpa, b.stable, opts.sample_n, opts.seed.?),
    };
    return .{ .boundaries = chosen, .skipped = b.stable.len - chosen.len };
}

fn skippedReason(sel: cli.Selection) []const u8 {
    return switch (sel) {
        .default => "not first or last on their line",
        .exhaustive => "",
        .sample => "not in the sample",
    };
}

pub fn planCrash(gpa: Allocator, b: *const session.Baseline, sel: Selection, signal: cli.Signal) ![]Planned {
    var plan: std.ArrayList(Planned) = .empty;
    errdefer plan.deinit(gpa);
    for (sel.boundaries) |bd| {
        try plan.append(gpa, .{
            .fault = .{ .crash = .{ .point = bd.id, .signal = toTrialSignal(signal) } },
            .boundary = bd,
        });
    }
    if (b.trace.main_end != null) {
        try plan.append(gpa, .{
            .fault = .{ .crash = .{ .point = "end", .signal = toTrialSignal(signal) } },
            .boundary = null,
        });
    }
    return plan.toOwnedSlice(gpa);
}

pub fn exitFinding(e: supervise.Exit, buf: []u8) []const u8 {
    return switch (e) {
        .code => |c| std.fmt.bufPrint(buf, "exit {d}", .{c}) catch "exit ?",
        .signal => |s| std.fmt.bufPrint(buf, "signal {d}", .{s}) catch "signal ?",
    };
}

const all_verdicts = std.enums.values(verdict.Verdict);

pub const Summary = struct {
    counts: [all_verdicts.len]usize = @splat(0),
    trials: usize = 0,
    findings: usize = 0,

    pub fn add(self: *Summary, v: verdict.Verdict) void {
        self.counts[@intFromEnum(v)] += 1;
        self.trials += 1;
        if (v.isFinding()) self.findings += 1;
    }
};

/// "4 trials: 3 PASS, 1 DRIFT", in the order of the verdict table.
pub fn formatCounts(gpa: Allocator, s: Summary) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    const head = try std.fmt.allocPrint(gpa, "{d} trial{s}", .{ s.trials, if (s.trials == 1) "" else "s" });
    defer gpa.free(head);
    try buf.appendSlice(gpa, head);
    var first = true;
    for (all_verdicts) |v| {
        const i = @intFromEnum(v);
        if (s.counts[i] > 0) {
            try buf.appendSlice(gpa, if (first) ": " else ", ");
            first = false;
            const part = try std.fmt.allocPrint(gpa, "{d} {s}", .{ s.counts[i], @tagName(v) });
            defer gpa.free(part);
            try buf.appendSlice(gpa, part);
        }
    }
    return buf.toOwnedSlice(gpa);
}

pub fn printTrialLine(out: Out, script: []const u8, number: usize, mode: verdict.Mode, v: verdict.Verdict, what: []const u8, p: Planned) void {
    _ = number;
    if (p.boundary) |bd| {
        out.print("{s: <8} {s} {s: <4} {s: <8} {s}:{d}  {s}\n", .{
            @tagName(v),
            @tagName(mode),
            what,
            bd.id,
            displaySource(script, bd.source),
            bd.line,
            shortCommand(bd.command, 72),
        });
    } else {
        out.print("{s: <8} {s} {s: <4} {s}\n", .{ @tagName(v), @tagName(mode), what, "end" });
    }
}

/// Runs a whole session and returns the exit status.
pub fn run(gpa: Allocator, io: std.Io, opts: cli.RunOptions, b: *session.Baseline) !u8 {
    const out = Out{ .gpa = gpa, .io = io };
    var summary = Summary{};

    var rerun_finding = false;
    if (b.rerun) |finding| {
        rerun_finding = true;
        switch (finding) {
            .failed => |exit| {
                var buf: [32]u8 = undefined;
                out.print("RERUN: second run failed ({s})\n", .{exitFinding(exit, &buf)});
            },
            .changed => |changes| {
                out.print("RERUN: second run changed the workspace\n", .{});
                for (changes) |c| out.print("  {s} {s}\n", .{ @tagName(c.what), c.path });
            },
        }
    }

    var externals = std.StringHashMap(usize).init(gpa);
    defer externals.deinit();
    for (b.trace.calls) |call| {
        const gop = try externals.getOrPut(call.name);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
    }
    out.print("baseline ok: {d} crash points, {d} external commands\n", .{ b.crash_points.len, externals.count() });

    const ref: trial.Reference = .{
        .ctx = &b.ctx,
        .manifest = b.reference,
        .boundaries = b.trace.boundaries,
        .main_end = b.trace.main_end,
        .stable = b.stable,
    };

    var number: usize = 0;
    if (opts.mode == .crash or opts.mode == .both) {
        const sel = try selectCrashPoints(gpa, b, opts);
        defer gpa.free(sel.boundaries);
        const plan = try planCrash(gpa, b, sel, opts.signal);
        defer gpa.free(plan);

        var crash_summary = Summary{};
        for (plan) |p| {
            number += 1;
            const name = try std.fmt.allocPrint(gpa, "trial-{d:0>4}", .{number});
            defer gpa.free(name);
            var outcome = try trial.run(gpa, io, ref, name, p.fault, .{});
            defer outcome.deinit(gpa);
            printTrialLine(out, b.ctx.abs_script, number, .crash, outcome.verdict, @tagName(opts.signal), p);
            crash_summary.add(outcome.verdict);
            summary.add(outcome.verdict);
        }
        const counts = try formatCounts(gpa, crash_summary);
        defer gpa.free(counts);
        out.print("crash: {s}\n", .{counts});
        if (sel.skipped > 0 or opts.selection != .exhaustive) {
            out.print("skipped: {d} boundaries {s}, {d} ambiguous\n", .{ sel.skipped, skippedReason(opts.selection), b.ambiguous });
        } else {
            out.print("skipped: {d} ambiguous\n", .{b.ambiguous});
        }
    }

    const findings = summary.findings + @intFromBool(rerun_finding);
    out.print("findings: {d}\n", .{findings});
    return if (findings > 0) 1 else 0;
}

test "display source strips the script directory" {
    try std.testing.expectEqualStrings("lib/x.sh", displaySource("/a/b/run.sh", "/a/b/lib/x.sh"));
    try std.testing.expectEqualStrings("/other/x.sh", displaySource("/a/b/run.sh", "/other/x.sh"));
}

test "counts are listed in verdict order" {
    var s = Summary{};
    s.add(.DRIFT);
    s.add(.PASS);
    s.add(.PASS);
    const text = try formatCounts(std.testing.allocator, s);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("3 trials: 2 PASS, 1 DRIFT", text);
    try std.testing.expectEqual(@as(usize, 1), s.findings);
}
