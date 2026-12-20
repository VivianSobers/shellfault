//! The end state of a run: the workspace manifest with the scenario's ignore rules and normalizers
//! applied.
const std = @import("std");
const Allocator = std.mem.Allocator;
const manifest = @import("manifest.zig");
const workspace = @import("workspace.zig");
const scenario = @import("scenario.zig");

pub const Settings = struct {
    /// Default ignores plus the scenario's.
    ignores: []const []const u8,
    scenario: ?*scenario.Scenario = null,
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
/// (a rerun starts from a copy of another workspace).
pub fn capture(
    gpa: Allocator,
    io: std.Io,
    settings: Settings,
    ws: []const u8,
    extra_tokens: []const []const u8,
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

    return m;
}
