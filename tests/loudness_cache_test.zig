//! The loudness cache and its file format.

const std = @import("std");
const cache = @import("loudness_cache");

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const a: cache.Entry = .{ .hash = 1, .frames = 100, .lufs = -14.5, .peak = 0.75, .target = -10, .reduction = 6, .gain_db = 4.25 };
const b: cache.Entry = .{ .hash = 2, .frames = 200, .lufs = -9, .peak = 1 }; // no gain yet

test "entries survive a round trip through the file format" {
    var c: cache.Cache = .{};
    defer c.deinit(gpa);
    c.put(gpa, a);
    c.put(gpa, b);
    const bytes = try c.serialize(gpa);
    defer gpa.free(bytes);

    var read: cache.Cache = .{};
    defer read.deinit(gpa);
    read.parse(gpa, bytes);
    try expectEqual(a, cache.find(read.items.items, 1, 100).?);
    const got = cache.find(read.items.items, 2, 200).?;
    try expect(!got.hasGain(-10, 6));
    try expect(cache.find(read.items.items, 1, 101) == null);
    try expect(!read.changed);
}

test "only a real change marks the cache as changed" {
    var c: cache.Cache = .{};
    defer c.deinit(gpa);
    c.put(gpa, b);
    try expect(c.changed);
    c.changed = false;
    c.put(gpa, b);
    try expect(!c.changed);
    var newer = b;
    newer.target = -12;
    newer.reduction = 3;
    c.put(gpa, newer);
    try expect(c.changed);
    try expectEqual(@as(usize, 1), c.items.items.len);
}

test "a damaged, cut short or outdated file is ignored" {
    var c: cache.Cache = .{};
    defer c.deinit(gpa);
    c.put(gpa, a);
    const bytes = try c.serialize(gpa);
    defer gpa.free(bytes);

    var read: cache.Cache = .{};
    defer read.deinit(gpa);
    read.parse(gpa, "");
    read.parse(gpa, bytes[0 .. bytes.len - 1]);
    bytes[bytes.len - 1] ^= 1;
    read.parse(gpa, bytes);
    bytes[bytes.len - 1] ^= 1;
    bytes[4] +%= 1; // version
    read.parse(gpa, bytes);
    try expectEqual(@as(usize, 0), read.items.items.len);
}
