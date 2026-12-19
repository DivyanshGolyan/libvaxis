const std = @import("std");
const vxfw = @import("vaxis").vxfw;

const Model = struct {
    input: *std.Io.Reader,
    output: *std.Io.Writer,
    check_termios: bool = false,
    clipboard_ready: bool = false,
    paste_probe: bool = false,
    keys: usize = 0,
    batch: bool,
    editor_storage: [16384]u8 = undefined,
    editor: vxfw.TextArea = undefined,

    fn widget(self: *Model) vxfw.Widget {
        return .{ .userdata = self, .captureHandler = if (self.paste_probe) capture else null, .eventHandler = handleEvent, .drawFn = draw };
    }

    fn capture(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) !void {
        const self: *Model = @ptrCast(@alignCast(ptr));
        switch (event) {
            .paste_start => {
                ctx.batch_paste = self.batch;
                std.debug.print("fixture:paste-start\n", .{});
            },
            .paste_end => {
                std.debug.print("fixture:paste-keys:{d}\n", .{self.keys});
                std.debug.print("fixture:paste-end:{s}\n", .{self.editor.text()});
            },
            .focus_out => std.debug.print("fixture:paste-blur\n", .{}),
            .key_press => |key| {
                self.keys += 1;
                if (key.mods.ctrl and key.codepoint == 'c') std.debug.print("fixture:paste-shortcut\n", .{});
                if (key.matches('q', .{})) {
                    self.check_termios = true;
                    ctx.quit = true;
                    ctx.consumeEvent();
                }
            },
            else => {},
        }
    }

    fn handleEvent(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) !void {
        const self: *Model = @ptrCast(@alignCast(ptr));
        switch (event) {
            .init => {
                if (self.paste_probe) try ctx.requestFocus(self.editor.widget());
                std.debug.print("fixture:ready\n", .{});
            },
            .key_press => |key| {
                if (key.matches('q', .{})) {
                    self.check_termios = true;
                    ctx.quit = true;
                }
                if (key.matches('c', .{})) self.clipboard_ready = true;
                if (key.matches('w', .{}) or key.matches('e', .{}) or key.matches('d', .{}) or key.matches('i', .{}) or key.matches('o', .{}) or key.matches('x', .{})) {
                    std.debug.print("fixture:in-handler\n", .{});
                    // The driver closes the master before releasing this callback.
                    if (try self.input.takeByte() != 'g') return error.BadTestHandshake;
                    if (key.matches('e', .{})) {
                        self.output.writeAll("x") catch return error.WriteFailed;
                        self.output.flush() catch return error.WriteFailed;
                        return error.ExpectedWriteFailure;
                    }
                    if (key.matches('d', .{})) return error.TerminalDisconnected;
                    if (key.matches('i', .{})) return error.InputOutput;
                    if (key.matches('o', .{})) return error.EndOfStream;
                    if (key.matches('x', .{})) {
                        ctx.quit = true;
                        return;
                    }
                    self.clipboard_ready = true;
                }
            },
            else => {},
        }
    }

    fn clipboardTarget(root: vxfw.Widget) ?u64 {
        const self: *const Model = @ptrCast(@alignCast(root.userdata));
        return if (self.clipboard_ready) 1 else null;
    }

    fn wake(_: *anyopaque, _: *vxfw.EventContext) !void {
        std.debug.print("fixture:wake\n", .{});
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Model = @ptrCast(@alignCast(ptr));
        if (self.paste_probe) {
            const children = try ctx.arena.alloc(vxfw.SubSurface, 1);
            children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = try self.editor.widget().draw(ctx) };
            return vxfw.Surface.initWithChildren(ctx.cell_arena, self.widget(), ctx.max.size(), children);
        }
        return .{ .size = ctx.max.size(), .widget = self.widget(), .buffer = &.{}, .children = &.{} };
    }
};

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer if (gpa.deinit() == .leak) @panic("App leaked memory");
    var tty_buffer: [1024]u8 = undefined;
    var app: vxfw.App = try .init(init.io, gpa.allocator(), init.environ_map, &tty_buffer);
    var pipe_buffer: [16]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &pipe_buffer);
    var model: Model = .{
        .input = &input.interface,
        .output = app.tty.writer(),
        .batch = init.environ_map.contains("VAXIS_TEST_BATCH"),
        .paste_probe = init.environ_map.contains("VAXIS_TEST_PASTE"),
    };
    model.editor = vxfw.TextArea.init(&model.editor_storage);

    var signal: vxfw.App.Wake = .{};
    var opts: vxfw.App.Options = .{ .clipboard = .{
        .currentTarget = Model.clipboardTarget,
        .idle_timeout = .fromSeconds(5),
        .choices = &.{.{ .read = .{ .mime = "text/plain", .max_bytes = 32 } }},
    } };
    if (init.environ_map.contains("VAXIS_TEST_WAKE")) {
        opts.wake = .{ .signal = &signal, .userdata = &model, .callback = Model.wake };
        signal.notify(init.io);
    }
    const result = app.run(model.widget(), opts);
    app.deinit();
    std.debug.print("fixture:deinit-complete\n", .{});
    if (result) |_| {
        std.debug.print("fixture:result:ok\n", .{});
    } else |err| {
        std.debug.print("fixture:result:{s}\n", .{@errorName(err)});
    }
    // macOS revokes the slave when the session leader exits.
    if (model.check_termios and try input.interface.takeByte() != 'g')
        return error.BadTestHandshake;
}
