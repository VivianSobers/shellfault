const std = @import("std");
const testing = std.testing;
const supervise = @import("supervise.zig");

pub const Verdict = enum {
    PASS,
    SILENT,
    STUCK,
    DRIFT,
    DOUBLE,
    ESCAPED,
    DIVERGED,
    TIMEOUT,
    RERUN,

    /// Findings make the exit status 1; DIVERGED and TIMEOUT are inconclusive, not bugs.
    pub fn isFinding(v: Verdict) bool {
        return switch (v) {
            .SILENT, .STUCK, .DRIFT, .DOUBLE, .ESCAPED, .RERUN => true,
            .PASS, .DIVERGED, .TIMEOUT => false,
        };
    }

    pub fn parse(text: []const u8) ?Verdict {
        return std.meta.stringToEnum(Verdict, text);
    }
};

pub const Mode = enum {
    crash,
    fail,
};

/// What one trial observed, reduced to the facts the verdict depends on.
pub const Inputs = struct {
    mode: Mode,
    faulted_exit: supervise.Exit,
    faulted_timed_out: bool = false,
    /// The fault fired in the faulted run.
    fired: bool = true,
    /// The faulted run's trace did not match the reference before the fault point.
    diverged: bool = false,
    recovery_exit: supervise.Exit = .{ .code = 0 },
    recovery_timed_out: bool = false,
    /// Paths that differ between the recovered state and the reference.
    recovered_changes: usize = 0,
    /// Paths that differ between the faulted run's end state and the reference (failure mode only).
    faulted_changes: usize = 0,
    /// The failed call matched an `optional` entry, so the faulted run is not judged.
    optional: bool = false,
    /// A `once` effect happened more than once across the faulted and recovery runs.
    doubled: bool = false,
    /// The trial wrote outside its workspace.
    escaped: bool = false,
};

fn exitedZero(e: supervise.Exit) bool {
    return switch (e) {
        .code => |c| c == 0,
        .signal => false,
    };
}

/// Assigns a verdict. Inconclusive outcomes come first, so that nothing that ran on a different path, or
/// never got to the fault, is reported as a bug.
pub fn classify(in: Inputs) Verdict {
    if (in.diverged or !in.fired) return .DIVERGED;
    if (in.faulted_timed_out or in.recovery_timed_out) return .TIMEOUT;
    if (in.escaped) return .ESCAPED;
    if (in.doubled) return .DOUBLE;
    if (in.mode == .fail and !in.optional and exitedZero(in.faulted_exit) and in.faulted_changes > 0) return .SILENT;
    if (!exitedZero(in.recovery_exit)) return .STUCK;
    if (in.recovered_changes > 0) return .DRIFT;
    return .PASS;
}

const Row = struct {
    name: []const u8,
    in: Inputs,
    want: Verdict,
};

test "crash mode verdict table" {
    const killed: supervise.Exit = .{ .signal = 9 };
    const rows = [_]Row{
        .{ .name = "recovered to the reference", .in = .{ .mode = .crash, .faulted_exit = killed }, .want = .PASS },
        .{ .name = "recovery failed", .in = .{ .mode = .crash, .faulted_exit = killed, .recovery_exit = .{ .code = 1 } }, .want = .STUCK },
        .{ .name = "recovery killed by a signal", .in = .{ .mode = .crash, .faulted_exit = killed, .recovery_exit = .{ .signal = 15 } }, .want = .STUCK },
        .{ .name = "recovered to a different state", .in = .{ .mode = .crash, .faulted_exit = killed, .recovered_changes = 2 }, .want = .DRIFT },
        .{ .name = "stuck wins over drift", .in = .{ .mode = .crash, .faulted_exit = killed, .recovery_exit = .{ .code = 3 }, .recovered_changes = 2 }, .want = .STUCK },
        .{ .name = "recovery timed out", .in = .{ .mode = .crash, .faulted_exit = killed, .recovery_timed_out = true, .recovered_changes = 1 }, .want = .TIMEOUT },
        .{ .name = "faulted run timed out", .in = .{ .mode = .crash, .faulted_exit = killed, .faulted_timed_out = true }, .want = .TIMEOUT },
        .{ .name = "trace diverged", .in = .{ .mode = .crash, .faulted_exit = killed, .diverged = true, .recovery_exit = .{ .code = 1 } }, .want = .DIVERGED },
        .{ .name = "fault never fired", .in = .{ .mode = .crash, .faulted_exit = .{ .code = 0 }, .fired = false }, .want = .DIVERGED },
        .{ .name = "diverged wins over timeout", .in = .{ .mode = .crash, .faulted_exit = killed, .diverged = true, .recovery_timed_out = true }, .want = .DIVERGED },
        .{ .name = "crash mode never reports silent", .in = .{ .mode = .crash, .faulted_exit = .{ .code = 0 }, .faulted_changes = 3 }, .want = .PASS },
    };
    for (rows) |row| {
        const got = classify(row.in);
        if (got != row.want) {
            std.debug.print("row \"{s}\": want {s}, got {s}\n", .{ row.name, @tagName(row.want), @tagName(got) });
            return error.TestUnexpectedResult;
        }
    }
}

test "failure mode verdict table" {
    const ok: supervise.Exit = .{ .code = 0 };
    const failed: supervise.Exit = .{ .code = 1 };
    const rows = [_]Row{
        .{ .name = "failure reported, recovery reaches the reference", .in = .{ .mode = .fail, .faulted_exit = failed, .faulted_changes = 2 }, .want = .PASS },
        .{ .name = "failure handled, state still right", .in = .{ .mode = .fail, .faulted_exit = ok }, .want = .PASS },
        .{ .name = "exit 0 with the wrong state", .in = .{ .mode = .fail, .faulted_exit = ok, .faulted_changes = 1 }, .want = .SILENT },
        .{ .name = "silent even when recovery repairs it", .in = .{ .mode = .fail, .faulted_exit = ok, .faulted_changes = 1, .recovered_changes = 0 }, .want = .SILENT },
        .{ .name = "silent wins over stuck", .in = .{ .mode = .fail, .faulted_exit = ok, .faulted_changes = 1, .recovery_exit = failed }, .want = .SILENT },
        .{ .name = "reported failure, stuck recovery", .in = .{ .mode = .fail, .faulted_exit = failed, .faulted_changes = 1, .recovery_exit = failed }, .want = .STUCK },
        .{ .name = "reported failure, drifting recovery", .in = .{ .mode = .fail, .faulted_exit = failed, .recovered_changes = 1 }, .want = .DRIFT },
        .{ .name = "optional call is not judged", .in = .{ .mode = .fail, .faulted_exit = ok, .faulted_changes = 1, .optional = true }, .want = .PASS },
        .{ .name = "optional call still needs recovery", .in = .{ .mode = .fail, .faulted_exit = ok, .faulted_changes = 1, .optional = true, .recovered_changes = 1 }, .want = .DRIFT },
        .{ .name = "failure never injected", .in = .{ .mode = .fail, .faulted_exit = ok, .fired = false }, .want = .DIVERGED },
    };
    for (rows) |row| {
        const got = classify(row.in);
        if (got != row.want) {
            std.debug.print("row \"{s}\": want {s}, got {s}\n", .{ row.name, @tagName(row.want), @tagName(got) });
            return error.TestUnexpectedResult;
        }
    }
}

test "findings and inconclusive verdicts" {
    try testing.expect(Verdict.STUCK.isFinding());
    try testing.expect(Verdict.DRIFT.isFinding());
    try testing.expect(Verdict.RERUN.isFinding());
    try testing.expect(!Verdict.PASS.isFinding());
    try testing.expect(!Verdict.DIVERGED.isFinding());
    try testing.expect(!Verdict.TIMEOUT.isFinding());
    try testing.expectEqual(Verdict.DRIFT, Verdict.parse("DRIFT").?);
    try testing.expect(Verdict.parse("drift") == null);
}
