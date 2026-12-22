//! Minimal tag reader for the local library: title / artist / album / track
//! from FLAC and Ogg Vorbis comments and ID3 (v2.2-2.4, v1) in mp3s, plus the
//! location of embedded cover art (FLAC PICTURE, ID3 APIC/PIC). Reads only
//! the metadata at the start (or, for ID3v1, end) of the file with
//! positional reads; never the audio.
const std = @import("std");
const Io = std.Io;

pub const Tags = struct {
    title: []const u8 = "",
    artist: []const u8 = "",
    album: []const u8 = "",
    track: u32 = 0,
};

/// Embedded picture: `len` bytes at `offset` in the file.
pub const Picture = struct {
    offset: u64,
    len: u64,
    mime: []const u8,
};

pub const Result = struct {
    tags: Tags = .{},
    picture: ?Picture = null,
};

/// Read tags (strings duped into `arena`) and locate cover art. Errors and
/// unknown formats give empty tags.
pub fn read(arena: std.mem.Allocator, io: Io, file: Io.File) Result {
    var head: [12]u8 = undefined;
    const n = file.readPositionalAll(io, &head, 0) catch return .{};
    if (n < 4) return .{};
    var r: Result = .{};
    if (std.mem.eql(u8, head[0..4], "fLaC")) {
        flac(arena, io, file, &r) catch {};
    } else if (std.mem.eql(u8, head[0..4], "OggS")) {
        ogg(arena, io, file, &r) catch {};
    } else {
        if (n >= 10 and std.mem.eql(u8, head[0..3], "ID3")) id3v2(arena, io, file, head[0..10], &r) catch {};
        if (r.tags.title.len == 0) id3v1(arena, io, file, &r) catch {};
    }
    return r;
}

// ------------------------------------------------------------------
// FLAC
// ------------------------------------------------------------------
fn flac(arena: std.mem.Allocator, io: Io, file: Io.File, r: *Result) !void {
    var off: u64 = 4;
    var best_pic_type: u32 = std.math.maxInt(u32);
    for (0..64) |_| {
        var h: [4]u8 = undefined;
        if (try file.readPositionalAll(io, &h, off) < 4) return;
        const last = h[0] & 0x80 != 0;
        const typ = h[0] & 0x7f;
        const len = std.mem.readInt(u24, h[1..4], .big);
        const body = off + 4;
        if (typ == 4) {
            const buf = try arena.alloc(u8, @min(len, 256 * 1024));
            const got = try file.readPositionalAll(io, buf, body);
            vorbisComments(arena, buf[0..got], &r.tags);
        } else if (typ == 6) {
            var pb: [2048]u8 = undefined;
            const got = try file.readPositionalAll(io, pb[0..@min(len, pb.len)], body);
            if (parseFlacPicture(pb[0..got])) |p| {
                // Prefer the front cover (type 3), else the first picture.
                const rank: u32 = if (p.kind == 3) 0 else p.kind + 1;
                if (rank < best_pic_type) {
                    best_pic_type = rank;
                    r.picture = .{ .offset = body + p.data_off, .len = p.data_len, .mime = try arena.dupe(u8, p.mime) };
                }
            }
        }
        if (last) return;
        off = body + len;
    }
}

const FlacPic = struct { kind: u32, mime: []const u8, data_off: u64, data_len: u64 };

fn parseFlacPicture(b: []const u8) ?FlacPic {
    var c: Cursor = .{ .b = b };
    const kind = c.u32be() orelse return null;
    const mime_len = c.u32be() orelse return null;
    const mime = c.take(mime_len) orelse return null;
    const desc_len = c.u32be() orelse return null;
    _ = c.take(desc_len) orelse return null;
    _ = c.take(16) orelse return null; // width, height, depth, colors
    const data_len = c.u32be() orelse return null;
    return .{ .kind = kind, .mime = mime, .data_off = c.i, .data_len = data_len };
}

/// Vorbis comment block (FLAC block 4 / Ogg packet after "\x03vorbis").
fn vorbisComments(arena: std.mem.Allocator, b: []const u8, t: *Tags) void {
    var c: Cursor = .{ .b = b };
    const vendor_len = c.u32le() orelse return;
    _ = c.take(vendor_len) orelse return;
    const count = c.u32le() orelse return;
    for (0..@min(count, 1024)) |_| {
        const l = c.u32le() orelse return;
        const kv = c.take(l) orelse return;
        if (kv.len > 1024) continue; // pictures and other blobs
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        const key = kv[0..eq];
        const val = std.mem.trim(u8, kv[eq + 1 ..], " \t\r\n");
        if (val.len == 0 or !std.unicode.utf8ValidateSlice(val)) continue;
        if (std.ascii.eqlIgnoreCase(key, "TITLE")) {
            if (t.title.len == 0) t.title = arena.dupe(u8, val) catch "";
        } else if (std.ascii.eqlIgnoreCase(key, "ARTIST")) {
            if (t.artist.len == 0) t.artist = arena.dupe(u8, val) catch "";
        } else if (std.ascii.eqlIgnoreCase(key, "ALBUMARTIST")) {
            if (t.artist.len == 0) t.artist = arena.dupe(u8, val) catch "";
        } else if (std.ascii.eqlIgnoreCase(key, "ALBUM")) {
            if (t.album.len == 0) t.album = arena.dupe(u8, val) catch "";
        } else if (std.ascii.eqlIgnoreCase(key, "TRACKNUMBER")) {
            if (t.track == 0) t.track = leadingInt(val);
        }
    }
}

// ------------------------------------------------------------------
// Ogg Vorbis: reassemble the second packet (the comment header) from pages.
// ------------------------------------------------------------------
fn ogg(arena: std.mem.Allocator, io: Io, file: Io.File, r: *Result) !void {
    const buf = try arena.alloc(u8, 256 * 1024);
    const n = try file.readPositionalAll(io, buf, 0);
    const data = buf[0..n];
    var packet: std.ArrayList(u8) = .empty;
    var packet_index: usize = 0;
    var pos: usize = 0;
    while (pos + 27 <= data.len and std.mem.eql(u8, data[pos..][0..4], "OggS")) {
        const nseg = data[pos + 26];
        const seg_table = pos + 27;
        if (seg_table + nseg > data.len) return;
        var body = seg_table + nseg;
        for (data[seg_table..][0..nseg]) |lace| {
            if (body + lace > data.len) return;
            if (packet_index == 1) try packet.appendSlice(arena, data[body..][0..lace]);
            body += lace;
            if (lace < 255) { // packet ends
                if (packet_index == 1) {
                    const p = packet.items;
                    if (p.len > 7 and std.mem.eql(u8, p[0..7], "\x03vorbis")) vorbisComments(arena, p[7..], &r.tags);
                    return;
                }
                packet_index += 1;
            }
        }
        pos = body;
    }
}

// ------------------------------------------------------------------
// ID3
// ------------------------------------------------------------------
fn synchsafe(b: []const u8) u32 {
    var v: u32 = 0;
    for (b[0..4]) |x| v = (v << 7) | (x & 0x7f);
    return v;
}

fn id3v2(arena: std.mem.Allocator, io: Io, file: Io.File, h: []const u8, r: *Result) !void {
    const ver = h[3];
    if (ver < 2 or ver > 4) return;
    const flags = h[5];
    const size = synchsafe(h[6..10]);
    const end: u64 = 10 + @as(u64, size);
    var pos: u64 = 10;
    if (ver >= 3 and flags & 0x40 != 0) { // extended header
        var eh: [4]u8 = undefined;
        if (try file.readPositionalAll(io, &eh, pos) < 4) return;
        pos += if (ver == 4) synchsafe(&eh) else std.mem.readInt(u32, &eh, .big) + 4;
    }
    const hdr_len: u64 = if (ver == 2) 6 else 10;
    for (0..512) |_| {
        if (pos + hdr_len > end) return;
        var fh: [10]u8 = undefined;
        if (try file.readPositionalAll(io, fh[0..hdr_len], pos) < hdr_len) return;
        if (fh[0] == 0) return; // padding
        const id = fh[0..if (ver == 2) 3 else 4];
        const flen: u64 = switch (ver) {
            2 => std.mem.readInt(u24, fh[3..6], .big),
            3 => std.mem.readInt(u32, fh[4..8], .big),
            else => synchsafe(fh[4..8]),
        };
        const body = pos + hdr_len;
        if (flen == 0 or body + flen > end) return;

        const which: ?*[]const u8 = if (eqlAny(id, &.{ "TIT2", "TT2" }))
            &r.tags.title
        else if (eqlAny(id, &.{ "TPE1", "TP1" }))
            &r.tags.artist
        else if (eqlAny(id, &.{ "TALB", "TAL" }))
            &r.tags.album
        else
            null;
        if (which) |dst| {
            var tb: [1024]u8 = undefined;
            const got = try file.readPositionalAll(io, tb[0..@min(flen, tb.len)], body);
            if (dst.*.len == 0) dst.* = try decodeText(arena, tb[0..got]);
        } else if (eqlAny(id, &.{ "TRCK", "TRK" })) {
            var tb: [64]u8 = undefined;
            const got = try file.readPositionalAll(io, tb[0..@min(flen, tb.len)], body);
            r.tags.track = leadingInt(try decodeText(arena, tb[0..got]));
        } else if (r.picture == null and eqlAny(id, &.{ "APIC", "PIC" })) {
            var pb: [1024]u8 = undefined;
            const got = try file.readPositionalAll(io, pb[0..@min(flen, pb.len)], body);
            if (parseApic(pb[0..got], ver == 2)) |p| {
                r.picture = .{ .offset = body + p.off, .len = flen - p.off, .mime = p.mime };
            }
        }
        pos = body + flen;
    }
}

fn parseApic(b: []const u8, v22: bool) ?struct { off: u64, mime: []const u8 } {
    if (b.len < 4) return null;
    const enc = b[0];
    var i: usize = 1;
    var mime: []const u8 = "image/jpeg";
    if (v22) {
        if (std.ascii.eqlIgnoreCase(b[1..4], "PNG")) mime = "image/png";
        i = 4;
    } else {
        const z = std.mem.indexOfScalarPos(u8, b, i, 0) orelse return null;
        const m = b[i..z];
        if (std.ascii.findIgnoreCase(m, "png") != null) mime = "image/png";
        i = z + 1;
    }
    i += 1; // picture type
    // Description, terminated per its encoding.
    if (enc == 1 or enc == 2) {
        while (i + 1 < b.len and !(b[i] == 0 and b[i + 1] == 0)) i += 2;
        i += 2;
    } else {
        const z = std.mem.indexOfScalarPos(u8, b, i, 0) orelse return null;
        i = z + 1;
    }
    if (i >= b.len) return null;
    return .{ .off = i, .mime = mime };
}

fn id3v1(arena: std.mem.Allocator, io: Io, file: Io.File, r: *Result) !void {
    const len = try file.length(io);
    if (len < 128) return;
    var b: [128]u8 = undefined;
    if (try file.readPositionalAll(io, &b, len - 128) < 128) return;
    if (!std.mem.eql(u8, b[0..3], "TAG")) return;
    r.tags.title = try latin1(arena, b[3..33]);
    if (r.tags.artist.len == 0) r.tags.artist = try latin1(arena, b[33..63]);
    if (r.tags.album.len == 0) r.tags.album = try latin1(arena, b[63..93]);
    if (b[125] == 0 and b[126] != 0) r.tags.track = b[126];
}

/// ID3 text frame body: encoding byte + string. First value only.
fn decodeText(arena: std.mem.Allocator, b: []const u8) ![]const u8 {
    if (b.len < 2) return "";
    const s = b[1..];
    return switch (b[0]) {
        0 => latin1(arena, s),
        3 => blk: {
            const v = s[0 .. std.mem.indexOfScalar(u8, s, 0) orelse s.len];
            const t = std.mem.trim(u8, v, " ");
            break :blk if (std.unicode.utf8ValidateSlice(t)) arena.dupe(u8, t) else "";
        },
        1, 2 => utf16(arena, s, b[0] == 2),
        else => "",
    };
}

fn latin1(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const s = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, 0) orelse raw.len], " ");
    var out: std.ArrayList(u8) = .empty;
    for (s) |ch| {
        if (ch < 0x80) {
            try out.append(arena, ch);
        } else {
            try out.append(arena, 0xc0 | (ch >> 6));
            try out.append(arena, 0x80 | (ch & 0x3f));
        }
    }
    return out.items;
}

fn utf16(arena: std.mem.Allocator, raw: []const u8, force_be: bool) ![]const u8 {
    var s = raw;
    var big = force_be;
    if (!force_be and s.len >= 2) {
        if (s[0] == 0xfe and s[1] == 0xff) {
            big = true;
            s = s[2..];
        } else if (s[0] == 0xff and s[1] == 0xfe) {
            s = s[2..];
        }
    }
    var units: std.ArrayList(u16) = .empty;
    var i: usize = 0;
    while (i + 1 < s.len) : (i += 2) {
        const u = if (big) (@as(u16, s[i]) << 8) | s[i + 1] else (@as(u16, s[i + 1]) << 8) | s[i];
        if (u == 0) break;
        try units.append(arena, u);
    }
    const out = std.unicode.utf16LeToUtf8Alloc(arena, units.items) catch return "";
    return std.mem.trim(u8, out, " ");
}

// ------------------------------------------------------------------
fn eqlAny(id: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, id, n)) return true;
    return false;
}

fn leadingInt(s: []const u8) u32 {
    var v: u32 = 0;
    for (std.mem.trim(u8, s, " ")) |ch| {
        if (ch < '0' or ch > '9') break;
        v = v *| 10 +| (ch - '0');
    }
    return v;
}

const Cursor = struct {
    b: []const u8,
    i: usize = 0,
    fn take(c: *Cursor, n: u64) ?[]const u8 {
        if (n > c.b.len - c.i) return null;
        const s = c.b[c.i..][0..@intCast(n)];
        c.i += @intCast(n);
        return s;
    }
    fn u32be(c: *Cursor) ?u32 {
        const s = c.take(4) orelse return null;
        return std.mem.readInt(u32, s[0..4], .big);
    }
    fn u32le(c: *Cursor) ?u32 {
        const s = c.take(4) orelse return null;
        return std.mem.readInt(u32, s[0..4], .little);
    }
};

test "leadingInt" {
    try std.testing.expectEqual(@as(u32, 3), leadingInt("3/12"));
    try std.testing.expectEqual(@as(u32, 0), leadingInt(""));
}

test "vorbisComments" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try w.writeInt(u32, 3, .little);
    try w.writeAll("ven");
    try w.writeInt(u32, 3, .little);
    for ([_][]const u8{ "TITLE=Battery", "artist=Metallica", "TRACKNUMBER=1/8" }) |kv| {
        try w.writeInt(u32, @intCast(kv.len), .little);
        try w.writeAll(kv);
    }
    var t: Tags = .{};
    vorbisComments(arena.allocator(), w.buffered(), &t);
    try std.testing.expectEqualStrings("Battery", t.title);
    try std.testing.expectEqualStrings("Metallica", t.artist);
    try std.testing.expectEqual(@as(u32, 1), t.track);
}
