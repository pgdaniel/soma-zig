//! Optional HTTP front end: serves the React web UI (embedded at build time,
//! see build.zig) and a small JSON API over the same command queue and status
//! snapshot as the Unix socket and MQTT bridge. Started by ipc.Server.start
//! when SOMA_HTTP_PORT is set or soma runs headless; otherwise it does nothing.
//!
//! Environment: SOMA_HTTP_PORT (default 6680 when headless, otherwise off
//! unless set), SOMA_HTTP_ADDR (bind address, default 0.0.0.0, use 127.0.0.1
//! to keep it local).
//!
//! Routes:
//!   GET  /api/status    status JSON (same as the socket's `status`)
//!   GET  /api/np        one line of text for chat bots:
//!                       "▶ Battery — Metallica (Master Of Puppets) [1:02/5:12]"
//!   GET  /api/events    Server-Sent Events: an `event: status` with the status
//!                       JSON on connect and whenever anything but the play
//!                       position changes (new track, pause, volume, ...);
//!                       a `: ping` comment every 15 s
//!   GET  /api/channels  JSON array of channels, SomaFM's default order
//!   GET  /api/library   {"root","files":[{path,title,artist,album,track}],"scanning"}
//!   GET  /api/cover?file=<path>  cover art for a library file (embedded or
//!                       cover.jpg/folder.jpg beside it), 404 if none
//!   POST /api/cmd       body is one socket command line ("play groovesalad",
//!                       "vol 40", "toggle", ...) → 200 "ok" / 400 "err ..."
//!   GET  /manifest.webmanifest, /apple-touch-icon.png, /icon-*.png, /favicon.png
//!   GET  anything else  the web UI (single-page app)
//!
//! No auth: anyone who can reach the port can control playback. Bind to
//! 127.0.0.1 or firewall it if the network isn't trusted.
const std = @import("std");
const ipc = @import("ipc.zig");
const web_assets = @import("web_assets");

fn env(name: [*:0]const u8) ?[]const u8 {
    const p = std.c.getenv(name) orelse return null;
    const s = std.mem.sliceTo(p, 0);
    return if (s.len == 0) null else s;
}

const Ctx = struct {
    server: *ipc.Server,
    alloc: std.mem.Allocator,
    io: std.Io,
};

pub const default_headless_port = "6680";

/// No-op unless SOMA_HTTP_PORT is set or we're headless. Leaks on purpose:
/// lives for the process.
pub fn start(server: *ipc.Server, alloc: std.mem.Allocator, io: std.Io) void {
    const port_s = env("SOMA_HTTP_PORT") orelse
        (if (server.headless) default_headless_port else return);
    startInner(server, alloc, io, port_s) catch |err| {
        std.debug.print("soma: web server not started: {s}\n", .{@errorName(err)});
    };
}

fn startInner(server: *ipc.Server, alloc: std.mem.Allocator, io: std.Io, port_s: []const u8) !void {
    const port = try std.fmt.parseInt(u16, port_s, 10);
    const host = env("SOMA_HTTP_ADDR") orelse "0.0.0.0";
    const addr = try std.Io.net.IpAddress.parse(host, port);
    const listener = try alloc.create(std.Io.net.Server);
    listener.* = try addr.listen(io, .{ .reuse_address = true });
    const ctx = try alloc.create(Ctx);
    ctx.* = .{ .server = server, .alloc = alloc, .io = io };
    (try std.Thread.spawn(.{}, acceptLoop, .{ ctx, listener })).detach();
    std.debug.print("soma: web UI on http://{s}:{d}/\n", .{ host, port });
}

fn acceptLoop(ctx: *Ctx, listener: *std.Io.net.Server) void {
    while (true) {
        const stream = listener.accept(ctx.io) catch continue;
        // One thread per connection so a browser's idle keep-alive socket
        // can't block other clients. Connections are few and short-lived.
        const t = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, serveConn, .{ ctx, stream }) catch {
            stream.close(ctx.io);
            continue;
        };
        t.detach();
    }
}

fn serveConn(ctx: *Ctx, stream: std.Io.net.Stream) void {
    defer stream.close(ctx.io);
    var rbuf: [8 * 1024]u8 = undefined;
    var wbuf: [16 * 1024]u8 = undefined;
    var reader = stream.reader(ctx.io, &rbuf);
    var writer = stream.writer(ctx.io, &wbuf);
    var http: std.http.Server = .init(&reader.interface, &writer.interface);

    while (true) {
        var req = http.receiveHead() catch return;
        handle(ctx, &req) catch return;
        if (!req.head.keep_alive) return;
    }
}

const json_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json" },
    .{ .name = "cache-control", .value = "no-store" },
};
const text_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
};
const html_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "text/html; charset=utf-8" },
};

const Status = struct {
    playing: bool = false,
    connecting: bool = false,
    paused: bool = false,
    source: []const u8 = "",
    channel: []const u8 = "",
    track: []const u8 = "",
    file: []const u8 = "",
    title: []const u8 = "",
    artist: []const u8 = "",
    album: []const u8 = "",
    position_ms: u64 = 0,
    duration_ms: u64 = 0,
    volume: u8 = 0,
};

/// Human one-liner for the current status JSON (see /api/np).
fn nowPlayingLine(out: []u8, json: []const u8) []const u8 {
    var fba_buf: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const parsed = std.json.parseFromSlice(Status, fba.allocator(), json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return "soma is starting up";
    const st = parsed.value;
    var w = std.Io.Writer.fixed(out);
    if (!st.playing and !st.connecting) {
        w.writeAll("⏹ Nothing playing") catch {};
    } else if (std.mem.eql(u8, st.source, "radio")) {
        if (st.track.len > 0) {
            w.print("{s} {s} — {s}", .{ if (st.paused) "⏸" else "📻", st.track, st.channel }) catch {};
        } else {
            w.print("📻 Tuning in: {s}", .{st.channel}) catch {};
        }
    } else {
        const name = if (st.title.len > 0) st.title else st.file[if (std.mem.lastIndexOfScalar(u8, st.file, '/')) |i| i + 1 else 0..];
        w.print("{s} {s}", .{ if (st.paused) "⏸" else "▶", name }) catch {};
        if (st.artist.len > 0) w.print(" — {s}", .{st.artist}) catch {};
        if (st.album.len > 0) w.print(" ({s})", .{st.album}) catch {};
        if (st.duration_ms > 0) w.print(" [{d}:{d:0>2}/{d}:{d:0>2}]", .{
            st.position_ms / 60000,  st.position_ms / 1000 % 60,
            st.duration_ms / 60000, st.duration_ms / 1000 % 60,
        }) catch {};
    }
    return w.buffered();
}

/// Status JSON without the ever-changing "position_ms" field, for change
/// detection.
fn withoutPosition(json: []const u8) [2]([]const u8) {
    const key = "\"position_ms\":";
    const i = std.mem.indexOf(u8, json, key) orelse return .{ json, "" };
    const rest = json[i + key.len ..];
    const j = std.mem.indexOfAny(u8, rest, ",}") orelse return .{ json, "" };
    return .{ json[0..i], rest[j..] };
}

fn events(ctx: *Ctx, req: *std.http.Server.Request) !void {
    var sbuf: [4096]u8 = undefined;
    var body = try req.respondStreaming(&sbuf, .{ .respond_options = .{
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/event-stream" },
            .{ .name = "cache-control", .value = "no-store" },
            .{ .name = "x-accel-buffering", .value = "no" },
        },
    } });
    const w = &body.writer;
    var last: [2048]u8 = undefined;
    var last_len: usize = std.math.maxInt(usize);
    var quiet_ticks: u32 = 0;
    while (true) {
        var buf: [2048]u8 = undefined;
        const snap = ctx.server.statusSnapshot(&buf);
        if (snap.len > 0) {
            const parts = withoutPosition(snap);
            var key_buf: [2048]u8 = undefined;
            const key = std.fmt.bufPrint(&key_buf, "{s}{s}", .{ parts[0], parts[1] }) catch snap;
            if (last_len != key.len or !std.mem.eql(u8, last[0..key.len], key)) {
                @memcpy(last[0..key.len], key);
                last_len = key.len;
                try w.print("event: status\ndata: {s}\n\n", .{snap});
                try w.flush(); // drain our buffer into a chunk
                try body.flush(); // and the chunk onto the socket
                quiet_ticks = 0;
            }
        }
        quiet_ticks += 1;
        if (quiet_ticks >= 30) { // ~15 s: keep proxies / clients from timing out
            try w.writeAll(": ping\n\n");
            try w.flush();
            try body.flush();
            quiet_ticks = 0;
        }
        std.Io.sleep(ctx.io, .fromMilliseconds(500), .awake) catch {};
    }
}

fn notFound(req: *std.http.Server.Request) !void {
    return req.respond("not found\n", .{ .status = .not_found, .extra_headers = &text_headers });
}

/// Read a small request body into `buf`, trimmed.
fn readBody(req: *std.http.Server.Request, buf: []u8) error{ TooLarge, ReadFailed }![]const u8 {
    const len = req.head.content_length orelse 0;
    if (len > buf.len) return error.TooLarge;
    var tbuf: [256]u8 = undefined;
    const body_reader = req.readerExpectContinue(&tbuf) catch return error.ReadFailed;
    const n: usize = @intCast(len);
    body_reader.readSliceAll(buf[0..n]) catch return error.ReadFailed;
    return std.mem.trim(u8, buf[0..n], " \t\r\n");
}

fn handle(ctx: *Ctx, req: *std.http.Server.Request) !void {
    const target = req.head.target;
    const path = if (std.mem.indexOfScalar(u8, target, '?')) |q| target[0..q] else target;
    const method = req.head.method;

    if (std.mem.eql(u8, path, "/api/status")) {
        var buf: [2048]u8 = undefined;
        const snap = ctx.server.statusSnapshot(&buf);
        return req.respond(if (snap.len == 0) "{}" else snap, .{ .extra_headers = &json_headers });
    }

    if (std.mem.eql(u8, path, "/api/np")) {
        var buf: [2048]u8 = undefined;
        var out: [1024]u8 = undefined;
        const line = nowPlayingLine(&out, ctx.server.statusSnapshot(&buf));
        return req.respond(line, .{ .extra_headers = &text_headers });
    }

    if (std.mem.eql(u8, path, "/api/events")) return events(ctx, req);

    if (std.mem.eql(u8, path, "/api/channels")) {
        const body = ctx.server.channelsSnapshot(ctx.alloc) catch
            return req.respond("[]", .{ .status = .internal_server_error, .extra_headers = &json_headers });
        defer ctx.alloc.free(body);
        return req.respond(if (body.len == 0) "[]" else body, .{ .extra_headers = &json_headers });
    }

    if (std.mem.eql(u8, path, "/api/library")) {
        const lib = ctx.server.lib orelse return req.respond("{\"root\":\"\",\"files\":[]}", .{ .extra_headers = &json_headers });
        const body = lib.jsonSnapshot(ctx.alloc) catch
            return req.respond("{}", .{ .status = .internal_server_error, .extra_headers = &json_headers });
        defer ctx.alloc.free(body);
        return req.respond(body, .{ .extra_headers = &json_headers });
    }

    if (std.mem.eql(u8, path, "/api/cover")) {
        // ?file=<percent-encoded path relative to the music root>
        const query = if (std.mem.indexOfScalar(u8, target, '?')) |q| target[q + 1 ..] else "";
        var file_buf: [2048]u8 = undefined;
        var rel: []const u8 = "";
        var it = std.mem.splitScalar(u8, query, '&');
        while (it.next()) |kv| {
            if (!std.mem.startsWith(u8, kv, "file=")) continue;
            const raw = kv[5..];
            if (raw.len > file_buf.len) break;
            @memcpy(file_buf[0..raw.len], raw);
            for (file_buf[0..raw.len]) |*ch| if (ch.* == '+') {
                ch.* = ' ';
            };
            rel = std.Uri.percentDecodeInPlace(file_buf[0..raw.len]);
        }
        const lib = ctx.server.lib orelse return notFound(req);
        const art = lib.cover(ctx.alloc, rel) orelse return notFound(req);
        defer ctx.alloc.free(art.bytes);
        return req.respond(art.bytes, .{ .extra_headers = &.{
            .{ .name = "content-type", .value = art.mime },
            .{ .name = "cache-control", .value = "max-age=86400" },
        } });
    }

    if (std.mem.eql(u8, path, "/api/eq")) {
        const store = ctx.server.eq orelse return notFound(req);
        if (method == .POST) {
            var body_buf: [512]u8 = undefined;
            const line = readBody(req, &body_buf) catch |err| switch (err) {
                error.TooLarge => return req.respond("err body too large\n", .{ .status = .payload_too_large, .extra_headers = &text_headers, .keep_alive = false }),
                else => return err,
            };
            store.apply(line) catch
                return req.respond("err usage: band <0-9> <dB> | bands <dB x10> | preamp <dB> | on | off | reset\n", .{ .status = .bad_request, .extra_headers = &text_headers });
        }
        var buf: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        store.writeJson(&w) catch return req.respond("{}", .{ .status = .internal_server_error, .extra_headers = &json_headers });
        return req.respond(w.buffered(), .{ .extra_headers = &json_headers });
    }

    if (std.mem.eql(u8, path, "/api/cmd")) {
        if (method != .POST) {
            return req.respond("err use POST\n", .{ .status = .method_not_allowed, .extra_headers = &text_headers });
        }
        var body_buf: [1100]u8 = undefined;
        const line = readBody(req, &body_buf) catch |err| switch (err) {
            error.TooLarge => return req.respond("err body too large\n", .{ .status = .payload_too_large, .extra_headers = &text_headers, .keep_alive = false }),
            else => return err,
        };
        const cmd = ipc.Server.parseCommand(line) orelse
            return req.respond("err unknown command\n", .{ .status = .bad_request, .extra_headers = &text_headers });
        ctx.server.enqueue(cmd);
        return req.respond("ok\n", .{ .extra_headers = &text_headers });
    }

    if (std.mem.startsWith(u8, path, "/api/")) {
        return req.respond("not found\n", .{ .status = .not_found, .extra_headers = &text_headers });
    }

    if (method != .GET and method != .HEAD) {
        return req.respond("err method not allowed\n", .{ .status = .method_not_allowed, .extra_headers = &text_headers });
    }
    for (web_assets.files) |f| {
        if (std.mem.eql(u8, path, f.path)) return req.respond(f.data, .{ .extra_headers = &.{
            .{ .name = "content-type", .value = f.mime },
            .{ .name = "cache-control", .value = "max-age=86400" },
        } });
    }
    return req.respond(web_assets.index_html, .{ .extra_headers = &html_headers });
}
