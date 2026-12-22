//! Local music library: a flat, sorted list of audio files under the music
//! root ($SOMA_MUSIC_DIR, else $HOME/Music), as paths relative to the root.
//! Scanned on a background thread at startup and on `rescan`; the UI thread
//! looks paths up here to build play queues, the web server serves the JSON.
const std = @import("std");
const tags_mod = @import("tags.zig");

pub const Tags = tags_mod.Tags;

pub const Entry = struct {
    /// Relative to the music root.
    path: []const u8,
    tags: Tags,
};

pub const extensions = [_][]const u8{ ".mp3", ".flac", ".wav", ".ogg", ".oga" };

pub fn isAudio(name: []const u8) bool {
    for (extensions) |ext| {
        if (name.len > ext.len and std.ascii.eqlIgnoreCase(name[name.len - ext.len ..], ext)) return true;
    }
    return false;
}

pub const Library = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    root: []const u8 = "",

    mtx: std.Io.Mutex = .init,
    /// Owns `files` and `json`; replaced wholesale on each scan.
    arena: ?*std.heap.ArenaAllocator = null,
    files: []const Entry = &.{},
    json: []const u8 = "",
    scanning: std.atomic.Value(bool) = .init(false),

    pub fn init(alloc: std.mem.Allocator, io: std.Io) Library {
        var self: Library = .{ .alloc = alloc, .io = io };
        if (std.c.getenv("SOMA_MUSIC_DIR")) |p| {
            self.root = alloc.dupe(u8, std.mem.sliceTo(p, 0)) catch "";
        } else if (std.c.getenv("HOME")) |h| {
            self.root = std.fmt.allocPrint(alloc, "{s}/Music", .{std.mem.sliceTo(h, 0)}) catch "";
        }
        while (self.root.len > 1 and self.root[self.root.len - 1] == '/') self.root = self.root[0 .. self.root.len - 1];
        return self;
    }

    /// Kick off a scan on a background thread (no-op if one is running).
    pub fn rescan(self: *Library) void {
        if (self.scanning.swap(true, .acq_rel)) return;
        const t = std.Thread.spawn(.{}, scanThread, .{self}) catch {
            self.scanning.store(false, .release);
            return;
        };
        t.detach();
    }

    fn scanThread(self: *Library) void {
        defer self.scanning.store(false, .release);
        self.scan() catch |err| {
            std.debug.print("soma: music scan of {s} failed: {s}\n", .{ self.root, @errorName(err) });
        };
    }

    fn scan(self: *Library) !void {
        const arena = try self.alloc.create(std.heap.ArenaAllocator);
        arena.* = .init(self.alloc);
        errdefer {
            arena.deinit();
            self.alloc.destroy(arena);
        }
        const a = arena.allocator();

        var list: std.ArrayList(Entry) = .empty;
        if (self.root.len > 0) walk: {
            var dir = std.Io.Dir.openDirAbsolute(self.io, self.root, .{ .iterate = true }) catch break :walk;
            defer dir.close(self.io);
            var walker = try dir.walk(self.alloc);
            defer walker.deinit();
            while (true) {
                const entry = walker.next(self.io) catch continue orelse break;
                if (entry.kind != .file and entry.kind != .sym_link) continue;
                if (!isAudio(entry.basename)) continue;
                if (entry.basename[0] == '.') continue;
                const t: Tags = if (entry.dir.openFile(self.io, entry.basename, .{})) |f| blk: {
                    defer f.close(self.io);
                    break :blk tags_mod.read(a, self.io, f).tags;
                } else |_| .{};
                try list.append(a, .{ .path = try a.dupe(u8, entry.path), .tags = t });
            }
        }
        std.mem.sort(Entry, list.items, {}, lessEntry);

        var out: std.Io.Writer.Allocating = .init(a);
        const w = &out.writer;
        try w.writeAll("{\"root\":");
        try writeJsonString(w, self.root);
        try w.writeAll(",\"files\":[");
        for (list.items, 0..) |e, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeAll("{\"path\":");
            try writeJsonString(w, e.path);
            try w.writeAll(",\"title\":");
            try writeJsonString(w, e.tags.title);
            try w.writeAll(",\"artist\":");
            try writeJsonString(w, e.tags.artist);
            try w.writeAll(",\"album\":");
            try writeJsonString(w, e.tags.album);
            try w.print(",\"track\":{d}}}", .{e.tags.track});
        }
        try w.writeAll("]}");

        self.mtx.lockUncancelable(self.io);
        const old = self.arena;
        self.arena = arena;
        self.files = list.items;
        self.json = out.written();
        self.mtx.unlock(self.io);
        // Readers copy out under the lock, so nothing still points here.
        if (old) |o| {
            o.deinit();
            self.alloc.destroy(o);
        }
        std.debug.print("soma: {d} music files under {s}\n", .{ list.items.len, self.root });
    }

    /// Folder, then album, then track number, then path: so a folder that
    /// mixes albums still plays each album in order.
    fn lessEntry(_: void, a: Entry, b: Entry) bool {
        const da = dirname(a.path);
        const db = dirname(b.path);
        if (!std.mem.eql(u8, da, db)) return std.ascii.lessThanIgnoreCase(da, db);
        if (!std.ascii.eqlIgnoreCase(a.tags.album, b.tags.album)) return std.ascii.lessThanIgnoreCase(a.tags.album, b.tags.album);
        if (a.tags.track != b.tags.track) return a.tags.track < b.tags.track;
        return std.ascii.lessThanIgnoreCase(a.path, b.path);
    }

    /// Tags for `rel`, with strings copied into `buf` (truncated to fit).
    pub fn lookup(self: *Library, rel: []const u8, buf: *[768]u8) ?Tags {
        self.mtx.lockUncancelable(self.io);
        defer self.mtx.unlock(self.io);
        for (self.files) |e| {
            if (!std.mem.eql(u8, e.path, rel)) continue;
            var w = std.Io.Writer.fixed(buf);
            var out: Tags = .{ .track = e.tags.track };
            inline for (.{ "title", "artist", "album" }) |f| {
                const v = @field(e.tags, f);
                const start = w.end;
                w.writeAll(v[0..@min(v.len, 255)]) catch {};
                @field(out, f) = buf[start..w.end];
            }
            return out;
        }
        return null;
    }

    pub fn contains(self: *Library, rel: []const u8) bool {
        self.mtx.lockUncancelable(self.io);
        defer self.mtx.unlock(self.io);
        for (self.files) |e| if (std.mem.eql(u8, e.path, rel)) return true;
        return false;
    }

    /// Cover art for a library file: embedded picture, else a cover/folder
    /// image in its folder. Bytes owned by `alloc`.
    pub fn cover(self: *Library, alloc: std.mem.Allocator, rel: []const u8) ?struct { bytes: []u8, mime: []const u8 } {
        if (!self.contains(rel)) return null;
        var path_buf: [2048]u8 = undefined;
        const abs = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ self.root, rel }) catch return null;
        var arena: std.heap.ArenaAllocator = .init(alloc);
        defer arena.deinit();
        if (std.Io.Dir.cwd().openFile(self.io, abs, .{})) |f| {
            defer f.close(self.io);
            const r = tags_mod.read(arena.allocator(), self.io, f);
            if (r.picture) |p| if (p.len > 0 and p.len < 16 * 1024 * 1024) {
                const bytes = alloc.alloc(u8, @intCast(p.len)) catch return null;
                const got = f.readPositionalAll(self.io, bytes, p.offset) catch 0;
                if (got == bytes.len) return .{ .bytes = bytes, .mime = if (std.mem.indexOf(u8, p.mime, "png") != null) "image/png" else "image/jpeg" };
                alloc.free(bytes);
            };
        } else |_| {}

        const dir = dirname(rel);
        const names = [_][]const u8{ "cover.jpg", "Cover.jpg", "folder.jpg", "Folder.jpg", "front.jpg", "cover.png", "folder.png" };
        for (names) |n| {
            const p = (if (dir.len > 0)
                std.fmt.bufPrint(&path_buf, "{s}/{s}/{s}", .{ self.root, dir, n })
            else
                std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ self.root, n })) catch continue;
            const f = std.Io.Dir.cwd().openFile(self.io, p, .{}) catch continue;
            defer f.close(self.io);
            const len = f.length(self.io) catch continue;
            if (len == 0 or len > 16 * 1024 * 1024) continue;
            const bytes = alloc.alloc(u8, @intCast(len)) catch return null;
            const got = f.readPositionalAll(self.io, bytes, 0) catch 0;
            if (got != bytes.len) {
                alloc.free(bytes);
                continue;
            }
            return .{ .bytes = bytes, .mime = if (std.mem.endsWith(u8, n, ".png")) "image/png" else "image/jpeg" };
        }
        return null;
    }

    /// Copy of the library JSON, owned by the caller.
    pub fn jsonSnapshot(self: *Library, alloc: std.mem.Allocator) ![]u8 {
        self.mtx.lockUncancelable(self.io);
        defer self.mtx.unlock(self.io);
        if (self.json.len == 0) {
            return std.fmt.allocPrint(alloc, "{{\"root\":\"\",\"files\":[],\"scanning\":{}}}", .{self.scanning.load(.acquire)});
        }
        // Splice in the live scanning flag.
        return std.fmt.allocPrint(alloc, "{s},\"scanning\":{}}}", .{ self.json[0 .. self.json.len - 1], self.scanning.load(.acquire) });
    }

    /// Build a play queue for `rel`: a file queues its folder (in order)
    /// starting at that file; a folder queues every file below it. Paths are
    /// duped into `alloc`. Returns the queue and the index to start at, or
    /// null if `rel` isn't in the library.
    pub fn queueFor(self: *Library, alloc: std.mem.Allocator, rel_in: []const u8) !?struct { items: [][]const u8, start: usize } {
        const rel = std.mem.trim(u8, rel_in, "/");
        self.mtx.lockUncancelable(self.io);
        defer self.mtx.unlock(self.io);

        var out: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (out.items) |p| alloc.free(p);
            out.deinit(alloc);
        }
        var start: ?usize = null;

        const dir_of_file: ?[]const u8 = for (self.files) |e| {
            if (std.mem.eql(u8, e.path, rel)) break dirname(e.path);
        } else null;

        for (self.files) |e| {
            const f = e.path;
            const take = if (dir_of_file) |d|
                std.mem.eql(u8, dirname(f), d)
            else
                rel.len == 0 or (f.len > rel.len and std.mem.startsWith(u8, f, rel) and f[rel.len] == '/');
            if (!take) continue;
            if (dir_of_file != null and std.mem.eql(u8, f, rel)) start = out.items.len;
            try out.append(alloc, try alloc.dupe(u8, f));
        }
        if (out.items.len == 0) return null;
        return .{ .items = try out.toOwnedSlice(alloc), .start = start orelse 0 };
    }
};

fn dirname(p: []const u8) []const u8 {
    const i = std.mem.lastIndexOfScalar(u8, p, '/') orelse return "";
    return p[0..i];
}

pub fn writeJsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |ch| switch (ch) {
        '"', '\\' => {
            try w.writeByte('\\');
            try w.writeByte(ch);
        },
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        else => if (ch < 0x20) try w.print("\\u{x:0>4}", .{ch}) else try w.writeByte(ch),
    };
    try w.writeByte('"');
}

test "isAudio" {
    try std.testing.expect(isAudio("a.FLAC"));
    try std.testing.expect(isAudio("x/y.mp3"));
    try std.testing.expect(!isAudio(".mp3"));
    try std.testing.expect(!isAudio("cover.jpg"));
}
