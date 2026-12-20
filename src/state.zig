//! The end state of a run: the workspace manifest with the scenario's ignore rules and normalizers
//! applied, plus the output of its probes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const manifest = @import("manifest.zig");
const workspace = @import("workspace.zig");
const supervise = @import("supervise.zig");
const scenario = @import("scenario.zig");

pub const Settings = struct {
    /// Default ignores plus the scenario's.
    ignores: []const []const u8,
    scenario: ?*scenario.Scenario = null,
    /// Bash that runs the probes.
    bash_exe: []const u8,
    timeout_s: u32,
};

/// Default ignores followed by the scenario's, owned by the caller.
pub fn ignoreList(gpa: Allocator, sc: ?*scenario.Scenario) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(gpa);
    try list.appendSlice(gpa, &workspace.default_ignores);
    if (sc) |s| try list.appendSlice(gpa, s.ignore);
    return list.toOwnedSlice(gpa);
}

fn wsTokens(io: std.Io, ws: []const u8, real_buf: *[std.Io.Dir.max_path_bytes]u8, out: *[4][]const u8, extra: []const []const u8) ![]const []const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, ws, .{});
    defer dir.close(io);
    const n = try dir.realPath(io, real_buf);
    var count: usize = 0;
    out[count] = ws;
    count += 1;
    if (!std.mem.eql(u8, ws, real_buf[0..n])) {
        out[count] = real_buf[0..n];
        count += 1;
    }
    for (extra) |t| {
        if (count == out.len) break;
        out[count] = t;
        count += 1;
    }
    return out[0..count];
}

/// Captures the state of `ws`. `extra_tokens` are other workspace paths that may appear in its files
/// (a rerun starts from a copy of another workspace). Probes run with `env` and write their output under
/// `ctl`; with no env, probes are skipped.
pub fn capture(
    gpa: Allocator,
    io: std.Io,
    settings: Settings,
    ws: []const u8,
    extra_tokens: []const []const u8,
    env: ?*const std.process.Environ.Map,
    ctl: []const u8,
) !manifest.Manifest {
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var tokens_buf: [4][]const u8 = undefined;
    const tokens = try wsTokens(io, ws, &real_buf, &tokens_buf, extra_tokens);

    var m = try manifest.build(gpa, io, ws, settings.ignores, tokens);
    errdefer m.deinit(gpa);
    const sc = settings.scenario orelse return m;

    if (sc.normalize.len > 0) {
        for (m.entries) |*e| {
            if (e.kind != .file) continue;
            const path = try std.fs.path.join(gpa, &.{ ws, e.path });
            defer gpa.free(path);
            const raw = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(manifest.max_normalize_file_size)) catch continue;
            defer gpa.free(raw);
            const replaced = try manifest.replaceTokens(gpa, raw, tokens);
            defer if (replaced) |r| gpa.free(r);
            const text = replaced orelse raw;
            const normalized = (try sc.normalizeText(gpa, e.path, text)) orelse continue;
            defer gpa.free(normalized);
            std.crypto.hash.sha2.Sha256.hash(normalized, &e.sha256, .{});
            e.size = normalized.len;
        }
    }

    if (sc.probes.len > 0) {
        const run_env = env orelse return m;
        var probe_env = try run_env.clone(gpa);
        defer probe_env.deinit();
        // Probes look at the state; they are not part of the traced run.
        _ = probe_env.swapRemove("BASH_ENV");
        _ = probe_env.swapRemove("SF_FAULT");

        var entries: std.ArrayList(manifest.Entry) = .empty;
        errdefer entries.deinit(gpa);
        try entries.appendSlice(gpa, m.entries);
        for (sc.probes) |probe| {
            const out_name = try std.fmt.allocPrint(gpa, "probe-{s}.out", .{probe.name});
            defer gpa.free(out_name);
            const out_path = try std.fs.path.join(gpa, &.{ ctl, out_name });
            defer gpa.free(out_path);
            const err_path = try std.fs.path.join(gpa, &.{ ctl, "probe.err" });
            defer gpa.free(err_path);
            const run_id = try std.fmt.allocPrint(gpa, "probe-{s}", .{probe.name});
            defer gpa.free(run_id);
            const res = try supervise.run(gpa, .{
                .argv = &.{ settings.bash_exe, "-c", probe.command },
                .env = &probe_env,
                .cwd = ws,
                .stdout_path = out_path,
                .stderr_path = err_path,
                .timeout_ms = settings.timeout_s * 1000,
                .run_id = run_id,
            });
            const raw = std.Io.Dir.cwd().readFileAlloc(io, out_path, gpa, .limited(manifest.max_normalize_file_size)) catch try gpa.dupe(u8, "");
            defer gpa.free(raw);
            const replaced = try manifest.replaceTokens(gpa, raw, tokens);
            defer if (replaced) |r| gpa.free(r);
            const text = replaced orelse raw;
            // A failing probe is part of the state too: its status goes into the hash.
            var h = std.crypto.hash.sha2.Sha256.init(.{});
            h.update(text);
            const status_text = switch (res.exit) {
                .code => |code| try std.fmt.allocPrint(gpa, "\x00exit {d}", .{code}),
                .signal => |sig| try std.fmt.allocPrint(gpa, "\x00signal {d}", .{sig}),
            };
            defer gpa.free(status_text);
            if (!(res.exit == .code and res.exit.code == 0)) h.update(status_text);
            var e: manifest.Entry = .{
                .path = try std.fmt.allocPrint(gpa, "probe:{s}", .{probe.name}),
                .kind = .file,
                .mode = 0,
                .size = text.len,
                .sha256 = undefined,
                .link = "",
            };
            h.final(&e.sha256);
            try entries.append(gpa, e);
        }
        gpa.free(m.entries);
        m.entries = try entries.toOwnedSlice(gpa);
        manifest.sortEntries(&m);
    }
    return m;
}
