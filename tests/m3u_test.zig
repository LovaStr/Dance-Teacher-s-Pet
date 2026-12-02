const std = @import("std");
const m3u = @import("m3u");
const testing = std.testing;

test "isPlaylist" {
    try testing.expect(m3u.isPlaylist("a.m3u8"));
    try testing.expect(m3u.isPlaylist("C:\\x\\A.M3U"));
    try testing.expect(!m3u.isPlaylist("a.mp3"));
}

test "lines skip the byte order mark, comments and blank lines" {
    var it = m3u.Lines.init("\xEF\xBB\xBF#EXTM3U\r\n\r\n#EXTINF:1,x\r\na.mp3\r\nsub\\b å.flac  \nc.wav");
    try testing.expectEqualStrings("a.mp3", it.next().?);
    try testing.expectEqualStrings("sub\\b å.flac", it.next().?);
    try testing.expectEqualStrings("c.wav", it.next().?);
    try testing.expect(it.next() == null);
}

fn expectResolved(expected: []const u8, dir: []const u8, line: []const u8) !void {
    const got = try m3u.resolve(testing.allocator, dir, line);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "resolve" {
    try expectResolved("C:\\music/a.mp3", "C:\\music", "a.mp3");
    try expectResolved("C:/a.mp3", "C:", "a.mp3");
    try expectResolved("D:\\b.mp3", "C:\\music", "D:\\b.mp3");
    try expectResolved("C:\\other\\b.mp3", "C:\\music", "\\other\\b.mp3");
    try expectResolved("\\\\server\\b.mp3", "C:\\music", "\\\\server\\b.mp3");
    try expectResolved("a.mp3", "", "a.mp3");
    try testing.expectEqualStrings("C:\\music", m3u.dirOf("C:\\music\\list.m3u8"));
    try testing.expectEqualStrings("", m3u.dirOf("list.m3u8"));
}

test "relativeTo" {
    try testing.expectEqualStrings("a.mp3", m3u.relativeTo("C:\\Music", "c:/music/a.mp3"));
    try testing.expectEqualStrings("x/a.mp3", m3u.relativeTo("C:\\Music", "C:\\Music\\x/a.mp3"));
    try testing.expectEqualStrings("C:\\Musicals\\a.mp3", m3u.relativeTo("C:\\Music", "C:\\Musicals\\a.mp3"));
    try testing.expectEqualStrings("D:\\a.mp3", m3u.relativeTo("C:\\Music", "D:\\a.mp3"));
}

test "appendEntry output reads back" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try m3u.appendEntry(testing.allocator, &out, "C:\\m", "C:\\m\\#1.mp3");
    try m3u.appendEntry(testing.allocator, &out, "C:\\m", "D:\\b.mp3");
    var it = m3u.Lines.init(out.items);
    try testing.expectEqualStrings("./#1.mp3", it.next().?);
    try testing.expectEqualStrings("D:\\b.mp3", it.next().?);
    try testing.expect(it.next() == null);
}
