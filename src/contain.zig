//! Containment backends: what keeps a run's writes outside its workspace, and its network traffic, away
//! from the machine. `none` relies on the workspace and the stubs alone. `unshare` (Linux) runs each run in
//! new user, mount and network namespaces with the top-level directories mounted as overlays, so writes
//! outside the workspace land in an upper directory that shellfault lists. `container` runs it in a Docker
//! or Podman container. `sandbox` (macOS) runs it under sandbox-exec, which refuses such writes.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const manifest = @import("manifest.zig");

pub const Backend = enum {
    none,
    unshare,
    container,
    sandbox,
};

pub fn defaultBackend(os: std.Target.Os.Tag) Backend {
    return switch (os) {
        .linux => .unshare,
        .macos => .sandbox,
        else => .none,
    };
}

pub const Decision = struct {
    backend: Backend,
    /// The requested backend could not be used and the run falls back to `none`.
    fell_back: bool,
    /// Running as root without containment, which shellfault refuses unless --unsafe is given.
    refuse: bool,
};

/// The decision table: the requested backend (or the platform default), whether its startup check passed,
/// and whether shellfault runs as root.
pub fn decide(requested: ?Backend, os: std.Target.Os.Tag, check_ok: bool, is_root: bool, unsafe: bool) Decision {
    const want = requested orelse defaultBackend(os);
    const supported = switch (want) {
        .none => true,
        .unshare => os == .linux,
        .sandbox => os == .macos,
        .container => os == .linux or os == .macos,
    };
    const ok = want == .none or (supported and check_ok);
    const backend: Backend = if (ok) want else .none;
    return .{
        .backend = backend,
        .fell_back = !ok,
        .refuse = backend == .none and is_root and !unsafe,
    };
}

/// A path written or removed outside the workspace.
pub const Escape = struct {
    path: []const u8,
    removed: bool,
};

pub fn freeEscapes(gpa: Allocator, list: []Escape) void {
    for (list) |e| gpa.free(e.path);
    gpa.free(list);
}

/// The backend chosen for a session, after its startup check.
pub const Plan = struct {
    backend: Backend = .none,
    /// unshare: the top-level directories mounted as overlays, such as "/etc".
    dirs: []const []const u8 = &.{},
    /// unshare: top-level directories left as they are.
    uncovered: []const []const u8 = &.{},
    /// container: the engine binary and the image.
    engine: []const u8 = "",
    image: []const u8 = "",
    uid: u32 = 0,
    gid: u32 = 0,
    is_root: bool = false,

    pub fn deinit(self: *Plan, gpa: Allocator) void {
        for (self.dirs) |d| gpa.free(d);
        gpa.free(self.dirs);
        for (self.uncovered) |d| gpa.free(d);
        gpa.free(self.uncovered);
        if (self.engine.len > 0) gpa.free(self.engine);
        if (self.image.len > 0) gpa.free(self.image);
        self.* = .{};
    }

    /// One line for the session summary, or null for `none`.
    pub fn describe(self: Plan, gpa: Allocator) !?[]u8 {
        switch (self.backend) {
            .none => return null,
            .unshare => {
                var list: std.ArrayList(u8) = .empty;
                defer list.deinit(gpa);
                for (self.uncovered, 0..) |d, i| {
                    if (i > 0) try list.appendSlice(gpa, ", ");
                    try list.appendSlice(gpa, d);
                }
                return try std.fmt.allocPrint(gpa, "contain: unshare (not covered: {s})\n", .{if (list.items.len > 0) list.items else "none"});
            },
            .container => return try std.fmt.allocPrint(gpa, "contain: container ({s}, image {s})\n", .{ std.fs.path.basename(self.engine), self.image }),
            .sandbox => return try std.fmt.allocPrint(gpa, "contain: sandbox\n", .{}),
        }
    }
};

/// Directories never mounted over: kernel file systems and the run time directory.
const skipped_dirs = [_][]const u8{ "proc", "sys", "dev", "run" };

/// The top-level directory of an absolute path: "/home" for "/home/a/b".
pub fn topLevel(path: []const u8) []const u8 {
    if (path.len < 2 or path[0] != '/') return "/";
    const end = std.mem.indexOfScalarPos(u8, path, 1, '/') orelse path.len;
    return path[0..end];
}

/// The top-level directories an unshare backend may overlay, and the ones it leaves alone. The one that
/// holds the session directory is left alone, because the overlay's upper layer lives in the session.
fn candidates(gpa: Allocator, io: std.Io, session_dir: []const u8, cover: *std.ArrayList([]const u8), skip: *std.ArrayList([]const u8)) !void {
    var root = try std.Io.Dir.openDirAbsolute(io, "/", .{ .iterate = true });
    defer root.close(io);
    const session_top = topLevel(session_dir);
    var it = root.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .directory) continue;
        const path = try std.fmt.allocPrint(gpa, "/{s}", .{e.name});
        var keep = true;
        for (skipped_dirs) |s| {
            if (std.mem.eql(u8, e.name, s)) keep = false;
        }
        if (std.mem.eql(u8, path, session_top)) keep = false;
        // Overlay options cannot hold these characters.
        if (std.mem.indexOfAny(u8, path, ",:\\") != null) keep = false;
        if (keep) try cover.append(gpa, path) else try skip.append(gpa, path);
    }
    std.sort.pdq([]const u8, cover.items, {}, lessThan);
    std.sort.pdq([]const u8, skip.items, {}, lessThan);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// What a forked child needs to enter the namespaces before exec, prepared in the parent.
pub const Prepared = struct {
    uid_map: [:0]u8,
    gid_map: [:0]u8,
    deny_setgroups: bool,
    targets: [][:0]u8,
    options: [][:0]u8,

    pub fn deinit(self: *Prepared, gpa: Allocator) void {
        gpa.free(self.uid_map);
        gpa.free(self.gid_map);
        for (self.targets) |t| gpa.free(t);
        gpa.free(self.targets);
        for (self.options) |o| gpa.free(o);
        gpa.free(self.options);
    }
};

/// The overlay directory for top-level directory `dir` under `root`: root/contain/etc.
fn layerDir(gpa: Allocator, root: []const u8, dir: []const u8) ![]u8 {
    const name = try gpa.dupe(u8, dir[1..]);
    defer gpa.free(name);
    for (name) |*c| {
        if (c.* == '/') c.* = '_';
    }
    return std.fs.path.join(gpa, &.{ root, "contain", name });
}

/// Creates the upper and work directories for `dirs` under `root` and the mount options for them.
pub fn prepare(gpa: Allocator, io: std.Io, plan: Plan, dirs: []const []const u8, root: []const u8) !Prepared {
    const uid_map = if (plan.is_root)
        try gpa.dupeSentinel(u8, "0 0 4294967295", 0)
    else
        try std.fmt.allocPrintSentinel(gpa, "{d} {d} 1", .{ plan.uid, plan.uid }, 0);
    errdefer gpa.free(uid_map);
    const gid_map = if (plan.is_root)
        try gpa.dupeSentinel(u8, "0 0 4294967295", 0)
    else
        try std.fmt.allocPrintSentinel(gpa, "{d} {d} 1", .{ plan.gid, plan.gid }, 0);
    errdefer gpa.free(gid_map);

    var targets: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (targets.items) |t| gpa.free(t);
        targets.deinit(gpa);
    }
    var options: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (options.items) |o| gpa.free(o);
        options.deinit(gpa);
    }
    for (dirs) |d| {
        const layer = try layerDir(gpa, root, d);
        defer gpa.free(layer);
        const upper = try std.fs.path.join(gpa, &.{ layer, "upper" });
        defer gpa.free(upper);
        const work = try std.fs.path.join(gpa, &.{ layer, "work" });
        defer gpa.free(work);
        try std.Io.Dir.cwd().createDirPath(io, upper);
        try std.Io.Dir.cwd().createDirPath(io, work);
        try targets.append(gpa, try gpa.dupeSentinel(u8, d, 0));
        try options.append(gpa, try std.fmt.allocPrintSentinel(gpa, "lowerdir={s},upperdir={s},workdir={s}", .{ d, upper, work }, 0));
    }
    return .{
        .uid_map = uid_map,
        .gid_map = gid_map,
        .deny_setgroups = !plan.is_root,
        .targets = try targets.toOwnedSlice(gpa),
        .options = try options.toOwnedSlice(gpa),
    };
}

const MS_REC: u32 = 0x4000;
const MS_PRIVATE: u32 = 1 << 18;

fn writeProc(path: [*:0]const u8, text: [:0]const u8) bool {
    const fd = std.c.open(path, .{ .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return false;
    defer _ = std.c.close(fd);
    return std.c.write(fd, text.ptr, text.len) == @as(isize, @intCast(text.len));
}

/// Brings the loopback interface of the new network namespace up, so a script can still talk to
/// services it starts itself.
fn loopbackUp() void {
    if (builtin.os.tag != .linux) return;
    const linux = std.os.linux;
    const fd = std.c.socket(linux.AF.INET, linux.SOCK.DGRAM, 0);
    if (fd < 0) return;
    defer _ = std.c.close(fd);
    var req = std.mem.zeroes(linux.ifreq);
    @memcpy(req.ifrn.name[0..2], "lo");
    if (linux.ioctl(fd, linux.SIOCGIFFLAGS, @intFromPtr(&req)) != 0) return;
    req.ifru.flags.UP = true;
    req.ifru.flags.RUNNING = true;
    _ = linux.ioctl(fd, linux.SIOCSIFFLAGS, @intFromPtr(&req));
}

/// Enters new user, mount and network namespaces and mounts the overlays. Runs in the forked child, so
/// it only makes system calls on memory prepared before the fork. Returns how many overlays it mounted,
/// stopping at the first failure; `results` (if given) gets one byte per overlay, '1' when it mounted.
pub fn enter(p: *const Prepared, keep_going: bool, results: ?[]u8) ?usize {
    if (builtin.os.tag != .linux) return null;
    const linux = std.os.linux;
    const flags = linux.CLONE.NEWUSER | linux.CLONE.NEWNS | linux.CLONE.NEWNET;
    if (linux.errno(linux.unshare(flags)) != .SUCCESS) return null;
    if (p.deny_setgroups) {
        if (!writeProc("/proc/self/setgroups", "deny")) return null;
    }
    if (!writeProc("/proc/self/uid_map", p.uid_map)) return null;
    if (!writeProc("/proc/self/gid_map", p.gid_map)) return null;
    if (linux.errno(linux.mount(null, "/", null, MS_REC | MS_PRIVATE, 0)) != .SUCCESS) return null;
    var mounted: usize = 0;
    for (p.targets, p.options, 0..) |t, o, i| {
        const ok = linux.errno(linux.mount("overlay", t.ptr, "overlay", 0, @intFromPtr(o.ptr))) == .SUCCESS;
        if (results) |r| r[i] = if (ok) '1' else '0';
        if (ok) {
            mounted += 1;
        } else if (!keep_going) {
            return null;
        }
    }
    loopbackUp();
    return mounted;
}

/// Makes the overlay work directories deletable: the kernel leaves them with mode 000.
pub fn unlockWorkDirs(gpa: Allocator, io: std.Io, root: []const u8) void {
    const contain_dir = std.fs.path.join(gpa, &.{ root, "contain" }) catch return;
    defer gpa.free(contain_dir);
    var dir = std.Io.Dir.cwd().openDir(io, contain_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        const path = std.fmt.allocPrintSentinel(gpa, "{s}/{s}/work/work", .{ contain_dir, e.name }, 0) catch continue;
        defer gpa.free(path);
        _ = std.c.chmod(path.ptr, 0o700);
    }
}

/// What shellfault itself keeps in a run's directory, next to the workspace.
const run_files = [_][]const u8{ "ws", "ctl", "ctl-recovery", "contain", "sandbox.sb" };

/// Lists what the runs under `root` wrote or removed outside the workspace: every entry in the overlay
/// upper directories, except directories that only hold other entries.
pub fn escapes(gpa: Allocator, io: std.Io, plan: Plan, root: []const u8) ![]Escape {
    var out: std.ArrayList(Escape) = .empty;
    errdefer {
        for (out.items) |e| gpa.free(e.path);
        out.deinit(gpa);
    }
    // Anything a run left next to its workspace, through a path like "$HOME/../..", is outside it too.
    // These are named relative to the run, so that trials and the reference compare.
    if (std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true })) |dir_const| {
        var dir = dir_const;
        defer dir.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        defer {
            for (names.items) |n| gpa.free(n);
            names.deinit(gpa);
        }
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            for (run_files) |known| {
                if (std.mem.eql(u8, e.name, known)) break;
            } else try names.append(gpa, try gpa.dupe(u8, e.name));
        }
        std.sort.pdq([]const u8, names.items, {}, lessThan);
        for (names.items) |n| {
            try out.append(gpa, .{ .path = try std.fmt.allocPrint(gpa, "<run>/{s}", .{n}), .removed = false });
        }
    } else |_| {}
    if (plan.backend != .unshare) return out.toOwnedSlice(gpa);
    for (plan.dirs) |d| {
        const layer = try layerDir(gpa, root, d);
        defer gpa.free(layer);
        const upper = try std.fs.path.join(gpa, &.{ layer, "upper" });
        defer gpa.free(upper);
        const m = manifest.build(gpa, io, upper, &.{}, &.{}) catch continue;
        defer m.deinit(gpa);
        for (m.entries, 0..) |e, i| {
            if (e.kind == .dir) {
                // A directory with entries below it is only the path to them.
                if (i + 1 < m.entries.len and std.mem.startsWith(u8, m.entries[i + 1].path, e.path) and
                    m.entries[i + 1].path.len > e.path.len and m.entries[i + 1].path[e.path.len] == '/') continue;
            }
            try out.append(gpa, .{
                .path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ d, e.path }),
                // Overlay whiteouts are character devices: the path was removed.
                .removed = e.kind == .other,
            });
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Escapes in `got` that are not in `reference`.
pub fn newEscapes(gpa: Allocator, got: []const Escape, reference: []const Escape) ![]Escape {
    var out: std.ArrayList(Escape) = .empty;
    errdefer {
        for (out.items) |e| gpa.free(e.path);
        out.deinit(gpa);
    }
    outer: for (got) |e| {
        for (reference) |r| {
            if (r.removed == e.removed and std.mem.eql(u8, r.path, e.path)) continue :outer;
        }
        try out.append(gpa, .{ .path = try gpa.dupe(u8, e.path), .removed = e.removed });
    }
    return out.toOwnedSlice(gpa);
}

/// Tries every candidate overlay in a throwaway child and keeps the ones that mount.
fn checkUnshare(gpa: Allocator, io: std.Io, session_dir: []const u8, plan: *Plan) !bool {
    if (builtin.os.tag != .linux) return false;
    var cover: std.ArrayList([]const u8) = .empty;
    defer cover.deinit(gpa);
    var skip: std.ArrayList([]const u8) = .empty;
    defer skip.deinit(gpa);
    errdefer {
        for (cover.items) |d| gpa.free(d);
        for (skip.items) |d| gpa.free(d);
    }
    try candidates(gpa, io, session_dir, &cover, &skip);

    const check_root = try std.fs.path.join(gpa, &.{ session_dir, "contain-check" });
    defer gpa.free(check_root);
    defer {
        unlockWorkDirs(gpa, io, check_root);
        std.Io.Dir.cwd().deleteTree(io, check_root) catch {};
    }
    var prepared = try prepare(gpa, io, plan.*, cover.items, check_root);
    defer prepared.deinit(gpa);

    var fds: [2]std.c.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    const results = try gpa.alloc(u8, cover.items.len + 1);
    defer gpa.free(results);
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = std.c.close(fds[0]);
        @memset(results, '0');
        const n = enter(&prepared, true, results[1..]);
        results[0] = if (n != null) '1' else '0';
        _ = std.c.write(fds[1], results.ptr, results.len);
        std.c.exit(0);
    }
    _ = std.c.close(fds[1]);
    @memset(results, '0');
    var got: usize = 0;
    while (got < results.len) {
        const r = std.c.read(fds[0], results[got..].ptr, results.len - got);
        if (r <= 0) break;
        got += @intCast(r);
    }
    _ = std.c.close(fds[0]);
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    if (got != results.len or results[0] != '1') {
        for (cover.items) |d| gpa.free(d);
        for (skip.items) |d| gpa.free(d);
        return false;
    }

    var dirs: std.ArrayList([]const u8) = .empty;
    errdefer dirs.deinit(gpa);
    for (cover.items, results[1..]) |d, ok| {
        if (ok == '1') try dirs.append(gpa, d) else try skip.append(gpa, d);
    }
    std.sort.pdq([]const u8, skip.items, {}, lessThan);
    plan.dirs = try dirs.toOwnedSlice(gpa);
    plan.uncovered = try skip.toOwnedSlice(gpa);
    return plan.dirs.len > 0;
}

/// Runs `argv` quietly and returns whether it exited 0.
fn runQuiet(gpa: Allocator, io: std.Io, argv: []const []const u8) bool {
    const r = std.process.run(gpa, io, .{ .argv = argv }) catch return false;
    gpa.free(r.stdout);
    gpa.free(r.stderr);
    return r.term == .exited and r.term.exited == 0;
}

/// Finds an executable on PATH.
fn findOnPath(gpa: Allocator, name: []const u8) !?[]u8 {
    const path = std.mem.span(std.c.getenv("PATH") orelse return null);
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |dir| {
        const full = try std.fs.path.joinZ(gpa, &.{ dir, name });
        defer gpa.free(full);
        if (std.c.access(full.ptr, std.c.X_OK) == 0) return try gpa.dupe(u8, full);
    }
    return null;
}

pub const Request = struct {
    backend: ?Backend = null,
    image: ?[]const u8 = null,
    unsafe: bool = false,
};

pub var warning_buf: [512]u8 = undefined;
/// Why the requested backend fell back to `none`, for the warning line.
pub var warning: []const u8 = "";

/// Chooses the backend for a session and runs its startup check.
pub fn setup(gpa: Allocator, io: std.Io, session_dir: []const u8, req: Request) !struct { plan: Plan, decision: Decision } {
    warning = "";
    const is_root = std.c.geteuid() == 0 or isTestRoot();
    var plan: Plan = .{ .uid = std.c.getuid(), .gid = std.c.getgid(), .is_root = std.c.geteuid() == 0 };
    errdefer plan.deinit(gpa);
    const want = req.backend orelse defaultBackend(builtin.os.tag);
    var check_ok = false;
    switch (want) {
        .none => check_ok = true,
        .unshare => {
            check_ok = checkUnshare(gpa, io, session_dir, &plan) catch false;
            if (!check_ok) warning = "cannot create user and mount namespaces (on Ubuntu, AppArmor may restrict unprivileged user namespaces)";
        },
        .sandbox => {
            check_ok = builtin.os.tag == .macos and runQuiet(gpa, io, &.{ "/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)", "/usr/bin/true" });
            if (!check_ok) warning = "sandbox-exec is not available";
        },
        .container => {
            const image = req.image orelse return error.MissingImage;
            const engine = (try findOnPath(gpa, "docker")) orelse (try findOnPath(gpa, "podman"));
            if (engine) |e| {
                check_ok = runQuiet(gpa, io, &.{ e, "run", "--rm", "--network", "none", image, "bash", "-c", "true" });
                if (check_ok) {
                    plan.engine = e;
                    plan.image = try gpa.dupe(u8, image);
                } else {
                    gpa.free(e);
                    warning = std.fmt.bufPrint(&warning_buf, "cannot run bash in the image {s}", .{image}) catch "cannot run the image";
                }
            } else warning = "neither docker nor podman is on PATH";
        },
    }
    const d = decide(req.backend, builtin.os.tag, check_ok, is_root, req.unsafe);
    if (d.fell_back and warning.len == 0) warning = "not available on this platform";
    if (d.fell_back) {
        plan.deinit(gpa);
        plan = .{ .uid = std.c.getuid(), .gid = std.c.getgid(), .is_root = std.c.geteuid() == 0 };
    }
    plan.backend = d.backend;
    return .{ .plan = plan, .decision = d };
}

/// Tests set SF_TEST_AS_ROOT=1 to see the root refusal without running as root.
fn isTestRoot() bool {
    const v = std.mem.span(std.c.getenv("SF_TEST_AS_ROOT") orelse return false);
    return std.mem.eql(u8, v, "1");
}

/// The sandbox-exec profile for a run whose files are all under `root`: writes only there and to the
/// terminal and null devices, no network.
pub fn sandboxProfile(gpa: Allocator, root: []const u8) ![]u8 {
    var escaped: std.ArrayList(u8) = .empty;
    defer escaped.deinit(gpa);
    for (root) |c| {
        if (c == '"' or c == '\\') try escaped.append(gpa, '\\');
        try escaped.append(gpa, c);
    }
    return std.fmt.allocPrint(gpa,
        \\(version 1)
        \\(allow default)
        \\(deny file-write*)
        \\(allow file-write* (subpath "{s}") (literal "/dev/null") (literal "/dev/tty") (literal "/dev/dtracehelper") (regex #"^/dev/fd/"))
        \\(deny network*)
        \\
    , .{escaped.items});
}

/// The command line for a run under the plan's backend. `root` holds the run's files; `run_name` names
/// its container. The caller frees the result with freeArgv.
pub fn wrapArgv(
    gpa: Allocator,
    io: std.Io,
    plan: Plan,
    argv: []const []const u8,
    root: []const u8,
    session_dir: []const u8,
    script: []const u8,
    ws: []const u8,
    env: *const std.process.Environ.Map,
    run_name: []const u8,
) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |a| gpa.free(a);
        out.deinit(gpa);
    }
    switch (plan.backend) {
        .none, .unshare => {
            for (argv) |a| try out.append(gpa, try gpa.dupe(u8, a));
        },
        .sandbox => {
            const real = blk: {
                var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                var d = try std.Io.Dir.cwd().openDir(io, root, .{});
                defer d.close(io);
                const n = try d.realPath(io, &buf);
                break :blk try gpa.dupe(u8, buf[0..n]);
            };
            defer gpa.free(real);
            const profile = try sandboxProfile(gpa, real);
            defer gpa.free(profile);
            const profile_path = try std.fs.path.join(gpa, &.{ root, "sandbox.sb" });
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = profile_path, .data = profile });
            try out.append(gpa, try gpa.dupe(u8, "/usr/bin/sandbox-exec"));
            try out.append(gpa, try gpa.dupe(u8, "-f"));
            try out.append(gpa, profile_path);
            for (argv) |a| try out.append(gpa, try gpa.dupe(u8, a));
        },
        .container => {
            try out.append(gpa, try gpa.dupe(u8, plan.engine));
            // --init keeps Bash from being process 1, which would ignore the crash signal.
            for ([_][]const u8{ "run", "--init", "--network", "none", "--name" }) |a| try out.append(gpa, try gpa.dupe(u8, a));
            try out.append(gpa, try containerName(gpa, run_name));
            try out.append(gpa, try gpa.dupe(u8, "--user"));
            try out.append(gpa, try std.fmt.allocPrint(gpa, "{d}:{d}", .{ plan.uid, plan.gid }));
            try out.append(gpa, try gpa.dupe(u8, "-v"));
            try out.append(gpa, try std.fmt.allocPrint(gpa, "{s}:{s}", .{ session_dir, session_dir }));
            const script_dir = std.fs.path.dirname(script) orelse "/";
            try out.append(gpa, try gpa.dupe(u8, "-v"));
            try out.append(gpa, try std.fmt.allocPrint(gpa, "{s}:{s}:ro", .{ script_dir, script_dir }));
            try out.append(gpa, try gpa.dupe(u8, "-w"));
            try out.append(gpa, try gpa.dupe(u8, ws));
            var it = env.iterator();
            while (it.next()) |e| {
                // The image's own PATH finds its tools; the host's would not.
                if (std.mem.eql(u8, e.key_ptr.*, "PATH")) continue;
                try out.append(gpa, try gpa.dupe(u8, "-e"));
                try out.append(gpa, try std.fmt.allocPrint(gpa, "{s}={s}", .{ e.key_ptr.*, e.value_ptr.* }));
            }
            try out.append(gpa, try gpa.dupe(u8, plan.image));
            // Bash from the image runs the script.
            try out.append(gpa, try gpa.dupe(u8, "bash"));
            for (argv[1..]) |a| try out.append(gpa, try gpa.dupe(u8, a));
        },
    }
    return out.toOwnedSlice(gpa);
}

pub fn freeArgv(gpa: Allocator, argv: [][]const u8) void {
    for (argv) |a| gpa.free(a);
    gpa.free(argv);
}

/// Container names allow letters, digits, '_', '.' and '-'.
pub fn containerName(gpa: Allocator, run_name: []const u8) ![]u8 {
    const name = try std.fmt.allocPrint(gpa, "sf-{s}", .{run_name});
    for (name) |*c| {
        switch (c.*) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '.', '-' => {},
            else => c.* = '_',
        }
    }
    return name;
}

/// Paths `docker diff` lists that the engine made, not the script: the mount points, the directories
/// created to hold them, what is inside them, and the init process that --init adds.
pub fn containerNoise(path: []const u8, mounts: []const []const u8) bool {
    for ([_][]const u8{ "/sbin/docker-init", "/usr/sbin/docker-init", "/run/podman-init", "/dev/init" }) |p| {
        if (std.mem.eql(u8, path, p)) return true;
    }
    for (mounts) |m| {
        // An ancestor of the mount point, the mount point, or a path below it.
        if (std.mem.startsWith(u8, m, path) and (m.len == path.len or m[path.len] == '/')) return true;
        if (std.mem.startsWith(u8, path, m) and (path.len == m.len or path[m.len] == '/')) return true;
    }
    return false;
}

/// After a container run: lists what it added or removed outside the mounted session (from `docker diff`)
/// and removes the container, which also stops one left running by a timeout.
pub fn finishContainer(gpa: Allocator, io: std.Io, plan: Plan, run_name: []const u8, mounts: []const []const u8, out: *std.ArrayList(Escape)) void {
    if (plan.backend != .container) return;
    const name = containerName(gpa, run_name) catch return;
    defer gpa.free(name);
    const res = std.process.run(gpa, io, .{ .argv = &.{ plan.engine, "diff", name } }) catch null;
    if (res) |r| {
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        var it = std.mem.tokenizeScalar(u8, r.stdout, '\n');
        while (it.next()) |line| {
            if (line.len < 3 or line[1] != ' ') continue;
            const path = line[2..];
            const removed = line[0] == 'D';
            if (line[0] != 'A' and !removed) continue;
            if (containerNoise(path, mounts)) continue;
            out.append(gpa, .{ .path = gpa.dupe(u8, path) catch continue, .removed = removed }) catch {};
        }
    }
    _ = runQuiet(gpa, io, &.{ plan.engine, "rm", "-f", name });
}

const testing = std.testing;

test "backend decision table" {
    // Platform defaults.
    try testing.expectEqual(Backend.unshare, decide(null, .linux, true, false, false).backend);
    try testing.expectEqual(Backend.sandbox, decide(null, .macos, true, false, false).backend);
    try testing.expectEqual(Backend.none, decide(null, .freebsd, true, false, false).backend);
    // A failed check falls back to none with a warning.
    const d = decide(.unshare, .linux, false, false, false);
    try testing.expectEqual(Backend.none, d.backend);
    try testing.expect(d.fell_back);
    // A backend for another platform falls back too.
    try testing.expect(decide(.sandbox, .linux, true, false, false).fell_back);
    try testing.expect(decide(.unshare, .macos, true, false, false).fell_back);
    // none is never a fallback.
    try testing.expect(!decide(.none, .linux, false, false, false).fell_back);
    // Root without containment is refused unless --unsafe.
    try testing.expect(decide(.none, .linux, true, true, false).refuse);
    try testing.expect(!decide(.none, .linux, true, true, true).refuse);
    try testing.expect(decide(.unshare, .linux, false, true, false).refuse);
    try testing.expect(!decide(.unshare, .linux, true, true, false).refuse);
    try testing.expect(!decide(.container, .linux, true, true, false).refuse);
}

test "top-level directory of a path" {
    try testing.expectEqualStrings("/home", topLevel("/home/a/b"));
    try testing.expectEqualStrings("/tmp", topLevel("/tmp"));
    try testing.expectEqualStrings("/", topLevel("/"));
}

test "sandbox profile denies writes outside the run and the network" {
    const text = try sandboxProfile(testing.allocator, "/private/tmp/s \"x\"/runs/t");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\(version 1)
        \\(allow default)
        \\(deny file-write*)
        \\(allow file-write* (subpath "/private/tmp/s \"x\"/runs/t") (literal "/dev/null") (literal "/dev/tty") (literal "/dev/dtracehelper") (regex #"^/dev/fd/"))
        \\(deny network*)
        \\
    , text);
}

test "container noise is left out of escapes" {
    const mounts = [_][]const u8{ "/tmp/a/session", "/work/scripts" };
    try testing.expect(containerNoise("/tmp", &mounts));
    try testing.expect(containerNoise("/tmp/a", &mounts));
    try testing.expect(containerNoise("/tmp/a/session/runs/x", &mounts));
    try testing.expect(containerNoise("/usr/sbin/docker-init", &mounts));
    try testing.expect(!containerNoise("/tmp/scratch", &mounts));
    try testing.expect(!containerNoise("/tmp/a/sessionx", &mounts));
    try testing.expect(!containerNoise("/etc/app.conf", &mounts));
}

test "container names keep only allowed characters" {
    const name = try containerName(testing.allocator, "session-1/trial 2");
    defer testing.allocator.free(name);
    try testing.expectEqualStrings("sf-session-1_trial_2", name);
}

test "escapes the reference also had are left out" {
    const gpa = testing.allocator;
    const got = [_]Escape{ .{ .path = "/etc/a", .removed = false }, .{ .path = "/etc/b", .removed = false } };
    const ref = [_]Escape{.{ .path = "/etc/a", .removed = false }};
    const n = try newEscapes(gpa, &got, &ref);
    defer freeEscapes(gpa, n);
    try testing.expectEqual(@as(usize, 1), n.len);
    try testing.expectEqualStrings("/etc/b", n[0].path);
}
