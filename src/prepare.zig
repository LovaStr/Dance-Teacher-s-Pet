//! Everything about loading a track that is slow and needs no audio device:
//! decoding, measuring, normalizing and analysing the loudness graph. It touches
//! no shared state, so it can run on any thread (see preload.zig).

const std = @import("std");
const decoder = @import("decoder.zig");
const loudness = @import("loudness.zig");
const waveform = @import("waveform.zig");
pub const cache = @import("loudness_cache.zig");

/// The settings the prepared samples depend on. The loudness is always measured
/// over the whole file, so the dancer mode is not one of them.
pub const NormKey = struct { on: bool, target: f32, reduction: f32 };

/// A track ready to be handed to a player. Owns all its memory.
pub const Prepared = struct {
    /// The samples as they will sound (normalized, not yet faded).
    track: *decoder.Track,
    /// The samples as decoded. Empty if memory ran out, in which case `track`
    /// is left as decoded.
    source: []f32,
    /// Measured loudness (null when it could not be measured).
    loudness: ?loudness.Result,
    /// Loudness graph of `track`.
    peaks: *waveform.Peaks,
    key: NormKey,
    /// What to remember about this track (null when it could not be measured).
    entry: ?cache.Entry,

    pub fn deinit(self: Prepared, gpa: std.mem.Allocator) void {
        self.track.destroy(gpa);
        gpa.free(self.source);
        gpa.destroy(self.peaks);
    }
};

/// Decode `path` and bring it to the loudness `key` asks for. What `known` (the
/// entries of the loudness cache) has about this audio is not calculated again.
pub fn prepare(gpa: std.mem.Allocator, path: []const u8, key: NormKey, known: []const cache.Entry) decoder.Error!Prepared {
    const t = try decoder.load(gpa, path);
    errdefer t.destroy(gpa);
    const peaks = try gpa.create(waveform.Peaks);

    const hash = cache.hashSamples(t.samples);
    const frames: u64 = t.frameCount();
    var entry = cache.find(known, hash, frames);
    var measured: ?loudness.Result = null;
    if (entry) |e| {
        measured = .{ .lufs = e.lufs, .peak = e.peak };
    } else if (loudness.measure(gpa, t.samples)) |m| {
        measured = m;
        entry = .{ .hash = hash, .frames = frames, .lufs = m.lufs, .peak = m.peak };
    }
    const source: []f32 = gpa.dupe(f32, t.samples) catch &.{};
    if (key.on and entry != null and source.len == t.samples.len) {
        normalize(gpa, source, t.samples, &entry.?, key);
    }
    waveform.analyze(peaks, t.samples);
    return .{ .track = t, .source = source, .loudness = measured, .peaks = peaks, .key = key, .entry = entry };
}

/// Fill `out` with `source` normalized for `key`, using the gain in `entry` if
/// it was computed for these settings and storing it there otherwise.
pub fn normalize(gpa: std.mem.Allocator, source: []const f32, out: []f32, entry: *cache.Entry, key: NormKey) void {
    if (entry.hasGain(key.target, key.reduction) and
        loudness.applyGain(gpa, source, out, entry.gain_db, key.reduction)) return;
    const m: loudness.Result = .{ .lufs = entry.lufs, .peak = entry.peak };
    entry.gain_db = loudness.normalize(gpa, source, out, m, key.target, key.reduction) orelse return;
    entry.target = key.target;
    entry.reduction = key.reduction;
}
