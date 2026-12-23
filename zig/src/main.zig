const std = @import("std");
const ui = @import("ui.zig");

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.c_allocator;

    // Single-threaded Io: all I/O blocks the calling thread; futex-based
    // locks/conditions still work across the app's own threads.
    var io_threaded: std.Io.Threaded = .init_single_threaded;
    const io = io_threaded.io();

    // Headless when asked to, or when there's no terminal to draw on
    // (systemd service, ssh without a tty, ...).
    var headless = std.c.isatty(0) == 0;
    var args = init.args.iterate();
    _ = args.skip();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--headless")) headless = true;
    }

    const app = ui.App.init(allocator, io, headless) catch |err| {
        std.debug.print("Failed to start SomaFM TUI: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer app.deinit();

    try app.run();
}

test {
    _ = @import("tags.zig");
    _ = @import("eq.zig");
    _ = @import("library.zig");
    _ = @import("ipc.zig");
}
