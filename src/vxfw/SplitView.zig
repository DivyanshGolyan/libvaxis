const std = @import("std");
const vaxis = @import("../main.zig");
const vxfw = @import("vxfw.zig");

const Allocator = std.mem.Allocator;
const SplitView = @This();

lhs: vxfw.Widget,
rhs: vxfw.Widget,
constrain: Side = .lhs,
style: vaxis.Style = .{},
/// One cell of text to paint between the panes.
divider: []const u8 = "│",
draggable: bool = true,
/// Include the last column of the left pane in the resize target without repainting it.
resize_lhs_edge: bool = false,
/// Minimum and maximum width of the constrained pane.
min_width: u16 = 0,
max_width: ?u16 = null,
/// Minimum width of the other pane.
min_other_width: u16 = 0,
/// Preferred width of the constrained pane. Drawing into a narrow frame does not change it.
width: u16,

drawn: Geometry = .{},

pub const Side = enum { lhs, rhs };
pub const Region = enum { lhs, divider, rhs };

const Pane = struct { col: u16 = 0, width: u16 = 0 };
const Resize = struct {
    side: Side,
    min: u16,
    max: u16,

    fn widthAt(self: Resize, size: vxfw.Size, col: i32) u16 {
        const width = switch (self.side) {
            .lhs => col,
            .rhs => @as(i32, size.width) - col - 1,
        };
        return @intCast(std.math.clamp(width, self.min, self.max));
    }
};

pub const Geometry = struct {
    size: vxfw.Size = .{},
    lhs: Pane = .{},
    rhs: Pane = .{},
    divider_col: ?u16 = null,
    resize: ?Resize = null,
    edge_col: ?u16 = null,

    pub fn regionAt(self: Geometry, mouse: vaxis.Mouse) ?Region {
        if (mouse.col < 0 or mouse.row < 0 or mouse.col >= self.size.width or mouse.row >= self.size.height) return null;
        if (self.divider_col) |col| if (mouse.col == col) return .divider;
        if (self.edge_col) |col| if (mouse.col == col) return .divider;
        return if (mouse.col < self.lhs.width) .lhs else .rhs;
    }

    /// Translate even when the pointer is outside the pane, as during a drag.
    pub fn mouseFor(self: Geometry, side: Side, mouse: vaxis.Mouse) vaxis.Mouse {
        const pane = switch (side) {
            .lhs => self.lhs,
            .rhs => self.rhs,
        };
        var local = mouse;
        local.col = std.math.lossyCast(i16, @as(i32, mouse.col) - pane.col);
        return local;
    }
};

pub fn geometry(self: *const SplitView) Geometry {
    return self.drawn;
}

/// Discard the input geometry when the caller omits this split from its frame.
pub fn hide(self: *SplitView) void {
    self.drawn = .{};
}

pub fn widget(self: *const SplitView) vxfw.Widget {
    return .{ .userdata = @constCast(self), .drawFn = draw };
}

fn layout(self: *const SplitView, size: vxfw.Size) Geometry {
    if (size.width == 0 or size.height == 0) return .{ .size = size };

    const fits = size.width > 1 and @as(u32, self.min_width) + self.min_other_width < size.width;
    const available = size.width - @as(u16, if (fits) 1 else 0);
    const max = @min(self.max_width orelse available, available -| self.min_other_width);
    const min = @min(self.min_width, max);
    const width = std.math.clamp(self.width, min, max);
    const other = available - width;
    const active = fits and self.draggable and min < max;
    const lhs_width = if (self.constrain == .lhs) width else other;
    return .{
        .size = size,
        .lhs = .{ .width = lhs_width },
        .rhs = .{ .col = lhs_width + @as(u16, if (fits) 1 else 0), .width = if (self.constrain == .rhs) width else other },
        .divider_col = if (fits) lhs_width else null,
        .edge_col = if (active and self.resize_lhs_edge and lhs_width > 0) lhs_width - 1 else null,
        .resize = if (active) .{ .side = self.constrain, .min = min, .max = max } else null,
    };
}

fn dividerWidget(self: *SplitView, active: bool) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = if (active) dragDivider else null, .drawFn = drawDivider };
}

fn dragDivider(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
    if (!ctx.mouse_grabbed or event != .mouse or event.mouse.type != .drag) return;
    const self: *SplitView = @ptrCast(@alignCast(raw));
    const drawn = self.geometry();
    const resize = drawn.resize orelse return;
    const mouse = event.mouse;
    if (mouse.button != .left and mouse.button != .none) return;
    const col = @as(i32, drawn.divider_col.?) + mouse.col;
    const width = resize.widthAt(drawn.size, col);
    if (width == std.math.clamp(self.width, resize.min, resize.max)) return;
    self.width = width;
    ctx.redraw = true;
}

fn drawDivider(raw: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const self: *SplitView = @ptrCast(@alignCast(raw));
    std.debug.assert(ctx.stringWidth(self.divider) == 1);
    const surface = try vxfw.Surface.init(ctx.cell_arena, self.dividerWidget(false), ctx.max.size());
    @memset(surface.buffer, .{
        .char = .{ .grapheme = self.divider, .width = 1 },
        .style = self.style,
    });
    return surface;
}

fn drawEdge(raw: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    var surface = vxfw.Surface.empty(.{ .userdata = raw, .eventHandler = dragDivider, .drawFn = drawEdge });
    surface.size = ctx.max.size();
    surface.mouse_grab = .@"ew-resize";
    return surface;
}

fn drawPane(ctx: vxfw.DrawContext, child: vxfw.Widget, pane: Pane, height: u16) Allocator.Error!vxfw.SubSurface {
    const size: vxfw.Size = .{ .width = pane.width, .height = height };
    return .{
        .surface = try child.draw(ctx.withConstraints(size, .fromSize(size))),
        .origin = .{ .row = 0, .col = pane.col },
    };
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const self: *SplitView = @ptrCast(@alignCast(raw));
    const size = ctx.max.size();
    const placed = self.layout(size);
    if (size.width == 0 or size.height == 0) {
        self.drawn = placed;
        var surface = vxfw.Surface.empty(self.widget());
        surface.size = size;
        return surface;
    }
    var children = try std.ArrayList(vxfw.SubSurface).initCapacity(ctx.arena, if (placed.edge_col != null) 4 else 3);
    if (placed.lhs.width > 0) children.appendAssumeCapacity(try drawPane(ctx, self.lhs, placed.lhs, size.height));
    if (placed.divider_col) |col| {
        const divider_size: vxfw.Size = .{ .width = 1, .height = size.height };
        const active = placed.resize != null;
        var surface = try drawDivider(raw, ctx.withConstraints(divider_size, .fromSize(divider_size)));
        surface.widget = self.dividerWidget(active);
        if (active) surface.mouse_grab = .@"ew-resize";
        children.appendAssumeCapacity(.{ .origin = .{ .row = 0, .col = col }, .surface = surface });
    }
    if (placed.rhs.width > 0) children.appendAssumeCapacity(try drawPane(ctx, self.rhs, placed.rhs, size.height));
    if (placed.edge_col) |col| {
        const edge_size: vxfw.Size = .{ .width = 1, .height = size.height };
        children.appendAssumeCapacity(.{
            .origin = .{ .row = 0, .col = col },
            .surface = try drawEdge(raw, ctx.withConstraints(edge_size, .fromSize(edge_size))),
        });
    }
    self.drawn = placed;
    return .{ .size = size, .widget = self.widget(), .buffer = &.{}, .children = children.items };
}

test SplitView {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .cell_arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 16, .height = 4 },
        .cell_size = .{},
    };
    const pane: vxfw.Text = .{ .text = "pane", .width_basis = .parent };
    var event_ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = arena.allocator(), .cmds = .empty, .redraw = false };
    for ([_]Side{ .lhs, .rhs }) |side| {
        var split: SplitView = .{
            .lhs = pane.widget(),
            .rhs = pane.widget(),
            .constrain = side,
            .width = 8,
            .min_width = 2,
            .max_width = 10,
            .min_other_width = 3,
            .divider = " ",
            .style = .{ .bold = true },
        };
        const surface = try split.widget().draw(ctx);
        try testing.expectEqual(ctx.max.size(), surface.size);
        const placed = split.geometry();
        const constrained_index: usize = if (side == .lhs) 0 else 2;
        try testing.expectEqual(8, surface.children[constrained_index].surface.size.width);
        const divider = surface.children[1];
        try testing.expectEqual(placed.divider_col.?, divider.origin.col);
        try testing.expectEqual(.@"ew-resize", divider.surface.mouse_grab);
        try testing.expectEqualStrings(" ", divider.surface.readCell(0, 0).char.grapheme);
        try testing.expect(divider.surface.readCell(0, 0).style.bold);
        var mouse: vaxis.Mouse = .{ .col = @intCast(divider.origin.col), .row = 0, .type = .press, .button = .left, .mods = .{} };
        try testing.expectEqual(.divider, placed.regionAt(mouse));
        try testing.expectEqual(-1, placed.mouseFor(.rhs, mouse).col);
        mouse.col += 1;
        try testing.expectEqual(.rhs, placed.regionAt(mouse));
        try testing.expectEqual(0, placed.mouseFor(.rhs, mouse).col);

        mouse.type = .drag;
        mouse.col = -300;
        try divider.surface.widget.handleEvent(&event_ctx, .{ .mouse = mouse });
        try testing.expectEqual(8, split.width);
        event_ctx.mouse_grabbed = true;
        try divider.surface.widget.handleEvent(&event_ctx, .{ .mouse = mouse });
        try testing.expectEqual(if (side == .lhs) @as(u16, 2) else 10, split.width);
        try testing.expect(event_ctx.redraw);
        mouse.col = 300;
        try divider.surface.widget.handleEvent(&event_ctx, .{ .mouse = mouse });
        try testing.expectEqual(if (side == .lhs) @as(u16, 10) else 2, split.width);
        event_ctx.mouse_grabbed = false;
        event_ctx.redraw = false;
    }
}

test "SplitView can resize from the left pane edge without covering its cells" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .cell_arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 16, .height = 3 },
        .cell_size = .{},
    };
    const pane: vxfw.Text = .{ .text = "sidebar|", .width_basis = .parent };
    var split: SplitView = .{ .lhs = pane.widget(), .rhs = pane.widget(), .width = 8 };
    var mouse: vaxis.Mouse = .{ .row = 1, .col = 7, .type = .press, .button = .left, .mods = .{} };
    _ = try split.widget().draw(ctx);
    try testing.expectEqual(.lhs, split.geometry().regionAt(mouse));
    split.resize_lhs_edge = true;
    const frame = try split.widget().draw(ctx);
    try testing.expectEqualStrings("|", frame.children[0].surface.readCell(7, 0).char.grapheme);
    const edge = frame.children[3];
    try testing.expectEqual(7, edge.origin.col);
    try testing.expectEqual(0, edge.surface.buffer.len);
    try testing.expect(!edge.surface.widget.eql(frame.children[1].surface.widget));
    var events: vxfw.EventContext = .{ .io = testing.io, .alloc = arena.allocator(), .cmds = .empty, .mouse_grabbed = true };
    for ([_]vxfw.SubSurface{ edge, frame.children[1] }) |handle| {
        split.width = 8;
        mouse.col = @intCast(handle.origin.col);
        try testing.expectEqual(.divider, split.geometry().regionAt(mouse));
        try testing.expectEqual(.@"ew-resize", handle.surface.mouse_grab);
        var drag = mouse;
        drag.type = .drag;
        drag.col = 3;
        try handle.surface.widget.handleEvent(&events, .{ .mouse = drag });
        try testing.expectEqual(11, split.width);
    }
    split.width = 8;
    mouse.col = 6;
    try testing.expectEqual(.lhs, split.geometry().regionAt(mouse));
    mouse.col = 7;
    split.draggable = false;
    _ = try split.widget().draw(ctx);
    try testing.expectEqual(.lhs, split.geometry().regionAt(mouse));
    split.draggable = true;
    split.width = 0;
    _ = try split.widget().draw(ctx);
    try testing.expectEqual(null, split.geometry().edge_col);
}

test "SplitView restores its preference after narrow or hidden frames" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);
    var ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .cell_arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 16, .height = 3 },
        .cell_size = .{},
    };
    const pane: vxfw.Text = .{ .text = "pane", .width_basis = .parent };
    var split: SplitView = .{ .lhs = pane.widget(), .rhs = pane.widget(), .width = 10, .min_width = 2, .min_other_width = 3 };
    for ([_]u16{ 16, 8, 5, 1, 0, 16 }) |width| {
        ctx.max.width = width;
        const surface = try split.widget().draw(ctx);
        const placed = split.geometry();
        try testing.expectEqual(10, split.width);
        try testing.expectEqual(width, surface.size.width);
        try testing.expectEqual(width, placed.lhs.width + placed.rhs.width + @as(u16, if (placed.divider_col == null) 0 else 1));
        if (width == 16) try testing.expectEqual(10, placed.lhs.width);
        if (width == 8) try testing.expectEqual(4, placed.lhs.width);
        if (width < 6) try testing.expectEqual(null, placed.divider_col);
    }
    split.draggable = false;
    const surface = try split.widget().draw(ctx);
    try testing.expectEqualStrings("│", surface.children[1].surface.readCell(0, 0).char.grapheme);
    try testing.expectEqual(null, surface.children[1].surface.mouse_grab);
    ctx.max.height = 0;
    try testing.expectEqual(0, (try split.widget().draw(ctx)).children.len);
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
