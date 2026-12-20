const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Mode = enum {
    crash,
    fail,
    both,
};

pub const Signal = enum {
    KILL,
    TERM,
    INT,
    HUP,
};

pub const RunOptions = struct {
    script: []const u8,
    args: []const []const u8 = &.{},
    fixture: ?[]const u8 = null,
    out: []const u8 = "shellfault-out",
    timeout_s: u32 = 60,
    bash: ?[]const u8 = null,
    mode: Mode = .both,
    signal: Signal = .KILL,
    selection: Selection = .default,
    sample_n: usize = 0,
    seed: ?u64 = null,
    keep: bool = false,
    fail_kind: FailKind = .before,
    /// Commands from the deny list that run for real (`--allow CMD`, repeatable).
    allow: []const []const u8 = &.{},
    /// Scenario file given with `-f`. When null, `./shellfault.lua` is used if it exists.
    scenario: ?[]const u8 = null,
    /// Containment backend; null means the platform default.
    contain: ?Contain = null,
    image: ?[]const u8 = null,
    /// Run as root without containment.
    unsafe: bool = false,
    /// Trials run at the same time.
    jobs: usize = 1,
    format: Format = .text,
};

pub const Format = enum {
    text,
    tap,
    junit,
    json,
};

pub const ReportOptions = struct {
    dir: []const u8,
    format: Format = .text,
};

var allow_buf: [64][]const u8 = undefined;

pub const Contain = enum {
    none,
    unshare,
    container,
    sandbox,
};

pub const FailKind = enum {
    before,
    after,
};

pub const Selection = enum {
    /// First and last occurrence of each source line.
    default,
    exhaustive,
    sample,
};

pub const ShellAt = enum {
    none,
    crash,
    recovery,
};

pub const ReplayOptions = struct {
    case_dir: []const u8,
    shell: ShellAt = .none,
};

pub const Options = union(enum) {
    version,
    points: RunOptions,
    run: RunOptions,
    replay: ReplayOptions,
    report: ReportOptions,
};

fn parseReplay(argv: []const []const u8) !Options {
    var opts: ?ReplayOptions = null;
    var shell: ShellAt = .none;
    for (argv[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--shell")) {
            shell = .recovery;
        } else if (std.mem.startsWith(u8, arg, "--shell=")) {
            shell = try parseEnumArg(ShellAt, "shell point", arg["--shell=".len..]);
            if (shell == .none) {
                err_msg = "--shell takes crash or recovery";
                return error.Usage;
            }
        } else if (std.mem.startsWith(u8, arg, "-")) {
            err_msg = std.fmt.bufPrint(&err_msg_buf, "unknown option: {s}", .{arg}) catch "unknown option";
            return error.Usage;
        } else if (opts == null) {
            opts = .{ .case_dir = arg };
        } else {
            err_msg = std.fmt.bufPrint(&err_msg_buf, "unexpected argument: {s}", .{arg}) catch "unexpected argument";
            return error.Usage;
        }
    }
    var o = opts orelse {
        err_msg = "missing case directory";
        return error.Usage;
    };
    o.shell = shell;
    return .{ .replay = o };
}

fn parseReport(argv: []const []const u8) !Options {
    var dir: ?[]const u8 = null;
    var format: Format = .text;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        if (try optValue(argv, &i, "--format", null)) |v| {
            format = try parseEnumArg(Format, "format", v);
        } else if (std.mem.startsWith(u8, argv[i], "-") or dir != null) {
            err_msg = "usage: shellfault report [--format FORMAT] DIR";
            return error.Usage;
        } else dir = argv[i];
    }
    return .{ .report = .{ .dir = dir orelse {
        err_msg = "usage: shellfault report [--format FORMAT] DIR";
        return error.Usage;
    }, .format = format } };
}

fn parseEnumArg(comptime E: type, what: []const u8, text: []const u8) !E {
    return std.meta.stringToEnum(E, text) orelse {
        err_msg = std.fmt.bufPrint(&err_msg_buf, "invalid {s}: {s}", .{ what, text }) catch "invalid option value";
        return error.Usage;
    };
}

/// Matches `--name VALUE`, `--name=VALUE` and, when `short` is given, `-x VALUE`. Advances `i` past the
/// value it consumed.
fn optValue(argv: []const []const u8, i: *usize, long: []const u8, short: ?[]const u8) !?[]const u8 {
    const arg = argv[i.*];
    const is_long = std.mem.eql(u8, arg, long);
    const is_short = if (short) |s| std.mem.eql(u8, arg, s) else false;
    if (is_long or is_short) {
        i.* += 1;
        if (i.* >= argv.len) {
            err_msg = std.fmt.bufPrint(&err_msg_buf, "{s} requires an argument", .{long}) catch "option requires an argument";
            return error.Usage;
        }
        return argv[i.*];
    }
    if (arg.len > long.len + 1 and std.mem.startsWith(u8, arg, long) and arg[long.len] == '=') {
        return arg[long.len + 1 ..];
    }
    return null;
}

pub var err_msg_buf: [256]u8 = undefined;
pub var err_msg: []const u8 = "";

pub fn parse(gpa: Allocator, argv: []const []const u8) !Options {
    _ = gpa;
    if (argv.len == 0) {
        err_msg = "missing command";
        return error.Usage;
    }

    const cmd = argv[0];
    if (std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-v") or std.mem.eql(u8, cmd, "version")) {
        return .version;
    }

    if (std.mem.eql(u8, cmd, "replay")) return parseReplay(argv);
    if (std.mem.eql(u8, cmd, "report")) return parseReport(argv);

    const is_run = std.mem.eql(u8, cmd, "run");
    const is_points = std.mem.eql(u8, cmd, "points");

    if (!is_run and !is_points) {
        err_msg = std.fmt.bufPrint(&err_msg_buf, "unknown command: {s}", .{cmd}) catch "unknown command";
        return error.Usage;
    }

    var run_opts = RunOptions{
        .script = "",
    };

    var script_set = false;
    var n_allow: usize = 0;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            if (i < argv.len) {
                run_opts.args = argv[i..];
            }
            break;
        } else if (std.mem.eql(u8, arg, "--fixture")) {
            i += 1;
            if (i >= argv.len) {
                err_msg = "--fixture requires an argument";
                return error.Usage;
            }
            run_opts.fixture = argv[i];
        } else if (std.mem.startsWith(u8, arg, "--fixture=")) {
            run_opts.fixture = arg["--fixture=".len..];
        } else if (std.mem.eql(u8, arg, "--out") or std.mem.eql(u8, arg, "-o")) {
            i += 1;
            if (i >= argv.len) {
                err_msg = "--out requires an argument";
                return error.Usage;
            }
            run_opts.out = argv[i];
        } else if (std.mem.startsWith(u8, arg, "--out=")) {
            run_opts.out = arg["--out=".len..];
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            i += 1;
            if (i >= argv.len) {
                err_msg = "--timeout requires an argument";
                return error.Usage;
            }
            run_opts.timeout_s = std.fmt.parseInt(u32, argv[i], 10) catch {
                err_msg = "invalid timeout";
                return error.Usage;
            };
        } else if (std.mem.startsWith(u8, arg, "--timeout=")) {
            run_opts.timeout_s = std.fmt.parseInt(u32, arg["--timeout=".len..], 10) catch {
                err_msg = "invalid timeout";
                return error.Usage;
            };
        } else if (try optValue(argv, &i, "--mode", "-m")) |v| {
            run_opts.mode = try parseEnumArg(Mode, "mode", v);
        } else if (try optValue(argv, &i, "--fail-kind", null)) |v| {
            run_opts.fail_kind = try parseEnumArg(FailKind, "failure kind", v);
        } else if (try optValue(argv, &i, "--allow", null)) |v| {
            if (n_allow == allow_buf.len) {
                err_msg = "too many --allow options";
                return error.Usage;
            }
            allow_buf[n_allow] = v;
            n_allow += 1;
            run_opts.allow = allow_buf[0..n_allow];
        } else if (try optValue(argv, &i, "--scenario", "-f")) |v| {
            run_opts.scenario = v;
        } else if (try optValue(argv, &i, "--contain", null)) |v| {
            run_opts.contain = try parseEnumArg(Contain, "containment backend", v);
        } else if (try optValue(argv, &i, "--image", null)) |v| {
            run_opts.image = v;
        } else if (try optValue(argv, &i, "--jobs", "-j")) |v| {
            run_opts.jobs = std.fmt.parseInt(usize, v, 10) catch 0;
            if (run_opts.jobs == 0) {
                err_msg = "invalid number of jobs";
                return error.Usage;
            }
        } else if (try optValue(argv, &i, "--format", null)) |v| {
            run_opts.format = try parseEnumArg(Format, "format", v);
        } else if (std.mem.eql(u8, arg, "--unsafe")) {
            run_opts.unsafe = true;
        } else if (std.mem.eql(u8, arg, "--keep")) {
            run_opts.keep = true;
        } else if (std.mem.eql(u8, arg, "--exhaustive")) {
            run_opts.selection = .exhaustive;
        } else if (try optValue(argv, &i, "--sample", null)) |v| {
            run_opts.selection = .sample;
            run_opts.sample_n = std.fmt.parseInt(usize, v, 10) catch {
                err_msg = "invalid sample size";
                return error.Usage;
            };
        } else if (try optValue(argv, &i, "--seed", null)) |v| {
            run_opts.seed = std.fmt.parseInt(u64, v, 10) catch {
                err_msg = "invalid seed";
                return error.Usage;
            };
        } else if (try optValue(argv, &i, "--signal", "-s")) |v| {
            run_opts.signal = try parseEnumArg(Signal, "signal", v);
        } else if (std.mem.eql(u8, arg, "--bash")) {
            i += 1;
            if (i >= argv.len) {
                err_msg = "--bash requires an argument";
                return error.Usage;
            }
            run_opts.bash = argv[i];
        } else if (std.mem.startsWith(u8, arg, "--bash=")) {
            run_opts.bash = arg["--bash=".len..];
        } else if (std.mem.startsWith(u8, arg, "-")) {
            err_msg = std.fmt.bufPrint(&err_msg_buf, "unknown option: {s}", .{arg}) catch "unknown option";
            return error.Usage;
        } else {
            if (!script_set) {
                run_opts.script = arg;
                script_set = true;
            } else {
                err_msg = std.fmt.bufPrint(&err_msg_buf, "unexpected argument: {s}", .{arg}) catch "unexpected argument";
                return error.Usage;
            }
        }
    }

    // A scenario file may name the script, so a missing script is checked once the scenario is loaded.

    if (run_opts.contain == .container and run_opts.image == null) {
        err_msg = "--contain container needs --image";
        return error.Usage;
    }

    if (run_opts.selection == .sample and run_opts.seed == null) {
        err_msg = "--sample needs --seed, so the subset can be reproduced";
        return error.Usage;
    }

    if (is_run) {
        return Options{ .run = run_opts };
    } else {
        return Options{ .points = run_opts };
    }
}

test "parses run with args after --" {
    const argv = [_][]const u8{ "run", "a b.sh", "--", "x", "--y" };
    const opts = try parse(std.testing.allocator, &argv);
    try std.testing.expect(opts == .run);
    try std.testing.expectEqualStrings("a b.sh", opts.run.script);
    try std.testing.expectEqual(@as(usize, 2), opts.run.args.len);
    try std.testing.expectEqualStrings("x", opts.run.args[0]);
    try std.testing.expectEqualStrings("--y", opts.run.args[1]);
}

test "unknown command is usage error" {
    const argv = [_][]const u8{"frobnicate"};
    try std.testing.expectError(error.Usage, parse(std.testing.allocator, &argv));
}

test "parses mode and signal" {
    const argv = [_][]const u8{ "run", "-m", "crash", "--signal=TERM", "s.sh" };
    const opts = try parse(std.testing.allocator, &argv);
    try std.testing.expectEqual(Mode.crash, opts.run.mode);
    try std.testing.expectEqual(Signal.TERM, opts.run.signal);
}

test "invalid signal is a usage error" {
    const argv = [_][]const u8{ "run", "--signal", "STOP", "s.sh" };
    try std.testing.expectError(error.Usage, parse(std.testing.allocator, &argv));
}

test "parses replay with a shell point" {
    const argv = [_][]const u8{ "replay", "cases/0001-crash-KILL-2", "--shell=crash" };
    const opts = try parse(std.testing.allocator, &argv);
    try std.testing.expectEqualStrings("cases/0001-crash-KILL-2", opts.replay.case_dir);
    try std.testing.expectEqual(ShellAt.crash, opts.replay.shell);
}

test "parses allow and scenario" {
    const argv = [_][]const u8{ "run", "--allow", "curl", "--allow=git:push", "-f", "sc.lua" };
    const opts = try parse(std.testing.allocator, &argv);
    try std.testing.expectEqual(@as(usize, 2), opts.run.allow.len);
    try std.testing.expectEqualStrings("curl", opts.run.allow[0]);
    try std.testing.expectEqualStrings("git:push", opts.run.allow[1]);
    try std.testing.expectEqualStrings("sc.lua", opts.run.scenario.?);
    try std.testing.expectEqualStrings("", opts.run.script);
}

test "parses containment options" {
    const argv = [_][]const u8{ "run", "--contain=container", "--image", "debian:12", "--unsafe", "s.sh" };
    const opts = try parse(std.testing.allocator, &argv);
    try std.testing.expectEqual(Contain.container, opts.run.contain.?);
    try std.testing.expectEqualStrings("debian:12", opts.run.image.?);
    try std.testing.expect(opts.run.unsafe);
    const bad = [_][]const u8{ "run", "--contain", "container", "s.sh" };
    try std.testing.expectError(error.Usage, parse(std.testing.allocator, &bad));
}
