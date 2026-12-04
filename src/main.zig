//! Dance Teacher’s Pet — a small audio player.
//!
//!   UI        ddalcu/zigui        (single page: now playing + play list)
//!   decoding  mackron/dr_libs     (MP3 / FLAC / WAV, see decoder.zig)
//!   playback  braheezy/zoto       (see audio.zig)
//!
//! Usage:  DanceTeachersPet [file-or-folder ...]

const std = @import("std");
const builtin = @import("builtin");
const zigui = @import("zigui");
const app = @import("zigui_app");
const decoder = @import("decoder.zig");
const util = @import("util.zig");
const tags = @import("tags.zig");
const transport = @import("transport.zig");
const waveform = @import("waveform.zig");
const loudness = @import("loudness.zig");
const icons = @import("icons.zig");
const m3u = @import("m3u.zig");
const loudness_cache = @import("loudness_cache.zig");
const Audio = @import("audio.zig").Audio;
const Preloader = @import("preload.zig").Preloader;

const sdl = app.c;

// --- theme ------------------------------------------------------------------

var g_theme = zigui.default_theme;

fn themeProvider() zigui.Theme {
    g_theme = zigui.themeForScheme(.macos, app.colorScheme());
    return g_theme;
}

inline fn colors() zigui.Palette {
    return g_theme.colors;
}

// --- layout -----------------------------------------------------------------

/// Sizes and spacing used by the views (points). Untyped so they fit whichever
/// numeric type a zigui modifier expects.
const layout = struct {
    /// Initial and minimum window size.
    const window_w = 760;
    const window_h = 720;
    /// Narrower than this the play list header (its title and six buttons) no
    /// longer fits.
    const window_min_w = 760;
    const window_min_h = 480;

    /// Left/right margin shared by the control strip, headers, rows and status bar.
    const margin_h = 16;
    const controls_v = 10;
    const header_v = 8;
    const row_v = 8;
    const status_v = 6;

    const now_playing_pad = 20;
    const now_playing_spacing = 8;
    const controls_spacing = 14;
    const header_spacing = 8;
    const row_spacing = 8;
    const empty_spacing = 6;

    /// Height of the loudness graph (left channel below, right above the centre line).
    const wave_h = 100;
    /// The graph is rendered at this many pixels per point, for sharp edges.
    const wave_scale = 2;
    const gear_icon = 20;
    const settings_w = 320;
    const settings_spacing = 10;
    const button_icon = 30;
    /// Size and corner radius of a custom image button's tile, chosen to match
    /// the tile zigui draws around an `IconButton`.
    const icon_tile_w = button_icon + 18;
    const icon_tile_h = button_icon + 8;
    const icon_glyph = 28;
    /// Font size of the dancer button's 1.30 label.
    const tile_text = 17;
    const icon_radius = 8;
    const volume_icon = 18;
    const row_icon = 14;
    /// Width of the row's leading column (track number or play/pause icon).
    const row_lead_w = 28;
    const volume_slider_w = 140;

    /// Opacity of a toggle button that is switched off.
    const dimmed = 0.35;
};

// --- state ------------------------------------------------------------------

const Entry = struct {
    path: []u8,
    /// File name without directory or extension.
    title: []u8,
};

const AppState = struct {
    gpa: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,
    /// Index of the track loaded into `audio` (playing or paused).
    current: ?usize = null,
    /// The user paused playback (as opposed to the track having ended).
    paused: bool = false,
    /// true: start the next track when one ends; false: stop after the current track.
    auto_advance: bool = false,
    /// true: the silence at the start and end of a track is skipped.
    skip_silence: bool = true,
    /// true: only the loudest `dancer_secs` of a track play, faded in and out.
    dancer: bool = true,
    /// Length of that part: `dancer_short_secs` (1.30 button) or `dancer_long_secs` (3.00 button).
    dancer_secs: u32 = dancer_short_secs,
    /// Fade length (seconds) of the dancer mode; a change is applied once it
    /// has stopped moving (`fade_seen` / `fade_changed_at` track that).
    fade_secs: zigui.State(f32),
    fade_seen: f32 = 0,
    fade_changed_at: u64 = 0,
    /// Loudness normalization (settings dialog). A new target restarts the
    /// player like the fade length does, so it is applied once it has stopped
    /// moving (`norm_seen` / `norm_changed_at`).
    norm_on: bool = true,
    norm_target: zigui.State(f32),
    norm_reduction: zigui.State(f32),
    norm_seen: f32 = loudness.default_target_lufs,
    red_seen: f32 = loudness.default_reduction_db,
    norm_changed_at: u64 = 0,
    /// true: a track that has finished playing is removed from the play list.
    remove_played: bool = true,
    /// Track that play starts from when nothing is loaded (see `stopAndCueNext`).
    cue: usize = 0,
    audio: ?Audio = null,
    /// Prepares the track likely to be played next (see `preloadNext`).
    preloader: Preloader,
    /// Loudness and gain of tracks loaded before, and the file that keeps them
    /// between runs (null: they are not kept).
    loudness_cache: loudness_cache.Cache = .{},
    cache_path: ?[:0]u8 = null,
    volume:zigui.State(f32),
    /// Settings dialog (gear button) and the loudness graph options it edits.
    show_settings: zigui.State(bool),
    wave_lines: zigui.State(f32),
    wave_line_w: zigui.State(f32),
    /// Index into `wave_scale_names` (and the `waveform.Scale` enum).
    wave_scale: zigui.State(i64),
    /// Index into `wave_display_names` (and the `waveform.Display` enum).
    wave_display: zigui.State(i64),
    /// Mean level (dBFS over one second) under which audio counts as silence.
    silence_db: zigui.State(f32),
    /// Display scale the window size is adapted to (0 before the first time).
    display_scale: f32 = 0,
    /// Window width seen by the previous frame (0 before the first one).
    last_window_w: f32 = 0,
    /// Cached picture of the loudness graph (see `waveView`).
    wave_img: WaveImage = .{},
    list_scroll: zigui.ScrollState = .{},
    /// `SDL_GetTicks` when the current track was first seen to have ended; the
    /// next track starts shortly after so the device can drain its buffer.
    ended_at: ?u64 = null,
    status_buf: [320]u8 = undefined,
    status_len: usize = 0,
    /// Play list entries skipped (missing or unsupported) since this was last reset.
    skipped: usize = 0,

    fn status(self: *const AppState) []const u8 {
        return self.status_buf[0..self.status_len];
    }

    fn setStatus(self: *AppState, comptime f: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.status_buf, f, args) catch return;
        self.status_len = s.len;
    }

    fn isPlaying(self: *const AppState) bool {
        return self.current != null and !self.paused;
    }
};

var g_app: ?*AppState = null;

// --- play list --------------------------------------------------------------

fn lessThan(_: void, a: Entry, b: Entry) bool {
    return util.pathLessThan(a.path, b.path);
}

const AddError = error{
    OutOfMemory,
    /// The path does not exist or cannot be accessed.
    NotFound,
    /// The folder exists but its contents could not be listed.
    FolderUnreadable,
    PlaylistUnreadable,
    PlaylistNotUtf8,
};

/// A user-facing sentence for `err` (decoder errors are described by the decoder).
fn describeError(err: anyerror) []const u8 {
    return switch (err) {
        error.NotFound => "Path does not exist or cannot be accessed",
        error.FolderUnreadable => "Folder contents could not be listed",
        error.PlaylistUnreadable => "Play list could not be read",
        error.PlaylistNotUtf8 => "Play list is not UTF-8 text",
        else => decoder.describeError(err),
    };
}

fn readTagBytes(ctx: *anyopaque, offset: u64, buf: []u8) usize {
    const io: *sdl.SDL_IOStream = @ptrCast(@alignCast(ctx));
    if (sdl.SDL_SeekIO(io, @intCast(offset), sdl.SDL_IO_SEEK_SET) < 0) return 0;
    return sdl.SDL_ReadIO(io, buf.ptr, buf.len);
}

/// Display name for a play list row: "title - artist" from the file's tags,
/// else the file name without extension. Never fails because of the tags.
fn tagTitle(gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]u8 {
    const fallback = util.titleOf(path);
    const cpath = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(cpath);
    const io = sdl.SDL_IOFromFile(cpath.ptr, "rb") orelse return gpa.dupe(u8, fallback);
    defer _ = sdl.SDL_CloseIO(io);
    const size = sdl.SDL_GetIOSize(io);
    if (size <= 0) return gpa.dupe(u8, fallback);
    const src: tags.Source = .{ .ctx = io, .readFn = readTagBytes, .size = @intCast(size) };
    const found = tags.read(src, std.ascii.endsWithIgnoreCase(path, ".mp3"));
    return tags.displayName(gpa, &found, fallback);
}

/// Append one audio file to the play list (unsupported extensions are ignored).
fn addFile(st: *AppState, path: []const u8) error{OutOfMemory}!void {
    if (!decoder.isSupported(path)) return;
    const owned = try st.gpa.dupe(u8, path);
    errdefer st.gpa.free(owned);
    const title = try tagTitle(st.gpa, path);
    errdefer st.gpa.free(title);
    try st.entries.append(st.gpa, .{ .path = owned, .title = title });
}

/// Append the tracks of an M3U / M3U8 file in its order. Entries that are missing
/// or unsupported are counted in `st.skipped`.
fn addPlaylist(st: *AppState, path: []const u8) AddError!void {
    const cpath = try st.gpa.dupeSentinel(u8, path, 0);
    defer st.gpa.free(cpath);
    var size: usize = 0;
    const data = sdl.SDL_LoadFile(cpath.ptr, &size) orelse return error.PlaylistUnreadable;
    defer sdl.SDL_free(data);
    const text = @as([*]const u8, @ptrCast(data))[0..size];
    if (!std.unicode.utf8ValidateSlice(text)) return error.PlaylistNotUtf8;

    var lines = m3u.Lines.init(text);
    while (lines.next()) |line| {
        const full = try m3u.resolve(st.gpa, m3u.dirOf(path), line);
        defer st.gpa.free(full);
        const cfull = try st.gpa.dupeSentinel(u8, full, 0);
        defer st.gpa.free(cfull);
        var info: sdl.SDL_PathInfo = undefined;
        if (decoder.isSupported(full) and sdl.SDL_GetPathInfo(cfull.ptr, &info) and info.type == sdl.SDL_PATHTYPE_FILE) {
            try addFile(st, full);
        } else {
            st.skipped += 1;
        }
    }
}

/// Add a file, the tracks of a play list, or every supported file found under a
/// folder (sorted by path). Files added before an error occurs stay in the play list.
fn addPath(st: *AppState, path: []const u8) AddError!void {
    const cpath = try st.gpa.dupeSentinel(u8, path, 0);
    defer st.gpa.free(cpath);

    var info: sdl.SDL_PathInfo = undefined;
    if (!sdl.SDL_GetPathInfo(cpath.ptr, &info)) return error.NotFound;
    if (info.type != sdl.SDL_PATHTYPE_DIRECTORY) {
        if (m3u.isPlaylist(path)) return addPlaylist(st, path);
        return addFile(st, path);
    }

    var count: c_int = 0;
    const list = sdl.SDL_GlobDirectory(cpath.ptr, null, 0, &count) orelse return error.FolderUnreadable;
    defer sdl.SDL_free(@ptrCast(list));

    const first_new = st.entries.items.len;
    defer std.mem.sort(Entry, st.entries.items[first_new..], {}, lessThan);
    var i: usize = 0;
    while (i < @as(usize, @intCast(count))) : (i += 1) {
        const rel = std.mem.span(list[i]);
        const full = try std.fmt.allocPrint(st.gpa, "{s}/{s}", .{ path, rel });
        defer st.gpa.free(full);
        try addFile(st, full);
    }
}

/// After tracks were added to an empty play list, select the first one: load it,
/// paused, so the graph shows it. Call before setting the status message.
fn cueFirstIfNew(st: *AppState, before: usize) void {
    if (before == 0 and st.entries.items.len > 0 and st.current == null) {
        st.cue = 0;
        loadIndex(st, 0, false);
    }
}

/// Add `path` and report the outcome in the status bar.
fn addPathReportingStatus(st: *AppState, path: []const u8) void {
    const before = st.entries.items.len;
    st.skipped = 0;
    addPath(st, path) catch |err| {
        cueFirstIfNew(st, before);
        st.setStatus("Could not add \"{s}\": {s}", .{ util.baseName(path), describeError(err) });
        return;
    };
    cueFirstIfNew(st, before);
    const added = st.entries.items.len - before;
    if (st.skipped > 0) {
        st.setStatus("Added {d} track(s), skipped {d} missing or unsupported", .{ added, st.skipped });
    } else if (added == 0) {
        st.setStatus("No supported audio files found in \"{s}\"", .{util.baseName(path)});
    } else {
        st.setStatus("Added {d} track(s)", .{added});
    }
}

fn freeEntries(st: *AppState) void {
    for (st.entries.items) |e| {
        st.gpa.free(e.path);
        st.gpa.free(e.title);
    }
    st.entries.clearRetainingCapacity();
}

fn clearPlaylist(st: *AppState) void {
    stopAudio(st);
    freeEntries(st);
    st.cue = 0;
    st.setStatus("Play list cleared", .{});
}

/// Replace the play list with the tracks of the file at `path`. The old list is
/// kept if the file cannot be read or holds no playable track.
fn loadPlaylist(st: *AppState, path: []const u8) void {
    const name = util.baseName(path);
    var old = st.entries;
    st.entries = .empty;
    st.skipped = 0;
    var failure: ?AddError = null;
    addPlaylist(st, path) catch |err| {
        failure = err;
    };
    if (failure != null or st.entries.items.len == 0) {
        freeEntries(st);
        st.entries.deinit(st.gpa);
        st.entries = old;
        if (failure) |err| {
            st.setStatus("Could not load \"{s}\": {s}", .{ name, describeError(err) });
        } else {
            st.setStatus("No playable tracks in \"{s}\"", .{name});
        }
        return;
    }
    // The new list is good: drop the old one.
    stopAudio(st);
    std.mem.swap(std.ArrayList(Entry), &st.entries, &old);
    freeEntries(st);
    st.entries.deinit(st.gpa);
    st.entries = old;
    st.cue = 0;
    loadIndex(st, 0, false);
    if (st.skipped > 0) {
        st.setStatus("Loaded {d} track(s), skipped {d} missing or unsupported", .{ st.entries.items.len, st.skipped });
    } else {
        st.setStatus("Loaded {d} track(s)", .{st.entries.items.len});
    }
}

/// Write the play list to `target`, through a temporary file so that a failed
/// save leaves an existing file intact.
fn writePlaylist(st: *AppState, target: [:0]const u8) !void {
    const cwd = sdl.SDL_GetCurrentDirectory() orelse return error.SaveFailed;
    defer sdl.SDL_free(cwd);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(st.gpa);
    try out.appendSlice(st.gpa, "#EXTM3U\r\n");
    for (st.entries.items) |e| {
        // Tracks given on the command line may be relative to the working directory.
        const full = try m3u.resolve(st.gpa, std.mem.span(cwd), e.path);
        defer st.gpa.free(full);
        try m3u.appendEntry(st.gpa, &out, m3u.dirOf(target), full);
    }

    const tmp = try std.mem.concatWithSentinel(st.gpa, u8, &.{ target, ".tmp" }, 0);
    defer st.gpa.free(tmp);
    if (!sdl.SDL_SaveFile(tmp.ptr, out.items.ptr, out.items.len) or !sdl.SDL_RenamePath(tmp.ptr, target.ptr)) {
        _ = sdl.SDL_RemovePath(tmp.ptr);
        return error.SaveFailed;
    }
}

/// Save to the path picked in the dialog, adding ".m3u8" if it has no play list
/// extension. The dialog has not asked about overwriting that longer name, so an
/// existing file with it is left alone.
fn savePlaylist(st: *AppState, picked: []const u8) void {
    const add_ext = !m3u.isPlaylist(picked);
    const target = std.mem.concatWithSentinel(st.gpa, u8, &.{ picked, if (add_ext) ".m3u8" else "" }, 0) catch {
        st.setStatus("Could not save the play list: out of memory", .{});
        return;
    };
    defer st.gpa.free(target);
    const name = util.baseName(target);
    var info: sdl.SDL_PathInfo = undefined;
    if (add_ext and sdl.SDL_GetPathInfo(target.ptr, &info)) {
        st.setStatus("Not saved: \"{s}\" already exists, select it to replace it", .{name});
        return;
    }
    writePlaylist(st, target) catch {
        st.setStatus("Could not save \"{s}\"", .{name});
        return;
    };
    st.setStatus("Saved {d} track(s) to \"{s}\"", .{ st.entries.items.len, name });
}

// --- loudness cache ---------------------------------------------------------

/// Read %LOCALAPPDATA%\DanceTeachersPet\loudness.cache, creating the folder.
/// Any failure just means that loudness is calculated again.
fn openLoudnessCache(st: *AppState) void {
    const env = sdl.SDL_GetEnvironment() orelse return;
    const base = sdl.SDL_GetEnvironmentVariable(env, "LOCALAPPDATA") orelse return;
    const dir = std.fmt.allocPrintSentinel(st.gpa, "{s}\\DanceTeachersPet", .{std.mem.span(base)}, 0) catch return;
    defer st.gpa.free(dir);
    if (!sdl.SDL_CreateDirectory(dir.ptr)) return;
    const path = std.fmt.allocPrintSentinel(st.gpa, "{s}\\loudness.cache", .{dir}, 0) catch return;
    st.cache_path = path;

    var size: usize = 0;
    const data = sdl.SDL_LoadFile(path.ptr, &size) orelse return;
    defer sdl.SDL_free(data);
    st.loudness_cache.parse(st.gpa, @as([*]const u8, @ptrCast(data))[0..size]);
}

/// Write the cache if it changed, through a temporary file. A failed write is
/// not reported: it only costs a recalculation in a later run.
fn saveLoudnessCache(st: *AppState) void {
    const path = st.cache_path orelse return;
    if (!st.loudness_cache.changed) return;
    const bytes = st.loudness_cache.serialize(st.gpa) catch return;
    defer st.gpa.free(bytes);
    const tmp = std.mem.concatWithSentinel(st.gpa, u8, &.{ path, ".tmp" }, 0) catch return;
    defer st.gpa.free(tmp);
    if (!sdl.SDL_SaveFile(tmp.ptr, bytes.ptr, bytes.len) or !sdl.SDL_RenamePath(tmp.ptr, path.ptr)) {
        _ = sdl.SDL_RemovePath(tmp.ptr);
    }
}

// --- transport --------------------------------------------------------------

fn stopAudio(st: *AppState) void {
    if (st.audio) |*au| au.unload();
    st.current = null;
    st.paused = false;
}

fn playIndex(st: *AppState, index: usize) void {
    loadIndex(st, index, true);
}

/// Load a track and either start it or leave it paused at its beginning.
fn loadIndex(st: *AppState, index: usize, autoplay: bool) void {
    if (index >= st.entries.items.len) return;
    const a = if (st.audio) |*au| au else {
        st.setStatus("No audio device available", .{});
        return;
    };
    const e = st.entries.items[index];
    a.trim_silence = st.skip_silence;
    a.dancer = st.dancer;
    a.window_secs = st.dancer_secs;
    a.fade_secs = st.fade_secs.get();
    a.normalize = st.norm_on;
    a.target_lufs = st.norm_target.get();
    a.max_reduction_db = st.norm_reduction.get();
    const ready = st.preloader.take(e.path, a.normKey());
    a.load(e.path, ready, autoplay) catch |err| {
        a.unload();
        st.current = null;
        st.paused = false;
        st.setStatus("Could not play \"{s}\": {s}", .{ e.title, describeError(err) });
        return;
    };
    st.current = index;
    st.paused = !autoplay;
    st.setStatus("{s}", .{if (autoplay) "Playing" else "Next track loaded, press play"});
}

/// Stop after a track ended on its own and cue the track that follows it (wrapping
/// to the first track past the end of the list). The cued track is loaded, paused,
/// so the graph shows what the next press of play will start. If played tracks
/// are removed, the finished one is dropped too.
fn stopAndCueNext(st: *AppState, finished: ?usize) void {
    stopAudio(st);
    st.cue = 0;
    if (finished) |f| {
        if (st.remove_played) {
            removeEntry(st, f);
            st.cue = f;
        } else {
            st.cue = f + 1;
        }
    }
    const len = st.entries.items.len;
    if (len > 0) loadIndex(st, if (st.cue < len) st.cue else 0, false);
}

fn togglePlayPause(st: *AppState) void {
    if (st.current == null) {
        const len = st.entries.items.len;
        if (len > 0) playIndex(st, if (st.cue < len) st.cue else 0);
        return;
    }
    const a = if (st.audio) |*au| au else return;
    if (st.paused) {
        a.resumePlayback() catch |err| {
            st.setStatus("Resume failed: {s}", .{describeError(err)});
            return;
        };
        st.paused = false;
    } else {
        a.pause();
        st.paused = true;
    }
}

/// Remove one entry from the play list. `index` must not be the loaded track.
fn removeEntry(st: *AppState, index: usize) void {
    const e = st.entries.orderedRemove(index);
    st.gpa.free(e.path);
    st.gpa.free(e.title);
    if (st.current) |c| {
        if (c > index) st.current = c - 1;
    }
}

// --- callbacks --------------------------------------------------------------

fn onPlayPause(st: *AppState) void {
    togglePlayPause(st);
}
fn onClear(st: *AppState) void {
    clearPlaylist(st);
}
fn onToggleRemovePlayed(st: *AppState) void {
    st.remove_played = !st.remove_played;
    st.setStatus("{s}", .{if (st.remove_played) "Played tracks are removed from the list" else "Played tracks stay in the list"});
}
fn onToggleAutoAdvance(st: *AppState) void {
    st.auto_advance = !st.auto_advance;
    st.setStatus("{s}", .{if (st.auto_advance) "Continuous playback" else "Stop after current track"});
}

fn onToggleSkipSilence(st: *AppState) void {
    st.skip_silence = !st.skip_silence;
    st.setStatus("{s}", .{if (st.skip_silence) "Silence at the start and end is skipped" else "Silence at the start and end is played"});
    if (st.current == null) return;
    const a = if (st.audio) |*au| au else return;
    a.setTrimSilence(st.skip_silence, !st.paused) catch |err| {
        stopAudio(st);
        st.setStatus("Seek failed: {s}", .{describeError(err)});
    };
}

const dancer_short_secs = 90;
const dancer_long_secs = 180;

fn onToggleDancerShort(st: *AppState) void {
    toggleDancer(st, dancer_short_secs);
}

fn onToggleDancerLong(st: *AppState) void {
    toggleDancer(st, dancer_long_secs);
}

/// A dancer button was pressed: switch its length off if it is the active one,
/// otherwise make it the active one (which switches the other off).
fn toggleDancer(st: *AppState, secs: u32) void {
    st.dancer = !(st.dancer and st.dancer_secs == secs);
    st.dancer_secs = secs;
    if (st.dancer) {
        st.setStatus("Playing the loudest {d}:{d:0>2} of each track, with fades", .{ secs / 60, secs % 60 });
    } else {
        st.setStatus("Playing whole tracks", .{});
    }
    if (st.current == null) return;
    const a = if (st.audio) |*au| au else return;
    a.setDancer(st.dancer, st.dancer_secs, !st.paused) catch |err| {
        stopAudio(st);
        st.setStatus("Seek failed: {s}", .{describeError(err)});
    };
}

fn onOpenSettings(st: *AppState) void {
    st.show_settings.set(true);
}

fn onToggleNormalize(st: *AppState) void {
    st.norm_on = !st.norm_on;
}

fn onCloseSettings(st: *AppState) void {
    st.show_settings.set(false);
}

const audio_filters = [_]app.FileFilter{
    .{ .name = "Audio files (mp3, flac, wav)", .pattern = "mp3;flac;wav" },
    .{ .name = "All files", .pattern = "*" },
};

/// Shuffle the play list and cue (select, not start) the first track of the new order.
fn onRandom(st: *AppState) void {
    if (st.entries.items.len == 0) return;
    stopAudio(st);
    var prng = std.Random.DefaultPrng.init(sdl.SDL_GetPerformanceCounter());
    prng.random().shuffle(Entry, st.entries.items);
    st.cue = 0;
    st.setStatus("Play list shuffled", .{});
}

const playlist_filters = [_]app.FileFilter{
    .{ .name = "Play lists (m3u8, m3u)", .pattern = "m3u8;m3u" },
};

// zigui's file dialog only picks a single file and cannot save, so "Add files",
// "Load" and "Save" talk to SDL's dialogs directly. SDL may call back on another
// thread: the callback only stores the picked paths (NUL-separated) and wakes the
// event loop; `frameHook` handles them on the main thread.
const FilesDialog = enum { add, load, save };
var g_files_kind: FilesDialog = .add; // main thread only
var g_files_open = false; // main thread only: a dialog is showing
var g_files_done: std.atomic.Value(bool) = .init(false);
var g_files_picked: ?[]u8 = null; // guarded by g_files_done

fn filesDialogThunk(_: ?*anyopaque, filelist: [*c]const [*c]const u8, _: c_int) callconv(.c) void {
    var picked: ?[]u8 = null;
    if (filelist != null and filelist[0] != null) {
        var buf: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (filelist[i] != null) : (i += 1) {
            buf.appendSlice(std.heap.c_allocator, std.mem.span(filelist[i])) catch break;
            buf.append(std.heap.c_allocator, 0) catch break;
        }
        picked = buf.toOwnedSlice(std.heap.c_allocator) catch null;
    }
    g_files_picked = picked;
    g_files_done.store(true, .release);
    var ev = std.mem.zeroes(sdl.SDL_Event);
    ev.type = sdl.SDL_EVENT_USER;
    _ = sdl.SDL_PushEvent(&ev);
}

/// Claim the dialog slot; false while another of these dialogs is showing.
fn beginFilesDialog(kind: FilesDialog) bool {
    if (g_files_open) return false;
    g_files_open = true;
    g_files_kind = kind;
    g_files_done.store(false, .release);
    return true;
}

fn onLoadPlaylist(_: *AppState) void {
    if (!beginFilesDialog(.load)) return;
    sdl.SDL_ShowOpenFileDialog(filesDialogThunk, null, sdl.SDL_GetKeyboardFocus(), &playlist_filters, playlist_filters.len, null, false);
}

fn onSavePlaylist(st: *AppState) void {
    if (st.entries.items.len == 0) {
        st.setStatus("The play list is empty, nothing to save", .{});
        return;
    }
    if (!beginFilesDialog(.save)) return;
    sdl.SDL_ShowSaveFileDialog(filesDialogThunk, null, sdl.SDL_GetKeyboardFocus(), &playlist_filters, playlist_filters.len, null);
}

fn onAddFile(_: *AppState) void {
    if (!beginFilesDialog(.add)) return;
    sdl.SDL_ShowOpenFileDialog(
        filesDialogThunk,
        null,
        sdl.SDL_GetKeyboardFocus(),
        &audio_filters,
        audio_filters.len,
        null,
        true, // allow_many
    );
}

/// Act on the files picked in one of these dialogs, once it has finished.
fn takePickedFiles(st: *AppState) void {
    if (!g_files_open or !g_files_done.load(.acquire)) return;
    g_files_open = false;
    const picked = g_files_picked orelse return;
    g_files_picked = null;
    defer std.heap.c_allocator.free(picked);

    if (g_files_kind != .add) {
        const path = std.mem.sliceTo(picked, 0);
        if (path.len == 0) return;
        return if (g_files_kind == .load) loadPlaylist(st, path) else savePlaylist(st, path);
    }

    st.skipped = 0;
    const before = st.entries.items.len;
    var failed: ?[]const u8 = null;
    var failure: anyerror = undefined;
    var it = std.mem.splitScalar(u8, picked, 0);
    while (it.next()) |path| {
        if (path.len == 0) continue;
        addPath(st, path) catch |err| {
            failed = path;
            failure = err;
        };
    }
    cueFirstIfNew(st, before);
    if (failed) |path| {
        st.setStatus("Could not add \"{s}\": {s}", .{ util.baseName(path), describeError(failure) });
    } else if (st.skipped > 0) {
        st.setStatus("Added {d} track(s), skipped {d} missing or unsupported", .{ st.entries.items.len - before, st.skipped });
    } else if (st.entries.items.len == before) {
        st.setStatus("No supported audio files selected", .{});
    } else {
        st.setStatus("Added {d} track(s)", .{st.entries.items.len - before});
    }
}
fn onAddFolder(_: *AppState) void {
    _ = app.openFolderDialog(null);
}

const RowCtx = struct { st: *AppState, index: usize };

fn onRowTap(p: ?*anyopaque) void {
    const ctx: *RowCtx = @ptrCast(@alignCast(p.?));
    playIndex(ctx.st, ctx.index);
}

// --- per-frame housekeeping (main thread) ----------------------------------

/// Have the track that is likely to be needed next prepared in the background:
/// the one after the loaded track (wrapping around), or with nothing loaded the
/// cued one.
fn preloadNext(st: *AppState) void {
    const a = if (st.audio) |*au| au else return;
    const len = st.entries.items.len;
    var path: ?[]const u8 = null;
    if (st.current) |c| {
        if (len > 1) path = st.entries.items[(c + 1) % len].path;
    } else if (len > 0) {
        path = st.entries.items[if (st.cue < len) st.cue else 0].path;
    }
    // The settings as `loadIndex` will apply them.
    var key = a.normKey();
    key.on = st.norm_on;
    key.target = st.norm_target.get();
    key.reduction = st.norm_reduction.get();
    // While a slider is still moving, wait: preparing for it would be wasted.
    if (key.target != a.target_lufs or key.reduction != a.max_reduction_db) return;
    st.preloader.want(path, key);
}

/// Called on the preload thread: wake the event loop so a frame runs.
fn wakeLoop() void {
    var ev = std.mem.zeroes(sdl.SDL_Event);
    ev.type = sdl.SDL_EVENT_USER;
    _ = sdl.SDL_PushEvent(&ev);
}

/// Space or any letter acts like the play/pause button. Keys with Ctrl/Alt/Gui held are left alone.
fn keyHandler(key: u32, mods: u16) bool {
    const st = g_app orelse return false;
    if (mods & (sdl.SDL_KMOD_CTRL | sdl.SDL_KMOD_ALT | sdl.SDL_KMOD_GUI) != 0) return false;
    // Delete stops the music and removes the loaded track from the play list;
    // the row that followed it becomes the cued track.
    if (key == sdl.SDLK_DELETE) {
        const c = st.current orelse return true;
        stopAudio(st);
        removeEntry(st, c);
        st.cue = if (c < st.entries.items.len) c else 0;
        st.setStatus("Removed from the play list", .{});
        return true;
    }
    // Arrows act like clicking the row above (up/left) or below (down/right)
    // the loaded track; with no such row nothing happens.
    const prev = key == sdl.SDLK_UP or key == sdl.SDLK_LEFT;
    const next = key == sdl.SDLK_DOWN or key == sdl.SDLK_RIGHT;
    if (prev or next) {
        const len = st.entries.items.len;
        // Only start the music if it was already playing; otherwise just move.
        const autoplay = st.isPlaying();
        if (st.current) |c| {
            if (prev and c > 0) loadIndex(st, c - 1, autoplay);
            if (next and c + 1 < len) loadIndex(st, c + 1, autoplay);
        } else if (next and st.cue < len) {
            loadIndex(st, st.cue, false); // nothing loaded: "below" is the cued row
        }
        return true;
    }
    const is_letter = key >= sdl.SDLK_A and key <= sdl.SDLK_Z;
    if (key != sdl.SDLK_SPACE and !is_letter) return false;
    togglePlayPause(st);
    return true;
}

/// SDL window sizes are physical pixels on Windows, while the views are laid
/// out in points (pixels / display scale), and zigui passes `layout`'s sizes to
/// SDL unscaled. So resize the window and its minimum size at start and whenever
/// the display scale changes (e.g. the window moves to another screen), keeping
/// both within the screen.
fn fitWindowToScale(st: *AppState) void {
    if (builtin.os.tag != .windows) return;
    var count: c_int = 0;
    const windows = sdl.SDL_GetWindows(&count) orelse return;
    defer sdl.SDL_free(@ptrCast(windows));
    if (count < 1) return;
    const window = windows[0] orelse return;

    const scale = sdl.SDL_GetWindowDisplayScale(window);
    if (scale <= 0 or scale == st.display_scale) return;
    const first = st.display_scale == 0;
    const ratio = if (first) scale else scale / st.display_scale;
    st.display_scale = scale;

    // Read the size first: raising the minimum size can itself grow the window.
    var w: c_int = 0;
    var h: c_int = 0;
    if (!sdl.SDL_GetWindowSize(window, &w, &h)) return;

    // Largest client area that fits the screen, if it can be queried.
    var area: sdl.SDL_Rect = undefined;
    const have_area = sdl.SDL_GetDisplayUsableBounds(sdl.SDL_GetDisplayForWindow(window), &area);
    var top: c_int = 0;
    var left: c_int = 0;
    var bottom: c_int = 0;
    var right: c_int = 0;
    _ = sdl.SDL_GetWindowBordersSize(window, &top, &left, &bottom, &right);
    const max_w: c_int = if (have_area) area.w - left - right else std.math.maxInt(c_int);
    const max_h: c_int = if (have_area) area.h - top - bottom else std.math.maxInt(c_int);

    _ = sdl.SDL_SetWindowMinimumSize(
        window,
        @min(scaled(layout.window_min_w, scale), max_w),
        @min(scaled(layout.window_min_h, scale), max_h),
    );
    // A maximized window already has the size the user asked for.
    if (sdl.SDL_GetWindowFlags(window) & (sdl.SDL_WINDOW_MAXIMIZED | sdl.SDL_WINDOW_FULLSCREEN) != 0) return;
    const new_w = @min(scaled(w, ratio), max_w);
    const new_h = @min(scaled(h, ratio), max_h);
    _ = sdl.SDL_SetWindowSize(window, new_w, new_h);

    // At start, pull a window that grew past the screen edge back inside. Later
    // changes come from the user moving the window, so leave its position alone.
    if (!first or !have_area) return;
    var x: c_int = 0;
    var y: c_int = 0;
    if (!sdl.SDL_GetWindowPosition(window, &x, &y)) return;
    _ = sdl.SDL_SetWindowPosition(
        window,
        @max(area.x + left, @min(x, area.x + area.w - right - new_w)),
        @max(area.y + top, @min(y, area.y + area.h - bottom - new_h)),
    );
}

fn scaled(size: c_int, factor: f32) c_int {
    return @intFromFloat(@round(@as(f32, @floatFromInt(size)) * factor));
}

fn frameHook() void {
    const st = g_app orelse return;

    fitWindowToScale(st);

    // Finished file / folder pickers.
    takePickedFiles(st);
    switch (app.takeFileDialogResult(st.gpa)) {
        .none, .canceled => {},
        .picked => |path| {
            defer st.gpa.free(path);
            addPathReportingStatus(st, path);
        },
    }

    // The graph gets one line per point of window width (after a resize).
    const win_w = zigui.view.viewport().width;
    if (win_w != st.last_window_w) {
        if (st.last_window_w != 0) st.wave_lines.set(std.math.clamp(@round(win_w), waveform.min_bars, waveform.max_bars));
        st.last_window_w = win_w;
    }

    const a = if (st.audio) |*au| au else return;
    // After everything below, so they see the track that is loaded now.
    defer preloadNext(st);
    defer saveLoudnessCache(st);
    a.setVolume(st.volume.get());
    a.silence_db = st.silence_db.get();

    // A new fade length restarts the player at the current position, so while
    // music plays wait until the slider has been still for a moment.
    const want_fade = st.fade_secs.get();
    if (want_fade != a.fade_secs) {
        const now = sdl.SDL_GetTicks();
        if (want_fade != st.fade_seen) {
            st.fade_seen = want_fade;
            st.fade_changed_at = now;
        }
        if (!st.isPlaying() or now -% st.fade_changed_at >= 250) {
            a.setFadeSeconds(want_fade, !st.paused) catch |err| {
                stopAudio(st);
                st.setStatus("Seek failed: {s}", .{describeError(err)});
            };
        }
    }

    // Same for the loudness target; the on/off button applies at once.
    const want_norm = st.norm_target.get();
    const want_red = st.norm_reduction.get();
    if (want_norm != a.target_lufs or want_red != a.max_reduction_db or st.norm_on != a.normalize) {
        const now = sdl.SDL_GetTicks();
        if (want_norm != st.norm_seen or want_red != st.red_seen) {
            st.norm_seen = want_norm;
            st.red_seen = want_red;
            st.norm_changed_at = now;
        }
        if (!st.isPlaying() or now -% st.norm_changed_at >= 250) {
            a.setNormalization(st.norm_on, want_norm, want_red, !st.paused) catch |err| {
                stopAudio(st);
                st.setStatus("Seek failed: {s}", .{describeError(err)});
            };
        }
    }

    // A track that was playing and has stopped by itself has ended: advance
    // (after a short grace period so the device can play out its buffer). With
    // no player at all (e.g. a failed seek) nothing ended, so do not advance.
    if (!a.hasPlayer()) {
        st.ended_at = null;
        return;
    }
    const step = transport.trackEnd(.{
        .current = st.current,
        .paused = st.paused,
        .device_playing = a.isPlaying(),
        .now = sdl.SDL_GetTicks(),
        .ended_at = st.ended_at,
        .len = st.entries.items.len,
        .auto_advance = st.auto_advance,
    });
    st.ended_at = step.ended_at;
    const finished = st.current;
    switch (step.action) {
        .none => {},
        .play => |i| {
            // Start the next track first (this unloads the finished one), then drop
            // the finished entry, which sits before it in the list.
            playIndex(st, i);
            if (st.remove_played) if (finished) |f| removeEntry(st, f);
        },
        .stop_after_track => {
            stopAndCueNext(st, finished);
            st.setStatus("Stopped after current track", .{});
        },
        .stop_end_of_list => {
            stopAndCueNext(st, finished);
            st.setStatus("Reached the end of the play list", .{});
        },
    }
}

/// Keep the loop redrawing (~60 fps) while music plays so the clock and progress
/// bar move.
fn busyCheck() bool {
    const st = g_app orelse return false;
    return st.isPlaying();
}

// --- views ------------------------------------------------------------------

fn fmtTime(seconds: f64) []const u8 {
    const t = util.splitTime(seconds);
    return zigui.components.fmt("{d}:{d:0>2}", .{ t.minutes, t.seconds });
}

/// The seek slider's binding: reads the playback position as a 0..1 fraction and
/// seeks when the user clicks or drags it.
fn seekGet(ctx: *anyopaque) f32 {
    const st: *AppState = @ptrCast(@alignCast(ctx));
    if (st.current == null) return 0;
    const a = if (st.audio) |*au| au else return 0;
    const dur = a.durationSeconds();
    if (dur <= 0) return 0;
    return @floatCast(@min(a.positionSeconds() / dur, 1.0));
}

fn seekSet(ctx: *anyopaque, v: f32) void {
    const st: *AppState = @ptrCast(@alignCast(ctx));
    if (st.current == null) return;
    const a = if (st.audio) |*au| au else return;
    a.seekSecondsGuarded(@as(f64, v) * a.durationSeconds(), !st.paused) catch |err| {
        // The old player is already gone; stop instead of letting the track-end
        // detection mistake the missing player for a finished track.
        stopAudio(st);
        st.setStatus("Seek failed: {s}", .{describeError(err)});
    };
}

/// What the cached loudness picture was rendered from. The picture is only
/// rebuilt when one of these changes (window width, settings, colour, track).
const WaveKey = struct {
    w: u32,
    h: u32,
    bars: usize,
    scale: waveform.Scale,
    display: waveform.Display,
    line_w: f32,
    rgb: [3]u8,
    gen: u32,
};

/// Labels of the "Scale" picker, in `waveform.Scale` order.
const wave_scale_names = [_][]const u8{ "dB", "Linear" };

/// Labels of the "Show" picker, in `waveform.Display` order.
const wave_display_names = [_][]const u8{ "Peak", "RMS", "Peak + RMS" };

/// Address and size of every pixel buffer ever handed to the renderer. zigui
/// caches an image's texture by (address, size), so a new picture must never
/// reuse that pair for different pixels.
const PixelKey = struct { addr: usize, w: u32, h: u32 };

const WaveImage = struct {
    pixels: []u8 = &.{},
    key: ?WaveKey = null,
    used: std.ArrayList(PixelKey) = .empty,

    fn deinit(self: *WaveImage, gpa: std.mem.Allocator) void {
        gpa.free(self.pixels);
        self.used.deinit(gpa);
    }

    fn seen(self: *const WaveImage, k: PixelKey) bool {
        for (self.used.items) |u| {
            if (u.addr == k.addr and u.w == k.w and u.h == k.h) return true;
        }
        return false;
    }

    /// Render `peaks` into a fresh buffer and make it the current picture.
    fn rebuild(self: *WaveImage, gpa: std.mem.Allocator, key: WaveKey, peaks: *const waveform.Peaks) !void {
        const len = @as(usize, key.w) * key.h * 4;
        // Buffers whose address was used before at this size are held back
        // (so the allocator hands out another) and released afterwards.
        var rejected: std.ArrayList([]u8) = .empty;
        defer {
            for (rejected.items) |r| gpa.free(r);
            rejected.deinit(gpa);
        }
        const buf = while (true) {
            const b = try gpa.alloc(u8, len);
            if (!self.seen(.{ .addr = @intFromPtr(b.ptr), .w = key.w, .h = key.h })) break b;
            rejected.append(gpa, b) catch {
                gpa.free(b);
                return error.OutOfMemory;
            };
        };
        errdefer gpa.free(buf);
        try self.used.append(gpa, .{ .addr = @intFromPtr(buf.ptr), .w = key.w, .h = key.h });
        waveform.render(buf, key.w, key.h, peaks, key.bars, key.scale, key.display, key.line_w, key.rgb);
        gpa.free(self.pixels);
        self.pixels = buf;
        self.key = key;
    }
};

/// The "Number of lines" setting as a whole number inside its allowed range.
fn waveBars(st: *const AppState) usize {
    const v = std.math.clamp(@round(st.wave_lines.get()), waveform.min_bars, waveform.max_bars);
    return @intFromFloat(v);
}

fn waveScale(st: *const AppState) waveform.Scale {
    return std.enums.fromInt(waveform.Scale, st.wave_scale.get()) orelse .db;
}

fn waveDisplay(st: *const AppState) waveform.Display {
    return std.enums.fromInt(waveform.Display, st.wave_display.get()) orelse .peak;
}

fn rgbOf(c: zigui.Color) [3]u8 {
    return .{
        @intFromFloat(@round(std.math.clamp(c.r, 0, 1) * 255)),
        @intFromFloat(@round(std.math.clamp(c.g, 0, 1) * 255)),
        @intFromFloat(@round(std.math.clamp(c.b, 0, 1) * 255)),
    };
}

/// Loudness graph: one vertical line per window, growing up from the (invisible)
/// centre line for the right channel and down from it for the left channel.
/// Drawn as a picture that is only re-rendered when its inputs change, not on
/// every frame while the track plays.
fn waveView(st: *AppState) zigui.View {
    const empty = zigui.Spacer().frameMaxWidth().frameHeight(layout.wave_h);
    const a = if (st.audio) |*au| au else return empty;
    if (st.current == null) return empty;
    const width_pt = @floor(zigui.viewport().width - 2 * layout.now_playing_pad);
    if (width_pt < 1) return empty;

    const key: WaveKey = .{
        .w = @intFromFloat(width_pt * layout.wave_scale),
        .h = layout.wave_h * layout.wave_scale,
        .bars = waveBars(st),
        .scale = waveScale(st),
        .display = waveDisplay(st),
        .line_w = st.wave_line_w.get() * layout.wave_scale,
        .rgb = rgbOf(colors().accent),
        .gen = a.peaks_gen,
    };
    const same = if (st.wave_img.key) |k| std.meta.eql(k, key) else false;
    if (!same) st.wave_img.rebuild(st.gpa, key, &a.peaks) catch return empty;

    // In dancer mode the parts outside the played window are dimmed.
    var lo: f32 = 0;
    var hi: f32 = 1;
    if (a.dancer) if (a.track) |t| {
        const frames: f32 = @floatFromInt(@max(t.frameCount(), 1));
        lo = @as(f32, @floatFromInt(a.bounds.start)) / frames;
        hi = @as(f32, @floatFromInt(a.bounds.end)) / frames;
    };

    const ctx = zigui.view.buildAlloc().create(WavePaint) catch return empty;
    ctx.* = .{
        .image = .{ .width = key.w, .height = key.h, .pixels = st.wave_img.pixels },
        .lo = lo,
        .hi = hi,
        .dim = colors().scrim,
    };
    return zigui.Drawing(WavePaint, ctx, paintWave).frameMaxWidth().frameHeight(layout.wave_h);
}

const WavePaint = struct { image: zigui.canvas.Image, lo: f32, hi: f32, dim: zigui.Color };

/// Stretch the cached picture over exactly the area the view got, which is the
/// same width as the seek slider below it (both fill the column), then dim what
/// lies outside the played window `lo..hi` (fractions of the track).
fn paintWave(ctx: *const WavePaint, pen: *zigui.Pen, r: zigui.Rect) std.mem.Allocator.Error!void {
    try pen.canvas.drawImage(r, ctx.image);
    if (ctx.lo > 0) try pen.canvas.fillRect(.{ .x = r.x, .y = r.y, .width = r.width * ctx.lo, .height = r.height }, ctx.dim);
    if (ctx.hi < 1) try pen.canvas.fillRect(.{ .x = r.x + r.width * ctx.hi, .y = r.y, .width = r.width * (1 - ctx.hi), .height = r.height }, ctx.dim);
}

fn nowPlaying(st: *AppState) zigui.View {
    const c = colors();

    var title: []const u8 = "Nothing playing";
    var subtitle: []const u8 = "Add some music, then pick a track";
    var pos: f64 = 0;
    var dur: f64 = 0;
    if (st.current) |i| {
        title = st.entries.items[i].title;
        subtitle = zigui.components.fmt("{s} · track {d} of {d}", .{
            if (st.paused) "Paused" else "Now playing",
            i + 1,
            st.entries.items.len,
        });
        if (st.audio) |*au| {
            pos = au.positionSeconds();
            dur = au.durationSeconds();
        }
    }

    return zigui.VStack(.{
        zigui.HStack(.{
            zigui.Spacer(),
            zigui.IconButton(.settings, layout.gear_icon, zigui.actionCtx(AppState, st, onOpenSettings)),
        }),
        waveView(st),
        zigui.Text(title).font(.title2).truncated(),
        zigui.Text(subtitle).font(.subheadline).foreground(c.secondary_label),
        zigui.Slider(.{ .ctx = st, .getFn = seekGet, .setFn = seekSet }, 0, 1).frameMaxWidth(),
        zigui.HStack(.{
            zigui.Text(fmtTime(pos)).font(.caption).foreground(c.secondary_label),
            zigui.Spacer(),
            zigui.Text(fmtTime(dur)).font(.caption).foreground(c.secondary_label),
        }),
    }).spacing(layout.now_playing_spacing).padding(layout.now_playing_pad).frameMaxWidth();
}

fn settingsView(st: *AppState) zigui.View {
    const c = colors();
    return zigui.VStack(.{
        zigui.Text("Settings").font(.title3),
        zigui.Text("Scale").font(.subheadline).foreground(c.secondary_label),
        zigui.Picker(st.wave_scale.binding(), &wave_scale_names),
        zigui.Text("Show").font(.subheadline).foreground(c.secondary_label),
        zigui.Picker(st.wave_display.binding(), &wave_display_names),
        zigui.Text(zigui.components.fmt("Silence below: {d:.0} dB (1 s average)", .{st.silence_db.get()})).font(.subheadline).foreground(c.secondary_label),
        zigui.Slider(st.silence_db.binding(), -80, -20).frameMaxWidth(),
        zigui.Text(zigui.components.fmt("Fade in / out: {d:.1} s", .{st.fade_secs.get()})).font(.subheadline).foreground(c.secondary_label),
        zigui.Slider(st.fade_secs.binding(), 0, 5).frameMaxWidth(),
        zigui.Button(if (st.norm_on) "Loudness normalization: on" else "Loudness normalization: off", zigui.actionCtx(AppState, st, onToggleNormalize)),
        zigui.Text(zigui.components.fmt("Target loudness: {d:.0} LUFS", .{st.norm_target.get()})).font(.subheadline).foreground(c.secondary_label),
        zigui.Slider(st.norm_target.binding(), loudness.min_target_lufs, loudness.max_target_lufs).frameMaxWidth(),
        zigui.Text(zigui.components.fmt("Limiter: up to {d:.1} dB gain reduction", .{st.norm_reduction.get()})).font(.subheadline).foreground(c.secondary_label),
        zigui.Slider(st.norm_reduction.binding(), 0, loudness.max_reduction_limit_db).frameMaxWidth(),
        zigui.HStack(.{
            zigui.Spacer(),
            zigui.Button("Close", zigui.actionCtx(AppState, st, onCloseSettings)),
        }).frameMaxWidth(),
    }).alignment(.leading).spacing(layout.settings_spacing).padding(layout.now_playing_pad).frameWidth(layout.settings_w);
}

fn controls(st: *AppState) zigui.View {
    const playing = st.isPlaying();
    return zigui.HStack(.{
        zigui.IconButton(if (playing) .pause else .play, layout.button_icon, zigui.actionCtx(AppState, st, onPlayPause)),
        autoAdvanceToggle(st),
        skipSilenceToggle(st),
        dancerToggle(st, "1.30", dancer_short_secs, onToggleDancerShort),
        dancerToggle(st, "3.00", dancer_long_secs, onToggleDancerLong),
        removePlayedToggle(st),
        zigui.Spacer(),
        zigui.Icon(.volume, layout.volume_icon, null),
        zigui.Slider(st.volume.binding(), 0, 1).frameWidth(layout.volume_slider_w),
    }).spacing(layout.controls_spacing).paddingInsets(.{ .top = layout.controls_v, .leading = layout.margin_h, .bottom = layout.controls_v, .trailing = layout.margin_h });
}

/// Arrow button: full strength while playback continues with the next track,
/// dimmed grey (like the trash button) while it stops after the current one.
fn autoAdvanceToggle(st: *AppState) zigui.View {
    const btn = zigui.IconButton(.arrow_right, layout.button_icon, zigui.actionCtx(AppState, st, onToggleAutoAdvance));
    return if (st.auto_advance) btn else btn.opacity(layout.dimmed);
}

/// Trim button: full strength while the silence at the start and end of a track
/// is skipped, dimmed grey while it is played.
fn skipSilenceToggle(st: *AppState) zigui.View {
    const dark = app.colorScheme() == .dark;
    const img: zigui.canvas.Image = .{ .width = icons.size, .height = icons.size, .pixels = icons.silence(dark) };
    return tileButton(.{ .image = img }, st.skip_silence, zigui.actionCtx(AppState, st, onToggleSkipSilence));
}

/// Dancer button, labelled with the length that plays ("1.30" = 90 s, "3.00" =
/// 180 s): full strength while it is the active length, dimmed grey otherwise.
/// Only one of the two is ever active.
fn dancerToggle(st: *AppState, label: []const u8, secs: u32, comptime onTap: fn (*AppState) void) zigui.View {
    return tileButton(.{ .text = label }, st.dancer and st.dancer_secs == secs, zigui.actionCtx(AppState, st, onTap));
}

/// Trash button: dimmed grey while played tracks stay in the list, full strength
/// while they are removed. Same size as the play/pause button.
fn removePlayedToggle(st: *AppState) zigui.View {
    const btn = zigui.IconButton(.trash, layout.button_icon, zigui.actionCtx(AppState, st, onToggleRemovePlayed));
    return if (st.remove_played) btn else btn.opacity(layout.dimmed);
}

const TileContent = union(enum) { image: zigui.canvas.Image, text: []const u8 };

/// Same footprint and look as an `IconButton` (a rounded tile with the content
/// centred in it), but showing an embedded picture or a short text.
fn tileButton(content: TileContent, on: bool, action: zigui.Callback) zigui.View {
    const c = colors();
    const ctx = zigui.view.buildAlloc().create(TilePaint) catch return zigui.Spacer();
    ctx.* = .{
        .content = content,
        .on = on,
        .chrome = c.control_background,
        .border = c.control_border,
        .backdrop = c.window_background,
        .label = c.label,
    };
    return zigui.Drawing(TilePaint, ctx, paintTile)
        .frame(layout.icon_tile_w, layout.icon_tile_h)
        .cornerRadius(layout.icon_radius)
        .hoverFill(c.hover)
        .onTap(action);
}

const TilePaint = struct {
    content: TileContent,
    on: bool,
    chrome: zigui.Color,
    border: zigui.Color,
    backdrop: zigui.Color,
    label: zigui.Color,
};

/// The tile, then its content centred in it. zigui cannot fade an image, so a
/// switched-off button is drawn fainter by laying the window colour over the
/// glyph (text is simply drawn with less alpha).
fn paintTile(ctx: *const TilePaint, pen: *zigui.Pen, r: zigui.Rect) std.mem.Allocator.Error!void {
    const fade: f32 = if (ctx.on) 1 else layout.dimmed;
    try pen.canvas.fillRoundedRect(r, layout.icon_radius, ctx.chrome.multiplyAlpha(fade));
    try pen.canvas.strokeRoundedRect(r, layout.icon_radius, 1, ctx.border.multiplyAlpha(fade));
    switch (ctx.content) {
        .image => |img| {
            const g: zigui.Rect = .{
                .x = r.x + (r.width - layout.icon_glyph) / 2,
                .y = r.y + (r.height - layout.icon_glyph) / 2,
                .width = layout.icon_glyph,
                .height = layout.icon_glyph,
            };
            try pen.canvas.drawImage(g, img);
            if (!ctx.on) try pen.canvas.fillRect(g, ctx.backdrop.multiplyAlpha(1 - layout.dimmed));
        },
        .text => |s| {
            const px = layout.tile_text;
            try pen.text(s, px, ctx.label.multiplyAlpha(fade), .{
                .x = r.x + (r.width - pen.textWidth(s, px)) / 2,
                .y = r.y + (r.height - pen.lineHeight(px)) / 2,
            });
        },
    }
}
fn playlistHeader(st: *AppState) zigui.View {
    return zigui.HStack(.{
        zigui.Text(zigui.components.fmt("Play list · {d}", .{st.entries.items.len})).font(.headline),
        zigui.Spacer(),
        zigui.Button("Random", zigui.actionCtx(AppState, st, onRandom)),
        zigui.Button("Add files…",zigui.actionCtx(AppState, st, onAddFile)),
        zigui.Button("Add folder…", zigui.actionCtx(AppState, st, onAddFolder)),
        zigui.Button("Load…", zigui.actionCtx(AppState, st, onLoadPlaylist)),
        zigui.Button("Save…", zigui.actionCtx(AppState, st, onSavePlaylist)),
        zigui.Button("Clear", zigui.actionCtx(AppState, st, onClear)),
    }).spacing(layout.header_spacing).paddingInsets(.{ .top = layout.header_v, .leading = layout.margin_h, .bottom = layout.header_v, .trailing = layout.margin_h });
}

/// Shown instead of the play list when the per-frame build arena is exhausted.
fn outOfMemoryView() zigui.View {
    return zigui.VStack(.{
        zigui.Spacer(),
        zigui.Text("Out of memory: cannot draw the play list").font(.headline).foreground(colors().secondary_label),
        zigui.Spacer(),
    }).frameMaxWidth().frameMaxHeight();
}

fn playlist(st: *AppState) zigui.View {
    const c = colors();
    if (st.entries.items.len == 0) {
        return zigui.VStack(.{
            zigui.Spacer(),
            zigui.Text("The play list is empty").font(.headline).foreground(c.secondary_label),
            zigui.Text("Use “Add files…” or “Add folder…”, or start Dance Teacher’s Pet with paths.")
                .font(.subheadline).foreground(c.tertiary_label),
            zigui.Spacer(),
        }).spacing(layout.empty_spacing).frameMaxWidth().frameMaxHeight();
    }

    // zigui registers a tap region for every row, clipped or not, and the last
    // region under the pointer wins. Rows scrolled out of view sit on top of the
    // controls above the list (e.g. the seek slider) and would steal their clicks,
    // so only rows lying fully inside the viewport are made tappable. Row pitch
    // comes from the content height measured on the previous frame.
    const n = st.entries.items.len;
    const hair = g_theme.metrics.hairline;
    const content_h = st.list_scroll.content_h;
    const view_h = st.list_scroll.viewport_h;
    const measured = content_h > 0 and view_h > 0;
    const pitch: f32 = if (measured) (content_h + hair) / @as(f32, @floatFromInt(n)) else 0;
    const row_h = pitch - hair;

    const arena = zigui.view.buildAlloc();
    const rows = arena.alloc(zigui.View, st.entries.items.len * 2) catch return outOfMemoryView();
    for (st.entries.items, 0..) |e, i| {
        const top = @as(f32, @floatFromInt(i)) * pitch - st.list_scroll.offset;
        const interactive = !measured or (top >= -0.5 and top + row_h <= view_h + 0.5);
        const ctx = arena.create(RowCtx) catch return outOfMemoryView();
        ctx.* = .{ .st = st, .index = i };
        const is_current = st.current != null and st.current.? == i;

        const lead = if (is_current)
            zigui.Icon(if (st.paused) .pause else .play, layout.row_icon, c.accent)
        else
            zigui.Text(zigui.components.fmt("{d}", .{i + 1})).font(.caption).foreground(c.tertiary_label);

        var row = zigui.HStack(.{
            lead.frameWidth(layout.row_lead_w),
            zigui.Text(e.title).truncated().frameMaxWidth().frameAlign(.leading),
        }).spacing(layout.row_spacing)
            .paddingInsets(.{ .top = layout.row_v, .leading = layout.margin_h, .bottom = layout.row_v, .trailing = layout.margin_h })
            .frameMaxWidth();
        if (interactive) row = row.hoverFill(c.hover).onTap(.{ .ctx = ctx, .func = onRowTap });
        // Blue: the loaded track, or with nothing loaded the one play will start.
        const is_cued = st.current == null and i == (if (st.cue < st.entries.items.len) st.cue else 0);
        if (is_current or is_cued) row = row.background(c.selection);

        rows[i * 2] = row;
        rows[i * 2 + 1] = zigui.Divider();
    }

    return zigui.ScrollViewState(&st.list_scroll, zigui.VStack(rows[0 .. rows.len - 1]).spacing(0))
        .frameMaxWidth()
        .frameMaxHeight();
}

fn statusBar(st: *AppState) zigui.View {
    return zigui.HStack(.{
        zigui.Text(st.status()).font(.caption).foreground(colors().secondary_label).truncated(),
        zigui.Spacer(),
    }).paddingInsets(.{ .top = layout.status_v, .leading = layout.margin_h, .bottom = layout.status_v, .trailing = layout.margin_h });
}

fn body(st: *AppState) zigui.View {
    return zigui.VStack(.{
        nowPlaying(st),
        controls(st),
        zigui.Divider(),
        playlistHeader(st),
        zigui.Divider(),
        playlist(st),
        zigui.Divider(),
        statusBar(st),
    }).spacing(0).frameMaxWidth().frameMaxHeight()
        .alert(st.show_settings.binding(), settingsView(st));
}

// --- entry point ------------------------------------------------------------

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.smp_allocator;

    var st = AppState{
        .gpa = gpa,
        .preloader = .{ .gpa = gpa, .wake = wakeLoop },
        .volume = zigui.State(f32).init(gpa, 1.0),
        .show_settings = zigui.State(bool).init(gpa, false),
        .wave_lines = zigui.State(f32).init(gpa, waveform.default_bars),
        .wave_line_w = zigui.State(f32).init(gpa, 1.5),
        .wave_scale = zigui.State(i64).init(gpa, @intFromEnum(waveform.Scale.linear)),
        .wave_display = zigui.State(i64).init(gpa, @intFromEnum(waveform.Display.peak)),
        .silence_db = zigui.State(f32).init(gpa, -34),
        .fade_secs = zigui.State(f32).init(gpa, 3),
        .fade_seen = 3,
        .norm_target = zigui.State(f32).init(gpa, loudness.default_target_lufs),
        .norm_reduction = zigui.State(f32).init(gpa, loudness.default_reduction_db),
    };
    defer {
        st.preloader.deinit();
        freeEntries(&st);
        st.entries.deinit(gpa);
        st.volume.deinit();
        st.show_settings.deinit();
        st.wave_lines.deinit();
        st.wave_line_w.deinit();
        st.wave_scale.deinit();
        st.wave_display.deinit();
        st.silence_db.deinit();
        st.fade_secs.deinit();
        st.norm_target.deinit();
        st.norm_reduction.deinit();
        st.wave_img.deinit(gpa);
    }
    g_app = &st;

    st.audio = Audio.init(gpa) catch |err| blk: {
        st.setStatus("Audio output unavailable: {s}", .{describeError(err)});
        break :blk null;
    };
    defer if (st.audio) |*au| au.deinit();
    if (st.audio != null) st.setStatus("Ready", .{});

    // Before the command line, which already loads the first track.
    openLoudnessCache(&st);
    defer {
        saveLoudnessCache(&st);
        st.loudness_cache.deinit(gpa);
        if (st.cache_path) |p| gpa.free(p);
    }
    st.preloader.cache = &st.loudness_cache;
    if (st.audio) |*au| au.cache = &st.loudness_cache;

    // Files and folders given on the command line fill the play list.
    var args = try std.process.Args.iterateAllocator(init.args, gpa);
    defer args.deinit();
    _ = args.next(); // argv[0]
    var arg_failed = false;
    while (args.next()) |arg| {
        addPath(&st, arg) catch |err| {
            arg_failed = true;
            st.setStatus("Could not add \"{s}\": {s}", .{ util.baseName(arg), describeError(err) });
        };
    }
    cueFirstIfNew(&st, 0);
    // Keep the error message if any argument failed; otherwise summarize.
    if (!arg_failed and st.skipped > 0) {
        st.setStatus("Loaded {d} track(s), skipped {d} missing or unsupported", .{ st.entries.items.len, st.skipped });
    } else if (!arg_failed and st.entries.items.len > 0) {
        st.setStatus("Loaded {d} track(s)", .{st.entries.items.len});
    }

    app.setThemeProvider(themeProvider);
    app.setFrameHook(frameHook);
    app.setKeyHandler(keyHandler);
    app.setBusyCheck(busyCheck);

    // By default SDL swallows the click that gives the window focus, so e.g.
    // pausing from another application would take two clicks.
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_MOUSE_FOCUS_CLICKTHROUGH, "1");

    try app.run(gpa, AppState, &st, .{
        .title = "Dance Teacher’s Pet",
        .width = layout.window_w,
        .height = layout.window_h,
        .min_width = layout.window_min_w,
        .min_height = layout.window_min_h,
    }, body, null);
}

