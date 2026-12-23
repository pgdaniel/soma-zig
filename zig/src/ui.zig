const std = @import("std");
const tui = @import("tui.zig");
const channels_mod = @import("channels.zig");
const player_mod = @import("player.zig");
const visualizer = @import("visualizer.zig");
const ipc = @import("ipc.zig");
const library = @import("library.zig");
const eq_mod = @import("eq.zig");

const Channel = channels_mod.Channel;
const Player = player_mod.Player;

const HEADER_H = 4;
const INFO_H = 8;

const SortMode = enum {
    default,
    listeners,
    genre,
};

pub const App = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    term: tui.Term,
    player: *Player,
    client: std.http.Client,
    channel_arena: std.heap.ArenaAllocator,
    frame_arena: std.heap.ArenaAllocator,

    channels: []Channel = &.{},
    selected: usize = 0,
    scroll: usize = 0,
    playing_idx: ?usize = null,
    volume: u8 = 80,
    sort_mode: SortMode = .default,

    viz: ?visualizer.Visualizer = null,
    last_viz_ms: i64 = 0,
    fullscreen_viz: bool = false,

    ipc: ipc.Server,
    /// No terminal: skip the TUI entirely and only take commands from the
    /// socket / MQTT / HTTP front ends (e.g. under systemd on a Pi).
    headless: bool = false,
    pre_mute_volume: ?u8 = null,

    status_buf: [256]u8 = undefined,
    status_len: usize = 0,

    /// Local music: the library, and the play queue (relative paths, owned
    /// by `allocator`) built from it. queue_idx is the current track while
    /// playing_file is set.
    library: library.Library,
    eq: eq_mod.Store = undefined,
    queue: std.ArrayList([]const u8) = .empty,
    queue_idx: usize = 0,
    playing_file: bool = false,
    /// Tags of the current local track (strings point into cur_tags_buf).
    cur_tags: library.Tags = .{},
    cur_tags_buf: [768]u8 = undefined,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, headless: bool) !*App {
        const self = try allocator.create(App);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .headless = headless,
            .term = if (headless) undefined else try tui.Term.init(allocator),
            .player = try Player.init(allocator, io),
            .client = .{ .allocator = allocator, .io = io },
            .channel_arena = std.heap.ArenaAllocator.init(allocator),
            .frame_arena = std.heap.ArenaAllocator.init(allocator),
            .ipc = .{ .alloc = allocator, .headless = headless },
            .library = .init(allocator, io),
        };
        self.setStatus("Loading SomaFM channels...");
        self.ipc.lib = &self.library;
        self.eq.init(allocator, io);
        self.player.eq = &self.eq;
        self.ipc.eq = &self.eq;
        self.library.rescan();
        self.ipc.start(allocator, io) catch {};
        return self;
    }

    pub fn deinit(self: *App) void {
        self.ipc.shutdown();
        self.player.deinit();
        self.clearQueue();
        self.queue.deinit(self.allocator);
        if (self.viz) |*v| v.deinit(self.allocator);
        self.client.deinit();
        self.channel_arena.deinit();
        self.frame_arena.deinit();
        if (!self.headless) self.term.deinit();
        self.allocator.destroy(self);
    }

    pub fn run(self: *App) !void {
        if (self.headless) return self.runHeadless();
        self.draw();
        self.loadChannels();

        var ipc_cmds: std.ArrayList(ipc.Command) = .empty;
        defer ipc_cmds.deinit(self.allocator);

        while (true) {
            if (self.term.pollKey(40)) |key| {
                switch (key) {
                    .ctrl_c => break,
                    .char => |ch| switch (ch) {
                        'q' => break,
                        'k' => self.moveSelection(-1),
                        'j' => self.moveSelection(1),
                        's', 'S' => self.stopPlayback(),
                        '+', '=' => self.adjustVolume(5),
                        '-', '_' => self.adjustVolume(-5),
                        'v', 'V' => self.cycleViz(),
                        'f', 'F' => self.toggleFullscreenViz(),
                        'l', 'L' => self.sortByListeners(),
                        'g', 'G' => self.sortByGenre(),
                        else => {},
                    },
                    .up => self.moveSelection(-1),
                    .down => self.moveSelection(1),
                    .enter, .space => self.playSelected(),
                    .escape => if (self.fullscreen_viz) self.toggleFullscreenViz(),
                    else => {},
                }
                self.draw();
            }
            self.ipc.drain(&ipc_cmds);
            if (ipc_cmds.items.len > 0) {
                for (ipc_cmds.items) |cmd| self.applyCommand(cmd);
                ipc_cmds.clearRetainingCapacity();
                self.draw();
            }
            if (self.checkTrackFinished()) self.draw();
            self.publishStatus();
            const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
            if (now - self.last_viz_ms >= 80) {
                self.last_viz_ms = now;
                self.draw();
            }
        }

        self.player.stop();
    }

    /// Main loop without a terminal: apply queued commands and keep the
    /// status snapshot fresh. Runs until the process is killed.
    fn runHeadless(self: *App) !void {
        std.debug.print("soma: running headless\n", .{});
        self.publishStatus();
        self.loadChannels();
        if (self.channels.len == 0) {
            // Network may not be up yet at boot; keep retrying.
            while (self.channels.len == 0) {
                std.debug.print("soma: {s}; retrying in 5s\n", .{self.status_buf[0..self.status_len]});
                std.Io.sleep(self.io, .fromSeconds(5), .awake) catch {};
                self.loadChannels();
            }
        }
        std.debug.print("soma: {d} channels loaded\n", .{self.channels.len});

        var ipc_cmds: std.ArrayList(ipc.Command) = .empty;
        defer ipc_cmds.deinit(self.allocator);
        while (true) {
            self.ipc.drain(&ipc_cmds);
            for (ipc_cmds.items) |cmd| self.applyCommand(cmd);
            ipc_cmds.clearRetainingCapacity();
            _ = self.checkTrackFinished();
            self.publishStatus();
            std.Io.sleep(self.io, .fromMilliseconds(50), .awake) catch {};
        }
    }

    // --------------------------------------------------------------
    // IPC (see ipc.zig for the wire protocol)
    // --------------------------------------------------------------
    fn applyCommand(self: *App, cmd: ipc.Command) void {
        switch (cmd) {
            .vol_set => |v| {
                self.volume = v;
                self.player.setVolume(v);
                self.pre_mute_volume = null;
                var buf: [256]u8 = undefined;
                self.setStatus(std.fmt.bufPrint(&buf, "Volume: {d}%", .{self.volume}) catch "Volume");
            },
            .vol_adj => |d| self.adjustVolume(d),
            .mute_toggle => {
                if (self.pre_mute_volume) |prev| {
                    self.volume = prev;
                    self.pre_mute_volume = null;
                } else {
                    self.pre_mute_volume = self.volume;
                    self.volume = 0;
                }
                self.player.setVolume(self.volume);
                self.setStatus(if (self.pre_mute_volume == null) "Unmuted" else "Muted");
            },
            .play_selected => self.playSelected(),
            .play_id => |pid| {
                const id = pid.buf[0..pid.len];
                for (self.channels, 0..) |ch, i| {
                    if (std.mem.eql(u8, ch.id, id)) {
                        self.selected = i;
                        self.playSelected();
                        return;
                    }
                }
                self.setStatus("Unknown channel id");
            },
            .stop => self.stopPlayback(),
            .toggle => {
                var ct: [128]u8 = undefined;
                var tr: [256]u8 = undefined;
                var msg: [256]u8 = undefined;
                const snap = self.player.snapshot(&ct, &tr, &msg);
                if (snap.playing or snap.connecting) self.stopPlayback() else self.playSelected();
            },
            .move => |d| self.moveSelection(d),
            .surf => |d| {
                self.moveSelection(d);
                self.playSelected();
            },
            .viz_next => self.cycleViz(),
            .file => |p| self.playLibrary(p.buf[0..p.len]),
            .pause_toggle => {
                const paused = !self.player.isPaused();
                self.player.setPaused(paused);
                self.setStatus(if (paused) "Paused" else "Resumed");
            },
            .track => |d| self.skipTrack(d),
            .seek_s => |sec| self.player.seek(@as(u64, sec) * 1000),
            .rescan => {
                self.library.rescan();
                self.setStatus("Rescanning music library");
            },
        }
    }

    // --------------------------------------------------------------
    // Local music
    // --------------------------------------------------------------
    fn clearQueue(self: *App) void {
        for (self.queue.items) |p| self.allocator.free(p);
        self.queue.clearRetainingCapacity();
        self.queue_idx = 0;
    }

    /// Queue `rel` (a file: its folder from there; a folder: everything in
    /// it) and start playing.
    fn playLibrary(self: *App, rel: []const u8) void {
        const q = (self.library.queueFor(self.allocator, rel) catch null) orelse {
            self.setStatus("Not in music library");
            return;
        };
        self.clearQueue();
        self.queue.appendSlice(self.allocator, q.items) catch {};
        self.allocator.free(q.items);
        self.playQueueAt(q.start);
    }

    fn playQueueAt(self: *App, idx: usize) void {
        if (idx >= self.queue.items.len) return;
        self.queue_idx = idx;
        const rel = self.queue.items[idx];
        var path_buf: [2048]u8 = undefined;
        const abs = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ self.library.root, rel }) catch {
            self.setStatus("Path too long");
            return;
        };
        const base = rel[if (std.mem.lastIndexOfScalar(u8, rel, '/')) |i| i + 1 else 0..];
        self.cur_tags = self.library.lookup(rel, &self.cur_tags_buf) orelse .{};
        const shown = if (self.cur_tags.title.len > 0) self.cur_tags.title else base;
        self.player.play(abs, shown) catch {
            self.setStatus("Playback error");
            return;
        };
        self.playing_idx = null;
        self.playing_file = true;
        var buf: [256]u8 = undefined;
        self.setStatus(std.fmt.bufPrint(&buf, "Playing: {s}", .{shown}) catch "Playing");
    }

    fn skipTrack(self: *App, delta: i32) void {
        if (!self.playing_file or self.queue.items.len == 0) return;
        const n: i64 = @intCast(self.queue.items.len);
        const next = @as(i64, @intCast(self.queue_idx)) + delta;
        if (next < 0 or next >= n) return;
        self.playQueueAt(@intCast(next));
    }

    /// Advance the queue when a local track plays out. True if it did anything.
    fn checkTrackFinished(self: *App) bool {
        if (!self.player.takeFinished()) return false;
        if (!self.playing_file) return false;
        if (self.queue_idx + 1 < self.queue.items.len) {
            self.playQueueAt(self.queue_idx + 1);
        } else {
            self.playing_file = false;
            self.player.stop();
            self.setStatus("End of queue");
        }
        return true;
    }

    /// Publishes the one-line JSON status snapshot the IPC thread serves.
    fn publishStatus(self: *App) void {
        var ct: [128]u8 = undefined;
        var tr: [256]u8 = undefined;
        var msg: [256]u8 = undefined;
        const snap = self.player.snapshot(&ct, &tr, &msg);
        const channel: []const u8 = if (self.playing_idx) |pi| self.channels[pi].title else "";
        const channel_id: []const u8 = if (self.playing_idx) |pi| self.channels[pi].id else "";
        const file: []const u8 = if (self.playing_file and self.queue_idx < self.queue.items.len) self.queue.items[self.queue_idx] else "";
        const source: []const u8 = if (self.playing_file) "file" else if (self.playing_idx != null) "radio" else "";

        var buf: [2048]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        w.writeAll("{\"playing\":") catch return;
        w.writeAll(if (snap.playing) "true" else "false") catch return;
        w.writeAll(",\"connecting\":") catch return;
        w.writeAll(if (snap.connecting) "true" else "false") catch return;
        w.writeAll(",\"channel\":\"") catch return;
        writeJsonEscaped(&w, channel) catch return;
        w.writeAll("\",\"channel_id\":\"") catch return;
        writeJsonEscaped(&w, channel_id) catch return;
        w.writeAll("\",\"track\":\"") catch return;
        writeJsonEscaped(&w, snap.track) catch return;
        w.print("\",\"volume\":{d},\"paused\":{},\"source\":\"{s}\",\"file\":", .{ self.volume, snap.paused, source }) catch return;
        library.writeJsonString(&w, file) catch return;
        const t: library.Tags = if (self.playing_file) self.cur_tags else .{};
        w.writeAll(",\"title\":") catch return;
        library.writeJsonString(&w, t.title) catch return;
        w.writeAll(",\"artist\":") catch return;
        library.writeJsonString(&w, t.artist) catch return;
        w.writeAll(",\"album\":") catch return;
        library.writeJsonString(&w, t.album) catch return;
        w.print(",\"position_ms\":{d},\"duration_ms\":{d},\"queue_pos\":{d},\"queue_len\":{d},\"message\":", .{
            snap.position_ms,                             snap.duration_ms,
            if (self.playing_file) self.queue_idx else 0, if (self.playing_file) self.queue.items.len else 0,
        }) catch return;
        library.writeJsonString(&w, if (snap.message.len > 0) snap.message else self.status_buf[0..self.status_len]) catch return;
        w.writeAll("}") catch return;
        self.ipc.publishStatus(w.buffered());
    }

    fn writeJsonEscaped(w: *std.Io.Writer, s: []const u8) !void {
        for (s) |ch| {
            switch (ch) {
                '"', '\\' => {
                    try w.writeByte('\\');
                    try w.writeByte(ch);
                },
                '\n' => try w.writeAll("\\n"),
                else => {
                    if (ch < 0x20) {
                        try w.print("\\u{x:0>4}", .{ch});
                    } else try w.writeByte(ch);
                },
            }
        }
    }

    // --------------------------------------------------------------
    // Actions
    // --------------------------------------------------------------
    fn loadChannels(self: *App) void {
        const chans = channels_mod.fetchChannels(self.channel_arena.allocator(), &self.client) catch |err| {
            var buf: [256]u8 = undefined;
            self.setStatus(std.fmt.bufPrint(&buf, "Error loading channels: {s}", .{@errorName(err)}) catch "Error loading channels");
            self.draw();
            return;
        };
        self.channels = chans;
        self.publishChannels();
        var buf: [256]u8 = undefined;
        self.setStatus(std.fmt.bufPrint(&buf, "{d} channels loaded", .{chans.len}) catch "Channels loaded");
        self.selected = 0;
        self.scroll = 0;
        self.draw();
    }

    /// Hand the channel list (as JSON) to the web server.
    fn publishChannels(self: *App) void {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        const w = &out.writer;
        w.writeByte('[') catch return;
        for (self.channels, 0..) |ch, i| {
            if (i > 0) w.writeByte(',') catch return;
            const fields = [_]struct { []const u8, []const u8 }{
                .{ "id", ch.id },                 .{ "title", ch.title },
                .{ "description", ch.description }, .{ "genre", ch.genre },
                .{ "dj", ch.dj },                 .{ "listeners", ch.listeners },
                .{ "last_playing", ch.last_playing }, .{ "image", ch.image },
            };
            w.writeByte('{') catch return;
            for (fields, 0..) |f, j| {
                if (j > 0) w.writeByte(',') catch return;
                library.writeJsonString(w, f[0]) catch return;
                w.writeByte(':') catch return;
                library.writeJsonString(w, f[1]) catch return;
            }
            w.writeByte('}') catch return;
        }
        w.writeByte(']') catch return;
        self.ipc.publishChannels(out.written());
    }

    fn moveSelection(self: *App, delta: i32) void {
        if (self.channels.len == 0) return;
        const n: i32 = @intCast(self.channels.len);
        var idx: i32 = @intCast(self.selected);
        idx = @max(0, @min(n - 1, idx + delta));
        self.selected = @intCast(idx);

        const view = self.listViewHeight();
        if (self.selected < self.scroll) self.scroll = self.selected;
        if (self.selected >= self.scroll + view) self.scroll = self.selected - view + 1;
    }

    fn playSelected(self: *App) void {
        if (self.channels.len == 0) return;
        const ch = self.channels[self.selected];
        if (ch.urls.len == 0) {
            var buf: [256]u8 = undefined;
            self.setStatus(std.fmt.bufPrint(&buf, "No stream URL for {s}", .{ch.title}) catch "No stream URL");
            return;
        }
        var buf: [256]u8 = undefined;
        self.setStatus(std.fmt.bufPrint(&buf, "Tuning in: {s}", .{ch.title}) catch "Tuning in...");
        self.playing_idx = self.selected;
        self.playing_file = false;
        self.player.play(ch.urls[0], ch.title) catch {
            self.setStatus("Playback error");
            return;
        };
        if (self.viz) |*v| {
            v.reset();
        }
        self.setStatus(std.fmt.bufPrint(&buf, "Now playing: {s}", .{ch.title}) catch "Now playing");
    }

    fn stopPlayback(self: *App) void {
        self.player.stop();
        self.playing_idx = null;
        self.playing_file = false;
        self.setStatus("Stopped");
    }

    fn adjustVolume(self: *App, delta: i32) void {
        const v: i32 = @as(i32, self.volume) + delta;
        self.volume = @intCast(@max(0, @min(100, v)));
        self.player.setVolume(self.volume);
        var buf: [256]u8 = undefined;
        self.setStatus(std.fmt.bufPrint(&buf, "Volume: {d}%", .{self.volume}) catch "Volume");
    }

    fn cycleViz(self: *App) void {
        var ct: [128]u8 = undefined;
        var tr: [256]u8 = undefined;
        var msg: [256]u8 = undefined;
        const snap = self.player.snapshot(&ct, &tr, &msg);
        if (!snap.playing) return;
        if (self.viz) |*v| {
            v.pattern = v.pattern.next();
            var buf: [256]u8 = undefined;
            self.setStatus(std.fmt.bufPrint(&buf, "Visualizer: {s}", .{v.pattern.name()}) catch "Visualizer");
        }
    }

    fn toggleFullscreenViz(self: *App) void {
        self.fullscreen_viz = !self.fullscreen_viz;
        self.setStatus(if (self.fullscreen_viz) "Fullscreen visualizer" else "Normal view");
    }

    fn sortByListeners(self: *App) void {
        if (self.channels.len == 0) return;
        const playing_id = if (self.playing_idx) |idx| self.channels[idx].id else null;
        const selected_id = self.channels[self.selected].id;
        
        std.mem.sort(Channel, self.channels, {}, struct {
            fn lessThan(ctx: void, a: Channel, b: Channel) bool {
                _ = ctx;
                const a_num = std.fmt.parseInt(u32, a.listeners, 10) catch 0;
                const b_num = std.fmt.parseInt(u32, b.listeners, 10) catch 0;
                return a_num > b_num;
            }
        }.lessThan);
        
        self.updateIndicesAfterSort(playing_id, selected_id);
        self.sort_mode = .listeners;
        var buf: [256]u8 = undefined;
        self.setStatus(std.fmt.bufPrint(&buf, "Sorted by listeners", .{}) catch "Sorted by listeners");
    }

    fn sortByGenre(self: *App) void {
        if (self.channels.len == 0) return;
        const playing_id = if (self.playing_idx) |idx| self.channels[idx].id else null;
        const selected_id = self.channels[self.selected].id;
        
        std.mem.sort(Channel, self.channels, {}, struct {
            fn lessThan(ctx: void, a: Channel, b: Channel) bool {
                _ = ctx;
                return std.ascii.lessThanIgnoreCase(a.genre, b.genre);
            }
        }.lessThan);
        
        self.updateIndicesAfterSort(playing_id, selected_id);
        self.sort_mode = .genre;
        var buf: [256]u8 = undefined;
        self.setStatus(std.fmt.bufPrint(&buf, "Sorted by genre", .{}) catch "Sorted by genre");
    }

    fn updateIndicesAfterSort(self: *App, playing_id: ?[]const u8, selected_id: []const u8) void {
        self.playing_idx = null;
        for (self.channels, 0..) |ch, i| {
            if (playing_id) |pid| {
                if (std.mem.eql(u8, ch.id, pid)) {
                    self.playing_idx = i;
                }
            }
            if (std.mem.eql(u8, ch.id, selected_id)) {
                self.selected = i;
            }
        }
        self.scroll = 0;
    }

    fn setStatus(self: *App, msg: []const u8) void {
        const n = @min(msg.len, self.status_buf.len);
        @memcpy(self.status_buf[0..n], msg[0..n]);
        self.status_len = n;
    }

    // --------------------------------------------------------------
    // Layout
    // --------------------------------------------------------------
    fn listViewHeight(self: *App) usize {
        if (self.headless) return 1;
        const s = self.term.size();
        const h: usize = if (s.rows > HEADER_H + 1) s.rows - HEADER_H - 1 else 1;
        return if (h > 2) h - 2 else 1;
    }

    const Layout = struct {
        rows: usize,
        cols: usize,
        list_row: usize,
        list_col: usize,
        list_w: usize,
        list_h: usize,
        side_col: usize,
        side_w: usize,
        info_row: usize,
        viz_row: usize,
        viz_h: usize,
    };

    fn layout(self: *App) Layout {
        const s = self.term.size();
        const rows: usize = s.rows;
        const cols: usize = s.cols;
        const list_w = @max(20, cols * 60 / 100);
        const side_col = list_w + 1;
        const side_w = if (cols > side_col) cols - side_col + 1 else 10;
        const list_row = HEADER_H + 1;
        const list_h = if (rows > list_row) rows - list_row else 3; // leaves last row for status
        const viz_row = list_row + INFO_H;
        const viz_h = if (rows > viz_row) rows - viz_row else 3;
        return .{
            .rows = rows,
            .cols = cols,
            .list_row = list_row,
            .list_col = 1,
            .list_w = list_w,
            .list_h = list_h,
            .side_col = side_col,
            .side_w = side_w,
            .info_row = list_row,
            .viz_row = viz_row,
            .viz_h = viz_h,
        };
    }

    // --------------------------------------------------------------
    // Drawing
    // --------------------------------------------------------------
    fn draw(self: *App) void {
        if (self.headless) return;
        const term = &self.term;
        term.begin();
        if (self.fullscreen_viz) {
            const s = term.size();
            term.clearRegion(1, 1, s.cols, s.rows);
            self.drawVizFullscreen(s.rows, s.cols);
            term.reset();
            term.flush() catch {};
            return;
        }
        const lay = self.layout();
        term.clearRegion(1, 1, lay.cols, lay.rows);
        self.drawHeader(lay);
        self.drawList(lay);
        self.drawInfo(lay);
        self.drawViz(lay);
        self.drawStatus(lay);
        term.reset();
        term.flush() catch {};
    }

    fn drawHeader(self: *App, lay: Layout) void {
        const term = &self.term;
        const art_w = 44;
        const col = if (lay.cols > art_w) (lay.cols - art_w) / 2 + 1 else 1;
        term.fg(.cyan, true);
        term.moveTo(1, col);
        term.text("╔══════════════════════════════════════════╗");
        term.moveTo(2, col);
        term.text("║");
        term.fg(.white, true);
        term.text("        S  O  M  A  F  M        ");
        term.fg(.cyan, true);
        term.text("║");
        term.moveTo(3, col);
        term.text("║");
        term.fg(.green, false);
        term.text("  Internet Radio Visualizer     ");
        term.fg(.cyan, true);
        term.text("║");
        term.moveTo(4, col);
        term.text("╚══════════════════════════════════════════╝");
        term.reset();
    }

    fn drawList(self: *App, lay: Layout) void {
        const term = &self.term;
        term.box(lay.list_row, lay.list_col, lay.list_w, lay.list_h, " SomaFM Channels ", .cyan);

        const view_h = if (lay.list_h > 2) lay.list_h - 2 else 0;
        const line_w = if (lay.list_w > 4) lay.list_w - 4 else 1;
        var buf: [512]u8 = undefined;

        var row: usize = 0;
        while (row < view_h) : (row += 1) {
            const idx = self.scroll + row;
            term.moveTo(lay.list_row + 1 + row, lay.list_col + 1);
            if (idx >= self.channels.len) break;
            const line = channels_mod.formatChannel(&buf, self.channels[idx], line_w);
            if (idx == self.selected) {
                term.text("\x1b[1;30;46m");
                term.textTrunc(line, line_w + 2);
                // Pad the selection highlight across the row.
                var pad: usize = if (line.len < line_w + 2) line_w + 2 - line.len else 0;
                while (pad > 0) : (pad -= 1) term.text(" ");
                term.reset();
            } else {
                term.fg(.white, false);
                term.textTrunc(line, line_w + 2);
            }
        }
        term.reset();
    }

    fn drawInfo(self: *App, lay: Layout) void {
        const term = &self.term;
        term.box(lay.info_row, lay.side_col, lay.side_w, INFO_H, " Now Playing ", .magenta);

        const inner_w = if (lay.side_w > 2) lay.side_w - 2 else 1;
        const row0 = lay.info_row + 1;
        const col0 = lay.side_col + 1;

        var ct: [128]u8 = undefined;
        var tr: [256]u8 = undefined;
        var msg: [256]u8 = undefined;
        const snap = self.player.snapshot(&ct, &tr, &msg);

        if (self.playing_file and self.queue_idx < self.queue.items.len) {
            const rel = self.queue.items[self.queue_idx];
            const slash = std.mem.lastIndexOfScalar(u8, rel, '/');
            var pos_buf: [64]u8 = undefined;
            const pos = std.fmt.bufPrint(&pos_buf, "{d}:{d:0>2} / {d}:{d:0>2}{s}", .{
                snap.position_ms / 60000,  snap.position_ms / 1000 % 60,
                snap.duration_ms / 60000, snap.duration_ms / 1000 % 60,
                if (snap.paused) "  (paused)" else "",
            }) catch "";
            var q_buf: [32]u8 = undefined;
            const q = std.fmt.bufPrint(&q_buf, "{d} of {d}", .{ self.queue_idx + 1, self.queue.items.len }) catch "";
            const t = self.cur_tags;
            self.infoLine(row0 + 0, col0, inner_w, "Title:", ct[0..snap.channel_title.len], true);
            self.infoLine(row0 + 1, col0, inner_w, if (t.artist.len > 0) "Artist:" else "Folder:", if (t.artist.len > 0) t.artist else if (slash) |i| rel[0..i] else "", false);
            if (t.album.len > 0) self.infoLine(row0 + 4, col0, inner_w, "Album:", t.album, false);
            self.infoLine(row0 + 2, col0, inner_w, "Time:", pos, false);
            self.infoLine(row0 + 3, col0, inner_w, "Queue:", q, false);
            var vb: [16]u8 = undefined;
            self.infoLine(row0 + 5, col0, inner_w, "Volume:", std.fmt.bufPrint(&vb, "{d}%", .{self.volume}) catch "?", false);
            return;
        }

        // Decide which channel to show.
        var show_idx: ?usize = null;
        if ((snap.playing or snap.connecting) and self.playing_idx != null) {
            show_idx = self.playing_idx;
        } else if (self.channels.len > 0) {
            show_idx = self.selected;
        }

        if (show_idx == null or self.channels.len == 0) {
            term.moveTo(row0 + 1, col0);
            term.fg(.gray, false);
            term.textTrunc("Select a channel to play", inner_w);
            term.reset();
            return;
        }

        const ch = self.channels[show_idx.?];
        const track = if (snap.track.len > 0 and show_idx.? == (self.playing_idx orelse std.math.maxInt(usize)))
            snap.track
        else if (ch.last_playing.len > 0)
            ch.last_playing
        else
            "Loading...";

        self.infoLine(row0 + 0, col0, inner_w, "Channel:", ch.title, true);
        self.infoLine(row0 + 1, col0, inner_w, "Genre:", ch.genre, false);
        self.infoLine(row0 + 2, col0, inner_w, "DJ:", if (ch.dj.len > 0) ch.dj else "None", false);
        self.infoLine(row0 + 3, col0, inner_w, "Listeners:", ch.listeners, false);
        self.infoLine(row0 + 4, col0, inner_w, "Now:", track, false);
        var vol_buf: [16]u8 = undefined;
        const vol_str = std.fmt.bufPrint(&vol_buf, "{d}%", .{self.volume}) catch "?";
        self.infoLine(row0 + 5, col0, inner_w, "Volume:", vol_str, false);
    }

    fn infoLine(self: *App, row: usize, col: usize, w: usize, label: []const u8, value: []const u8, bold: bool) void {
        const term = &self.term;
        term.moveTo(row, col);
        term.fg(.cyan, false);
        term.text(" ");
        term.text(label);
        term.text(" ");
        term.fg(.white, bold);
        const used = 1 + label.len + 1;
        term.textTrunc(value, if (w > used) w - used else 0);
        term.reset();
    }

    fn drawViz(self: *App, lay: Layout) void {
        const term = &self.term;
        term.box(lay.viz_row, lay.side_col, lay.side_w, lay.viz_h, " Visualizer ", .green);

        const inner_w = if (lay.side_w > 2) lay.side_w - 2 else 1;
        const inner_h = if (lay.viz_h > 2) lay.viz_h - 2 else 1;

        const bars = @max(8, inner_w);
        if (self.viz == null) {
            var seed: u64 = undefined;
            std.Io.random(self.io, std.mem.asBytes(&seed));
            self.viz = visualizer.Visualizer.init(self.allocator, bars, inner_h, .waves, seed) catch return;
        }
        if (self.viz.?.bars != bars or self.viz.?.height != inner_h) {
            self.viz.?.resize(self.allocator, bars, inner_h) catch return;
        }

        var window: [player_mod.VIZ_WINDOW]f32 = undefined;
        const has_audio = self.player.vizWindow(&window);

        _ = self.frame_arena.reset(.retain_capacity);
        const alloc = self.frame_arena.allocator();
        const lines = self.viz.?.render(alloc, if (has_audio) window[0..] else null, player_mod.SAMPLE_RATE) catch return;
        for (lines, 0..) |line, i| {
            if (i >= inner_h) break;
            term.moveTo(lay.viz_row + 1 + i, lay.side_col + 1);
            term.text(line);
        }
        term.reset();
    }

    /// Edge-to-edge visualizer: no border, no status row — the pattern
    /// itself covers every row and column of the terminal.
    fn drawVizFullscreen(self: *App, rows: usize, cols: usize) void {
        const term = &self.term;

        const bars = @max(8, cols);
        const height = @max(1, rows);
        if (self.viz == null) {
            var seed: u64 = undefined;
            std.Io.random(self.io, std.mem.asBytes(&seed));
            self.viz = visualizer.Visualizer.init(self.allocator, bars, height, .waves, seed) catch return;
        }
        if (self.viz.?.bars != bars or self.viz.?.height != height) {
            self.viz.?.resize(self.allocator, bars, height) catch return;
        }

        var window: [player_mod.VIZ_WINDOW]f32 = undefined;
        const has_audio = self.player.vizWindow(&window);

        _ = self.frame_arena.reset(.retain_capacity);
        const alloc = self.frame_arena.allocator();
        const lines = self.viz.?.render(alloc, if (has_audio) window[0..] else null, player_mod.SAMPLE_RATE) catch return;
        for (lines, 0..) |line, i| {
            if (i >= height) break;
            term.moveTo(1 + i, 1);
            term.text(line);
        }
        term.reset();
    }

    fn drawStatus(self: *App, lay: Layout) void {
        const term = &self.term;

        var ct: [128]u8 = undefined;
        var tr: [256]u8 = undefined;
        var msg: [256]u8 = undefined;
        const snap = self.player.snapshot(&ct, &tr, &msg);

        const status = if (snap.message.len > 0) snap.message else self.status_buf[0..self.status_len];

        term.moveTo(lay.rows, 1);
        term.text("\x1b[30;46m");
        term.text(" ");
        term.textTrunc(status, lay.cols -| 45);
        term.text(" | ");
        const hints = "↑↓nav Enter play s stop +/- vol v viz f fullscreen l listeners g genre q quit";
        term.textTrunc(hints, lay.cols);
        // Fill the rest of the row.
        var i: usize = 1 + @min(status.len, lay.cols -| 45) + 3 + @min(hints.len, lay.cols);
        while (i < lay.cols) : (i += 1) term.text(" ");
        term.reset();
    }
};
