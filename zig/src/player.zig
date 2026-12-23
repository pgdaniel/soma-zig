const std = @import("std");
const ring_mod = @import("ring.zig");
const channels = @import("channels.zig");
const eq_mod = @import("eq.zig");

const c = @import("miniaudio");

const Atomic = std.atomic.Value;
const ByteRing = ring_mod.Ring(u8);
const PcmRing = ring_mod.Ring(f32);

pub const SAMPLE_RATE = 44100;
const CHANNELS = 2;
/// ~1 MiB of compressed stream (~60 s at 128 kbps).
const BYTE_RING_CAP = 1 * 1024 * 1024;
/// ~2 s of decoded stereo f32 audio.
const PCM_RING_CAP = SAMPLE_RATE * CHANNELS * 2;
/// Rolling mono window handed to the visualizer: ~46 ms at 44.1 kHz, long
/// enough to resolve bass frequencies but short enough to feel live.
pub const VIZ_WINDOW = 2048;

pub const Player = struct {
    allocator: std.mem.Allocator,
    io: std.Io,

    byte_ring: ByteRing,
    pcm_ring: PcmRing,

    /// Rolling capture of the most recently *played* audio, downmixed to
    /// mono, for the visualizer to analyze. Written from the real-time
    /// audio callback, read from the UI thread — guarded by viz_mutex.
    viz_mutex: std.Io.Mutex = .init,
    viz_ring: [VIZ_WINDOW]f32 = @splat(0),
    viz_write: usize = 0,
    viz_filled: bool = false,

    net_thread: ?std.Thread = null,
    dec_thread: ?std.Thread = null,

    /// Device pointer is owned by the decoder thread; guarded by device_mutex
    /// so the UI thread can retarget volume changes safely.
    device_mutex: std.Io.Mutex = .init,
    device: ?*c.ma_device = null,

    /// Per-device EQ settings (owned by the App); null = no EQ.
    eq: ?*eq_mod.Store = null,
    /// Audio-callback-owned filter state.
    eq_filter: eq_mod.Filter(CHANNELS) = .{},

    state_mutex: std.Io.Mutex = .init,
    playing: bool = false,
    connecting: bool = false,
    volume: u8 = 80,
    channel_title_buf: [128]u8 = undefined,
    channel_title_len: usize = 0,
    track_buf: [256]u8 = undefined,
    track_len: usize = 0,
    message_buf: [256]u8 = undefined,
    message_len: usize = 0,

    source_url_buf: [1024]u8 = undefined,
    source_url_len: usize = 0,
    /// Source is a local file path (absolute), not a stream URL.
    is_file: bool = false,

    paused: bool = false,
    /// Frames handed to the device since play()/seek: the playback position.
    played_frames: Atomic(u64) = .init(0),
    /// Total length of a local file in frames at SAMPLE_RATE (0 = unknown/live).
    length_frames: Atomic(u64) = .init(0),
    /// Pending seek target in frames, or maxInt for none. Set by the UI
    /// thread, applied by the decoder thread (which owns the decoder).
    seek_frames: Atomic(u64) = .init(std.math.maxInt(u64)),
    /// Set once the source has played out to its end (not on stop/abort).
    finished: Atomic(bool) = .init(false),

    /// Rewind cache for the decoder. dr_mp3 needs seekable input while it
    /// probes for the first frame during init, so every byte served is
    /// cached and backward seeks within the cache are allowed. Only used
    /// during decoder init (probing); freed immediately after. Decode-thread
    /// local, no locking needed.
    cache: std.ArrayList(u8),
    cache_cursor: usize = 0,
    cache_enabled: bool = true,

    pub const Snapshot = struct {
        playing: bool,
        connecting: bool,
        volume: u8,
        channel_title: []const u8,
        track: []const u8,
        message: []const u8,
        paused: bool,
        is_file: bool,
        position_ms: u64,
        duration_ms: u64,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !*Player {
        const self = try allocator.create(Player);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .byte_ring = try ByteRing.init(allocator, BYTE_RING_CAP, io),
            .pcm_ring = try PcmRing.init(allocator, PCM_RING_CAP, io),
            .cache = .empty,
        };
        self.setMessage("");
        self.setTrack("");
        self.setChannelTitle("");
        return self;
    }

    pub fn deinit(self: *Player) void {
        self.stop();
        self.byte_ring.deinit(self.allocator);
        self.pcm_ring.deinit(self.allocator);
        self.cache.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Start playing. `source` may be a .pls playlist URL, a direct stream
    /// URL, or an absolute path to a local audio file (mp3/flac/wav/ogg).
    /// Returns immediately; progress is reported via the shared state (see
    /// snapshot()).
    pub fn play(self: *Player, source: []const u8, channel_title: []const u8) !void {
        if (source.len >= self.source_url_buf.len) return error.UrlTooLong;

        // Allocate fresh rings first so a failure leaves the old state intact.
        var new_byte_ring = try ByteRing.init(self.allocator, BYTE_RING_CAP, self.io);
        errdefer new_byte_ring.deinit(self.allocator);
        var new_pcm_ring = try PcmRing.init(self.allocator, PCM_RING_CAP, self.io);
        errdefer new_pcm_ring.deinit(self.allocator);

        self.stop();
        self.byte_ring.deinit(self.allocator);
        self.pcm_ring.deinit(self.allocator);
        self.byte_ring = new_byte_ring;
        self.pcm_ring = new_pcm_ring;

        self.viz_mutex.lockUncancelable(self.io);
        @memset(&self.viz_ring, 0);
        self.viz_write = 0;
        self.viz_filled = false;
        self.viz_mutex.unlock(self.io);

        @memcpy(self.source_url_buf[0..source.len], source);
        self.source_url_buf[source.len] = 0;
        self.source_url_len = source.len;
        self.is_file = source.len > 0 and source[0] == '/';
        self.played_frames.store(0, .release);
        self.length_frames.store(0, .release);
        self.seek_frames.store(std.math.maxInt(u64), .release);
        self.finished.store(false, .release);
        self.setChannelTitle(channel_title);
        self.setTrack("");

        // Fresh rewind cache for the new stream.
        self.cache.clearRetainingCapacity();
        self.cache_cursor = 0;
        self.cache_enabled = true;

        self.state_mutex.lockUncancelable(self.io);
        self.connecting = true;
        self.playing = false;
        self.paused = false;
        self.state_mutex.unlock(self.io);
        self.setMessage(if (self.is_file) "Opening..." else "Connecting...");

        // Local files are read by miniaudio directly; no network thread.
        if (!self.is_file) self.net_thread = try std.Thread.spawn(.{}, netThreadMain, .{self});
        self.dec_thread = try std.Thread.spawn(.{}, decThreadMain, .{self});
    }

    pub fn stop(self: *Player) void {
        self.byte_ring.abort();
        self.pcm_ring.abort();
        if (self.net_thread) |t| {
            t.join();
            self.net_thread = null;
        }
        if (self.dec_thread) |t| {
            t.join();
            self.dec_thread = null;
        }
        self.state_mutex.lockUncancelable(self.io);
        self.playing = false;
        self.connecting = false;
        self.paused = false;
        self.state_mutex.unlock(self.io);
        self.length_frames.store(0, .release);
        self.played_frames.store(0, .release);
        // Otherwise the last stream's ICY track title lingers in snapshot()
        // (and so in the IPC status JSON) indefinitely after stopping,
        // reading as "still playing" to anything showing it — play() clears
        // it on the way in, but nothing previously cleared it on the way out.
        self.setTrack("");
    }

    pub fn setVolume(self: *Player, vol: u8) void {
        self.state_mutex.lockUncancelable(self.io);
        self.volume = vol;
        self.state_mutex.unlock(self.io);
        const gain: f32 = @as(f32, @floatFromInt(vol)) / 100.0;
        self.device_mutex.lockUncancelable(self.io);
        defer self.device_mutex.unlock(self.io);
        if (self.device) |dev| {
            _ = c.ma_device_set_master_volume(dev, gain);
        }
    }

    /// Pause/resume the output device (decoding stalls once the PCM ring is
    /// full, so a paused stream just stops reading from the network).
    pub fn setPaused(self: *Player, paused: bool) void {
        self.device_mutex.lockUncancelable(self.io);
        defer self.device_mutex.unlock(self.io);
        const dev = self.device orelse return;
        _ = if (paused) c.ma_device_stop(dev) else c.ma_device_start(dev);
        self.state_mutex.lockUncancelable(self.io);
        self.paused = paused;
        self.state_mutex.unlock(self.io);
    }

    pub fn isPaused(self: *Player) bool {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        return self.paused;
    }

    /// Seek a local file to `ms` (ignored for streams).
    pub fn seek(self: *Player, ms: u64) void {
        if (!self.is_file) return;
        self.seek_frames.store(ms * SAMPLE_RATE / 1000, .release);
    }

    /// True once (per play) when the source has played out to its end.
    pub fn takeFinished(self: *Player) bool {
        return self.finished.swap(false, .acq_rel);
    }

    pub fn snapshot(
        self: *Player,
        channel_title: *[128]u8,
        track: *[256]u8,
        message: *[256]u8,
    ) Snapshot {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        @memcpy(channel_title[0..self.channel_title_len], self.channel_title_buf[0..self.channel_title_len]);
        @memcpy(track[0..self.track_len], self.track_buf[0..self.track_len]);
        @memcpy(message[0..self.message_len], self.message_buf[0..self.message_len]);
        return .{
            .playing = self.playing,
            .connecting = self.connecting,
            .volume = self.volume,
            .channel_title = channel_title[0..self.channel_title_len],
            .track = track[0..self.track_len],
            .message = message[0..self.message_len],
            .paused = self.paused,
            .is_file = self.is_file,
            .position_ms = self.played_frames.load(.acquire) * 1000 / SAMPLE_RATE,
            .duration_ms = self.length_frames.load(.acquire) * 1000 / SAMPLE_RATE,
        };
    }

    fn setChannelTitle(self: *Player, s: []const u8) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        const n = @min(s.len, self.channel_title_buf.len);
        @memcpy(self.channel_title_buf[0..n], s[0..n]);
        self.channel_title_len = n;
    }

    fn setTrack(self: *Player, s: []const u8) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        const n = @min(s.len, self.track_buf.len);
        @memcpy(self.track_buf[0..n], s[0..n]);
        self.track_len = n;
    }

    fn setMessage(self: *Player, s: []const u8) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        const n = @min(s.len, self.message_buf.len);
        @memcpy(self.message_buf[0..n], s[0..n]);
        self.message_len = n;
    }

    fn setPlaying(self: *Player, playing: bool, connecting: bool) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        self.playing = playing;
        self.connecting = connecting;
    }

    // ------------------------------------------------------------------
    // Network thread: resolve playlist, connect, demux ICY metadata,
    // push raw MP3 bytes into byte_ring.
    // ------------------------------------------------------------------
    fn netThreadMain(self: *Player) void {
        defer self.byte_ring.setEof();
        self.netRun() catch |err| {
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "Stream error: {s}", .{@errorName(err)}) catch "Stream error";
            self.setMessage(msg);
        };
    }

    fn netRun(self: *Player) !void {
        var arena_inst = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_inst.deinit();
        const arena = arena_inst.allocator();

        var client: std.http.Client = .{ .allocator = arena, .io = self.io };
        defer client.deinit();

        const source = self.source_url_buf[0..self.source_url_len];

        // Resolve to direct stream URLs.
        var urls: [][]const u8 = undefined;
        if (std.mem.endsWith(u8, source, ".pls")) {
            urls = try channels.resolvePlaylist(arena, &client, source);
        } else {
            const list = try arena.alloc([]const u8, 1);
            list[0] = source;
            urls = list;
        }

        var last_err: ?anyerror = null;
        for (urls) |url| {
            self.streamOnce(&client, url) catch |err| {
                last_err = err;
                continue; // try the next mirror
            };
            return; // clean EOF
        }
        if (last_err) |err| return err;
        return error.NoStreamUrls;
    }

    fn streamOnce(
        self: *Player,
        client: *std.http.Client,
        url: []const u8,
    ) !void {
        const uri = try std.Uri.parse(url);

        var req = try client.request(.GET, uri, .{
            .extra_headers = &.{
                .{ .name = "Icy-MetaData", .value = "1" },
                .{ .name = "User-Agent", .value = "soma-zig/1.0" },
            },
        });
        defer req.deinit();

        try req.sendBodiless();
        var redirect_buf: [8 * 1024]u8 = undefined;
        var res = try req.receiveHead(&redirect_buf);

        switch (res.head.status) {
            .ok, .partial_content => {},
            else => return error.StreamHttpError,
        }

        var metaint: usize = 0;
        var it = res.head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "icy-metaint")) {
                metaint = std.fmt.parseInt(usize, std.mem.trim(u8, h.value, " "), 10) catch 0;
            } else if (std.ascii.eqlIgnoreCase(h.name, "icy-name")) {
                self.setTrack(h.value);
            }
        }

        self.setMessage("");
        self.setPlaying(true, false);

        // NB: reader() invalidates the header strings, so it is created only
        // after the ICY headers above have been consumed.
        var transfer_buf: [4096]u8 = undefined;
        const reader = res.reader(&transfer_buf);
        var chunk: [16384]u8 = undefined;
        var until_meta: usize = metaint; // bytes of audio left before a metadata block

        while (!self.byte_ring.isAborted()) {
            // Push audio bytes, respecting the metadata interval.
            var want: usize = chunk.len;
            if (metaint > 0) {
                if (until_meta == 0) {
                    try self.readIcyMetadata(reader);
                    until_meta = metaint;
                }
                want = @min(want, until_meta);
            }
            const n = reader.readSliceShort(chunk[0..want]) catch return error.StreamReadError;
            if (n == 0) {
                self.setMessage("Stream ended");
                self.setPlaying(false, false);
                return;
            }
            var off: usize = 0;
            while (off < n) {
                off += self.byte_ring.pushBlocking(chunk[off..n]) catch return;
            }
            if (metaint > 0) until_meta -= n;
        }
    }

    fn readIcyMetadata(self: *Player, reader: anytype) !void {
        var len_byte: [1]u8 = undefined;
        const got = reader.readSliceShort(&len_byte) catch return error.MetadataReadError;
        if (got == 0) return error.MetadataReadError;
        const meta_len: usize = @as(usize, len_byte[0]) * 16;
        if (meta_len == 0) return;
        var meta_buf: [4096]u8 = undefined;
        if (meta_len > meta_buf.len) return error.MetadataTooLarge;
        reader.readSliceAll(meta_buf[0..meta_len]) catch return error.MetadataReadError;
        const meta = std.mem.sliceTo(meta_buf[0..meta_len], 0);

        if (extractIcyValue(meta, "StreamTitle='")) |title| {
            if (title.len > 0) self.setTrack(title);
        }
    }

    fn extractIcyValue(meta: []const u8, key: []const u8) ?[]const u8 {
        const start = std.mem.indexOf(u8, meta, key) orelse return null;
        const rest = meta[start + key.len ..];
        const end = std.mem.indexOfScalar(u8, rest, '\'') orelse return null;
        return rest[0..end];
    }

    // ------------------------------------------------------------------
    // Decoder thread: pull MP3 bytes from byte_ring via miniaudio's
    // decoder, push PCM into pcm_ring, own the playback device.
    // ------------------------------------------------------------------
    fn decThreadMain(self: *Player) void {
        self.decRun() catch |err| {
            if (err != error.Aborted) {
                var buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "Audio error: {s}", .{@errorName(err)}) catch "Audio error";
                self.setMessage(msg);
                self.setPlaying(false, false);
            }
        };
    }

    fn readProc(dec: ?*c.ma_decoder, out: ?*anyopaque, bytes_to_read: usize, bytes_read: ?*usize) callconv(.c) c.ma_result {
        const self: *Player = @ptrCast(@alignCast(dec.?.pUserData));
        const buf: [*]u8 = @ptrCast(out.?);
        const slice = buf[0..bytes_to_read];

        if (self.cache_enabled) {
            // Serve from the rewind cache when possible.
            if (self.cache_cursor < self.cache.items.len) {
                const avail = self.cache.items.len - self.cache_cursor;
                const n = @min(avail, slice.len);
                @memcpy(slice[0..n], self.cache.items[self.cache_cursor..][0..n]);
                self.cache_cursor += n;
                bytes_read.?.* = n;
                return c.MA_SUCCESS;
            }
            const n = self.byte_ring.popBlocking(slice) catch blk: {
                break :blk 0;
            };
            if (n > 0) {
                self.cache.appendSlice(self.allocator, slice[0..n]) catch {
                    // OOM: stop caching; backward seeks will start failing.
                    self.cache_enabled = false;
                };
                self.cache_cursor += n;
            }
            bytes_read.?.* = n;
            if (n == 0) return c.MA_AT_END;
            return c.MA_SUCCESS;
        }

        const n = self.byte_ring.popBlocking(slice) catch blk: {
            break :blk 0;
        };
        bytes_read.?.* = n;
        if (n == 0) return c.MA_AT_END;
        return c.MA_SUCCESS;
    }

    fn audioCallback(
        device: ?*c.ma_device,
        output: ?*anyopaque,
        input: ?*const anyopaque,
        frame_count: c.ma_uint32,
    ) callconv(.c) void {
        _ = input;
        const self: *Player = @ptrCast(@alignCast(device.?.*.pUserData));
        const total: usize = @as(usize, frame_count) * CHANNELS;
        const out: [*]f32 = @ptrCast(@alignCast(output.?));
        const n = self.pcm_ring.popTry(out[0..total]);
        if (n < total) @memset(out[n..total], 0); // underrun: silence
        if (self.eq) |store| {
            self.eq_filter.sync(store, SAMPLE_RATE);
            self.eq_filter.process(out[0..n]);
        }
        _ = self.played_frames.fetchAdd(n / CHANNELS, .monotonic);
        self.captureViz(out[0..total]);
    }

    /// Downmix interleaved stereo frames to mono and stash them in the
    /// rolling viz window. Called from the real-time audio callback, so
    /// this mirrors exactly what's audible right now (including silence on
    /// underrun) rather than what's merely been decoded.
    fn captureViz(self: *Player, interleaved: []const f32) void {
        self.viz_mutex.lockUncancelable(self.io);
        defer self.viz_mutex.unlock(self.io);
        var i: usize = 0;
        while (i + 1 < interleaved.len) : (i += CHANNELS) {
            self.viz_ring[self.viz_write] = (interleaved[i] + interleaved[i + 1]) * 0.5;
            self.viz_write = (self.viz_write + 1) % VIZ_WINDOW;
        }
        self.viz_filled = true;
    }

    /// Copy the most recent VIZ_WINDOW mono samples (oldest -> newest) into
    /// `out`. Returns false if no audio has played yet (buffer still all
    /// silence/undefined), so callers can render true silence instead.
    pub fn vizWindow(self: *Player, out: *[VIZ_WINDOW]f32) bool {
        self.viz_mutex.lockUncancelable(self.io);
        defer self.viz_mutex.unlock(self.io);
        if (!self.viz_filled) return false;
        const w = self.viz_write;
        @memcpy(out[0 .. VIZ_WINDOW - w], self.viz_ring[w..]);
        @memcpy(out[VIZ_WINDOW - w ..], self.viz_ring[0..w]);
        return true;
    }

    fn seekProc(dec: ?*c.ma_decoder, offset: c.ma_int64, origin: c.ma_seek_origin) callconv(.c) c.ma_result {
        const self: *Player = @ptrCast(@alignCast(dec.?.pUserData));
        if (!self.cache_enabled) return c.MA_NOT_IMPLEMENTED;

        var abs: i64 = undefined;
        if (origin == c.ma_seek_origin_start) {
            abs = offset;
        } else if (origin == c.ma_seek_origin_current) {
            abs = @as(i64, @intCast(self.cache_cursor)) + offset;
        } else {
            return c.MA_NOT_IMPLEMENTED; // seek_origin_end: live stream has no end
        }
        if (abs < 0) return c.MA_ERROR;
        const pos: usize = @intCast(abs);
        if (pos > self.cache.items.len) return c.MA_ERROR;
        self.cache_cursor = pos;
        return c.MA_SUCCESS;
    }

    fn decRun(self: *Player) !void {
        var decoder: c.ma_decoder = undefined;
        var decoder_config = c.ma_decoder_config_init(c.ma_format_f32, CHANNELS, SAMPLE_RATE);
        const dec_res = if (self.is_file) blk: {
            // miniaudio picks the codec from the extension, falling back to
            // probing; the file is seekable so that's cheap.
            const path: [*:0]const u8 = @ptrCast(&self.source_url_buf);
            break :blk c.ma_decoder_init_file(path, &decoder_config, &decoder);
        } else blk: {
            // Skip trial-and-error backend probing (which would consume stream
            // bytes and require a working seek to rewind): we know it's MP3.
            decoder_config.encodingFormat = c.ma_encoding_format_mp3;
            // Pulls (blocking) from byte_ring until it has sniffed a valid format.
            break :blk c.ma_decoder_init(readProc, seekProc, self, &decoder_config, &decoder);
        };
        // Probing is done; the rest of the stream is pull-only.
        self.cache_enabled = false;
        self.cache.clearRetainingCapacity();
        self.cache_cursor = 0;
        if (dec_res != c.MA_SUCCESS) return error.DecoderInitFailed;
        defer _ = c.ma_decoder_uninit(&decoder);

        if (self.is_file) {
            var len: c.ma_uint64 = 0;
            if (c.ma_decoder_get_length_in_pcm_frames(&decoder, &len) == c.MA_SUCCESS)
                self.length_frames.store(len, .release);
            self.setMessage("");
            self.setPlaying(true, false);
        }

        var device: c.ma_device = undefined;
        var device_config = c.ma_device_config_init(c.ma_device_type_playback);
        device_config.playback.format = c.ma_format_f32;
        device_config.playback.channels = CHANNELS;
        device_config.sampleRate = SAMPLE_RATE;
        device_config.dataCallback = audioCallback;
        device_config.pUserData = self;
        var context: c.ma_context = undefined;
        if (c.ma_context_init(null, 0, null, &context) != c.MA_SUCCESS) return error.DeviceInitFailed;
        defer _ = c.ma_context_uninit(&context);
        try self.openDevice(&context, &device_config, &device);
        defer c.ma_device_uninit(&device);
        if (self.eq) |store| {
            var name: [256]u8 = undefined;
            var len: usize = 0;
            if (c.ma_device_get_name(&device, c.ma_device_type_playback, &name, name.len, &len) != c.MA_SUCCESS) len = 0;
            store.deviceOpened(name[0..@min(len, name.len)]);
            self.eq_filter.reset(); // the callback isn't running yet
        }

        {
            self.device_mutex.lockUncancelable(self.io);
            defer self.device_mutex.unlock(self.io);
            self.device = &device;
        }
        defer {
            self.device_mutex.lockUncancelable(self.io);
            self.device = null;
            self.device_mutex.unlock(self.io);
        }

        self.setVolume(self.snapshotVolume());
        if (c.ma_device_start(&device) != c.MA_SUCCESS) return error.DeviceStartFailed;

        var frames_buf: [4096 * CHANNELS]f32 = undefined;
        while (!self.pcm_ring.isAborted()) {
            const target = self.seek_frames.swap(std.math.maxInt(u64), .acq_rel);
            if (target != std.math.maxInt(u64)) {
                if (c.ma_decoder_seek_to_pcm_frame(&decoder, target) == c.MA_SUCCESS) {
                    self.pcm_ring.clear();
                    self.played_frames.store(target, .release);
                }
            }
            var frames_read: c.ma_uint64 = 0;
            const res = c.ma_decoder_read_pcm_frames(&decoder, &frames_buf, 4096, &frames_read);
            if (res != c.MA_SUCCESS or frames_read == 0) {
                // At EOF the decoder reports MA_AT_END; anything else while
                // aborted is just teardown noise.
                if (res == c.MA_AT_END or frames_read == 0) self.drainThenFinish();
                break;
            }
            const samples = frames_buf[0 .. @as(usize, @intCast(frames_read)) * CHANNELS];
            var off: usize = 0;
            while (off < samples.len) {
                off += self.pcm_ring.pushBlocking(samples[off..]) catch return;
            }
        }
    }

    /// Decoder hit the end: let the device play out what's buffered, then
    /// flag the track as finished so the UI can advance its queue. Returns
    /// early on stop() (abort) and doesn't flag anything then.
    fn drainThenFinish(self: *Player) void {
        while (!self.pcm_ring.isAborted()) {
            if (self.pcm_ring.available() == 0) {
                // Let the device's own buffer empty too.
                std.Io.sleep(self.io, .fromMilliseconds(150), .awake) catch {};
                if (self.pcm_ring.isAborted()) return;
                self.setPlaying(false, false);
                self.finished.store(true, .release);
                return;
            }
            std.Io.sleep(self.io, .fromMilliseconds(50), .awake) catch {};
        }
    }

    /// Open a playback device: the one whose name contains $SOMA_AUDIO_DEVICE
    /// (case-insensitive) if set, else the backend default, else the first
    /// device that opens. The fallback matters on a headless Pi, where the
    /// default can be a disconnected HDMI port (or a PipeWire session the
    /// service can't reach) while a DAC sits idle.
    ///
    /// A named device that exists but is busy (AirPlay's shairport-sync
    /// shares it, and may still be letting go) is retried for a few seconds
    /// and never swapped for another output: falling back to, say, the Pi's
    /// headphone jack plays into nothing.
    fn openDevice(self: *Player, ctx: *c.ma_context, cfg: *c.ma_device_config, dev: *c.ma_device) !void {
        var infos: [*c]c.ma_device_info = null;
        var count: c.ma_uint32 = 0;
        const have_list = c.ma_context_get_devices(ctx, &infos, &count, null, null) == c.MA_SUCCESS;

        if (std.c.getenv("SOMA_AUDIO_DEVICE")) |want_z| {
            const want = std.mem.sliceTo(want_z, 0);
            if (want.len > 0 and have_list) {
                var found = false;
                var attempt: usize = 0;
                while (attempt < 24) : (attempt += 1) {
                    for (infos[0..count]) |*info| {
                        const name = std.mem.sliceTo(&info.name, 0);
                        if (std.ascii.findIgnoreCase(name, want) == null) continue;
                        found = true;
                        cfg.playback.pDeviceID = &info.id;
                        if (c.ma_device_init(ctx, cfg, dev) == c.MA_SUCCESS) {
                            if (attempt > 0) self.setMessage("");
                            return;
                        }
                    }
                    if (!found or self.pcm_ring.isAborted()) break;
                    if (attempt == 0) self.setMessage("Waiting for the audio device (in use by AirPlay?)");
                    std.Io.sleep(self.io, .fromMilliseconds(250), .awake) catch {};
                }
                if (found) {
                    std.debug.print("soma: audio device matching \"{s}\" is busy\n", .{want});
                    return error.AudioDeviceBusy;
                }
                std.debug.print("soma: no audio device matches \"{s}\"; trying the default\n", .{want});
            }
        }

        cfg.playback.pDeviceID = null;
        if (c.ma_device_init(ctx, cfg, dev) == c.MA_SUCCESS) return;

        if (have_list) {
            for (infos[0..count]) |*info| {
                // ALSA lists its "null" sink first; it opens fine and
                // silently swallows everything (at full speed, too).
                if (std.mem.startsWith(u8, std.mem.sliceTo(&info.name, 0), "Discard all samples")) continue;
                cfg.playback.pDeviceID = &info.id;
                if (c.ma_device_init(ctx, cfg, dev) == c.MA_SUCCESS) {
                    std.debug.print("soma: default audio device failed; using \"{s}\"\n", .{std.mem.sliceTo(&info.name, 0)});
                    return;
                }
            }
        }
        return error.DeviceInitFailed;
    }

    fn snapshotVolume(self: *Player) u8 {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        return self.volume;
    }
};
