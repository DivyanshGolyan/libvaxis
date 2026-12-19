const std = @import("std");
const vaxis = @import("../main.zig");
const vxfw = @import("vxfw.zig");
const clipboard_read = @import("clipboard/Read.zig");

const assert = std.debug.assert;

const Allocator = std.mem.Allocator;

const InputEvent = union(enum) {
    key_press: vaxis.Key,
    key_release: vaxis.Key,
    mouse: vaxis.Mouse,
    mouse_leave,
    focus_in,
    focus_out,
    paste_start,
    paste_chunk: []const u8,
    paste_end,
    paste: []const u8,
    clipboard_protocol: bool,
    osc_5522: []const u8,
    osc_5522_invalid,
    color_report: vaxis.Color.Report,
    color_scheme: vaxis.Color.Scheme,
    winsize: vaxis.Winsize,
    init,
    app: vxfw.UserEvent,
};

const EventLoop = vaxis.Loop(InputEvent);
const Widget = vxfw.Widget;

const App = @This();

io: std.Io,
allocator: Allocator,
tty: vaxis.Tty,
vx: vaxis.Vaxis,
timers: std.ArrayList(vxfw.Tick),
wants_focus: ?vxfw.Widget,
clipboard_mode: bool = false,
terminal_disconnected: bool = false,
clipboard: ?Clipboard = null,

// This tracks only committed focus and terminal blur. It does not validate a
// widget removed by an event callback before the next committed layout.
paste_focus: PasteFocus = .idle,
paste_chunk: ?struct { bytes: []const u8, offset: usize = 0 } = null,

const PasteFocus = union(enum) {
    idle,
    /// Focus has settled, but its event path still belongs to the previous frame.
    pending: Widget,
    active: struct { widget: Widget, batch: bool = false },
    draining,
    /// The target disappeared before any widget received the opening marker.
    unclaimed,
};

/// A coalesced notification for one App.run consumer. Keep its address stable
/// until run has returned and every notifying task has joined.
pub const Wake = struct {
    pending: std.atomic.Value(bool) = .init(false),
    activity: std.Io.Event = .unset,

    /// Publish application state first. May be called before run, while it is
    /// waiting or drawing, or after it returns. Use the application's Io.
    pub fn notify(self: *Wake, io: std.Io) void {
        if (!self.pending.swap(true, .acq_rel)) self.activity.set(io);
    }

    fn wait(self: *Wake, loop: *EventLoop, timeout: std.Io.Timeout) !bool {
        // Arm before checking both level predicates. A concurrent producer
        // either changes a predicate we observe or leaves activity set.
        self.activity.reset();
        if (self.pending.swap(false, .acq_rel)) return true;
        if (try loop.queue.readable()) return false;
        self.activity.waitTimeout(loop.io, timeout) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return err,
        };
        return self.pending.swap(false, .acq_rel);
    }
};

/// Runtime options
pub const Options = struct {
    /// Frames per second
    framerate: u8 = 60,
    /// Dispatch on input, timer deadlines and external notifications. The
    /// callback runs on the run thread before layout, once per consumed bit.
    wake: ?struct {
        signal: *Wake,
        userdata: *anyopaque,
        callback: *const fn (*anyopaque, *vxfw.EventContext) anyerror!void,
    } = null,
    /// Elect the root widget to receive typed terminal clipboard paste results.
    clipboard: ?vxfw.clipboard.Options = null,
};

const Clipboard = struct {
    options: vxfw.clipboard.Options,
    transaction: clipboard_read.Transaction,
    supported: bool = false,
    window_focused: bool = false,
    target: ?u64 = null,
    deadline: ?std.Io.Timestamp = null,

    fn init(options: vxfw.clipboard.Options) Clipboard {
        return .{ .options = options, .transaction = .{ .choices = options.choices } };
    }
};

/// Create an application. We require stable pointers to do the set up, so this will create an App
/// object on the heap. Call destroy when the app is complete to reset terminal state and release
/// resources
pub fn init(io: std.Io, allocator: Allocator, env_map: *std.process.Environ.Map, buffer: []u8) !App {
    var tty = try vaxis.Tty.init(io, buffer);
    errdefer tty.deinit();
    return .{
        .io = io,
        .allocator = allocator,
        .tty = tty,
        .vx = try vaxis.init(io, allocator, env_map, .{
            .system_clipboard_allocator = allocator,
            .kitty_keyboard_flags = .{
                .report_events = true,
            },
        }),
        .timers = .empty,
        .wants_focus = null,
    };
}

pub fn deinit(self: *App) void {
    self.timers.deinit(self.allocator);
    if (self.terminal_disconnected) {
        var discard_buffer: [128]u8 = undefined;
        var discard: std.Io.Writer.Discarding = .init(&discard_buffer);
        self.vx.deinit(self.allocator, &discard.writer);
    } else {
        self.vx.deinit(self.allocator, self.tty.writer());
    }
    if (!@import("builtin").is_test and @import("builtin").os.tag != .windows) {
        self.tty.deinitAfterHangup(self.terminal_disconnected);
    } else {
        self.tty.deinit();
    }
}

pub fn run(self: *App, widget: vxfw.Widget, opts: Options) anyerror!void {
    self.terminal_disconnected = false;
    self.paste_focus = .idle;
    defer self.paste_focus = .idle;
    self.runLoop(widget, opts) catch |err| {
        if (err == error.TerminalDisconnected and self.terminal_disconnected) return;
        return err;
    };
}

/// Settle the last consumer failure after joining it, before terminal teardown.
pub fn finishOutput(self: *App, ended: anyerror!void, failure: ?std.Io.File.Writer.Error) anyerror!void {
    const err = failure orelse return ended;
    if (!@import("builtin").is_test) self.tty.output.stream.err = err;
    const classified = self.terminalWriteError(error.WriteFailed);
    try ended;
    if (!self.terminal_disconnected) return classified;
}

fn terminalWriteError(self: *App, err: anyerror) anyerror {
    if (!@import("builtin").is_test and @import("builtin").os.tag != .windows and
        err == error.WriteFailed and self.tty.output.stream.err != null and
        self.tty.output.stream.err.? == error.InputOutput and self.tty.hungUp())
    {
        self.terminal_disconnected = true;
        return error.TerminalDisconnected;
    }
    return err;
}

fn runLoop(self: *App, widget: vxfw.Widget, opts: Options) anyerror!void {
    const tty = &self.tty;
    const vx = &self.vx;

    var loop: EventLoop = .init(self.io, tty, vx);
    loop.paste_chunks = self.allocator;
    if (opts.wake) |wake| loop.queue.activity = &wake.signal.activity;
    try loop.postEvent(.init);
    try loop.postEvent(.focus_in);
    try loop.start();
    if (opts.clipboard) |options| self.clipboard = .init(options);
    // A failed cleanup write must not turn a callback error into a disconnect.
    // On success, retain a disconnect discovered during cleanup for deinit.
    var disconnected_before_cleanup = false;
    errdefer self.terminal_disconnected = disconnected_before_cleanup;
    defer {
        if (self.clipboard) |*clipboard| clipboard.transaction.deinit(self.allocator);
        self.clipboard = null;
        disconnected_before_cleanup = self.terminal_disconnected;
        if (!self.terminal_disconnected) self.setClipboardMode(false) catch {};
        loop.stop();
        self.discardEvents(&loop);
    }

    vx.enterAltScreen(tty.writer()) catch |err| return self.terminalWriteError(err);
    const blank_columns = if (tty.getWinsize()) |ws| ws.cols else |_| 0;
    vx.queryTerminalAtStartup(tty.writer(), .fromSeconds(1), blank_columns) catch |err| return self.terminalWriteError(err);
    if (vx.state.kitty_keyboard and vx.opts.kitty_keyboard_flags.disambiguate and vx.opts.kitty_keyboard_flags.report_all_as_ctl_seqs) loop.setDisambiguatedInput();
    if (self.clipboard != null and @import("builtin").os.tag != .windows) try self.clipboardOutput("\x1b[?5522$p");
    vx.setBracketedPaste(tty.writer(), true) catch |err| return self.terminalWriteError(err);
    vx.subscribeToColorSchemeUpdates(tty.writer()) catch |err| return self.terminalWriteError(err);

    // This part deserves a comment. loop.installResizeHandler installs
    // a signal handler for the tty. We wait to installResizeHandler the
    // loop until we know if we need this handler. We don't need it if the
    // terminal supports in-band-resize.
    const use_signal_resize = !vx.state.in_band_resize;
    if (use_signal_resize) try loop.installResizeHandler();
    defer if (use_signal_resize) loop.uninstallResizeHandler();

    // NOTE: We don't use pixel mouse anywhere
    vx.caps.sgr_pixels = false;
    vx.setMouseMode(tty.writer(), true) catch |err| return self.terminalWriteError(err);

    vxfw.DrawContext.init(vx.screen.width_method);

    // Calculate tick rate
    const framerate: u64 = if (opts.framerate > 0) opts.framerate else 60;
    const tick: std.Io.Duration = .fromNanoseconds(@divFloor(std.time.ns_per_s, framerate));

    // Set up arena and context
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    var cell_arena = std.heap.ArenaAllocator.init(self.allocator);
    defer cell_arena.deinit();

    var mouse_handler = MouseHandler.init(widget);
    defer mouse_handler.deinit(self.allocator);
    var focus_handler = FocusHandler.init(self.allocator, widget);
    try focus_handler.path_to_focused.append(self.allocator, widget);
    defer focus_handler.deinit(self.allocator);

    // Timestamp of our next frame
    var next_frame = std.Io.Timestamp.now(self.io, .awake);

    // Create our event context
    var ctx: vxfw.EventContext = .{
        .io = self.io,
        .alloc = self.allocator,
        .phase = .capturing,
        .cmds = .empty,
        .consume_event = false,
        .redraw = false,
        .quit = false,
    };
    defer {
        self.clearCommands(&ctx.cmds);
        ctx.cmds.deinit(self.allocator);
    }

    while (true) {
        const notified = if (opts.wake) |wake|
            if (self.paste_chunk != null or self.paste_focus == .pending) wake.signal.pending.swap(false, .acq_rel) else try wake.signal.wait(&loop, self.waitTimeout(if (ctx.redraw) next_frame else null))
        else blk: {
            const now = std.Io.Timestamp.now(self.io, .awake);
            const duration = now.durationTo(next_frame);
            if (duration.nanoseconds <= 0) {
                next_frame = now.addDuration(tick);
            } else {
                try self.io.sleep(duration, .awake);
                next_frame = next_frame.addDuration(tick);
            }
            break :blk false;
        };

        try self.checkTimers(&ctx, if (opts.wake != null) loop.queue.buf.len else self.timers.items.len);
        if (ctx.quit) return;
        try self.expireClipboard(&ctx, widget);
        if (ctx.quit) return;
        try self.dispatchEvents(&loop, &ctx, &mouse_handler, &focus_handler);
        if (notified and !ctx.quit) {
            ctx.phase = .at_target;
            try opts.wake.?.callback(opts.wake.?.userdata, &ctx);
            resetEventState(&ctx);
            try self.handleCommand(&ctx.cmds);
        }

        // If we have a focus change, handle that event before we layout
        try self.updateFocus(&ctx, &focus_handler);

        // Check if we should quit
        if (ctx.quit) return;
        try self.syncClipboard(widget);

        // Check if we need a redraw
        if (!ctx.redraw) continue;
        if (opts.wake != null) {
            const now = std.Io.Timestamp.now(self.io, .awake);
            if (!focus_handler.frameDue(self.paste_focus, now, next_frame)) continue;
            next_frame = now.addDuration(tick);
        }
        ctx.redraw = false;
        // Clear the arena.
        _ = arena.reset(.free_all);
        // Assert that we have handled all commands
        assert(ctx.cmds.items.len == 0);

        const surface: vxfw.Surface = blk: {
            // Draw the root widget
            const surface = try self.doLayout(widget, &arena, &cell_arena);

            // Check if any hover or mouse effects changed
            try mouse_handler.updateMouse(self, surface, &ctx);
            // Our focus may have changed. Handle that here
            try self.updateFocus(&ctx, &focus_handler);

            assert(ctx.cmds.items.len == 0);
            if (!ctx.redraw) break :blk surface;
            // If updating the mouse required a redraw, we do the layout again
            break :blk try self.doLayout(widget, &arena, &cell_arena);
        };

        // Store the last frame
        mouse_handler.commitFrame(surface);
        // Update the focus handler list
        try self.updateFocusPath(&focus_handler, surface);
        try self.syncClipboard(widget);
        const legacy_mouse_shape = self.vx.screen.mouse_shape;
        defer self.vx.setMouseShape(legacy_mouse_shape);
        if (mouse_handler.shape()) |shape| self.vx.setMouseShape(shape);
        try self.render(surface, focus_handler.focused_widget, &cell_arena);
    }
}

fn updateFocus(self: *App, ctx: *vxfw.EventContext, handler: *FocusHandler) anyerror!void {
    while (self.wants_focus) |widget| {
        self.wants_focus = null;
        try handler.focusWidget(ctx, widget);
        self.pasteFocusChanged(handler.focused_widget);
        try self.handleCommand(&ctx.cmds);
    }
}

fn updateFocusPath(self: *App, handler: *FocusHandler, surface: vxfw.Surface) Allocator.Error!void {
    try handler.update(self.allocator, surface);
    self.pasteFocusChanged(handler.focused_widget);
}

fn pasteFocusChanged(self: *App, focused: Widget) void {
    switch (self.paste_focus) {
        .pending => |target| if (!target.eql(focused)) {
            self.paste_focus = .unclaimed;
        },
        .active => |owner| if (!owner.widget.eql(focused)) {
            self.paste_focus = .draining;
        },
        else => {},
    }
}

fn releaseChunk(self: *App) void {
    const chunk = self.paste_chunk orelse return;
    self.allocator.free(chunk.bytes);
    self.paste_chunk = null;
}

fn nextInput(self: *App, loop: *EventLoop) !?InputEvent {
    if (self.paste_focus == .pending) return .paste_start;
    if (self.paste_chunk == null) {
        const event = try loop.tryEvent() orelse return null;
        if (event != .paste_chunk) return event;
        self.paste_chunk = .{ .bytes = event.paste_chunk };
    }
    const chunk = &self.paste_chunk.?;
    const text = chunk.bytes[chunk.offset..];
    if (self.paste_focus != .active or self.paste_focus.active.batch) {
        chunk.offset = chunk.bytes.len;
        return .{ .key_press = .{ .codepoint = vaxis.Key.multicodepoint, .text = text } };
    }
    var parser: vaxis.Parser = .{};
    const result = try parser.parse(text, null);
    chunk.offset += result.n;
    return .{ .key_press = result.event.?.key_press };
}

fn dispatchEvents(
    self: *App,
    loop: *EventLoop,
    ctx: *vxfw.EventContext,
    mouse_handler: *MouseHandler,
    focus_handler: *FocusHandler,
) !void {
    // Bound the batch so continuously arriving input cannot starve frames
    // or timers. tryEvent releases the queue mutex before handlers run.
    for (0..loop.queue.buf.len) |_| {
        const event = (self.nextInput(loop) catch |err| switch (err) {
            error.EndOfStream => {
                self.terminal_disconnected = true;
                ctx.quit = true;
                return;
            },
            else => return err,
        }) orelse break;
        defer resetEventState(ctx);
        defer if (self.paste_chunk) |chunk| {
            if (chunk.offset == chunk.bytes.len) self.releaseChunk();
        };
        if ((self.paste_focus == .draining or self.paste_focus == .unclaimed) and switch (event) {
            .key_press, .key_release, .paste_start => true,
            else => false,
        }) continue;
        switch (event) {
            .paste_start => {
                if (self.paste_focus != .active) {
                    try self.updateFocus(ctx, focus_handler);
                    if (ctx.quit) return;
                    if (self.paste_focus == .unclaimed) return;
                    const target = focus_handler.focused_widget;
                    if (!focus_handler.pathCurrent()) {
                        self.paste_focus = .{ .pending = target };
                        ctx.redraw = true;
                        return;
                    }
                    self.paste_focus = .{ .active = .{ .widget = target } };
                }
                try focus_handler.handleEvent(ctx, .paste_start);
                self.paste_focus.active.batch = ctx.batch_paste;
                try self.handleCommand(&ctx.cmds);
            },
            .paste_chunk => unreachable,
            .paste_end => {
                const previous = self.paste_focus;
                self.paste_focus = .idle;
                if (previous == .unclaimed) continue;
                if (previous == .draining) {
                    // Root capture owns the matching boundary even when the
                    // recipient was cancelled. Drained keys do not reach it.
                    ctx.phase = .capturing;
                    try focus_handler.root.captureEvent(ctx, .paste_end);
                } else try focus_handler.handleEvent(ctx, .paste_end);
                try self.handleCommand(&ctx.cmds);
            },
            .focus_out => {
                if (self.paste_focus == .active) self.paste_focus = .draining;
                if (self.clipboard) |*clipboard| clipboard.window_focused = false;
                try mouse_handler.mouseExit(self, ctx);
                try focus_handler.handleEvent(ctx, .focus_out);
                try self.handleCommand(&ctx.cmds);
            },
            .focus_in => {
                if (self.clipboard) |*clipboard| clipboard.window_focused = true;
                try focus_handler.handleEvent(ctx, .focus_in);
                try self.handleCommand(&ctx.cmds);
            },
            .mouse => |mouse| try mouse_handler.handleMouse(self, ctx, mouse),
            .clipboard_protocol => |supported| if (self.clipboard) |*clipboard| {
                clipboard.supported = supported;
            },
            .osc_5522 => |payload| {
                defer self.allocator.free(payload);
                try self.clipboardFrame(ctx, focus_handler.root, payload);
            },
            .osc_5522_invalid => if (self.clipboard) |*clipboard| {
                clipboard.transaction.invalidFrame(self.allocator);
            },
            .winsize => |ws| {
                self.vx.resize(self.allocator, self.tty.writer(), ws) catch |err| return self.terminalWriteError(err);
                ctx.redraw = true;
            },
            inline else => |value, tag| {
                try focus_handler.handleEvent(ctx, @unionInit(vxfw.Event, @tagName(tag), value));
                try self.handleCommand(&ctx.cmds);
            },
        }
        if (ctx.quit) return;
        try self.syncClipboard(focus_handler.root);
    }
}

fn doLayout(
    self: *App,
    widget: vxfw.Widget,
    arena: *std.heap.ArenaAllocator,
    cell_arena: *std.heap.ArenaAllocator,
) !vxfw.Surface {
    const vx = &self.vx;

    const draw_context: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .cell_arena = cell_arena.allocator(),
        .min = .{ .width = 0, .height = 0 },
        .max = .{
            .width = @intCast(vx.screen.width),
            .height = @intCast(vx.screen.height),
        },
        .cell_size = .{
            .width = if (vx.screen.width == 0) 0 else vx.screen.width_pix / vx.screen.width,
            .height = if (vx.screen.height == 0) 0 else vx.screen.height_pix / vx.screen.height,
        },
    };
    return widget.draw(draw_context);
}

fn render(
    self: *App,
    surface: vxfw.Surface,
    focused_widget: vxfw.Widget,
    cell_arena: *std.heap.ArenaAllocator,
) !void {
    // The tree's metadata stays alive for event dispatch, but its cells are no
    // longer needed once vx.render has emitted the frame. Release even on error.
    defer _ = cell_arena.reset(.free_all);
    const vx = &self.vx;
    const tty = &self.tty;

    const win = vx.window();
    win.clear();
    win.hideCursor();
    win.setCursorShape(.default);

    const root_win = win.child(.{
        .width = surface.size.width,
        .height = surface.size.height,
    });
    try surface.render(root_win, focused_widget);

    vx.render(tty.writer()) catch |err| return self.terminalWriteError(err);
}

fn addTick(self: *App, tick: vxfw.Tick) Allocator.Error!void {
    try self.timers.append(self.allocator, tick);
    std.sort.insertion(vxfw.Tick, self.timers.items, {}, vxfw.Tick.lessThan);
}

fn syncClipboard(self: *App, root: Widget) anyerror!void {
    const clipboard = if (self.clipboard) |*state| state else return;
    const target = if (clipboard.supported and clipboard.window_focused) clipboard.options.currentTarget(root) else null;
    if (target != clipboard.target) {
        clipboard.transaction.abort(self.allocator);
        clipboard.target = target;
    }
    try self.setClipboardMode(target != null);
}

fn clipboardFrame(self: *App, ctx: *vxfw.EventContext, root: Widget, payload: []const u8) !void {
    const clipboard = if (self.clipboard) |*state| state else return;
    try self.expireClipboard(ctx, root);
    if (ctx.quit) return;
    const effect = clipboard.transaction.receive(self.allocator, payload, clipboard.target);
    clipboard.deadline = if (clipboard.transaction.pending())
        std.Io.Timestamp.now(self.io, .awake).addDuration(clipboard.options.idle_timeout)
    else
        null;
    if (effect) |action| switch (action) {
        .read => |request| try self.clipboardOutput(request.bytes()),
        .deliver => |result| try self.deliverClipboard(ctx, root, result),
    };
}

fn expireClipboard(self: *App, ctx: *vxfw.EventContext, root: Widget) !void {
    const clipboard = if (self.clipboard) |*state| state else return;
    try self.syncClipboard(root);
    const deadline = clipboard.deadline orelse return;
    if (std.Io.Timestamp.now(self.io, .awake).nanoseconds < deadline.nanoseconds) return;
    clipboard.deadline = null;
    if (clipboard.transaction.expire(self.allocator, clipboard.target)) |effect| {
        try self.deliverClipboard(ctx, root, effect.deliver);
        if (!ctx.quit) try self.syncClipboard(root);
    }
}

fn deliverClipboard(self: *App, ctx: *vxfw.EventContext, root: Widget, result: vxfw.clipboard.Result) !void {
    var delivery = result;
    defer switch (delivery.outcome) {
        .text => |bytes| self.allocator.free(bytes),
        .binary => if (delivery.takeBinary()) |bytes| self.allocator.free(bytes),
        .delegated, .failure => {},
    };
    try self.syncClipboard(root);
    if (delivery.generation != self.clipboard.?.target) return;
    defer resetEventState(ctx);
    ctx.phase = .at_target;
    try root.handleEvent(ctx, .{ .clipboard_read = &delivery });
    try self.handleCommand(&ctx.cmds);
}

fn setClipboardMode(self: *App, enabled: bool) anyerror!void {
    if (self.clipboard_mode == enabled) return;
    // Reset on exit even if enabling failed after a partial TTY write.
    if (enabled) self.clipboard_mode = true;
    try self.clipboardOutput(if (enabled) "\x1b[?5522h" else "\x1b[?5522l");
    self.clipboard_mode = enabled;
}

fn clipboardOutput(self: *App, bytes: []const u8) anyerror!void {
    const writer = self.tty.writer();
    writer.writeAll(bytes) catch |err| return self.terminalWriteError(err);
    writer.flush() catch |err| return self.terminalWriteError(err);
}

fn discardEvents(self: *App, loop: *EventLoop) void {
    self.releaseChunk();
    while (loop.tryEvent() catch null) |event| switch (event) {
        .osc_5522, .paste, .paste_chunk => |payload| self.allocator.free(payload),
        else => {},
    };
}

fn handleCommand(self: *App, cmds: *vxfw.CommandList) anyerror!void {
    defer self.clearCommands(cmds);
    for (cmds.items) |cmd| {
        switch (cmd) {
            .tick => |tick| try self.addTick(tick),
            .set_mouse_shape => |shape| self.vx.setMouseShape(shape),
            .request_focus => |widget| self.wants_focus = widget,
            .copy_to_clipboard => |content| {
                self.vx.copyToSystemClipboard(self.tty.writer(), content, self.allocator) catch |err| {
                    const classified = self.terminalWriteError(err);
                    if (classified == error.TerminalDisconnected and self.terminal_disconnected) return classified;
                    switch (err) {
                        error.OutOfMemory => return Allocator.Error.OutOfMemory,
                        else => std.log.err("copy error: {}", .{err}),
                    }
                };
            },
            .set_title => |title| {
                self.vx.setTitle(self.tty.writer(), title) catch |err| {
                    const classified = self.terminalWriteError(err);
                    if (classified == error.TerminalDisconnected and self.terminal_disconnected) return classified;
                    std.log.err("set_title error: {}", .{err});
                };
            },
            .queue_refresh => self.vx.queueRefresh(),
            .notify => |notification| {
                self.vx.notify(self.tty.writer(), notification.title, notification.body) catch |err| {
                    const classified = self.terminalWriteError(err);
                    if (classified == error.TerminalDisconnected and self.terminal_disconnected) return classified;
                    std.log.err("notify error: {}", .{err});
                };
            },
            .query_color => |kind| {
                self.vx.queryColor(self.tty.writer(), kind) catch |err| {
                    const classified = self.terminalWriteError(err);
                    if (classified == error.TerminalDisconnected and self.terminal_disconnected) return classified;
                    std.log.err("queryColor error: {}", .{err});
                };
            },
        }
    }
}

fn clearCommands(self: *App, cmds: *vxfw.CommandList) void {
    for (cmds.items) |cmd| switch (cmd) {
        .copy_to_clipboard, .set_title => |content| self.allocator.free(content),
        .notify => |notification| {
            if (notification.title) |title| self.allocator.free(title);
            self.allocator.free(notification.body);
        },
        else => {},
    };
    cmds.clearRetainingCapacity();
}

fn resetEventState(ctx: *vxfw.EventContext) void {
    ctx.consume_event = false;
    ctx.batch_paste = false;
    ctx.phase = .capturing;
}

fn waitTimeout(self: *App, redraw_deadline: ?std.Io.Timestamp) std.Io.Timeout {
    var deadline = redraw_deadline;
    if (self.timers.getLastOrNull()) |timer| {
        if (deadline == null or timer.deadline.nanoseconds < deadline.?.nanoseconds)
            deadline = timer.deadline;
    }
    if (self.clipboard) |*clipboard| if (clipboard.deadline) |clipboard_deadline| {
        if (deadline == null or clipboard_deadline.nanoseconds < deadline.?.nanoseconds)
            deadline = clipboard_deadline;
    };
    return if (deadline) |ts| .{ .deadline = .{ .raw = ts, .clock = .awake } } else .none;
}

fn checkTimers(self: *App, ctx: *vxfw.EventContext, limit: usize) anyerror!void {
    const now: std.Io.Timestamp = .now(self.io, .awake);

    // timers are always sorted descending
    for (0..limit) |_| {
        const tick = self.timers.pop() orelse break;
        const duration = now.durationTo(tick.deadline);
        if (duration.nanoseconds > 0) {
            // re-add the timer as no more timers will trigger now
            try self.timers.append(self.allocator, tick);
            break;
        }
        resetEventState(ctx);
        ctx.phase = .at_target;
        try tick.widget.handleEvent(ctx, .tick);
        resetEventState(ctx);
    }
    try self.handleCommand(&ctx.cmds);
}

const MouseHandler = struct {
    last_frame: vxfw.Surface,
    last_hit_list: []vxfw.HitResult,
    mouse: ?vaxis.Mouse,
    hover_shape: ?vaxis.Mouse.Shape = null,
    grab: ?Grab = null,

    fn init(root: Widget) MouseHandler {
        return .{
            .last_frame = .{
                .size = .{ .width = 0, .height = 0 },
                .widget = root,
                .buffer = &.{},
                .children = &.{},
            },
            .last_hit_list = &.{},
            .mouse = null,
        };
    }

    fn deinit(self: MouseHandler, gpa: Allocator) void {
        gpa.free(self.last_hit_list);
    }

    fn hitTest(
        surface: vxfw.Surface,
        allocator: Allocator,
        hits: *std.ArrayList(vxfw.HitResult),
        mouse: vaxis.Mouse,
    ) Allocator.Error!void {
        if (mouse.row < 0 or mouse.col < 0 or mouse.row >= surface.size.height or mouse.col >= surface.size.width) return;
        try surface.hitTest(allocator, hits, .{ .row = @intCast(mouse.row), .col = @intCast(mouse.col) });
    }

    fn shape(self: MouseHandler) ?vaxis.Mouse.Shape {
        return if (self.grab) |grab| grab.shape else self.hover_shape;
    }

    fn commitFrame(self: *MouseHandler, surface: vxfw.Surface) void {
        self.last_frame = surface;
        if (self.grab) |grab| {
            self.grab = Grab.find(surface, grab.widget, .{}, .{ .end = .{ .col = surface.size.width, .row = surface.size.height } });
        }
        const hover = self.hoverGrab();
        self.hover_shape = if (hover) |grab| grab.shape else null;
    }

    fn updateMouse(
        self: *MouseHandler,
        app: *App,
        surface: vxfw.Surface,
        ctx: *vxfw.EventContext,
    ) anyerror!void {
        const mouse = self.mouse orelse return;
        var hits: std.ArrayList(vxfw.HitResult) = .empty;
        defer hits.deinit(app.allocator);
        try hitTest(surface, app.allocator, &hits, mouse);
        try self.notifyHover(app, ctx, hits.items);
    }

    fn notifyHover(self: *MouseHandler, app: *App, ctx: *vxfw.EventContext, hits: []const vxfw.HitResult) anyerror!void {
        for (self.last_hit_list) |old| {
            if (old.mouse_grab != null) continue;
            for (hits) |hit| {
                if (old.widget.eql(hit.widget)) break;
            } else {
                try old.widget.handleEvent(ctx, .mouse_leave);
                try app.handleCommand(&ctx.cmds);
            }
        }
        for (hits) |hit| {
            if (hit.mouse_grab != null) continue;
            for (self.last_hit_list) |old| {
                if (hit.widget.eql(old.widget)) break;
            } else {
                try hit.widget.handleEvent(ctx, .mouse_enter);
                try app.handleCommand(&ctx.cmds);
            }
        }
        const next = try app.allocator.dupe(vxfw.HitResult, hits);
        app.allocator.free(self.last_hit_list);
        self.last_hit_list = next;
    }

    fn handleMouse(self: *MouseHandler, app: *App, ctx: *vxfw.EventContext, mouse: vaxis.Mouse) anyerror!void {
        const previous_shape = self.shape();
        defer if (previous_shape != self.shape()) {
            ctx.redraw = true;
        };
        self.mouse = mouse;

        var hits: std.ArrayList(vxfw.HitResult) = .empty;
        defer hits.deinit(app.allocator);
        try hitTest(self.last_frame, app.allocator, &hits, mouse);
        try self.notifyHover(app, ctx, hits.items);
        const hover = self.hoverGrab();
        self.hover_shape = if (hover) |grab| grab.shape else null;

        if (self.grab) |grab| {
            if (mouse.releases(.left)) self.grab = null;
            return deliverGrab(grab, app, ctx, mouse);
        }

        const target = hits.pop() orelse return;

        ctx.phase = .capturing;
        for (hits.items) |item| {
            try item.widget.captureEvent(ctx, .{ .mouse = localMouse(mouse, item.local) });
            try app.handleCommand(&ctx.cmds);
            if (ctx.consume_event) return;
        }

        if (hover) |grab| {
            if (grab.widget.eql(target.widget) and mouse.type == .press and mouse.button == .left and std.meta.eql(mouse.mods, vaxis.Mouse.Modifiers{})) {
                self.grab = grab;
                return deliverGrab(grab, app, ctx, mouse);
            }
        }

        ctx.phase = .at_target;
        try target.widget.handleEvent(ctx, .{ .mouse = localMouse(mouse, target.local) });
        try app.handleCommand(&ctx.cmds);
        if (ctx.consume_event) return;

        ctx.phase = .bubbling;
        while (hits.pop()) |item| {
            try item.widget.handleEvent(ctx, .{ .mouse = localMouse(mouse, item.local) });
            try app.handleCommand(&ctx.cmds);
            if (ctx.consume_event) return;
        }
    }

    fn hoverGrab(self: MouseHandler) ?Grab {
        const mouse = self.mouse orelse return null;
        const frame = self.last_frame;
        if (mouse.row < 0 or mouse.col < 0 or mouse.row >= frame.size.height or mouse.col >= frame.size.width) return null;
        return switch (Grab.targetAt(frame, .{}, .{ .col = @intCast(mouse.col), .row = @intCast(mouse.row) })) {
            .handle => |grab| grab,
            .ordinary, .none => null,
        };
    }

    fn localMouse(mouse: vaxis.Mouse, point: vxfw.Point) vaxis.Mouse {
        var local = mouse;
        local.col = std.math.lossyCast(i16, point.col);
        local.row = std.math.lossyCast(i16, point.row);
        return local;
    }

    fn deliverGrab(grab: Grab, app: *App, ctx: *vxfw.EventContext, mouse: vaxis.Mouse) anyerror!void {
        var local = mouse;
        local.col = std.math.lossyCast(i16, @as(i32, mouse.col) - grab.origin.col);
        local.row = std.math.lossyCast(i16, @as(i32, mouse.row) - grab.origin.row);
        ctx.phase = .at_target;
        ctx.mouse_grabbed = true;
        defer ctx.mouse_grabbed = false;
        try grab.widget.handleEvent(ctx, .{ .mouse = local });
        try app.handleCommand(&ctx.cmds);
    }

    fn mouseExit(self: *MouseHandler, app: *App, ctx: *vxfw.EventContext) anyerror!void {
        if (self.shape() != null) ctx.redraw = true;
        self.mouse = null;
        self.grab = null;
        self.hover_shape = null;
        try self.notifyHover(app, ctx, &.{});
    }

    const Grab = struct {
        widget: Widget,
        origin: Position,
        shape: vaxis.Mouse.Shape,

        const Position = struct { col: i32 = 0, row: i32 = 0 };
        const Bounds = struct { start: Position = .{}, end: Position };

        const Target = union(enum) { none, ordinary, handle: Grab };

        fn targetAt(surface: vxfw.Surface, origin: Position, point: vxfw.Point) Target {
            var top: ?vxfw.SubSurface = null;
            for (surface.children) |child| {
                if (!child.containsPoint(point)) continue;
                if (top == null or child.z_index >= top.?.z_index) top = child;
            }
            if (top) |child| {
                const target = targetAt(child.surface, .{
                    .col = origin.col + child.origin.col,
                    .row = origin.row + child.origin.row,
                }, .{
                    .col = @intCast(point.col - child.origin.col),
                    .row = @intCast(point.row - child.origin.row),
                });
                if (target != .none) return target;
            }
            if (surface.widget.eventHandler != null) {
                const grab_shape = surface.mouse_grab orelse return .ordinary;
                return .{ .handle = .{ .widget = surface.widget, .origin = origin, .shape = grab_shape } };
            }
            return if (surface.widget.captureHandler != null) .ordinary else .none;
        }

        fn find(surface: vxfw.Surface, widget: Widget, origin: Position, clip: Bounds) ?Grab {
            const visible: Bounds = .{
                .start = .{ .col = @max(clip.start.col, origin.col), .row = @max(clip.start.row, origin.row) },
                .end = .{
                    .col = @min(clip.end.col, origin.col + surface.size.width),
                    .row = @min(clip.end.row, origin.row + surface.size.height),
                },
            };
            if (visible.start.col >= visible.end.col or visible.start.row >= visible.end.row) return null;
            if (surface.widget.eql(widget)) {
                const grab_shape = surface.mouse_grab orelse return null;
                return .{ .widget = surface.widget, .origin = origin, .shape = grab_shape };
            }
            for (surface.children) |child| {
                const local: Position = .{ .col = origin.col + child.origin.col, .row = origin.row + child.origin.row };
                if (find(child.surface, widget, local, visible)) |grab| return grab;
            }
            return null;
        }
    };
};

/// Maintains a tree of focusable nodes. Delivers events to the currently focused node, walking up
/// the tree until the event is handled
const FocusHandler = struct {
    root: Widget,
    focused_widget: vxfw.Widget,
    path_to_focused: std.ArrayList(Widget),

    fn init(_: Allocator, root: Widget) FocusHandler {
        return .{
            .root = root,
            .focused_widget = root,
            .path_to_focused = .empty,
        };
    }

    fn deinit(self: *FocusHandler, allocator: Allocator) void {
        self.path_to_focused.deinit(allocator);
    }

    /// Update the focus list
    fn update(self: *FocusHandler, allocator: Allocator, surface: vxfw.Surface) Allocator.Error!void {
        // clear path
        self.path_to_focused.clearAndFree(allocator);

        // Find the path to the focused widget. This builds a list that has the first element as the
        // focused widget, and walks backward to the root.
        if (!try self.childHasFocus(allocator, surface)) {
            // Silently fall back to the root. The missing widget may already be destroyed, so
            // do not send it focus_out or retain it as the focused widget.
            try self.path_to_focused.append(allocator, self.root);
            self.focused_widget = self.root;
            return;
        }

        if (!self.root.eql(surface.widget)) {
            // If the root of surface is not the initial widget, we append the initial widget
            try self.path_to_focused.append(allocator, self.root);
        }

        // reverse path_to_focused so that it is root first
        std.mem.reverse(Widget, self.path_to_focused.items);
    }

    /// Returns true if a child of surface is the focused widget
    fn childHasFocus(
        self: *FocusHandler,
        allocator: Allocator,
        surface: vxfw.Surface,
    ) Allocator.Error!bool {
        // Check if we are the focused widget
        if (self.focused_widget.eql(surface.widget)) {
            try self.path_to_focused.append(allocator, surface.widget);
            return true;
        }
        for (surface.children) |child| {
            // Add child to list if it is the focused widget or one of it's own children is
            if (try self.childHasFocus(allocator, child.surface)) {
                try self.path_to_focused.append(allocator, surface.widget);
                return true;
            }
        }
        return false;
    }

    fn pathCurrent(self: *const FocusHandler) bool {
        return self.path_to_focused.last().?.eql(self.focused_widget);
    }

    fn frameDue(self: *const FocusHandler, paste: PasteFocus, now: std.Io.Timestamp, deadline: std.Io.Timestamp) bool {
        return now.nanoseconds >= deadline.nanoseconds or (paste != .idle and !self.pathCurrent());
    }

    fn focusWidget(self: *FocusHandler, ctx: *vxfw.EventContext, widget: vxfw.Widget) anyerror!void {
        // Focusing a widget requires it to have an event handler
        assert(widget.eventHandler != null);
        if (self.focused_widget.eql(widget)) return;

        defer resetEventState(ctx);
        ctx.phase = .at_target;
        ctx.consume_event = false;
        try self.focused_widget.handleEvent(ctx, .focus_out);
        self.focused_widget = widget;
        ctx.phase = .at_target;
        ctx.consume_event = false;
        try self.focused_widget.handleEvent(ctx, .focus_in);
        ctx.redraw = true;
    }

    fn handleEvent(self: *FocusHandler, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const path = self.path_to_focused.items;
        assert(path.len > 0);

        // Capturing phase. We send capture events from the root to the target (inclusive of target)
        ctx.phase = .capturing;
        for (path) |widget| {
            try widget.captureEvent(ctx, event);
            if (ctx.consume_event) return;
        }

        // Target phase. This is only sent to the target
        ctx.phase = .at_target;
        const target = self.path_to_focused.last().?;
        try target.handleEvent(ctx, event);
        if (ctx.consume_event) return;

        // Bubbling phase. Bubbling phase moves from target (exclusive) to the root
        ctx.phase = .bubbling;
        const target_idx = path.len - 1;
        var iter = std.mem.reverseIterator(path[0..target_idx]);
        while (iter.next()) |widget| {
            try widget.handleEvent(ctx, event);
            if (ctx.consume_event) return;
        }
    }
};

test "TextArea render releases cells while focus metadata and editor storage survive" {
    // Upstream has a single frame arena. This additionally exercises the real
    // release path when built with a separate cell arena, without requiring it.
    if (@hasField(vxfw.DrawContext, "cell_arena")) {
        const testing = std.testing;
        const Root = struct {
            area: *vxfw.TextArea,

            fn widget(self: *@This()) Widget {
                return .{ .userdata = self, .drawFn = draw };
            }

            fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
                const self: *@This() = @ptrCast(@alignCast(raw));
                const children = try ctx.arena.alloc(vxfw.SubSurface, 1);
                children[0] = .{
                    .origin = .{ .row = 1, .col = 1 },
                    .surface = try self.area.draw(ctx.withConstraints(.{}, .{ .width = 3, .height = 2 })),
                };
                return .{ .size = ctx.max.size(), .widget = self.widget(), .buffer = &.{}, .children = children };
            }
        };
        var env = try testing.environ.createMap(testing.allocator);
        defer env.deinit();
        var tty_buffer: [128]u8 = undefined;
        var app = try App.init(testing.io, testing.allocator, &env, &tty_buffer);
        defer app.deinit();
        try app.vx.resize(testing.allocator, app.tty.writer(), .{ .cols = 5, .rows = 4, .x_pixel = 50, .y_pixel = 40 });
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var cells = std.heap.ArenaAllocator.init(testing.allocator);
        defer cells.deinit();
        var storage: [80]u8 = undefined;
        var area = vxfw.TextArea.init(&storage);
        _ = area.setText("abc", 3);
        var root: Root = .{ .area = &area };
        var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
        defer ctx.cmds.deinit(testing.allocator);
        for (0..2) |frame| {
            try testing.expectEqual(@as(usize, 0), cells.queryCapacity());
            _ = arena.reset(.free_all);
            const surface = try app.doLayout(root.widget(), &arena, &cells);
            try testing.expect(cells.queryCapacity() > 0);
            var focus = FocusHandler.init(testing.allocator, root.widget());
            defer focus.deinit(testing.allocator);
            focus.focused_widget = area.widget();
            try focus.update(testing.allocator, surface);
            const view = area.viewport();
            try app.render(surface, focus.focused_widget, &cells);
            try testing.expectEqual(@as(usize, 0), cells.queryCapacity());
            try testing.expect(arena.queryCapacity() > 0);
            try testing.expectEqualStrings("a", app.vx.screen.readCell(1, 1).?.char.grapheme);
            try testing.expectEqualDeep(view, area.viewport());
            // Event dispatch uses the surviving surface tree, not released cells.
            ctx.consume_event = false;
            try focus.handleEvent(&ctx, .{ .key_press = .{ .codepoint = 'x', .text = "x" } });
            try testing.expectEqualStrings(if (frame == 0) "abcx" else "abcxx", area.text());
        }
    }
}

test "a focus request made while handling focus_in is applied" {
    const testing = std.testing;
    const Node = struct {
        child: ?*@This() = null,

        fn widget(self: *@This()) Widget {
            return .{ .userdata = self, .eventHandler = handle, .drawFn = draw };
        }

        // A container hands the focus it receives to its child.
        fn handle(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .focus_out => ctx.consumeEvent(),
                .focus_in => {
                    try testing.expect(!ctx.consume_event);
                    if (self.child) |child| try ctx.requestFocus(child.widget());
                },
                else => {},
            }
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }
    };
    var app: App = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .tty = undefined,
        .vx = undefined,
        .timers = .empty,
        .wants_focus = null,
    };
    var leaf: Node = .{};
    var screen: Node = .{ .child = &leaf };
    var root: Node = .{};
    var focus = FocusHandler.init(testing.allocator, root.widget());
    defer focus.deinit(testing.allocator);
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);

    app.wants_focus = screen.widget();
    try app.updateFocus(&ctx, &focus);
    try testing.expect(focus.focused_widget.eql(leaf.widget()));
    try testing.expectEqual(@as(?Widget, null), app.wants_focus);
}

test "focus requests redraw the cursor and route the next input batch" {
    const testing = std.testing;
    const Inert = struct {
        keys: usize = 0,

        fn handle(raw: *anyopaque, _: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event == .key_press) self.keys += 1;
        }

        fn draw(raw: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            return .empty(.{ .userdata = raw, .eventHandler = handle, .drawFn = draw });
        }
    };
    const Root = struct {
        target: Widget = undefined,
        first: *vxfw.TextArea,
        second: *vxfw.TextArea,
        inert: Widget,

        fn widget(self: *@This()) Widget {
            return .{ .userdata = self, .captureHandler = handle, .eventHandler = handle, .drawFn = draw };
        }

        fn handle(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event == .app) {
                const target = if (std.mem.eql(u8, event.app.name, "same")) self.widget() else self.target;
                try ctx.requestFocus(target);
                ctx.consumeEvent();
            }
        }

        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const children = try ctx.arena.alloc(vxfw.SubSurface, 3);
            const child_ctx = ctx.withConstraints(.{}, .{ .width = 4, .height = 1 });
            children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = try self.first.draw(child_ctx) };
            children[1] = .{ .origin = .{ .row = 1, .col = 0 }, .surface = try self.second.draw(child_ctx) };
            children[2] = .{ .origin = .{ .row = 2, .col = 0 }, .surface = try self.inert.draw(child_ctx) };
            return .{ .size = ctx.max.size(), .widget = self.widget(), .buffer = &.{}, .children = children };
        }
    };
    var env = try testing.environ.createMap(testing.allocator);
    defer env.deinit();
    var tty_buffer: [128]u8 = undefined;
    var app = try App.init(testing.io, testing.allocator, &env, &tty_buffer);
    defer app.deinit();
    try app.vx.resize(testing.allocator, app.tty.writer(), .{ .cols = 4, .rows = 3, .x_pixel = 40, .y_pixel = 30 });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var cells = std.heap.ArenaAllocator.init(testing.allocator);
    defer cells.deinit();
    var loop: EventLoop = .init(testing.io, &app.tty, &app.vx);
    var first_buffer: [8]u8 = undefined;
    var second_buffer: [8]u8 = undefined;
    var first = vxfw.TextArea.init(&first_buffer);
    var second = vxfw.TextArea.init(&second_buffer);
    var inert: Inert = .{};
    var root: Root = .{ .first = &first, .second = &second, .inert = .{
        .userdata = &inert,
        .eventHandler = Inert.handle,
        .drawFn = Inert.draw,
    } };
    const widget = root.widget();
    var mouse = MouseHandler.init(widget);
    defer mouse.deinit(testing.allocator);
    var focus = FocusHandler.init(testing.allocator, widget);
    defer focus.deinit(testing.allocator);
    const initial_surface = try app.doLayout(widget, &arena, &cells);
    try focus.update(testing.allocator, initial_surface);
    try app.render(initial_surface, focus.focused_widget, &cells);
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty, .redraw = false };
    defer ctx.cmds.deinit(testing.allocator);

    // The initial root already has focus. Requesting it again is a no-op.
    root.target = widget;
    try loop.postEvent(.{ .app = .{ .name = "focus" } });
    try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
    try app.updateFocus(&ctx, &focus);
    try testing.expect(!ctx.redraw);

    const Case = struct {
        target: Widget,
        cursor_row: ?u16 = null,
        send_key: bool = false,
        second_text: []const u8 = "",
    };
    for ([_]Case{
        .{ .target = root.inert, .send_key = true },
        .{ .target = first.widget(), .cursor_row = 0 },
        .{ .target = second.widget(), .cursor_row = 1, .send_key = true, .second_text = "x" },
        .{ .target = widget, .second_text = "x" },
        .{ .target = second.widget(), .cursor_row = 1, .send_key = true, .second_text = "x" },
    }) |case| {
        root.target = case.target;
        if (case.target.eql(root.inert)) try loop.postEvent(.{ .app = .{ .name = "same" } });
        if (focus.focused_widget.eql(first.widget())) {
            // A local transaction makes TextArea consume its blur notification.
            _ = first.apply(.beginPaste);
        }
        try loop.postEvent(.{ .app = .{ .name = "focus" } });
        try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
        try app.updateFocus(&ctx, &focus);
        try testing.expect(ctx.redraw);

        ctx.redraw = false;
        _ = arena.reset(.free_all);
        const surface = try app.doLayout(widget, &arena, &cells);
        try focus.update(testing.allocator, surface);
        try app.render(surface, focus.focused_widget, &cells);
        try testing.expectEqual(case.cursor_row != null, app.vx.screen.cursor_vis);
        if (case.cursor_row) |row| try testing.expectEqual(row, app.vx.screen.cursor.row);
        if (case.send_key) try loop.postEvent(.{ .key_press = .{ .codepoint = 'x', .text = "x" } });
        try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
        try testing.expectEqualStrings("", first.text());
        try testing.expect(first.paste_state == null);
        try testing.expectEqualStrings(case.second_text, second.text());
        if (case.target.eql(root.inert)) try testing.expectEqual(@as(usize, 1), inert.keys);
        if (case.target.eql(second.widget())) second.bindings = .none;
        ctx.redraw = false;
    }
}

test "FocusHandler: a FlexColumn child below the last row keeps focus" {
    const top: vxfw.Text = .{ .text = "top" };
    const inner: vxfw.Text = .{ .text = "inner" };
    const border: vxfw.Border = .{ .child = inner.widget() };
    const column: vxfw.FlexColumn = .{ .children = &.{
        .{ .widget = top.widget(), .flex = 0 },
        .{ .widget = border.widget(), .flex = 0 },
    } };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);
    var cells = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer cells.deinit();
    var handler = FocusHandler.init(std.testing.allocator, column.widget());
    defer handler.deinit(std.testing.allocator);
    handler.focused_widget = inner.widget();
    for ([_]u16{ 5, 1, 0, 5 }) |height| {
        const surface = try column.draw(.{
            .arena = arena.allocator(),
            .cell_arena = cells.allocator(),
            .min = .{},
            .max = .{ .width = 10, .height = height },
            .cell_size = .{},
        });
        if (height <= 1) try std.testing.expectEqual(0, surface.children[1].surface.size.height);
        _ = cells.reset(.free_all);
        try handler.update(std.testing.allocator, surface);
        try std.testing.expect(handler.focused_widget.eql(inner.widget()));
    }
}

test "FocusHandler: removed focus falls back to root without calling the removed widget" {
    const testing = std.testing;
    const Record = struct {
        id: u8,
        phase: vxfw.EventContext.Phase,
        event: std.meta.Tag(vxfw.Event),
    };
    const TestWidget = struct {
        id: u8,
        events: *std.ArrayList(Record),

        fn widget(self: *@This()) Widget {
            return .{
                .userdata = self,
                .captureHandler = handle,
                .eventHandler = handle,
                .drawFn = draw,
            };
        }

        fn handle(userdata: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            try self.events.append(ctx.alloc, .{
                .id = self.id,
                .phase = ctx.phase,
                .event = std.meta.activeTag(event),
            });
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }
    };

    for ([_]bool{ false, true }) |different_surface_root| {
        var events: std.ArrayList(Record) = .empty;
        defer events.deinit(testing.allocator);
        var root: TestWidget = .{ .id = 0, .events = &events };
        var branch: TestWidget = .{ .id = 1, .events = &events };
        var leaf: TestWidget = .{ .id = 2, .events = &events };
        var sibling: TestWidget = .{ .id = 3, .events = &events };
        var children = [_]vxfw.SubSurface{
            .{ .origin = .{ .row = 0, .col = 0 }, .surface = .empty(sibling.widget()) },
            .{ .origin = .{ .row = 1, .col = 0 }, .surface = .empty(leaf.widget()) },
        };
        var surface: vxfw.Surface = .empty(if (different_surface_root) branch.widget() else root.widget());
        surface.children = &children;
        var handler = FocusHandler.init(testing.allocator, root.widget());
        defer handler.deinit(testing.allocator);
        var ctx: vxfw.EventContext = .{
            .io = testing.io,
            .alloc = testing.allocator,
            .phase = .capturing,
            .cmds = .empty,
            .consume_event = false,
            .redraw = false,
            .quit = false,
        };
        defer ctx.cmds.deinit(testing.allocator);

        try handler.focusWidget(&ctx, leaf.widget());
        events.clearRetainingCapacity();
        try handler.update(testing.allocator, surface);
        try testing.expectEqual(0, events.items.len);
        try testing.expect(handler.focused_widget.eql(leaf.widget()));

        // A present target retains capture/target/bubble order, including an implicit root.
        const key: vxfw.Event = .{ .key_press = .{ .codepoint = 'x' } };
        try handler.handleEvent(&ctx, key);
        const expected: []const Record = if (different_surface_root) &.{
            .{ .id = 0, .phase = .capturing, .event = .key_press },
            .{ .id = 1, .phase = .capturing, .event = .key_press },
            .{ .id = 2, .phase = .capturing, .event = .key_press },
            .{ .id = 2, .phase = .at_target, .event = .key_press },
            .{ .id = 1, .phase = .bubbling, .event = .key_press },
            .{ .id = 0, .phase = .bubbling, .event = .key_press },
        } else &.{
            .{ .id = 0, .phase = .capturing, .event = .key_press },
            .{ .id = 2, .phase = .capturing, .event = .key_press },
            .{ .id = 2, .phase = .at_target, .event = .key_press },
            .{ .id = 0, .phase = .bubbling, .event = .key_press },
        };
        try testing.expectEqualDeep(expected, @as([]const Record, events.items));
        events.clearRetainingCapacity();

        // Remove the focused leaf but keep its sibling. Reconciliation must be silent.
        surface.children = children[0..1];
        try handler.update(testing.allocator, surface);
        try testing.expectEqual(0, events.items.len);
        try testing.expectEqual(1, handler.path_to_focused.items.len);
        try testing.expect(handler.path_to_focused.items[0].eql(root.widget()));
        try testing.expect(handler.focused_widget.eql(root.widget()));

        try handler.handleEvent(&ctx, key);
        try testing.expectEqualDeep(@as([]const Record, &.{
            .{ .id = 0, .phase = .capturing, .event = .key_press },
            .{ .id = 0, .phase = .at_target, .event = .key_press },
        }), @as([]const Record, events.items));
        events.clearRetainingCapacity();

        // A later focus request must not send focus_out to the removed leaf.
        try handler.focusWidget(&ctx, sibling.widget());
        try testing.expect(handler.focused_widget.eql(sibling.widget()));
        try testing.expectEqualDeep(@as([]const Record, &.{
            .{ .id = 0, .phase = .at_target, .event = .focus_out },
            .{ .id = 3, .phase = .at_target, .event = .focus_in },
        }), @as([]const Record, events.items));
    }
}

test "event dispatch unlocks before handlers and yields a continuously replenished queue" {
    const testing = std.testing;
    const TestWidget = struct {
        loop: *EventLoop,
        keys: usize = 0,
        ticks: usize = 0,

        fn handle(userdata: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            switch (event) {
                .key_press => {
                    // Fail rather than deadlock if dispatch still holds the lock.
                    try testing.expect(self.loop.queue.mutex.tryLock());
                    self.loop.queue.mutex.unlock(testing.io);
                    self.keys += 1;
                    if (self.keys > 512) return error.UnboundedBatch;
                    try self.loop.postEvent(.{ .key_press = event.key_press });
                    ctx.redraw = true;
                },
                .tick => self.ticks += 1,
                else => {},
            }
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }
    };
    var app: App = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .tty = undefined,
        .vx = undefined,
        .timers = .empty,
        .wants_focus = null,
    };
    defer app.timers.deinit(testing.allocator);
    var loop: EventLoop = .init(testing.io, &app.tty, &app.vx);
    var test_widget: TestWidget = .{ .loop = &loop };
    const widget: Widget = .{
        .userdata = &test_widget,
        .eventHandler = TestWidget.handle,
        .drawFn = TestWidget.draw,
    };
    var mouse = MouseHandler.init(widget);
    defer mouse.deinit(testing.allocator);
    var focus = FocusHandler.init(testing.allocator, widget);
    defer focus.deinit(testing.allocator);
    try focus.path_to_focused.append(testing.allocator, widget);
    var ctx: vxfw.EventContext = .{
        .io = testing.io,
        .alloc = testing.allocator,
        .phase = .capturing,
        .cmds = .empty,
        .consume_event = false,
        .redraw = false,
        .quit = false,
    };
    defer ctx.cmds.deinit(testing.allocator);
    try loop.postEvent(.{ .key_press = .{ .codepoint = 'x' } });
    try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
    try testing.expectEqual(512, test_widget.keys);
    try testing.expect(ctx.redraw);
    try testing.expectEqual('x', (try loop.tryEvent()).?.key_press.codepoint);
    try app.timers.append(testing.allocator, .{
        .deadline = std.Io.Timestamp.now(testing.io, .awake).addDuration(.fromMilliseconds(-1)),
        .widget = widget,
    });
    try app.checkTimers(&ctx, app.timers.items.len);
    try testing.expectEqual(1, test_widget.ticks);
}

test "terminal EOF quits but other input errors and callback EOF propagate" {
    const testing = std.testing;
    var app: App = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .tty = undefined,
        .vx = undefined,
        .timers = .empty,
        .wants_focus = null,
    };
    defer app.timers.deinit(testing.allocator);
    var loop: EventLoop = .init(testing.io, &app.tty, &app.vx);
    const text: vxfw.Text = .{ .text = "" };
    var widget = text.widget();
    widget.eventHandler = struct {
        fn event(_: *anyopaque, _: *vxfw.EventContext, _: vxfw.Event) !void {
            return error.EndOfStream;
        }
    }.event;
    var mouse = MouseHandler.init(widget);
    defer mouse.deinit(testing.allocator);
    var focus = FocusHandler.init(testing.allocator, widget);
    defer focus.deinit(testing.allocator);
    try focus.path_to_focused.append(testing.allocator, widget);
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    loop.queue.close(error.EndOfStream);
    try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
    try testing.expect(ctx.quit);
    ctx.quit = false;
    loop.queue.reopen();
    loop.queue.close(error.InputOutput);
    try testing.expectError(error.InputOutput, app.dispatchEvents(&loop, &ctx, &mouse, &focus));
    try testing.expect(!ctx.quit);
    loop.queue.reopen();
    try loop.postEvent(.{ .key_press = .{ .codepoint = 'x' } });
    try testing.expectError(error.EndOfStream, app.dispatchEvents(&loop, &ctx, &mouse, &focus));
    try testing.expect(!ctx.quit);
}

test "timer consume does not leak to the next event" {
    const testing = std.testing;

    const TestWidget = struct {
        fn handle(_: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            if (event == .tick) ctx.consumeAndRedraw();
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }
    };

    var app: App = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .tty = undefined,
        .vx = undefined,
        .timers = .empty,
        .wants_focus = null,
    };
    defer app.timers.deinit(testing.allocator);

    var userdata: u8 = 0;
    const widget: vxfw.Widget = .{
        .userdata = &userdata,
        .eventHandler = TestWidget.handle,
        .drawFn = TestWidget.draw,
    };

    const now: std.Io.Timestamp = .now(testing.io, .awake);
    try app.timers.append(testing.allocator, .{
        .deadline = now.addDuration(.fromMilliseconds(-1)),
        .widget = widget,
    });

    var ctx: vxfw.EventContext = .{
        .io = testing.io,
        .alloc = testing.allocator,
        .phase = .capturing,
        .cmds = .empty,
        .consume_event = false,
        .redraw = false,
        .quit = false,
    };
    defer ctx.cmds.deinit(testing.allocator);

    try app.checkTimers(&ctx, app.timers.items.len);

    try testing.expect(ctx.redraw);
    try testing.expect(!ctx.consume_event);
    try testing.expectEqual(vxfw.EventContext.Phase.capturing, ctx.phase);
}

test "init releases the terminal when Vaxis fails to initialize" {
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    // The test terminal allocates from the testing allocator, which reports
    // it as a leak if init fails without releasing it.
    try std.testing.expectError(error.OutOfMemory, App.init(std.testing.io, failing.allocator(), &env, &.{}));
}

test "a surface drag handle owns delivery and cursor until release or cancellation" {
    const testing = std.testing;
    const Node = struct {
        block_press: bool = false,
        grabbed: std.ArrayList(vaxis.Mouse) = .empty,
        ordinary: usize = 0,

        fn widget(self: *@This()) Widget {
            return .{ .userdata = self, .captureHandler = capture, .eventHandler = event, .drawFn = draw };
        }

        fn capture(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.block_press and input == .mouse and input.mouse.type == .press) ctx.consumeEvent();
        }

        fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (input != .mouse) return;
            if (ctx.mouse_grabbed) {
                try testing.expectEqual(.at_target, ctx.phase);
                try self.grabbed.append(testing.allocator, input.mouse);
            } else {
                self.ordinary += 1;
            }
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }
    };
    var parent: Node = .{};
    var handle: Node = .{};
    defer handle.grabbed.deinit(testing.allocator);
    var sibling: Node = .{};
    const label: vxfw.Text = .{ .text = "│" };
    var decoration = [_]vxfw.SubSurface{.{ .origin = .{ .row = 0, .col = 0 }, .surface = .{
        .size = .{ .width = 1, .height = 2 },
        .widget = label.widget(),
        .buffer = &.{},
        .children = &.{},
    } }};
    var children = [_]vxfw.SubSurface{
        .{ .origin = .{ .row = 1, .col = 3 }, .surface = .{
            .size = .{ .width = 1, .height = 2 },
            .widget = handle.widget(),
            .buffer = &.{},
            .children = &decoration,
            .mouse_grab = .@"ew-resize",
        } },
        .{ .origin = .{ .row = 0, .col = 4 }, .surface = .{
            .size = .{ .width = 3, .height = 4 },
            .widget = sibling.widget(),
            .buffer = &.{},
            .children = &.{},
        } },
    };
    const frame: vxfw.Surface = .{ .size = .{ .width = 8, .height = 4 }, .widget = parent.widget(), .buffer = &.{}, .children = &children };
    var handler = MouseHandler.init(parent.widget());
    defer handler.deinit(testing.allocator);
    var app: App = .{ .io = testing.io, .allocator = testing.allocator, .tty = undefined, .vx = undefined, .timers = .empty, .wants_focus = null };
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    handler.commitFrame(frame);

    const press: vaxis.Mouse = .{ .col = 3, .row = 2, .type = .press, .button = .left, .mods = .{} };
    parent.block_press = true;
    try handler.handleMouse(&app, &ctx, press);
    try testing.expectEqual(.@"ew-resize", handler.shape());
    try testing.expectEqual(0, handle.grabbed.items.len);
    parent.block_press = false;
    resetEventState(&ctx);
    var modified = press;
    modified.mods.alt = true;
    try handler.handleMouse(&app, &ctx, modified);
    modified.mods = .{};
    modified.button = .right;
    try handler.handleMouse(&app, &ctx, modified);
    try testing.expectEqual(0, handle.grabbed.items.len);

    try handler.handleMouse(&app, &ctx, press);
    try testing.expectEqual(0, handle.grabbed.items[0].col);
    try testing.expectEqual(1, handle.grabbed.items[0].row);
    children[0].origin.col = 2;
    handler.commitFrame(frame);
    const across: vaxis.Mouse = .{ .col = 6, .row = 0, .type = .drag, .button = .left, .mods = .{} };
    try handler.handleMouse(&app, &ctx, across);
    try testing.expectEqual(4, handle.grabbed.items[1].col);
    try testing.expectEqual(-1, handle.grabbed.items[1].row);
    try testing.expectEqual(0, sibling.ordinary);
    try testing.expectEqual(.@"ew-resize", handler.shape());
    const release: vaxis.Mouse = .{ .col = -2, .row = -3, .type = .release, .button = .none, .mods = .{} };
    try handler.handleMouse(&app, &ctx, release);
    try testing.expectEqual(-4, handle.grabbed.items[2].col);
    try testing.expectEqual(-4, handle.grabbed.items[2].row);
    try testing.expectEqual(null, handler.shape());
    try testing.expect(!ctx.mouse_grabbed);
    try handler.handleMouse(&app, &ctx, across);
    try testing.expectEqual(1, sibling.ordinary);

    children[0].origin.col = 3;
    handler.commitFrame(frame);
    try handler.handleMouse(&app, &ctx, press);
    try handler.mouseExit(&app, &ctx);
    handler.commitFrame(frame);
    try testing.expectEqual(null, handler.shape());
    try handler.handleMouse(&app, &ctx, across);
    try testing.expectEqual(4, handle.grabbed.items.len);

    try handler.handleMouse(&app, &ctx, press);
    var removed = frame;
    removed.children = children[1..];
    handler.commitFrame(removed);
    try testing.expectEqual(null, handler.shape());
    try handler.handleMouse(&app, &ctx, release);
    try testing.expectEqual(5, handle.grabbed.items.len);

    handler.commitFrame(frame);
    try handler.handleMouse(&app, &ctx, press);
    children[0].surface.mouse_grab = null;
    handler.commitFrame(frame);
    try testing.expectEqual(null, handler.shape());
    try handler.handleMouse(&app, &ctx, across);
    try testing.expectEqual(6, handle.grabbed.items.len);

    children[0].surface.mouse_grab = .@"ew-resize";
    var child_target: Node = .{};
    defer child_target.grabbed.deinit(testing.allocator);
    decoration[0].surface.widget = child_target.widget();
    handler.commitFrame(frame);
    try handler.handleMouse(&app, &ctx, press);
    try testing.expectEqual(null, handler.shape());
    try testing.expectEqual(1, child_target.ordinary);
    try testing.expectEqual(6, handle.grabbed.items.len);

    decoration[0].surface.widget = label.widget();
    children[1].origin.col = 3;
    children[1].z_index = 1;
    children[1].surface.widget.eventHandler = null;
    children[1].surface.widget.captureHandler = null;
    handler.commitFrame(frame);
    try handler.handleMouse(&app, &ctx, press);
    try testing.expectEqual(null, handler.shape());
    try testing.expectEqual(6, handle.grabbed.items.len);
}

test "MouseHandler: negative coordinates leave the hovered widget" {
    const testing = std.testing;

    const TestWidget = struct {
        mouse_events: usize = 0,
        mouse_enters: usize = 0,
        mouse_leaves: usize = 0,

        fn handle(userdata: *anyopaque, _: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            switch (event) {
                .mouse => self.mouse_events += 1,
                .mouse_enter => self.mouse_enters += 1,
                .mouse_leave => self.mouse_leaves += 1,
                else => {},
            }
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }
    };
    var test_widget: TestWidget = .{};
    const widget: Widget = .{
        .userdata = &test_widget,
        .eventHandler = TestWidget.handle,
        .drawFn = TestWidget.draw,
    };
    const surface: vxfw.Surface = .{
        .size = .{ .width = 1, .height = 1 },
        .widget = widget,
        .buffer = &.{},
        .children = &.{},
    };
    var app: App = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .tty = undefined,
        .vx = undefined,
        .timers = .empty,
        .wants_focus = null,
    };
    defer app.timers.deinit(testing.allocator);
    var ctx: vxfw.EventContext = .{
        .io = testing.io,
        .alloc = testing.allocator,
        .phase = .capturing,
        .cmds = .empty,
        .consume_event = false,
        .redraw = false,
        .quit = false,
    };
    defer ctx.cmds.deinit(testing.allocator);
    var handler = MouseHandler.init(widget);
    handler.last_frame = surface;
    defer handler.deinit(testing.allocator);

    const on_screen_mouse: vaxis.Mouse = .{
        .row = 0,
        .col = 0,
        .button = .none,
        .mods = .{},
        .type = .motion,
    };
    try handler.handleMouse(&app, &ctx, on_screen_mouse);
    try testing.expectEqual(1, test_widget.mouse_events);
    try testing.expectEqual(1, test_widget.mouse_enters);
    try testing.expectEqual(0, test_widget.mouse_leaves);

    var negative_mouse = on_screen_mouse;
    negative_mouse.col = -1;
    handler.mouse = negative_mouse;
    try handler.updateMouse(&app, surface, &ctx);
    try testing.expectEqual(1, test_widget.mouse_events);
    try testing.expectEqual(1, test_widget.mouse_enters);
    try testing.expectEqual(1, test_widget.mouse_leaves);

    try handler.handleMouse(&app, &ctx, on_screen_mouse);
    negative_mouse.row = -1;
    negative_mouse.col = 0;
    try handler.handleMouse(&app, &ctx, negative_mouse);
    try testing.expectEqual(2, test_widget.mouse_events);
    try testing.expectEqual(2, test_widget.mouse_enters);
    try testing.expectEqual(2, test_widget.mouse_leaves);
}

test "App layout returns from zero width and zero height" {
    const Probe = struct {
        cells: vxfw.Size = .{},

        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.cells = ctx.cell_size;
            return vxfw.Surface.init(ctx.cell_arena, .{ .userdata = self, .drawFn = draw }, ctx.max.size());
        }
    };
    var app: App = undefined;
    // Layout reads only screen geometry; this test needs no terminal custody.
    app.vx.screen = .{ .width_pix = 800, .height_pix = 240 };
    var probe: Probe = .{};
    const widget: Widget = .{ .userdata = &probe, .drawFn = Probe.draw };
    for ([_]vxfw.Size{ .{ .width = 0, .height = 1 }, .{ .width = 1, .height = 0 } }) |empty| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var cell_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer cell_arena.deinit();
        app.vx.screen.width = empty.width;
        app.vx.screen.height = empty.height;
        const hidden = try app.doLayout(widget, &arena, &cell_arena);
        try std.testing.expectEqual(empty, hidden.size);
        try std.testing.expectEqual(@as(usize, 0), hidden.buffer.len);
        try std.testing.expectEqual(@as(u16, if (empty.width == 0) 0 else 800), probe.cells.width);
        try std.testing.expectEqual(@as(u16, if (empty.height == 0) 0 else 240), probe.cells.height);
        app.vx.screen.width = 80;
        app.vx.screen.height = 24;
        const visible = try app.doLayout(widget, &arena, &cell_arena);
        try std.testing.expectEqual(vxfw.Size{ .width = 80, .height = 24 }, visible.size);
        try std.testing.expectEqual(@as(usize, 1920), visible.buffer.len);
        try std.testing.expectEqual(vxfw.Size{ .width = 10, .height = 10 }, probe.cells);
    }
}

test "render frees cell buffers between frames and preserves mouse and focus dispatch" {
    const testing = std.testing;
    const Observed = struct {
        mouse_events: usize = 0,
        key_events: usize = 0,
        local: vxfw.Point = .{ .row = 0, .col = 0 },
    };
    const Child = struct {
        observed: *Observed,
        label: []const u8,

        fn widget(self: *@This()) Widget {
            return .{ .userdata = self, .drawFn = draw, .eventHandler = handle };
        }

        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), ctx.max.size());
            surface.writeCell(0, 0, .{ .char = .{ .grapheme = self.label[0..1] } });
            return surface;
        }

        fn handle(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            // Both the widget and its label belong to the metadata arena.
            try testing.expectEqualStrings("frame widget state", self.label);
            if (ctx.phase != .at_target) return;
            switch (event) {
                .mouse => |mouse| {
                    self.observed.mouse_events += 1;
                    self.observed.local = .{ .row = @intCast(mouse.row), .col = @intCast(mouse.col) };
                },
                .key_press => self.observed.key_events += 1,
                else => {},
            }
        }
    };
    const Root = struct {
        observed: *Observed,

        fn widget(self: *@This()) Widget {
            return .{ .userdata = self, .drawFn = draw };
        }

        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const child = try ctx.arena.create(Child);
            child.* = .{ .observed = self.observed, .label = try ctx.arena.dupe(u8, "frame widget state") };
            const children = try ctx.arena.alloc(vxfw.SubSurface, 1);
            children[0] = .{
                .origin = .{ .row = 1, .col = 2 },
                .surface = try child.widget().draw(ctx.withConstraints(.{}, .{ .width = 2, .height = 1 })),
            };
            return vxfw.Surface.initWithChildren(ctx.cell_arena, self.widget(), ctx.max.size(), children);
        }
    };
    var env = try testing.environ.createMap(testing.allocator);
    defer env.deinit();
    var tty_buffer: [128]u8 = undefined;
    var app = try App.init(testing.io, testing.allocator, &env, &tty_buffer);
    defer app.deinit();
    try app.vx.resize(testing.allocator, app.tty.writer(), .{ .cols = 5, .rows = 3, .x_pixel = 50, .y_pixel = 30 });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var cell_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer cell_arena.deinit();
    var observed: Observed = .{};
    var root: Root = .{ .observed = &observed };
    var ctx: vxfw.EventContext = .{
        .io = testing.io,
        .alloc = testing.allocator,
        .phase = .capturing,
        .cmds = .empty,
        .consume_event = false,
        .redraw = false,
        .quit = false,
    };
    defer ctx.cmds.deinit(testing.allocator);

    for (0..2) |frame| {
        // No cell allocations from the previous frame may survive until layout.
        try testing.expectEqual(@as(usize, 0), cell_arena.queryCapacity());
        _ = arena.reset(.free_all);
        const surface = try app.doLayout(root.widget(), &arena, &cell_arena);
        try testing.expect(cell_arena.queryCapacity() > 0);
        var mouse = MouseHandler.init(root.widget());
        defer mouse.deinit(testing.allocator);
        mouse.last_frame = surface;
        var focus = FocusHandler.init(testing.allocator, root.widget());
        defer focus.deinit(testing.allocator);
        focus.focused_widget = surface.children[0].surface.widget;
        try focus.update(testing.allocator, surface);

        // This is the same render path used by App.run, not a manual reset.
        try app.render(surface, focus.focused_widget, &cell_arena);
        try testing.expectEqual(@as(usize, 0), cell_arena.queryCapacity());
        try testing.expect(arena.queryCapacity() > 0);
        try testing.expectEqualStrings("f", app.vx.screen.readCell(2, 1).?.char.grapheme);
        try mouse.handleMouse(&app, &ctx, .{ .row = 1, .col = 3, .button = .none, .mods = .{}, .type = .motion });
        try testing.expectEqual(frame + 1, observed.mouse_events);
        try testing.expectEqual(vxfw.Point{ .row = 0, .col = 1 }, observed.local);
        try focus.handleEvent(&ctx, .{ .key_press = .{ .codepoint = 'x' } });
        try testing.expectEqual(frame + 1, observed.key_events);
    }
}

test {
    std.testing.refAllDecls(@This());
}

test "SUI-128 OSC 5522 transport delivers copied frames only to the current App root" {
    const testing = std.testing;
    const Observe = struct {
        generation: u64 = 38,
        deliveries: usize = 0,

        fn target(root_widget: Widget) ?u64 {
            const self: *const @This() = @ptrCast(@alignCast(root_widget.userdata));
            return self.generation;
        }

        fn root(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try testing.expectEqual(vxfw.EventContext.Phase.at_target, ctx.phase);
            if (event != .clipboard_read) return error.UnexpectedRootEvent;
            const result = event.clipboard_read;
            try testing.expectEqual(self.generation, result.generation);
            try testing.expectEqualStrings("copied packet", result.outcome.text);
            self.deliveries += 1;
        }

        fn child(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .focus_out, .focus_in => {},
                .key_press => self.generation += 1,
                else => return error.UnexpectedChildEvent,
            }
            ctx.consumeEvent();
        }

        fn drawChild(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }
    };
    const choices: []const vxfw.clipboard.Choice = &.{.{ .read = .{ .mime = "text/plain", .max_bytes = 32 } }};
    const Scenario = enum { current, current_during_paste_drain, destination_changed, window_blurred };
    for (std.enums.values(Scenario)) |scenario| {
        var observed: Observe = .{};
        const root: Widget = .{ .userdata = &observed, .eventHandler = Observe.root, .drawFn = Observe.draw };
        const child: Widget = .{ .userdata = &observed, .eventHandler = Observe.child, .drawFn = Observe.drawChild };
        var mouse = MouseHandler.init(root);
        defer mouse.deinit(testing.allocator);
        var focus = FocusHandler.init(testing.allocator, root);
        defer focus.deinit(testing.allocator);
        focus.focused_widget = child;
        try focus.path_to_focused.appendSlice(testing.allocator, &.{ root, child });
        var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
        defer ctx.cmds.deinit(testing.allocator);
        var output: [128]u8 = undefined;
        var state: Clipboard = .init(.{ .currentTarget = Observe.target, .choices = choices, .idle_timeout = .fromSeconds(5) });
        state.window_focused = true;
        var app: App = .{
            .io = testing.io,
            .allocator = testing.allocator,
            .tty = try .init(testing.io, &output),
            .vx = undefined,
            .timers = .empty,
            .wants_focus = null,
            .clipboard = state,
        };
        defer app.tty.deinit();
        defer app.clipboard.?.transaction.deinit(testing.allocator);
        if (scenario == .current_during_paste_drain) app.paste_focus = .draining;
        var loop: EventLoop = .init(testing.io, &app.tty, &app.vx);
        defer app.discardEvents(&loop);
        var osc: vaxis.Parser.Osc5522 = .{};
        var parser: vaxis.Parser = .{ .osc_5522 = &osc };
        var cache: vaxis.GraphemeCache = .{};
        for ([_][]const u8{
            "\x1b[?5522;2$y",
            "\x1b]5522;type=read:status=OK:pw=dG9rZW4=\x07",
            "\x1b]5522;type=read:status=DATA:mime=Lg==;dGV4dC9wbGFpbg==\x07",
            "\x1b]5522;type=read:status=DONE\x07",
            "\x1b]5522;type=read:status=OK:id=1\x07",
            "\x1b]5522;type=read:status=DATA:id=1:mime=dGV4dC9wbGFpbg==;Y29waWVkIHBhY2tldA==\x07",
        }) |input| {
            const event = (try parser.parse(input, null)).event.?;
            try vaxis.loop.handleEventGeneric(&loop, &app.vx, &cache, InputEvent, event, testing.allocator);
        }
        switch (scenario) {
            .current, .current_during_paste_drain => {},
            .destination_changed => try loop.postEvent(.{ .key_press = .{ .codepoint = 'x' } }),
            .window_blurred => {
                try loop.postEvent(.focus_out);
                try loop.postEvent(.focus_in);
            },
        }
        const done = (try parser.parse("\x1b]5522;type=read:status=DONE:id=1\x07", null)).event.?;
        try vaxis.loop.handleEventGeneric(&loop, &app.vx, &cache, InputEvent, done, testing.allocator);
        try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
        try testing.expectEqual(@as(usize, @intFromBool(scenario == .current or scenario == .current_during_paste_drain)), observed.deliveries);
        try testing.expect(!app.clipboard.?.transaction.pending());
        try testing.expect(app.clipboard_mode);
        try app.setClipboardMode(false);
        if (@import("builtin").os.tag == .linux) {
            const enable = "\x1b[?5522h";
            const disable = "\x1b[?5522l";
            const writes = app.tty.tty_writer.written();
            try testing.expect(std.mem.startsWith(u8, writes, enable));
            try testing.expect(std.mem.endsWith(u8, writes, disable));
            try testing.expectEqual(@as(usize, if (scenario == .window_blurred) 2 else 1), std.mem.count(u8, writes, disable));
        }
    }
}

test "SUI-147 OSC 5522 clipboard expiry follows the latest frame deadline" {
    const testing = std.testing;
    const Observe = struct {
        var time: i96 = 0;
        starts: usize = 0,
        expired: usize = 0,

        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (clock != .awake) return testing.io.vtable.now(userdata, clock);
            return .fromNanoseconds(time);
        }

        fn target(_: Widget) ?u64 {
            return 17;
        }

        fn handle(raw: *anyopaque, _: *vxfw.EventContext, event: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const read = event.clipboard_read;
            try testing.expectEqual(@as(u64, 17), read.generation);
            switch (read.outcome) {
                .text => |bytes| {
                    try testing.expectEqualStrings("x", bytes);
                    self.starts += 1;
                },
                .failure => |failure| {
                    try testing.expectEqual(.timed_out, failure);
                    self.expired += 1;
                },
                else => return error.UnexpectedClipboardResult,
            }
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.now = Observe.now;
    var io = testing.io;
    io.vtable = &vtable;
    const choices: []const vxfw.clipboard.Choice = &.{.{ .read = .{ .mime = "text/plain", .max_bytes = 8 } }};
    for ([_]i64{ 750, 5000 }) |idle_ms| {
        for ([_]i96{ -1, 0, 1 }) |offset| {
            var observed: Observe = .{};
            const root: Widget = .{ .userdata = &observed, .eventHandler = Observe.handle, .drawFn = Observe.draw };
            var ctx: vxfw.EventContext = .{ .io = io, .alloc = testing.allocator, .cmds = .empty };
            defer ctx.cmds.deinit(testing.allocator);
            var output: [128]u8 = undefined;
            var state: Clipboard = .init(.{ .currentTarget = Observe.target, .choices = choices, .idle_timeout = .fromMilliseconds(idle_ms) });
            state.window_focused = true;
            state.supported = true;
            var app: App = .{
                .io = io,
                .allocator = testing.allocator,
                .tty = try .init(io, &output),
                .vx = undefined,
                .timers = .empty,
                .wants_focus = null,
                .clipboard = state,
            };
            defer app.tty.deinit();
            defer app.clipboard.?.transaction.deinit(testing.allocator);
            Observe.time = 100 * std.time.ns_per_s;
            for ([_][]const u8{
                "type=read:status=OK:pw=dG9rZW4=",
                "type=read:status=DATA:mime=Lg==;dGV4dC9wbGFpbg==",
                "type=read:status=DONE",
                "type=read:status=OK:id=1",
            }) |frame| {
                Observe.time += 100 * std.time.ns_per_ms;
                try app.clipboardFrame(&ctx, root, frame);
            }
            const expires_at = Observe.time + idle_ms * std.time.ns_per_ms;
            try testing.expectEqual(std.Io.Timeout{ .deadline = .{ .raw = .fromNanoseconds(expires_at), .clock = .awake } }, app.waitTimeout(null));
            try testing.expectEqual(std.Io.Timeout{ .deadline = .{ .raw = .fromNanoseconds(expires_at - 1), .clock = .awake } }, app.waitTimeout(.fromNanoseconds(expires_at - 1)));
            Observe.time += idle_ms * std.time.ns_per_ms + offset;
            try app.expireClipboard(&ctx, root);
            try testing.expectEqual(@as(usize, @intFromBool(offset >= 0)), observed.expired);
            try app.clipboardFrame(&ctx, root, "type=read:status=DATA:id=1:mime=dGV4dC9wbGFpbg==;eA==");
            try app.clipboardFrame(&ctx, root, "type=read:status=DONE:id=1");
            try testing.expectEqual(@as(usize, @intFromBool(offset < 0)), observed.starts);
            try testing.expectEqual(std.Io.Timeout.none, app.waitTimeout(null));
            Observe.time += 6 * std.time.ns_per_s;
            try app.expireClipboard(&ctx, root);
            try testing.expectEqual(@as(usize, @intFromBool(offset >= 0)), observed.expired);
        }
    }
}

test "OSC 5522 clipboard settles unclaimed buffers when the receiver returns an error" {
    const testing = std.testing;
    const Receiver = struct {
        adopt: bool,
        adopted: ?[]u8 = null,

        fn target(_: Widget) ?u64 {
            return 1;
        }

        fn handle(raw: *anyopaque, _: *vxfw.EventContext, event: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const result = event.clipboard_read;
            if (self.adopt) {
                self.adopted = result.takeBinary() orelse return error.MissingImage;
                try testing.expectEqual(null, result.takeBinary());
            }
            return error.HandlerFailed;
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }
    };
    for ([_]bool{ false, true }) |adopt| {
        var receiver: Receiver = .{ .adopt = adopt };
        defer if (receiver.adopted) |bytes| testing.allocator.free(bytes);
        const root: Widget = .{ .userdata = &receiver, .eventHandler = Receiver.handle, .drawFn = Receiver.draw };
        var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
        defer ctx.cmds.deinit(testing.allocator);
        var state: Clipboard = .init(.{ .currentTarget = Receiver.target, .choices = &.{}, .idle_timeout = .fromSeconds(5) });
        state.window_focused = true;
        state.supported = true;
        var app: App = .{
            .io = testing.io,
            .allocator = testing.allocator,
            .tty = undefined,
            .vx = undefined,
            .timers = .empty,
            .wants_focus = null,
            .clipboard_mode = true,
            .clipboard = state,
        };
        const bytes = try testing.allocator.dupe(u8, "image");
        try testing.expectError(error.HandlerFailed, app.deliverClipboard(&ctx, root, .{
            .generation = 1,
            .outcome = .{ .binary = .{ .mime = "image/png", .bytes = bytes } },
        }));
        if (adopt) try testing.expectEqualStrings("image", receiver.adopted.?);
    }
}

test "wakeable run coalesces notifications, services timers, and draws at the pending deadline" {
    const testing = std.testing;
    const Probe = struct {
        threadlocal var current: ?*@This() = null;
        signal: Wake = .{},
        clock: std.Io.Timestamp = .zero,
        initialized: bool = false,
        callbacks: usize = 0,
        draws: usize = 0,
        initial_ticks: usize = 0,
        ticks: usize = 0,
        start_reader: std.Io.Event = .unset,
        outcome: ?u8 = null,
        io: std.Io,

        fn widget(self: *@This()) Widget {
            return .{ .userdata = self, .drawFn = draw, .eventHandler = event };
        }

        fn event(raw: *anyopaque, _: *vxfw.EventContext, ev: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (ev) {
                .init => self.initialized = true,
                .tick => if (self.clock.nanoseconds == 0) {
                    self.initial_ticks += 1;
                } else {
                    try testing.expectEqual(5, self.clock.toMilliseconds());
                    self.ticks += 1;
                },
                else => {},
            }
        }

        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.draws += 1;
            if (self.draws == 1) self.signal.notify(self.io);
            return vxfw.Surface.init(ctx.cell_arena, self.widget(), ctx.max.size());
        }

        fn callback(raw: *anyopaque, ctx: *vxfw.EventContext) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try testing.expect(current == self and self.initialized);
            try testing.expectEqual(.at_target, ctx.phase);
            try testing.expect(!ctx.consume_event);
            self.callbacks += 1;
            switch (self.callbacks) {
                1 => {
                    try testing.expectEqual(0, self.draws);
                    try testing.expectEqual(512, self.initial_ticks);
                    try ctx.tick(5, self.widget());
                    ctx.consumeAndRedraw();
                },
                2 => {
                    try testing.expectEqual(1, self.draws);
                    try testing.expectEqual(513, self.initial_ticks);
                    ctx.redraw = true;
                },
                3 => {
                    try testing.expectEqual(2, self.draws);
                    try testing.expectEqual(1, self.ticks);
                    try testing.expectEqual(20, self.clock.toMilliseconds());
                    try testing.expectEqual(@as(?u8, 42), self.outcome);
                    ctx.quit = true;
                },
                else => return error.UnexpectedWake,
            }
        }

        fn reader(self: *@This()) void {
            self.start_reader.waitUncancelable(testing.io);
            self.outcome = 42;
            self.signal.notify(self.io);
        }

        fn now(data: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (current) |self| if (clock == .awake) return self.clock;
            return testing.io.vtable.now(data, clock);
        }

        // Advance only the application wait. At idle, release a real reader
        // exactly at the park boundary, independent of OS thread scheduling.
        fn wait(data: ?*anyopaque, ptr: *const u32, expected: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
            if (current) |self| if (ptr == @as(*const u32, @ptrCast(&self.signal.activity))) {
                switch (timeout) {
                    .deadline => |deadline| {
                        if (deadline.clock != .awake or deadline.raw.nanoseconds <= self.clock.nanoseconds)
                            return error.Canceled;
                        self.clock = deadline.raw;
                    },
                    .none => {
                        if (self.draws != 2 or self.callbacks != 2 or self.ticks != 1) return error.Canceled;
                        self.start_reader.set(testing.io);
                        return testing.io.vtable.futexWait(data, ptr, expected, timeout);
                    },
                    .duration => return error.Canceled,
                }
                return;
            };
            return testing.io.vtable.futexWait(data, ptr, expected, timeout);
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.now = Probe.now;
    vtable.futexWait = Probe.wait;
    var probe: Probe = .{ .io = .{ .vtable = &vtable, .userdata = testing.io.userdata } };
    Probe.current = &probe;
    defer Probe.current = null;
    const worker = try std.Thread.spawn(.{}, Probe.reader, .{&probe});
    defer {
        probe.start_reader.set(testing.io);
        worker.join();
    }
    var env = try testing.environ.createMap(testing.allocator);
    defer env.deinit();
    var buffer: [256]u8 = undefined;
    {
        var app = try App.init(probe.io, testing.allocator, &env, &buffer);
        defer app.deinit();
        app.vx.query_futex.store(1, .release);
        try app.timers.appendNTimes(testing.allocator, .{ .widget = probe.widget(), .deadline = .zero }, 513);
        probe.signal.notify(probe.io);
        probe.signal.notify(probe.io);
        try app.run(probe.widget(), .{ .framerate = 50, .wake = .{
            .signal = &probe.signal,
            .userdata = &probe,
            .callback = Probe.callback,
        } });
    }
    probe.signal.notify(probe.io);
    try testing.expectEqual(3, probe.callbacks);
}

const PasteFocusProbe = struct {
    const Node = struct {
        request: ?Widget = null,
        on_focus: ?Widget = null,
        consume_start: bool = false,
        fail_end: bool = false,
        starts: usize = 0,
        ends: usize = 0,
        shortcuts: usize = 0,
        releases: usize = 0,
        keys: usize = 0,
        last_key: u21 = 0,

        fn widget(self: *@This()) Widget {
            return .{ .userdata = self, .captureHandler = capture, .eventHandler = handle, .drawFn = draw };
        }
        fn capture(raw: *anyopaque, ctx: *vxfw.EventContext, ev: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (ev) {
                .paste_start => {
                    self.starts += 1;
                    if (self.consume_start) ctx.consumeEvent();
                },
                .paste_end => {
                    self.ends += 1;
                    if (self.fail_end) return error.RootEndFailed;
                },
                .key_press => |key| if (key.mods.ctrl) {
                    self.shortcuts += 1;
                },
                .key_release => self.releases += 1,
                else => {},
            }
        }
        fn handle(raw: *anyopaque, ctx: *vxfw.EventContext, ev: vxfw.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (ev) {
                .focus_in => if (self.on_focus) |child| try ctx.requestFocus(child),
                .app => if (self.request) |next| {
                    try ctx.requestFocus(next);
                    ctx.consumeEvent();
                },
                .key_press => |key| if (ctx.phase == .at_target) {
                    self.keys += 1;
                    self.last_key = key.codepoint;
                },
                else => {},
            }
        }
        fn draw(raw: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .empty(self.widget());
        }
    };
};

test "paste focus custody: paste and the next key follow committed focus before the frame deadline" {
    const testing = std.testing;
    const Outcome = enum { shown, delegated, removed, redirected, wake_pending, wake_active };
    for (std.enums.values(Outcome)) |outcome| {
        errdefer std.debug.print("pending focus: {s}\n", .{@tagName(outcome)});
        var app: App = .{ .io = testing.io, .allocator = testing.allocator, .tty = undefined, .vx = undefined, .timers = .empty, .wants_focus = null };
        var root: PasteFocusProbe.Node = .{};
        var editor: PasteFocusProbe.Node = .{};
        var sibling: PasteFocusProbe.Node = .{};
        var focus = FocusHandler.init(testing.allocator, root.widget());
        defer focus.deinit(testing.allocator);
        var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
        defer ctx.cmds.deinit(testing.allocator);
        var surface: vxfw.Surface = .empty(root.widget());
        var children = [_]vxfw.SubSurface{
            .{ .origin = .{ .row = 0, .col = 0 }, .surface = .empty(editor.widget()) },
            .{ .origin = .{ .row = 1, .col = 0 }, .surface = .empty(sibling.widget()) },
        };
        if (outcome != .removed) surface.children = &children;
        if (outcome == .wake_active) try focus.focusWidget(&ctx, editor.widget());
        try app.updateFocusPath(&focus, surface);
        var mouse = MouseHandler.init(root.widget());
        defer mouse.deinit(testing.allocator);
        var loop: EventLoop = .init(testing.io, &app.tty, &app.vx);
        defer app.discardEvents(&loop);
        var container: PasteFocusProbe.Node = .{ .on_focus = editor.widget() };
        if (outcome != .wake_active) {
            try ctx.requestFocus(if (outcome == .delegated) container.widget() else editor.widget());
            try app.handleCommand(&ctx.cmds);
        }
        try loop.postEvent(.paste_start);
        try loop.postEvent(.{ .key_press = .{ .codepoint = 'a' } });
        try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
        const switched = outcome == .wake_pending or outcome == .wake_active;
        if (switched) {
            try ctx.requestFocus(sibling.widget());
            try app.handleCommand(&ctx.cmds);
        }
        try app.updateFocus(&ctx, &focus);
        const now: std.Io.Timestamp = .fromNanoseconds(1);
        const deadline: std.Io.Timestamp = .fromNanoseconds(2);
        try testing.expect(ctx.redraw and focus.frameDue(app.paste_focus, now, deadline));
        try app.updateFocusPath(&focus, surface);
        try testing.expect(!focus.frameDue(app.paste_focus, now, deadline));
        if (outcome == .redirected) {
            try ctx.requestFocus(root.widget());
            try app.handleCommand(&ctx.cmds);
        }
        try loop.postEvent(.{ .key_press = .{ .codepoint = 'b' } });
        try loop.postEvent(.paste_end);
        try loop.postEvent(.{ .key_press = .{ .codepoint = 'z' } });
        try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
        try app.updateFocus(&ctx, &focus);
        if (focus.frameDue(app.paste_focus, now, deadline)) try app.updateFocusPath(&focus, surface);
        try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
        const complete = outcome == .shown or outcome == .delegated;
        const claimed = complete or outcome == .wake_active;
        try testing.expectEqual(@intFromBool(claimed), root.starts);
        try testing.expectEqual(root.starts, root.ends);
        try testing.expectEqual(root.starts, editor.starts);
        try testing.expectEqual(@intFromBool(complete), editor.ends);
        try testing.expectEqual(if (complete) @as(usize, 3) else @intFromBool(claimed), editor.keys);
        try testing.expectEqual(0, sibling.starts);
        try testing.expectEqual(0, sibling.ends);
        try testing.expectEqual(@intFromBool(switched), sibling.keys);
        try testing.expectEqual(@intFromBool(outcome == .removed or outcome == .redirected), root.keys);
        const receiver = if (complete) &editor else if (switched) &sibling else &root;
        try testing.expectEqual('z', receiver.last_key);
    }
}

test "paste focus custody: committed focus and window blur drain until the end marker" {
    const testing = std.testing;
    const Case = enum { unchanged, same_focus, new_focus, blur, missing_after_frame };
    for ([_]Case{ .blur, .unchanged, .same_focus, .new_focus, .missing_after_frame }) |case| {
        for ([_]bool{ false, true }) |consume_start| {
            var app: App = .{ .io = testing.io, .allocator = testing.allocator, .tty = undefined, .vx = undefined, .timers = .empty, .wants_focus = null };
            var root: PasteFocusProbe.Node = .{ .consume_start = consume_start };
            var first: PasteFocusProbe.Node = .{};
            var second: PasteFocusProbe.Node = .{};
            var children = [_]vxfw.SubSurface{
                .{ .origin = .{ .row = 0, .col = 0 }, .surface = .empty(first.widget()) },
                .{ .origin = .{ .row = 1, .col = 0 }, .surface = .empty(second.widget()) },
            };
            var surface: vxfw.Surface = .empty(root.widget());
            surface.children = &children;
            var focus = FocusHandler.init(testing.allocator, root.widget());
            defer focus.deinit(testing.allocator);
            var mouse = MouseHandler.init(root.widget());
            defer mouse.deinit(testing.allocator);
            var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
            defer ctx.cmds.deinit(testing.allocator);
            try focus.focusWidget(&ctx, first.widget());
            try focus.update(testing.allocator, surface);
            var loop: EventLoop = .init(testing.io, &app.tty, &app.vx);
            try loop.postEvent(.paste_start);
            try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
            if (case == .same_focus or case == .new_focus) {
                root.request = if (case == .same_focus) first.widget() else second.widget();
                try loop.postEvent(.{ .app = .{ .name = "focus" } });
                try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
                try app.updateFocus(&ctx, &focus);
                try focus.update(testing.allocator, surface);
            }
            if (case == .blur) {
                try loop.postEvent(.focus_out);
                try loop.postEvent(.focus_in);
                try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
            }
            if (case == .missing_after_frame) {
                surface.children = children[1..];
                try app.updateFocusPath(&focus, surface);
            }
            const draining = case == .new_focus or case == .blur or case == .missing_after_frame;
            try loop.postEvent(.{ .key_press = .{ .codepoint = if (draining) 'c' else 'p', .mods = if (draining) .{ .ctrl = true } else .{} } });
            try loop.postEvent(.{ .key_release = .{ .codepoint = 'r' } });
            try loop.postEvent(.paste_end);
            try loop.postEvent(.{ .key_press = .{ .codepoint = 'x', .text = "x" } });
            try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
            try testing.expectEqual(@as(usize, 1), root.starts);
            try testing.expectEqual(@as(usize, 1), root.ends);
            try testing.expectEqual(@as(usize, if (consume_start) 0 else 1), first.starts);
            try testing.expectEqual(@as(usize, if (draining) 0 else 1), first.ends);
            try testing.expectEqual(@as(usize, 0), second.ends);
            try testing.expectEqual(@as(usize, 0), root.shortcuts);
            try testing.expectEqual(@as(usize, if (draining) 0 else 1), root.releases);
            try testing.expectEqual(@as(usize, if (case == .unchanged or case == .same_focus) 2 else if (case == .blur) 1 else 0), first.keys);
            try testing.expectEqual(@as(usize, if (case == .new_focus) 1 else 0), second.keys);
            if (case == .new_focus) try testing.expectEqual(@as(u21, 'x'), second.last_key) else if (case != .missing_after_frame) try testing.expectEqual(@as(u21, 'x'), first.last_key);
        }
    }
}

test "paste replay yields at the event budget and drains the pending suffix before the next key" {
    const testing = std.testing;
    var app: App = .{ .io = testing.io, .allocator = testing.allocator, .tty = undefined, .vx = undefined, .timers = .empty, .wants_focus = null };
    var root: PasteFocusProbe.Node = .{};
    var second: PasteFocusProbe.Node = .{};
    var focus = FocusHandler.init(testing.allocator, root.widget());
    defer focus.deinit(testing.allocator);
    try focus.update(testing.allocator, .empty(root.widget()));
    var mouse = MouseHandler.init(root.widget());
    defer mouse.deinit(testing.allocator);
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    var loop: EventLoop = .init(testing.io, &app.tty, &app.vx);
    defer app.discardEvents(&loop);
    try loop.postEvent(.paste_start);
    const chunk = try testing.allocator.alloc(u8, 1024);
    @memset(chunk, 'p');
    try loop.postEvent(.{ .paste_chunk = chunk });
    try loop.postEvent(.paste_end);
    try loop.postEvent(.{ .key_press = .{ .codepoint = 'z', .text = "z" } });
    try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
    try testing.expectEqual(loop.queue.buf.len - 1, root.keys);
    try ctx.requestFocus(second.widget());
    try app.handleCommand(&ctx.cmds);
    try app.updateFocus(&ctx, &focus);
    var surface: vxfw.Surface = .empty(root.widget());
    var children = [_]vxfw.SubSurface{.{ .origin = .{ .row = 0, .col = 0 }, .surface = .empty(second.widget()) }};
    surface.children = &children;
    try focus.update(testing.allocator, surface);
    try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
    try testing.expectEqual(1, root.ends);
    try testing.expectEqual(1, second.keys);
    try testing.expectEqual('z', second.last_key);
}

test "paste focus custody: root end callback errors propagate while draining" {
    const testing = std.testing;
    var app: App = .{ .io = testing.io, .allocator = testing.allocator, .tty = undefined, .vx = undefined, .timers = .empty, .wants_focus = null, .paste_focus = .draining };
    var root: PasteFocusProbe.Node = .{ .fail_end = true };
    const widget = root.widget();
    var focus = FocusHandler.init(testing.allocator, widget);
    defer focus.deinit(testing.allocator);
    try focus.path_to_focused.append(testing.allocator, widget);
    var mouse = MouseHandler.init(widget);
    defer mouse.deinit(testing.allocator);
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    var loop: EventLoop = .init(testing.io, &app.tty, &app.vx);
    try loop.postEvent(.paste_end);
    try testing.expectError(error.RootEndFailed, app.dispatchEvents(&loop, &ctx, &mouse, &focus));
    try testing.expectEqual(@as(usize, 1), root.ends);
}
