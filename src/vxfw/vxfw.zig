const std = @import("std");
const vaxis = @import("../main.zig");
const uucode = @import("uucode");

const testing = std.testing;

const assert = std.debug.assert;

const Allocator = std.mem.Allocator;

pub const App = @import("App.zig");
pub const cell_line = @import("cell_line.zig");
pub const clipboard = @import("clipboard/types.zig");

// Widgets
pub const Border = @import("Border.zig");
pub const BoundedColumn = @import("BoundedColumn.zig");
pub const Button = @import("Button.zig");
pub const Center = @import("Center.zig");
pub const FlexColumn = @import("FlexColumn.zig");
pub const FlexRow = @import("FlexRow.zig");
pub const ListView = @import("ListView.zig");
pub const Padding = @import("Padding.zig");
pub const RichText = @import("RichText.zig");
pub const ScrollView = @import("ScrollView.zig");
pub const ScrollBars = @import("ScrollBars.zig");
pub const SizedBox = @import("SizedBox.zig");
pub const SplitView = @import("SplitView.zig");
pub const Spinner = @import("Spinner.zig");
pub const Text = @import("Text.zig");
pub const TextArea = @import("TextArea.zig");
pub const TextField = @import("TextField.zig");

pub const CommandList = std.ArrayList(Command);

pub const UserEvent = struct {
    name: []const u8,
    data: ?*const anyopaque = null,
};

pub const Event = union(enum) {
    key_press: vaxis.Key,
    key_release: vaxis.Key,
    mouse: vaxis.Mouse,
    focus_in, // window has gained focus
    focus_out, // window has lost focus
    paste_start, // bracketed paste start
    paste_end, // bracketed paste end
    paste: []const u8, // osc 52 paste, caller must free
    clipboard_read: *clipboard.Result, // synchronous delivery to the App root
    color_report: vaxis.Color.Report, // osc 4, 10, 11, 12 response
    color_scheme: vaxis.Color.Scheme, // light / dark OS theme changes
    winsize: vaxis.Winsize, // the window size has changed. This event is always sent when the loop is started
    app: UserEvent, // A custom event from the app
    tick, // An event from a Tick command
    init, // sent when the application starts
    mouse_leave, // The mouse has left the widget
    mouse_enter, // The mouse has entered the widget
};

pub const Tick = struct {
    deadline: std.Io.Timestamp,
    widget: Widget,

    pub fn lessThan(_: void, lhs: Tick, rhs: Tick) bool {
        return lhs.deadline.nanoseconds > rhs.deadline.nanoseconds;
    }

    pub fn in(io: std.Io, ms: u32, widget: Widget) Command {
        const now: std.Io.Timestamp = .now(io, .awake);
        const deadline = now.addDuration(.fromMilliseconds(ms));
        return .{
            .tick = .{
                .deadline = deadline,
                .widget = widget,
            },
        };
    }
};

pub const Command = union(enum) {
    /// Callback the event with a tick event at the specified deadlline
    tick: Tick,
    /// Change the mouse shape. This also has an implicit redraw
    set_mouse_shape: vaxis.Mouse.Shape,
    /// Request that this widget receives focus
    request_focus: Widget,

    /// Try to copy the provided text to the host clipboard. Uses OSC 52. Silently fails if terminal
    /// doesn't support OSC 52
    copy_to_clipboard: []const u8,

    /// Set the title of the terminal
    set_title: []const u8,

    /// Queue a refresh of the entire screen. Implicitly sets redraw
    queue_refresh,

    /// Send a system notification
    notify: struct {
        title: ?[]const u8,
        body: []const u8,
    },

    query_color: vaxis.Cell.Color.Kind,
};

pub const EventContext = struct {
    phase: Phase = .at_target,
    io: std.Io,
    alloc: Allocator,
    cmds: CommandList,

    /// The event was handled, do not pass it on
    consume_event: bool = false,
    /// Set during paste_start to receive bracketed paste text (including CR,
    /// LF and tab) in borrowed multicodepoint key presses. Other controls and
    /// paste boundaries remain individual events.
    batch_paste: bool = false,
    /// Tells the event loop to redraw the UI
    redraw: bool = true,
    /// This event belongs to a surface-owned left-button drag.
    mouse_grabbed: bool = false,
    /// Quit the application
    quit: bool = false,

    pub const Phase = enum {
        capturing,
        at_target,
        bubbling,
    };

    pub fn addCmd(self: *EventContext, cmd: Command) Allocator.Error!void {
        try self.cmds.append(self.alloc, cmd);
    }

    pub fn tick(self: *EventContext, ms: u32, widget: Widget) Allocator.Error!void {
        try self.addCmd(Tick.in(self.io, ms, widget));
    }

    pub fn consumeAndRedraw(self: *EventContext) void {
        self.consume_event = true;
        self.redraw = true;
    }

    pub fn consumeEvent(self: *EventContext) void {
        self.consume_event = true;
    }

    pub fn setMouseShape(self: *EventContext, shape: vaxis.Mouse.Shape) Allocator.Error!void {
        try self.addCmd(.{ .set_mouse_shape = shape });
        self.redraw = true;
    }

    pub const CommandCheckpoint = enum(usize) { _ };

    /// Valid while the existing command prefix remains in this event's queue.
    pub fn commandCheckpoint(self: *const EventContext) CommandCheckpoint {
        return @fromBackingInt(self.cmds.items.len);
    }

    /// Cancel only focus requests appended since the checkpoint.
    pub fn discardFocusRequestsSince(self: *EventContext, checkpoint: CommandCheckpoint) void {
        const start = @backingInt(checkpoint);
        var kept = start;
        for (self.cmds.items[start..]) |command| {
            if (command == .request_focus) continue;
            self.cmds.items[kept] = command;
            kept += 1;
        }
        self.cmds.items.len = kept;
    }

    pub fn requestFocus(self: *EventContext, widget: Widget) Allocator.Error!void {
        try self.addCmd(.{ .request_focus = widget });
    }

    /// Copy content to clipboard.
    /// content is duplicated using self.alloc.
    /// Caller retains ownership of their copy of content.
    pub fn copyToClipboard(self: *EventContext, content: []const u8) Allocator.Error!void {
        try self.addCmd(.{ .copy_to_clipboard = try self.alloc.dupe(u8, content) });
    }

    /// Set window title.
    /// title is duplicated using self.alloc.
    /// Caller retains ownership of their copy of title.
    pub fn setTitle(self: *EventContext, title: []const u8) Allocator.Error!void {
        try self.addCmd(.{ .set_title = try self.alloc.dupe(u8, title) });
    }

    pub fn queueRefresh(self: *EventContext) Allocator.Error!void {
        try self.addCmd(.queue_refresh);
        self.redraw = true;
    }

    /// Send a system notification. This function dupes title and body using it's own allocator.
    /// They will be freed once the notification has been sent
    pub fn sendNotification(
        self: *EventContext,
        maybe_title: ?[]const u8,
        body: []const u8,
    ) Allocator.Error!void {
        const alloc = self.alloc;
        if (maybe_title) |title| {
            return self.addCmd(.{ .notify = .{
                .title = try alloc.dupe(u8, title),
                .body = try alloc.dupe(u8, body),
            } });
        }
        return self.addCmd(.{ .notify = .{
            .title = null,
            .body = try alloc.dupe(u8, body),
        } });
    }

    pub fn queryColor(self: *EventContext, kind: vaxis.Cell.Color.Kind) Allocator.Error!void {
        try self.addCmd(.{ .query_color = kind });
    }
};

pub const DrawContext = struct {
    /// Frame arena for widget state, text, children and other metadata. It stays
    /// alive until the next frame so mouse and focus dispatch can use the tree.
    arena: std.mem.Allocator,
    /// Arena for surface cell buffers only. App frees it immediately after
    /// rendering the frame: a Surface.buffer is invalid after rendering. Do
    /// not allocate widget state or data referenced by cells here.
    cell_arena: std.mem.Allocator,
    // Constraints
    min: Size,
    max: MaxSize,

    // Size of a single cell, in pixels
    cell_size: Size,
    width_override: ?vaxis.gwidth.Method = null,

    // Unicode stuff
    var width_method: vaxis.gwidth.Method = .unicode;

    pub fn init(method: vaxis.gwidth.Method) void {
        DrawContext.width_method = method;
    }

    pub fn stringWidth(self: DrawContext, str: []const u8) usize {
        return vaxis.gwidth.gwidth(str, self.widthMethod());
    }

    pub fn graphemeIterator(_: DrawContext, str: []const u8) vaxis.unicode.GraphemeIterator {
        return vaxis.unicode.graphemeIterator(str);
    }

    /// The method `stringWidth` measures with.
    pub fn widthMethod(self: DrawContext) vaxis.gwidth.Method {
        return self.width_override orelse DrawContext.width_method;
    }

    /// Measure and draw this subtree with the same method as its layout.
    pub fn withWidthMethod(self: DrawContext, method: vaxis.gwidth.Method) DrawContext {
        var child = self;
        child.width_override = method;
        return child;
    }

    pub fn withConstraints(self: DrawContext, min: Size, max: MaxSize) DrawContext {
        var child = self;
        child.min = min;
        child.max = max;
        return child;
    }
};

pub const Size = struct {
    width: u16 = 0,
    height: u16 = 0,
};

pub const MaxSize = struct {
    width: ?u16 = null,
    height: ?u16 = null,

    /// Returns true if the row would fall outside of this height. A null height value is infinite
    /// and always returns false
    pub fn outsideHeight(self: MaxSize, row: u16) bool {
        const max = self.height orelse return false;
        return row >= max;
    }

    /// Returns true if the col would fall outside of this width. A null width value is infinite
    /// and always returns false
    pub fn outsideWidth(self: MaxSize, col: u16) bool {
        const max = self.width orelse return false;
        return col >= max;
    }

    /// Asserts that neither height nor width are null
    pub fn size(self: MaxSize) Size {
        assert(self.width != null);
        assert(self.height != null);
        return .{
            .width = self.width.?,
            .height = self.height.?,
        };
    }

    pub fn fromSize(other: Size) MaxSize {
        return .{
            .width = other.width,
            .height = other.height,
        };
    }
};

/// The Widget interface
pub const Widget = struct {
    userdata: *anyopaque,
    captureHandler: ?*const fn (userdata: *anyopaque, ctx: *EventContext, event: Event) anyerror!void = null,
    eventHandler: ?*const fn (userdata: *anyopaque, ctx: *EventContext, event: Event) anyerror!void = null,
    drawFn: *const fn (userdata: *anyopaque, ctx: DrawContext) Allocator.Error!Surface,

    pub fn captureEvent(self: Widget, ctx: *EventContext, event: Event) anyerror!void {
        if (self.captureHandler) |handle| {
            return handle(self.userdata, ctx, event);
        }
    }

    pub fn handleEvent(self: Widget, ctx: *EventContext, event: Event) anyerror!void {
        if (self.eventHandler) |handle| {
            return handle(self.userdata, ctx, event);
        }
    }

    pub fn draw(self: Widget, ctx: DrawContext) Allocator.Error!Surface {
        return self.drawFn(self.userdata, ctx);
    }

    /// Returns true if the Widgets point to the same widget instance. To be considered the same,
    /// the userdata and drawFn fields must point to the same values in both widgets
    pub fn eql(self: Widget, other: Widget) bool {
        return @intFromPtr(self.userdata) == @intFromPtr(other.userdata) and
            @intFromPtr(self.drawFn) == @intFromPtr(other.drawFn);
    }
};

pub const FlexItem = struct {
    widget: Widget,
    /// A value of zero means the child will have it's inherent size. Any value greater than zero
    /// and the remaining space will be proportioned to each item
    flex: u8 = 1,

    pub fn init(child: Widget, flex: u8) FlexItem {
        return .{ .widget = child, .flex = flex };
    }
};

pub const Point = struct {
    row: u16,
    col: u16,
};

pub const RelativePoint = struct {
    row: i17,
    col: i17,
};

/// Result of a hit test
pub const HitResult = struct {
    local: Point,
    widget: Widget,
    mouse_grab: ?vaxis.Mouse.Shape = null,
};

pub const CursorState = struct {
    /// Local coordinates
    row: u16,
    /// Local coordinates
    col: u16,
    shape: vaxis.Cell.CursorShape = .default,
};

pub const Surface = struct {
    /// Size of this surface
    size: Size,
    /// The widget this surface belongs to
    widget: Widget,

    /// Cursor state
    cursor: ?CursorState = null,

    /// A dedicated drag handle with an event handler. Sets the mouse shape over
    /// the handle and captures an unmodified left press after ancestor capture.
    /// Non-interactive children remain part of the handle.
    /// App sends the drag and release directly to this widget with signed local
    /// coordinates. Keep widget identity unique across frames. Capture ends on
    /// release, terminal focus loss, or when this handle leaves the visible tree.
    /// Drag handles use mouse coordinates in place of mouse_enter and mouse_leave.
    mouse_grab: ?vaxis.Mouse.Shape = null,

    /// Contents of this surface. Must be len == 0 or len == size.width * size.height.
    /// Invalid after the frame is rendered. App releases buffers allocated with
    /// DrawContext.cell_arena then; sizes, children, origins and widgets remain
    /// available for event dispatch until the next frame.
    buffer: []vaxis.Cell,

    children: []SubSurface,

    pub fn empty(widget: Widget) Surface {
        return .{
            .size = .{},
            .widget = widget,
            .buffer = &.{},
            .children = &.{},
        };
    }

    /// Creates a slice of vaxis.Cell's equal to size.width * size.height.
    /// Pass DrawContext.cell_arena for early release after rendering. Passing
    /// the general frame arena still works, but retains cells until next frame.
    pub fn createBuffer(allocator: Allocator, size: Size) Allocator.Error![]vaxis.Cell {
        const buffer = try allocator.alloc(vaxis.Cell, @as(usize, size.width) * size.height);
        @memset(buffer, .{ .default = true });
        return buffer;
    }

    pub fn init(allocator: Allocator, widget: Widget, size: Size) Allocator.Error!Surface {
        return .{
            .size = size,
            .widget = widget,
            .buffer = try Surface.createBuffer(allocator, size),
            .children = &.{},
        };
    }

    pub fn initWithChildren(
        allocator: Allocator,
        widget: Widget,
        size: Size,
        children: []SubSurface,
    ) Allocator.Error!Surface {
        return .{
            .size = size,
            .widget = widget,
            .buffer = try Surface.createBuffer(allocator, size),
            .children = children,
        };
    }

    /// Draw directly into this surface's cells. A container without cells
    /// yields an empty window. Cursor changes stay on the scratch screen.
    /// Keep the buffer and scratch screen alive while using the window or
    /// its children. Do not deinit the scratch screen or free its buffer.
    pub fn window(self: Surface, ctx: DrawContext, screen: *vaxis.Screen) vaxis.Window {
        const count = @as(usize, self.size.width) * self.size.height;
        assert(self.buffer.len == 0 or self.buffer.len == count);
        const size: Size = if (self.buffer.len == count) self.size else .{};
        screen.* = .{
            .width = size.width,
            .height = size.height,
            .width_method = ctx.widthMethod(),
            .buf = self.buffer,
        };
        return .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = size.width,
            .height = size.height,
            .screen = screen,
        };
    }

    pub fn writeCell(self: Surface, col: u16, row: u16, cell: vaxis.Cell) void {
        if (self.size.width <= col) return;
        if (self.size.height <= row) return;
        const i = (@as(usize, row) * self.size.width) + col;
        assert(i < self.buffer.len);
        self.buffer[i] = cell;
    }

    pub fn readCell(self: Surface, col: usize, row: usize) vaxis.Cell {
        assert(col < self.size.width and row < self.size.height);
        const i = (row * self.size.width) + col;
        assert(i < self.buffer.len);
        return self.buffer[i];
    }

    /// Clips the bottom rows, keeping frame metadata and any cursor still in view.
    pub fn trimHeight(self: Surface, height: u16) Surface {
        assert(height <= self.size.height);
        var trimmed = self;
        trimmed.size.height = height;
        if (self.buffer.len != 0)
            trimmed.buffer = self.buffer[0 .. @as(usize, self.size.width) * height];
        if (self.cursor) |cursor| {
            if (cursor.row >= height) trimmed.cursor = null;
        }
        return trimmed;
    }

    /// Walks the Surface tree to produce a list of all widgets that intersect Point. Point will
    /// always be translated to local Surface coordinates. Asserts that this Surface does contain Point
    pub fn hitTest(self: Surface, allocator: Allocator, list: *std.ArrayList(HitResult), point: Point) Allocator.Error!void {
        assert(point.col < self.size.width and point.row < self.size.height);
        // Add this widget to the hit list if it has an event or capture handler
        if (self.widget.eventHandler != null or self.widget.captureHandler != null)
            try list.append(allocator, .{ .local = point, .widget = self.widget, .mouse_grab = self.mouse_grab });
        for (self.children) |child| {
            if (!child.containsPoint(point)) continue;
            const child_point: Point = .{
                .row = @intCast(point.row - child.origin.row),
                .col = @intCast(point.col - child.origin.col),
            };
            try child.surface.hitTest(allocator, list, child_point);
        }
    }

    /// Copies all cells from Surface to Window, including image placements.
    /// Source placements need only remain valid until this call returns.
    pub fn render(self: Surface, win: vaxis.Window, focused: Widget) Allocator.Error!void {
        // render self first
        if (self.buffer.len > 0) {
            assert(self.buffer.len == @as(usize, self.size.width) * self.size.height);
            for (self.buffer, 0..) |cell, i| {
                const row = i / self.size.width;
                const col = i % self.size.width;
                try win.writeCellOwned(@intCast(col), @intCast(row), cell);
            }
        }

        if (self.cursor) |cursor| {
            if (self.widget.eql(focused)) {
                win.showCursor(cursor.col, cursor.row);
                win.setCursorShape(cursor.shape);
            }
        }

        // Sort children by z-index
        std.mem.sort(SubSurface, self.children, {}, SubSurface.lessThan);

        // for each child, we make a window and render to it
        for (self.children) |child| {
            const child_win = win.child(.{
                .x_off = @intCast(child.origin.col),
                .y_off = @intCast(child.origin.row),
                .width = @intCast(child.surface.size.width),
                .height = @intCast(child.surface.size.height),
            });
            try child.surface.render(child_win, focused);
        }
    }

    /// Returns true if the surface satisfies a set of constraints
    pub fn satisfiesConstraints(self: Surface, min: Size, max: Size) bool {
        return self.size.width < max.width and
            self.size.width > min.width and
            self.size.height < max.height and
            self.size.height > min.height;
    }
};

pub const SubSurface = struct {
    /// Origin relative to parent
    origin: RelativePoint,
    /// This surface
    surface: Surface,
    /// z-index relative to siblings
    z_index: u8 = 0,

    pub fn lessThan(_: void, lhs: SubSurface, rhs: SubSurface) bool {
        return lhs.z_index < rhs.z_index;
    }

    /// Returns true if this SubSurface contains Point. Point must be in parent local units
    pub fn containsPoint(self: SubSurface, point: Point) bool {
        return point.col >= self.origin.col and
            point.row >= self.origin.row and
            point.col < (self.origin.col + self.surface.size.width) and
            point.row < (self.origin.row + self.surface.size.height);
    }
};

test {
    std.testing.refAllDecls(@This());
}

test "SubSurface: containsPoint" {
    const surf: SubSurface = .{
        .origin = .{ .row = 2, .col = 2 },
        .surface = .{
            .size = .{ .width = 10, .height = 10 },
            .widget = undefined,
            .children = &.{},
            .buffer = &.{},
        },
        .z_index = 0,
    };

    try testing.expect(surf.containsPoint(.{ .row = 2, .col = 2 }));
    try testing.expect(surf.containsPoint(.{ .row = 3, .col = 3 }));
    try testing.expect(surf.containsPoint(.{ .row = 11, .col = 11 }));

    try testing.expect(!surf.containsPoint(.{ .row = 1, .col = 1 }));
    try testing.expect(!surf.containsPoint(.{ .row = 12, .col = 12 }));
    try testing.expect(!surf.containsPoint(.{ .row = 2, .col = 12 }));
    try testing.expect(!surf.containsPoint(.{ .row = 12, .col = 2 }));
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}

test "Surface.window borrows cells and clips child writes" {
    var cells: [6]vaxis.Cell = @splat(.{});
    var surface: Surface = .{
        .size = .{ .width = 3, .height = 2 },
        .widget = undefined,
        .buffer = &cells,
        .children = &.{},
    };
    surface.writeCell(0, 0, .{ .char = .{ .grapheme = "a" } });
    var screen: vaxis.Screen = undefined;

    const ctx: DrawContext = .{ .arena = testing.allocator, .cell_arena = testing.allocator, .min = .{}, .max = .{}, .cell_size = .{} };

    const previous = ctx.widthMethod();
    defer DrawContext.init(previous);

    DrawContext.init(.unicode);
    const win = surface.window(ctx, &screen);
    try testing.expectEqualStrings("a", win.readCell(0, 0).?.char.grapheme);
    try testing.expectEqual(vaxis.gwidth.Method.unicode, win.screen.width_method);
    const child = win.child(.{ .x_off = 1, .y_off = 1, .width = 1 });
    child.writeCell(0, 0, .{ .char = .{ .grapheme = "b" } });
    child.writeCell(1, 0, .{ .char = .{ .grapheme = "c" } });
    try testing.expectEqualStrings("b", surface.readCell(1, 1).char.grapheme);
    try testing.expectEqualDeep(vaxis.Cell{}, surface.readCell(2, 1));

    surface.buffer = &.{};

    DrawContext.init(.wcwidth);
    const empty = surface.window(ctx, &screen);
    empty.writeCell(0, 0, .{});
    try testing.expect(empty.readCell(0, 0) == null);

    surface.size.height = 0;
    DrawContext.init(.unicode);
    const flat = surface.window(ctx, &screen);
    try testing.expectEqual(surface.size.width, flat.width);
    try testing.expectEqual(0, flat.height);
}

test "Surface: satisfiesConstraints" {
    const surf: Surface = .{
        .size = .{ .width = 10, .height = 10 },
        .widget = undefined,
        .children = &.{},
        .buffer = &.{},
    };

    try testing.expect(surf.satisfiesConstraints(.{ .width = 1, .height = 1 }, .{ .width = 20, .height = 20 }));
    try testing.expect(!surf.satisfiesConstraints(.{ .width = 10, .height = 10 }, .{ .width = 20, .height = 20 }));
    try testing.expect(!surf.satisfiesConstraints(.{ .width = 1, .height = 1 }, .{ .width = 10, .height = 10 }));
}

test "Surface.trimHeight preserves metadata and the visible cursor" {
    const text: Text = .{ .text = "body" };
    var cells: [6]vaxis.Cell = @splat(.{});
    var children = [_]SubSurface{.{ .origin = .{ .row = 0, .col = 0 }, .surface = .empty(text.widget()) }};
    const source: Surface = .{
        .size = .{ .width = 2, .height = 3 },
        .widget = text.widget(),
        .cursor = .{ .row = 1, .col = 1 },
        .mouse_grab = .@"ew-resize",
        .buffer = &cells,
        .children = &children,
    };
    const visible = source.trimHeight(2);
    try testing.expectEqual(Size{ .width = 2, .height = 2 }, visible.size);
    try testing.expect(visible.widget.eql(source.widget));
    try testing.expectEqual(source.children.ptr, visible.children.ptr);
    try testing.expectEqual(source.buffer.ptr, visible.buffer.ptr);
    try testing.expectEqual(4, visible.buffer.len);
    try testing.expectEqual(source.cursor, visible.cursor);
    try testing.expectEqual(source.mouse_grab, visible.mouse_grab);
    try testing.expectEqual(null, source.trimHeight(1).cursor);

    var composite = source;
    composite.buffer = &.{};
    const invisible = composite.trimHeight(0);
    try testing.expectEqual(0, invisible.buffer.len);
    try testing.expectEqual(source.children.ptr, invisible.children.ptr);
    try testing.expectEqual(source.mouse_grab, invisible.mouse_grab);
    try testing.expectEqual(null, invisible.cursor);
}

test "All widgets have a doctest and refAllDecls test" {
    const io = std.testing.io;
    // This test goes through every file in src/ and checks that it has a doctest (the filename
    // stripped of ".zig" matches a test name) and a test called "refAllDecls". It makes no
    // guarantees about the quality of the test, but it does ensure it exists which at least makes
    // it easy to fail CI early, or spot bad tests vs non-existant tests
    const excludes = &[_][]const u8{ "vxfw.zig", "App.zig" };

    var cwd = try std.Io.Dir.cwd().openDir(io, "./src/vxfw", .{ .iterate = true });
    var iter = cwd.iterate();
    defer cwd.close(io);
    outer: while (try iter.next(io)) |file| {
        if (file.kind != .file) continue;
        for (excludes) |ex| if (std.mem.eql(u8, ex, file.name)) continue :outer;

        const container_name = if (std.mem.lastIndexOf(u8, file.name, ".zig")) |idx|
            file.name[0..idx]
        else
            continue;
        const data = try cwd.readFileAllocOptions(io, file.name, std.testing.allocator, .limited(10_000_000), .of(u8), 0x00);
        defer std.testing.allocator.free(data);
        var ast = try std.zig.Ast.parse(std.testing.allocator, data, .{});
        defer ast.deinit(std.testing.allocator);

        var has_doctest: bool = false;
        var has_refAllDecls: bool = false;
        for (ast.rootDecls()) |root_decl| {
            const decl = ast.nodes.get(@backingInt(root_decl));
            switch (decl.tag) {
                .test_decl => {
                    const test_name = ast.tokenSlice(decl.main_token + 1);
                    if (std.mem.eql(u8, "\"refAllDecls\"", test_name))
                        has_refAllDecls = true
                    else if (std.mem.eql(u8, container_name, test_name))
                        has_doctest = true;
                },
                else => continue,
            }
        }
        if (!has_doctest) {
            std.log.err("file {s} has no doctest", .{file.name});
            return error.TestExpectedDoctest;
        }
        if (!has_refAllDecls) {
            std.log.err("file {s} has no 'refAllDecls' test", .{file.name});
            return error.TestExpectedRefAllDecls;
        }
    }
}

test "DrawContext preserves the separate cell allocator with constraints" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var cells: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer cells.deinit();
    const ctx: DrawContext = .{
        .arena = arena.allocator(),
        .cell_arena = cells.allocator(),
        .min = .{},
        .max = .{ .width = 2, .height = 1 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const child = ctx.withConstraints(.{}, .{ .width = 1, .height = 1 });
    try std.testing.expectEqual(ctx.cell_arena.ptr, child.cell_arena.ptr);
    try std.testing.expectEqual(ctx.cell_arena.vtable, child.cell_arena.vtable);
    const text: Text = .{ .text = "x" };
    _ = try text.widget().draw(child);
    try std.testing.expect(cells.queryCapacity() > 0);
    try std.testing.expectEqual(@as(usize, 0), arena.queryCapacity());
}

test "scoped width survives constraints and agrees across fitting and drawing" {
    const ctx: DrawContext = .{ .arena = testing.allocator, .cell_arena = testing.allocator, .min = .{}, .max = .{}, .cell_size = .{} };
    const previous = ctx.widthMethod();
    defer DrawContext.init(previous);
    DrawContext.init(.unicode);
    const child = ctx.withWidthMethod(.wcwidth).withConstraints(.{}, .{ .width = 4, .height = 1 });
    const emoji = "👩‍🚀";
    try testing.expectEqual(@as(usize, 2), ctx.stringWidth(emoji));
    try testing.expectEqual(@as(usize, 4), child.stringWidth(emoji));
    try testing.expectEqualStrings("", cell_line.fit(child, emoji, 2).text);
    try testing.expectEqualStrings(emoji, cell_line.fit(ctx, emoji, 2).text);
    var cells: [4]vaxis.Cell = @splat(.{});
    const surface: Surface = .{ .size = child.max.size(), .widget = undefined, .buffer = &cells, .children = &.{} };
    var screen: vaxis.Screen = undefined;
    const win = surface.window(child, &screen);
    try testing.expectEqual(vaxis.gwidth.Method.wcwidth, win.screen.width_method);
}

test "discardFocusRequestsSince keeps prior focus and preserves command order" {
    var ctx: EventContext = .{ .alloc = testing.allocator, .io = testing.io, .cmds = .empty };
    defer ctx.cmds.deinit(ctx.alloc);
    var text: Text = .{ .text = "example" };
    try ctx.requestFocus(text.widget());
    const start = ctx.commandCheckpoint();
    try ctx.requestFocus(text.widget());
    try testing.expect(ctx.commandCheckpoint() != start);
    ctx.discardFocusRequestsSince(start);
    try testing.expectEqual(start, ctx.commandCheckpoint());
    try ctx.requestFocus(text.widget());
    try ctx.queueRefresh();
    try ctx.requestFocus(text.widget());
    try ctx.setMouseShape(.pointer);
    ctx.discardFocusRequestsSince(start);
    try testing.expectEqual(@as(usize, 3), ctx.cmds.items.len);
    try testing.expect(ctx.cmds.items[0].request_focus.eql(text.widget()));
    try testing.expect(ctx.cmds.items[1] == .queue_refresh);
    try testing.expectEqual(vaxis.Mouse.Shape.pointer, ctx.cmds.items[2].set_mouse_shape);
}

test "Surface: buffer over 65535 cells" {
    const surf = try Surface.init(testing.allocator, undefined, .{ .width = 2, .height = 40000 });
    defer testing.allocator.free(surf.buffer);
    try testing.expectEqual(80000, surf.buffer.len);

    const cell: vaxis.Cell = .{ .char = .{ .grapheme = "x", .width = 1 } };
    surf.writeCell(1, 39999, cell);
    try testing.expectEqualStrings("x", surf.readCell(1, 39999).char.grapheme);
    try testing.expectEqual(79998, surf.trimHeight(39999).buffer.len);
}
