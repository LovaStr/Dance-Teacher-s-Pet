//! M3U / M3U8 play lists: UTF-8 text, one path per line, `#` lines are comments.
//! Pure (no file access), so it can be unit-tested (see tests/m3u_test.zig).

const std = @import("std");

const bom = "\xEF\xBB\xBF";

pub fn isPlaylist(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".m3u8") or std.ascii.endsWithIgnoreCase(path, ".m3u");
}

/// The folder part of a path, without the trailing separator ("" if none).
pub fn dirOf(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfAny(u8, path, "/\\") orelse return "";
    return path[0..slash];
}

/// The path lines of a play list, in order.
pub const Lines = struct {
    it: std.mem.SplitIterator(u8, .scalar),

    pub fn init(text: []const u8) Lines {
        const body = if (std.mem.startsWith(u8, text, bom)) text[bom.len..] else text;
        return .{ .it = std.mem.splitScalar(u8, body, '\n') };
    }

    pub fn next(self: *Lines) ?[]const u8 {
        while (self.it.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            return line;
        }
        return null;
    }
};

fn isSep(c: u8) bool {
    return c == '/' or c == '\\';
}

fn hasDrive(path: []const u8) bool {
    return path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':';
}

/// The path that `line` means in a play list (or working directory) `dir`.
/// Caller owns the result.
pub fn resolve(gpa: std.mem.Allocator, dir: []const u8, line: []const u8) std.mem.Allocator.Error![]u8 {
    if (hasDrive(line) or dir.len == 0) return gpa.dupe(u8, line);
    if (line.len > 0 and isSep(line[0])) {
        // A network path is complete; "\music\a.mp3" is on the drive of `dir`.
        const network = line.len > 1 and isSep(line[1]);
        const drive = if (!network and hasDrive(dir)) dir[0..2] else "";
        return std.mem.concat(gpa, u8, &.{ drive, line });
    }
    const sep: []const u8 = if (isSep(dir[dir.len - 1])) "" else "/";
    return std.mem.concat(gpa, u8, &.{ dir, sep, line });
}

/// `path` relative to `dir` if it lies in or below it, else `path` unchanged.
/// Like Windows, ignores (ASCII) case and treats both separators as equal.
pub fn relativeTo(dir: []const u8, path: []const u8) []const u8 {
    const base = std.mem.trimEnd(u8, dir, "/\\");
    if (base.len == 0 or path.len <= base.len + 1 or !isSep(path[base.len])) return path;
    for (base, path[0..base.len]) |a, b| {
        if (isSep(a) and isSep(b)) continue;
        if (std.ascii.toLower(a) != std.ascii.toLower(b)) return path;
    }
    return path[base.len + 1 ..];
}

/// Append the line for the track at `path` to the text of a play list in `dir`.
pub fn appendEntry(gpa: std.mem.Allocator, out: *std.ArrayList(u8), dir: []const u8, path: []const u8) std.mem.Allocator.Error!void {
    const line = relativeTo(dir, path);
    // Keep a file name starting with '#' from being read back as a comment.
    if (line.len > 0 and line[0] == '#') try out.appendSlice(gpa, "./");
    try out.appendSlice(gpa, line);
    try out.appendSlice(gpa, "\r\n");
}
