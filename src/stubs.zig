//! Stubs for commands that act outside the workspace. During every run of a session the preload replaces
//! them with functions that record the call in the effects journal instead of running the command.
const std = @import("std");
const Allocator = std.mem.Allocator;
const scenario = @import("scenario.zig");

/// Commands stubbed by default. "git:push" stubs only `git push`; "rsync:remote" stubs rsync only when an
/// argument names a remote host.
pub const default_deny = [_][]const u8{
    "curl",      "wget",       "ssh",        "scp",          "sftp",         "rsync:remote",
    "systemctl", "service",    "launchctl",  "apt-get",      "apt",          "dpkg",
    "dnf",       "yum",        "rpm",        "zypper",       "pacman",       "apk",
    "brew",      "port",       "snap",       "flatpak",      "docker",       "podman",
    "kubectl",   "helm",       "useradd",    "userdel",      "usermod",      "groupadd",
    "groupdel",  "passwd",     "chpasswd",   "crontab",      "sudo",         "su",
    "doas",      "mount",      "umount",     "reboot",       "shutdown",     "halt",
    "poweroff",  "git:push",   "npm:publish", "twine:upload", "gem:push",    "cargo:publish",
};

fn commandOf(entry: []const u8) []const u8 {
    const colon = std.mem.indexOfScalar(u8, entry, ':') orelse return entry;
    return entry[0..colon];
}

/// `--allow git` and `--allow git:push` both let `git push` run.
fn allowed(allow: []const []const u8, entry: []const u8) bool {
    for (allow) |a| {
        if (std.mem.eql(u8, a, entry) or std.mem.eql(u8, a, commandOf(entry))) return true;
    }
    return false;
}

/// The stub list the preload reads from SF_STUBS: default entries, minus --allow, plus the scenario's
/// stubs (which replace a default entry for the same command).
pub fn list(gpa: Allocator, sc: ?*scenario.Scenario, allow: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (default_deny) |entry| {
        const cmd = commandOf(entry);
        if (allowed(allow, entry)) continue;
        if (sc) |s| {
            var replaced = false;
            for (s.stubs) |st| {
                if (std.mem.eql(u8, st.cmd, cmd)) replaced = true;
            }
            if (replaced) continue;
        }
        if (out.items.len > 0) try out.append(gpa, ' ');
        try out.appendSlice(gpa, entry);
    }
    if (sc) |s| {
        for (s.stubs) |st| {
            if (out.items.len > 0) try out.append(gpa, ' ');
            try out.appendSlice(gpa, st.cmd);
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Writes the scenario's stub markers, output, status and Bash files into session/stubs and points the run
/// environment at them.
pub fn setup(
    gpa: Allocator,
    io: std.Io,
    session_dir: []const u8,
    sc: ?*scenario.Scenario,
    allow: []const []const u8,
    env: *std.process.Environ.Map,
) !void {
    const dir_path = try std.fs.path.join(gpa, &.{ session_dir, "stubs" });
    defer gpa.free(dir_path);
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);

    if (sc) |s| {
        for (s.stubs) |st| {
            // Marks the stub as the scenario's, so the preload defines it even when the command is not
            // installed (a default stub is defined only for an installed command).
            const marker = try std.fmt.allocPrint(gpa, "{s}.scenario", .{st.cmd});
            defer gpa.free(marker);
            try dir.writeFile(io, .{ .sub_path = marker, .data = "" });
            if (st.stdout) |text| {
                const name = try std.fmt.allocPrint(gpa, "{s}.stdout", .{st.cmd});
                defer gpa.free(name);
                try dir.writeFile(io, .{ .sub_path = name, .data = text });
            }
            if (st.status) |code| {
                const name = try std.fmt.allocPrint(gpa, "{s}.status", .{st.cmd});
                defer gpa.free(name);
                var buf: [8]u8 = undefined;
                try dir.writeFile(io, .{ .sub_path = name, .data = try std.fmt.bufPrint(&buf, "{d}\n", .{code}) });
            }
            if (st.bash) |file| {
                const text = std.Io.Dir.cwd().readFileAlloc(io, file, gpa, .limited(1024 * 1024)) catch {
                    scenario.err_msg = "cannot read a stub's bash file";
                    return error.Scenario;
                };
                defer gpa.free(text);
                const name = try std.fmt.allocPrint(gpa, "{s}.bash", .{st.cmd});
                defer gpa.free(name);
                try dir.writeFile(io, .{ .sub_path = name, .data = text });
            }
        }
    }

    const stub_list = try list(gpa, sc, allow);
    defer gpa.free(stub_list);
    try env.put("SF_STUBS", stub_list);
    try env.put("SF_STUBS_DIR", dir_path);
}

/// One effects journal line: command, arguments as Bash would quote them, working directory, stdin hash.
pub const Effect = struct {
    cmd: []const u8,
    args: []const u8,
};

/// Parses an effects journal. Slices point into `text`.
pub fn parseJournal(gpa: Allocator, text: []const u8) ![]Effect {
    var out: std.ArrayList(Effect) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var f = std.mem.splitScalar(u8, line, '\t');
        const cmd = f.next() orelse continue;
        const args = f.next() orelse "";
        try out.append(gpa, .{ .cmd = cmd, .args = args });
    }
    return out.toOwnedSlice(gpa);
}

test "allow removes a default stub and scenario stubs are added" {
    const gpa = std.testing.allocator;
    const allow = [_][]const u8{"curl"};
    const text = try list(gpa, null, &allow);
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "curl") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "wget") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "git:push") != null);
}

test "allow takes a command or a command with its subcommand" {
    const gpa = std.testing.allocator;
    const allow = [_][]const u8{ "git:push", "rsync" };
    const text = try list(gpa, null, &allow);
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "git:push") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "rsync") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "npm:publish") != null);
}

test "journal lines are parsed" {
    const gpa = std.testing.allocator;
    const effects = try parseJournal(gpa, "curl\t-X POST https://h\t/w\tabc\nssh\thost\t/w\t-\n");
    defer gpa.free(effects);
    try std.testing.expectEqual(@as(usize, 2), effects.len);
    try std.testing.expectEqualStrings("-X POST https://h", effects[0].args);
}
