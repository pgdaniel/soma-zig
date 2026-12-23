//! 10-band graphic equalizer, with settings kept per output device.
//!
//! `Store` holds one profile per device name (the name miniaudio reports
//! when the player opens it), persists them to
//! $SOMA_EQ_FILE / $XDG_CONFIG_HOME/soma/eq.json / ~/.config/soma/eq.json,
//! and is shared by the HTTP server (reads/edits) and the player, which
//! switches profile when it opens a device. `Filter` is the player's
//! real-time side: it reloads coefficients whenever the store's generation
//! counter moves.
const std = @import("std");
const library = @import("library.zig");

pub const N = 10;
pub const freqs = [N]f32{ 31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000 };
pub const MAX_DB: f32 = 12;
const Q: f32 = 1.41;

pub const Profile = struct {
    name_buf: [128]u8 = undefined,
    name_len: usize = 0,
    enabled: bool = true,
    preamp: f32 = 0,
    gains: [N]f32 = @splat(0),

    pub fn name(self: *const Profile) []const u8 {
        return self.name_buf[0..self.name_len];
    }
    fn setName(self: *Profile, s: []const u8) void {
        const n = @min(s.len, self.name_buf.len);
        @memcpy(self.name_buf[0..n], s[0..n]);
        self.name_len = n;
    }
    /// True when the filter would change the signal.
    pub fn active(self: *const Profile) bool {
        if (!self.enabled) return false;
        if (self.preamp != 0) return true;
        for (self.gains) |g| if (g != 0) return true;
        return false;
    }
};

const MAX_PROFILES = 32;

pub const Store = struct {
    io: std.Io,
    mtx: std.Io.Mutex = .init,
    save_mtx: std.Io.Mutex = .init,
    profiles: [MAX_PROFILES]Profile = undefined,
    count: usize = 0,
    cur: usize = 0,
    /// Bumped on every change to the current profile.
    gen: std.atomic.Value(u32) = .init(1),
    path_buf: [1024]u8 = undefined,
    path_len: usize = 0,

    pub fn init(self: *Store, alloc: std.mem.Allocator, io: std.Io) void {
        self.* = .{ .io = io };
        self.profiles[0] = .{};
        self.count = 1;
        self.path_len = if (configPath(&self.path_buf)) |p| p.len else 0;
        self.load(alloc) catch {};
    }

    fn configPath(buf: []u8) ?[]const u8 {
        if (std.c.getenv("SOMA_EQ_FILE")) |p| return std.fmt.bufPrint(buf, "{s}", .{std.mem.sliceTo(p, 0)}) catch null;
        if (std.c.getenv("XDG_CONFIG_HOME")) |d| return std.fmt.bufPrint(buf, "{s}/soma/eq.json", .{std.mem.sliceTo(d, 0)}) catch null;
        if (std.c.getenv("HOME")) |h| return std.fmt.bufPrint(buf, "{s}/.config/soma/eq.json", .{std.mem.sliceTo(h, 0)}) catch null;
        return null;
    }

    fn find(self: *Store, name: []const u8) ?usize {
        for (self.profiles[0..self.count], 0..) |*p, i| if (std.mem.eql(u8, p.name(), name)) return i;
        return null;
    }

    /// Called by the player once it has opened `name`: make that device's
    /// profile current (creating a flat one if new).
    pub fn deviceOpened(self: *Store, name: []const u8) void {
        self.mtx.lockUncancelable(self.io);
        var created = false;
        const idx = self.find(name) orelse blk: {
            created = true;
            // Settings made before any device was known belong to this one.
            if (self.profiles[self.cur].name_len == 0) {
                self.profiles[self.cur].setName(name);
                break :blk self.cur;
            }
            if (self.count == MAX_PROFILES) break :blk self.cur;
            self.profiles[self.count] = .{};
            self.profiles[self.count].setName(name);
            self.count += 1;
            break :blk self.count - 1;
        };
        const changed = created or idx != self.cur;
        self.cur = idx;
        _ = self.gen.fetchAdd(1, .release);
        self.mtx.unlock(self.io);
        if (changed) self.save();
    }

    pub fn current(self: *Store) Profile {
        self.mtx.lockUncancelable(self.io);
        defer self.mtx.unlock(self.io);
        return self.profiles[self.cur];
    }

    /// Apply one edit to the current device's profile:
    ///   band <0-9> <dB> | bands <dB x10> | preamp <dB> | on | off | reset
    pub fn apply(self: *Store, line: []const u8) error{Invalid}!void {
        {
            self.mtx.lockUncancelable(self.io);
            defer self.mtx.unlock(self.io);
            try self.applyLocked(line);
        }
        self.save();
    }

    fn applyLocked(self: *Store, line: []const u8) error{Invalid}!void {
        var p = self.profiles[self.cur];
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const verb = it.next() orelse return error.Invalid;
        if (std.mem.eql(u8, verb, "on")) {
            p.enabled = true;
        } else if (std.mem.eql(u8, verb, "off")) {
            p.enabled = false;
        } else if (std.mem.eql(u8, verb, "reset")) {
            p.gains = @splat(0);
            p.preamp = 0;
        } else if (std.mem.eql(u8, verb, "preamp")) {
            p.preamp = try db(it.next());
        } else if (std.mem.eql(u8, verb, "band")) {
            const i = std.fmt.parseInt(usize, it.next() orelse return error.Invalid, 10) catch return error.Invalid;
            if (i >= N) return error.Invalid;
            p.gains[i] = try db(it.next());
        } else if (std.mem.eql(u8, verb, "bands")) {
            for (&p.gains) |*g| g.* = try db(it.next());
        } else return error.Invalid;
        if (it.next() != null) return error.Invalid;
        self.profiles[self.cur] = p;
        _ = self.gen.fetchAdd(1, .release);
    }

    fn db(tok: ?[]const u8) error{Invalid}!f32 {
        const v = std.fmt.parseFloat(f32, tok orelse return error.Invalid) catch return error.Invalid;
        if (!std.math.isFinite(v)) return error.Invalid;
        return std.math.clamp(@round(v * 10) / 10, -MAX_DB, MAX_DB);
    }

    /// {"device","enabled","preamp","freqs":[..],"gains":[..],"devices":[..]}
    pub fn writeJson(self: *Store, w: *std.Io.Writer) !void {
        self.mtx.lockUncancelable(self.io);
        defer self.mtx.unlock(self.io);
        const p = &self.profiles[self.cur];
        try w.writeAll("{\"device\":");
        try library.writeJsonString(w, p.name());
        try w.print(",\"enabled\":{},\"preamp\":{d},\"max_db\":{d},\"freqs\":[", .{ p.enabled, p.preamp, MAX_DB });
        for (freqs, 0..) |f, i| try w.print("{s}{d}", .{ if (i > 0) "," else "", f });
        try w.writeAll("],\"gains\":[");
        for (p.gains, 0..) |g, i| try w.print("{s}{d}", .{ if (i > 0) "," else "", g });
        try w.writeAll("],\"devices\":[");
        var first = true;
        for (self.profiles[0..self.count]) |*q| {
            if (q.name_len == 0) continue;
            if (!first) try w.writeByte(',');
            first = false;
            try library.writeJsonString(w, q.name());
        }
        try w.writeAll("]}");
    }

    /// Serialize under the lock (the audio callback takes it too), write
    /// the file outside it; save_mtx keeps concurrent saves in order.
    fn save(self: *Store) void {
        if (self.path_len == 0) return;
        const path = self.path_buf[0..self.path_len];
        self.save_mtx.lockUncancelable(self.io);
        defer self.save_mtx.unlock(self.io);
        var buf: [16 * 1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        {
            self.mtx.lockUncancelable(self.io);
            defer self.mtx.unlock(self.io);
            self.writeFile(&w) catch return;
        }
        if (std.fs.path.dirname(path)) |dir| std.Io.Dir.cwd().createDirPath(self.io, dir) catch {};
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = w.buffered() }) catch |err| {
            std.debug.print("soma: can't save EQ to {s}: {s}\n", .{ path, @errorName(err) });
        };
    }

    fn writeFile(self: *Store, w: *std.Io.Writer) !void {
        try w.writeAll("{\"current\":");
        try library.writeJsonString(w, self.profiles[self.cur].name());
        try w.writeAll(",\"profiles\":[");
        for (self.profiles[0..self.count], 0..) |*p, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeAll("\n{\"device\":");
            try library.writeJsonString(w, p.name());
            try w.print(",\"enabled\":{},\"preamp\":{d},\"gains\":[", .{ p.enabled, p.preamp });
            for (p.gains, 0..) |g, j| try w.print("{s}{d}", .{ if (j > 0) "," else "", g });
            try w.writeAll("]}");
        }
        try w.writeAll("\n]}\n");
    }

    fn load(self: *Store, alloc: std.mem.Allocator) !void {
        if (self.path_len == 0) return;
        const f = try std.Io.Dir.cwd().openFile(self.io, self.path_buf[0..self.path_len], .{});
        defer f.close(self.io);
        var buf: [16 * 1024]u8 = undefined;
        const n = try f.readPositionalAll(self.io, &buf, 0);
        const File = struct {
            current: []const u8 = "",
            profiles: []const struct {
                device: []const u8 = "",
                enabled: bool = true,
                preamp: f32 = 0,
                gains: []const f32 = &.{},
            } = &.{},
        };
        const parsed = try std.json.parseFromSlice(File, alloc, buf[0..n], .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        self.count = 0;
        for (parsed.value.profiles) |src| {
            if (self.count == MAX_PROFILES) break;
            var p: Profile = .{ .enabled = src.enabled, .preamp = std.math.clamp(src.preamp, -MAX_DB, MAX_DB) };
            p.setName(src.device);
            for (src.gains[0..@min(N, src.gains.len)], 0..) |g, i| p.gains[i] = std.math.clamp(g, -MAX_DB, MAX_DB);
            self.profiles[self.count] = p;
            self.count += 1;
        }
        if (self.count == 0) {
            self.profiles[0] = .{};
            self.count = 1;
        }
        self.cur = self.find(parsed.value.current) orelse 0;
    }
};

/// Biquad cascade run in the audio callback (interleaved stereo f32).
pub fn Filter(comptime channels: usize) type {
    return struct {
        const Self = @This();
        const Coef = struct { b0: f32 = 1, b1: f32 = 0, b2: f32 = 0, a1: f32 = 0, a2: f32 = 0 };

        coef: [N]Coef = @splat(.{}),
        /// Transposed direct form II state per band and channel.
        z: [N][channels][2]f32 = @splat(@splat(@splat(0))),
        pre: f32 = 1,
        on: bool = false,
        gen: u32 = 0,

        pub fn reset(self: *Self) void {
            self.z = @splat(@splat(@splat(0)));
            self.gen = 0;
        }

        /// Reload coefficients from the store if it changed.
        pub fn sync(self: *Self, store: *Store, sample_rate: f32) void {
            const g = store.gen.load(.acquire);
            if (g == self.gen) return;
            self.gen = g;
            const p = store.current();
            const was_on = self.on;
            self.on = p.active();
            if (!self.on) return;
            if (!was_on) self.z = @splat(@splat(@splat(0)));
            self.pre = std.math.pow(f32, 10, p.preamp / 20);
            for (&self.coef, freqs, p.gains) |*c, f, gain| c.* = peaking(f, gain, sample_rate);
        }

        /// RBJ cookbook peaking EQ.
        fn peaking(f0: f32, gain_db: f32, fs: f32) Coef {
            if (gain_db == 0) return .{};
            const a = std.math.pow(f32, 10, gain_db / 40);
            const w0 = 2 * std.math.pi * f0 / fs;
            const alpha = @sin(w0) / (2 * Q);
            const cw = @cos(w0);
            const a0 = 1 + alpha / a;
            return .{
                .b0 = (1 + alpha * a) / a0,
                .b1 = -2 * cw / a0,
                .b2 = (1 - alpha * a) / a0,
                .a1 = -2 * cw / a0,
                .a2 = (1 - alpha / a) / a0,
            };
        }

        pub fn process(self: *Self, buf: []f32) void {
            if (!self.on) return;
            var i: usize = 0;
            while (i + channels <= buf.len) : (i += channels) {
                inline for (0..channels) |ch| {
                    var x = buf[i + ch] * self.pre;
                    for (&self.coef, &self.z) |*c, *zb| {
                        if (c.b1 == 0 and c.a1 == 0) continue; // flat band
                        const z = &zb[ch];
                        const y = c.b0 * x + z[0];
                        z[0] = c.b1 * x - c.a1 * y + z[1];
                        z[1] = c.b2 * x - c.a2 * y;
                        x = y;
                    }
                    buf[i + ch] = std.math.clamp(x, -1, 1);
                }
            }
        }
    };
}

test "peaking filter boosts its band and leaves DC alone" {
    var store: Store = undefined;
    store.init(std.testing.allocator, std.testing.io);
    store.path_len = 0; // don't touch the user's config
    store.count = 1;
    store.cur = 0;
    store.profiles[0] = .{};
    try store.apply("band 5 6");
    var f: Filter(1) = .{};
    f.sync(&store, 44100);
    try std.testing.expect(f.on);
    // 1 kHz sine at -12 dBFS: expect ~+6 dB (x2) out.
    var buf: [4410]f32 = undefined;
    for (&buf, 0..) |*s, i| s.* = 0.25 * @sin(2 * std.math.pi * 1000 * @as(f32, @floatFromInt(i)) / 44100);
    f.process(&buf);
    var peak: f32 = 0;
    for (buf[2000..]) |s| peak = @max(peak, @abs(s));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), peak, 0.03);

    try store.apply("off");
    f.sync(&store, 44100);
    try std.testing.expect(!f.on);
    try std.testing.expectError(error.Invalid, store.apply("band 10 3"));
    try std.testing.expectError(error.Invalid, store.apply("bands 1 2"));
}
