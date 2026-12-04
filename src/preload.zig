//! Prepares one track ahead of time on a background thread, so that switching to
//! it needs no decoding or normalizing.
//!
//! All methods are for one thread (the UI thread). The worker only touches its
//! own `Job`, which is read after `done` is set or the thread is joined.

const std = @import("std");
const decoder = @import("decoder.zig");
pub const prepare = @import("prepare.zig");

pub const Preloader = struct {
    gpa: std.mem.Allocator,
    /// The track being prepared, or ready (or failed) and waiting to be taken.
    job: ?*Job = null,
    /// The loudness cache. A worker gets its own copy of the entries.
    cache: ?*const prepare.cache.Cache = null,
    /// Called on the worker thread when it has finished.
    wake: ?*const fn () void = null,

    const Job = struct {
        path: []u8,
        key: prepare.NormKey,
        known: []prepare.cache.Entry,
        wake:?*const fn () void,
        thread: std.Thread = undefined,
        done: std.atomic.Value(bool) = .init(false),
        result: decoder.Error!prepare.Prepared = error.OutOfMemory,

        fn matches(self: *const Job, path: []const u8, key: prepare.NormKey) bool {
            return std.mem.eql(u8, self.path, path) and std.meta.eql(self.key, key);
        }
    };

    /// Say which track is likely to be needed next (null: none). Never blocks: a
    /// worker that is busy with something else is left to finish, and a later
    /// call replaces its result. A track that failed is not retried.
    pub fn want(self: *Preloader, path: ?[]const u8, key: prepare.NormKey) void {
        if (self.job) |j| {
            if (path) |p| if (j.matches(p, key)) return;
            if (!j.done.load(.acquire)) return;
            self.discard();
        }
        self.start(path orelse return, key) catch {}; // the track is then loaded when asked for
    }

    /// The prepared track for `path`, now owned by the caller. If the worker is
    /// still busy with it, this waits for it to finish. Null if it was not
    /// prepared (or failed): the caller then prepares it itself.
    pub fn take(self: *Preloader, path: []const u8, key: prepare.NormKey) ?prepare.Prepared {
        const j = self.job orelse return null;
        if (!j.matches(path, key)) return null;
        j.thread.join();
        self.job = null;
        defer self.free(j);
        return j.result catch null;
    }

    /// Waits for a running worker.
    pub fn deinit(self: *Preloader) void {
        if (self.job != null) self.discard();
    }

    fn start(self: *Preloader, path: []const u8, key: prepare.NormKey) !void {
        const j = try self.gpa.create(Job);
        errdefer self.gpa.destroy(j);
        const owned = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(owned);
        // Without a copy (out of memory) the worker just calculates everything.
        const known: []prepare.cache.Entry = if (self.cache) |c| self.gpa.dupe(prepare.cache.Entry, c.items.items) catch &.{} else &.{};
        errdefer self.gpa.free(known);
        j.* = .{ .path = owned, .key = key, .known = known, .wake = self.wake };
        j.thread = try std.Thread.spawn(.{}, run, .{ self.gpa, j });
        self.job = j;
    }

    fn run(gpa: std.mem.Allocator, j: *Job) void {
        j.result = prepare.prepare(gpa, j.path, j.key, j.known);
        j.done.store(true, .release);
        if (j.wake) |w| w();
    }

    fn discard(self: *Preloader) void {
        const j = self.job.?;
        j.thread.join();
        self.job = null;
        if (j.result) |p| p.deinit(self.gpa) else |_| {}
        self.free(j);
    }

    fn free(self: *Preloader, j: *Job) void {
        self.gpa.free(j.path);
        self.gpa.free(j.known);
        self.gpa.destroy(j);
    }
};
