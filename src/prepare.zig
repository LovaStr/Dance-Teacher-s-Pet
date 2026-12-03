//! Everything about loading a track that is slow and needs no audio device:
//! decoding, measuring, normalizing and analysing the loudness graph. It touches
//! no shared state, so it can run on any thread (see preload.zig).

const std = @import("std");
const decoder = @import("decoder.zig");
const loudness = @import("loudness.zig");
const waveform = @import("waveform.zig");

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

    pub fn deinit(self: Prepared, gpa: std.mem.Allocator) void {
        self.track.destroy(gpa);
        gpa.free(self.source);
        gpa.destroy(self.peaks);
    }
};

/// Decode `path` and bring it to the loudness `key` asks for.
pub fn prepare(gpa: std.mem.Allocator, path: []const u8, key: NormKey) decoder.Error!Prepared {
    const t = try decoder.load(gpa, path);
    errdefer t.destroy(gpa);
    const peaks = try gpa.create(waveform.Peaks);

    const measured = loudness.measure(gpa, t.samples);
    const source: []f32 = gpa.dupe(f32, t.samples) catch &.{};
    if (key.on and measured != null and source.len == t.samples.len) {
        loudness.normalize(gpa, source, t.samples, measured.?, key.target, key.reduction);
    }
    waveform.analyze(peaks, t.samples);
    return .{ .track = t, .source = source, .loudness = measured, .peaks = peaks, .key = key };
}
