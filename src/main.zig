// std
const std = @import("std");

// project
const app = @import("app/main.zig");
const graphics = @import("graphics/main.zig");
const terminal = @import("terminal/main.zig");

// local
const cli = @import("cli.zig");

// ====================================================================================================
// Constants
// ====================================================================================================

/// Restores the terminal before reporting a panic, so the message isn't lost
/// on the alternate screen and the shell isn't left in raw mode.
pub const panic = std.debug.FullPanic(panicRestoringTerminal);

// ====================================================================================================
// Public API
// ====================================================================================================

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const options = try cli.parse(init);

    // Large enough that a typical tile upload goes out in a few writes.
    var stdout_buffer: [256 * 1024]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    const raw = terminal.RawMode.enter() catch std.process.fatal("input is not a terminal", .{});
    defer raw.restore();

    var input_buffer: [1024]u8 = undefined;
    var input: terminal.Input = .init(&input_buffer, 1000);
    // Each of the three startup probes needs the whole query buffer, even
    // when an earlier reply arrived in the middle of a paste.
    var event_buffer: [3 * input_buffer.len]u8 = undefined;
    var events: std.ArrayList(u8) = .initBuffer(&event_buffer);
    const size = terminal.size(&input.interface, stdout) catch |err| switch (err) {
        error.NotATerminal => fail("output is not a terminal", .{}),
        else => fail("cannot determine the terminal size: {t}", .{err}),
    };
    events.appendSliceAssumeCapacity(input.takeEvents());
    // Forcing the protocol skips detection, so also the faster medium.
    const detected = if (options.protocol == .auto) graphics.detect(&input.interface, stdout) catch |err| switch (err) {
        error.NoReply => null,
        else => fail("cannot query the terminal: {t}", .{err}),
    } else .direct;
    events.appendSliceAssumeCapacity(input.takeEvents());
    const medium = detected orelse fail(
        "terminal does not support the kitty graphics protocol (use --protocol kitty to try anyway)",
        .{},
    );

    // Forcing the graphics protocol can be a workaround for terminals that
    // cannot answer queries. Only ask those terminals for an opted-in theme.
    input.timeout_ms = 200;
    const theme = if (options.protocol == .auto or options.dark or options.theme != .light)
        terminal.theme(&input.interface, stdout) catch terminal.Theme{}
    else
        terminal.Theme{};
    events.appendSliceAssumeCapacity(input.takeEvents());
    app.run(io, init.gpa, .{
        .path = options.path,
        .page = options.page,
        .dark = options.dark or options.theme == .dark or (options.theme == .auto and theme.dark),
        .palette = if (theme.palette) |palette| .{
            .background = palette.background,
            .foreground = palette.foreground,
        } else .soft,
        .watch = options.watch,
        .medium = medium,
    }, size, events.items, stdout) catch |err| switch (err) {
        error.NoUsableFile => fail("no usable documents or images in {q}", .{options.path}),
        error.CannotReadDirectory => fail("cannot read directory {q}", .{options.path}),
        error.FileNotFound => fail("cannot open {q}: file not found", .{options.path}),
        error.IsDir => fail("cannot open {q}: is a directory", .{options.path}),
        error.AccessDenied => fail("cannot open {q}: permission denied", .{options.path}),
        error.FileTooBig => fail("cannot open {q}: file too big", .{options.path}),
        error.InvalidFormat => fail("cannot open {q}: unsupported or corrupted document", .{options.path}),
        error.PasswordRequired => fail("cannot open {q}: password protected", .{options.path}),
        error.UnsupportedSecurity => fail("cannot open {q}: unsupported encryption", .{options.path}),
        else => return err,
    };
}

// ====================================================================================================
// Private Functions
// ====================================================================================================

/// `std.process.fatal`, after leaving raw mode, which `fatal` would skip.
fn fail(comptime format: []const u8, args: anytype) noreturn {
    terminal.restoreAfterCrash();
    std.process.fatal(format, args);
}

fn panicRestoringTerminal(message: []const u8, first_trace_address: ?usize) noreturn {
    terminal.restoreAfterCrash();
    std.debug.defaultPanic(message, first_trace_address);
}

// ====================================================================================================
// Tests
// ====================================================================================================

test {
    _ = @import("argparse.zig");
    _ = app;
    _ = graphics;
    _ = @import("document/main.zig");
    _ = terminal;
    _ = @import("viewer/main.zig");
}
