//! Remembers each track's loudness and normalization gain, keyed by a hash of
//! its decoded audio, so a file that was moved, renamed or retagged is still
//! found. Pure code: the caller reads and writes the bytes (see `parse` and
//! `serialize`). Used by one thread; a worker gets a copy of `items`.

const std = @import("std");

/// Bump when loudness measurement, normalization, decoding or the format below
/// changes: older files are then ignored and everything is calculated again.
pub const version: u32 = 1;

pub const Entry = struct {
    /// `hashSamples` and frame count of the decoded track.
    hash: u64,
    frames: u64,
    /// The measurement of the track (depends on the audio only).
    lufs: f64,
    peak: f32,
    /// The settings `gain_db` was computed for. NaN while there is no gain.
    target: f32 = std.math.nan(f32),
    reduction: f32 = std.math.nan(f32),
    gain_db: f64 = 0,

    /// True if `gain_db` is the gain for these settings.
    pub fn hasGain(self: Entry, target: f32, reduction: f32) bool {
        return self.target == target and self.reduction == reduction;
    }
};

pub fn hashSamples(samples: []const f32) u64 {
    return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(samples));
}

pub fn find(items: []const Entry, hash: u64, frames: u64) ?Entry {
    for (items) |e| {
        if (e.hash == hash and e.frames == frames) return e;
    }
    return null;
}

const magic = "DTPL";
const header_len = magic.len + 4 + 8; // magic, version, checksum of the records
const record_len = 8 + 8 + 8 + 4 + 4 + 4 + 8;

pub const Cache = struct {
    items: std.ArrayList(Entry) = .empty,
    /// An entry changed since the last `serialize`.
    changed: bool = false,

    pub fn deinit(self: *Cache, gpa: std.mem.Allocator) void {
        self.items.deinit(gpa);
    }

    /// Add `entry`, replacing the one for the same audio. Running out of memory
    /// only means the track is calculated again next time.
    pub fn put(self: *Cache, gpa: std.mem.Allocator, entry: Entry) void {
        for (self.items.items) |*e| {
            if (e.hash != entry.hash or e.frames != entry.frames) continue;
            // Compared as bytes, because NaN is not equal to itself.
            if (std.mem.eql(u8, &encode(e.*), &encode(entry))) return;
            e.* = entry;
            self.changed = true;
            return;
        }
        self.items.append(gpa, entry) catch return;
        self.changed = true;
    }

    /// Add the entries of a file written by `serialize`. A damaged file or one
    /// of another version is ignored as a whole.
    pub fn parse(self: *Cache, gpa: std.mem.Allocator, bytes: []const u8) void {
        if (bytes.len < header_len or !std.mem.eql(u8, bytes[0..magic.len], magic)) return;
        if (std.mem.readInt(u32, bytes[4..8], .little) != version) return;
        const body = bytes[header_len..];
        if (body.len % record_len != 0) return;
        if (std.mem.readInt(u64, bytes[8..16], .little) != std.hash.Wyhash.hash(0, body)) return;
        var i: usize = 0;
        while (i < body.len) : (i += record_len) {
            self.items.append(gpa, decode(body[i..][0..record_len])) catch return;
        }
    }

    /// The file contents for the current entries (caller owns them).
    pub fn serialize(self: *Cache, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        const out = try gpa.alloc(u8, header_len + self.items.items.len * record_len);
        for (self.items.items, 0..) |e, i| out[header_len + i * record_len ..][0..record_len].* = encode(e);
        out[0..magic.len].* = magic.*;
        std.mem.writeInt(u32, out[4..8], version, .little);
        std.mem.writeInt(u64, out[8..16], std.hash.Wyhash.hash(0, out[header_len..]), .little);
        self.changed = false;
        return out;
    }
};

fn encode(e: Entry) [record_len]u8 {
    var b: [record_len]u8 = undefined;
    std.mem.writeInt(u64, b[0..8], e.hash, .little);
    std.mem.writeInt(u64, b[8..16], e.frames, .little);
    std.mem.writeInt(u64, b[16..24], @bitCast(e.lufs), .little);
    std.mem.writeInt(u32, b[24..28], @bitCast(e.peak), .little);
    std.mem.writeInt(u32, b[28..32], @bitCast(e.target), .little);
    std.mem.writeInt(u32, b[32..36], @bitCast(e.reduction), .little);
    std.mem.writeInt(u64, b[36..44], @bitCast(e.gain_db), .little);
    return b;
}

fn decode(b: *const [record_len]u8) Entry {
    return .{
        .hash = std.mem.readInt(u64, b[0..8], .little),
        .frames = std.mem.readInt(u64, b[8..16], .little),
        .lufs = @bitCast(std.mem.readInt(u64, b[16..24], .little)),
        .peak = @bitCast(std.mem.readInt(u32, b[24..28], .little)),
        .target = @bitCast(std.mem.readInt(u32, b[28..32], .little)),
        .reduction = @bitCast(std.mem.readInt(u32, b[32..36], .little)),
        .gain_db = @bitCast(std.mem.readInt(u64, b[36..44], .little)),
    };
}
