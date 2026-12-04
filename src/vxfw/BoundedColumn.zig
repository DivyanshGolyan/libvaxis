//! Lays out natural-height rows around an optional fill widget in finite bounds.
//! Natural children draw once from the priority edge inward, then fill draws
//! once with the remaining height. Children appear in visual order regardless
//! of draw order. The column clips children that exceed their height allowance.
//! Fill reserves its full allowance even if it draws fewer rows.
//! The column uses the maximum width and ignores minimum constraints. Its
//! height is the sum of the drawn rows without fill, or the maximum with fill.
//! A zero width skips drawing. Children can receive a zero height so they can
//! update any state that depends on the space available this frame.

const std = @import("std");
const vxfw = @import("vxfw.zig");

const BoundedColumn = @This();

before: []const vxfw.Widget = &.{},
fill: ?vxfw.Widget = null,
after: []const vxfw.Widget = &.{},
priority: enum { top, bottom } = .bottom,

pub fn widget(self: *const BoundedColumn) vxfw.Widget {
    return .{ .userdata = @constCast(self), .drawFn = draw };
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *const BoundedColumn = @ptrCast(@alignCast(raw));
    const size = ctx.max.size();
    if (size.width == 0) return .empty(self.widget());

    const fill_count = @intFromBool(self.fill != null);
    const natural_count = self.before.len + self.after.len;
    const children = try ctx.arena.alloc(vxfw.SubSurface, natural_count + fill_count);
    var remaining = size.height;
    for (0..natural_count) |step| {
        const index = if (self.priority == .bottom) natural_count - 1 - step else step;
        const in_before = index < self.before.len;
        const child = if (in_before) self.before[index] else self.after[index - self.before.len];
        const drawn = try drawChild(child, ctx, size.width, remaining);
        children[if (in_before) index else index + fill_count] = drawn;
        remaining -= drawn.surface.size.height;
    }
    if (self.fill) |fill| {
        children[self.before.len] = try drawChild(fill, ctx, size.width, remaining);
    }

    var row: u16 = 0;
    for (children, 0..) |*child, index| {
        child.origin.row = row;
        row += if (self.fill != null and index == self.before.len) remaining else child.surface.size.height;
    }
    return .{ .widget = self.widget(), .size = .{ .width = size.width, .height = row }, .buffer = &.{}, .children = children };
}

fn drawChild(child: vxfw.Widget, ctx: vxfw.DrawContext, width: u16, height: u16) std.mem.Allocator.Error!vxfw.SubSurface {
    var surface = try child.draw(ctx.withConstraints(.{}, .{ .width = width, .height = height }));
    if (surface.size.height > height) surface = surface.trimHeight(height);
    return .{ .origin = .{ .row = 0, .col = 0 }, .surface = surface };
}

test BoundedColumn {
    const header: vxfw.Text = .{ .text = "a\nb" };
    const body: vxfw.Text = .{ .text = "c" };
    const footer: vxfw.Text = .{ .text = "d\ne" };
    const column: BoundedColumn = .{ .before = &.{header.widget()}, .fill = body.widget(), .after = &.{footer.widget()} };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 8, .height = 9 }, .cell_size = .{} };
    const drawn = try column.widget().draw(ctx);
    try std.testing.expectEqual(vxfw.Size{ .width = 8, .height = 9 }, drawn.size);
    try std.testing.expectEqual(3, drawn.children.len);
    try std.testing.expectEqual(0, drawn.children[0].origin.row);
    try std.testing.expectEqual(2, drawn.children[1].origin.row);
    try std.testing.expectEqual(1, drawn.children[1].surface.size.height);
    try std.testing.expectEqual(7, drawn.children[2].origin.row);

    const natural: BoundedColumn = .{ .before = column.before, .after = column.after };
    const compact = try natural.widget().draw(ctx);
    try std.testing.expectEqual(vxfw.Size{ .width = 8, .height = 4 }, compact.size);
    try std.testing.expectEqual(2, compact.children[1].origin.row);

    const empty: BoundedColumn = .{};
    const no_children = try empty.widget().draw(ctx);
    try std.testing.expectEqual(vxfw.Size{ .width = 8 }, no_children.size);
    try std.testing.expectEqual(0, no_children.children.len);
    const only_fill: BoundedColumn = .{ .fill = body.widget() };
    const filled = try only_fill.widget().draw(ctx);
    try std.testing.expectEqual(vxfw.Size{ .width = 8, .height = 9 }, filled.size);
    try std.testing.expectEqual(1, filled.children.len);
    try std.testing.expectEqual(0, filled.children[0].origin.row);
}

test "draws each child once with finite remaining height in priority order" {
    const Probe = struct {
        const Call = struct { id: u8, min: vxfw.Size, max: vxfw.MaxSize };
        const Log = std.ArrayList(Call);
        id: u8,
        log: *Log,

        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .drawFn = drawProbe };
        }

        fn drawProbe(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try self.log.append(ctx.arena, .{ .id = self.id, .min = ctx.min, .max = ctx.max });
            const size = ctx.max.size();
            var surface = vxfw.Surface.empty(self.widget());
            surface.size = .{ .width = size.width, .height = @min(1, size.height) };
            return surface;
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var calls: Probe.Log = .empty;
    var probes: [5]Probe = undefined;
    for (&probes, 0..) |*probe, id| probe.* = .{ .id = @intCast(id), .log = &calls };
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 8, .height = 3 }, .cell_size = .{} };
    const top_order = [_]u8{ 0, 1, 3, 4, 2 };
    const bottom_order = [_]u8{ 4, 3, 1, 0, 2 };
    const top_origins = [_][5]u16{
        .{ 0, 0, 0, 0, 0 },
        .{ 0, 1, 1, 1, 1 },
        .{ 0, 1, 2, 2, 2 },
        .{ 0, 1, 2, 2, 3 },
        .{ 0, 1, 2, 2, 3 },
        .{ 0, 1, 2, 3, 4 },
    };
    const bottom_origins = [_][5]u16{
        .{ 0, 0, 0, 0, 0 },
        .{ 0, 0, 0, 0, 0 },
        .{ 0, 0, 0, 0, 1 },
        .{ 0, 0, 1, 1, 2 },
        .{ 0, 1, 2, 2, 3 },
        .{ 0, 1, 2, 3, 4 },
    };
    for ([_]@FieldType(BoundedColumn, "priority"){ .top, .bottom }) |priority| {
        const column: BoundedColumn = .{
            .before = &.{ probes[0].widget(), probes[1].widget() },
            .fill = probes[2].widget(),
            .after = &.{ probes[3].widget(), probes[4].widget() },
            .priority = priority,
        };
        const order = if (priority == .top) top_order else bottom_order;
        const expected_origins = if (priority == .top) top_origins else bottom_origins;
        for (expected_origins, 0..) |origins, height| {
            calls.clearRetainingCapacity();
            const rows: u16 = @intCast(height);
            const surface = try column.widget().draw(ctx.withConstraints(.{ .width = 4, .height = rows }, .{ .width = 8, .height = rows }));
            try std.testing.expectEqual(vxfw.Size{ .width = 8, .height = rows }, surface.size);
            try std.testing.expectEqual(probes.len, calls.items.len);
            try std.testing.expectEqual(probes.len, surface.children.len);
            for (calls.items, order, 0..) |call, id, step| {
                try std.testing.expectEqual(id, call.id);
                try std.testing.expectEqual(vxfw.Size{}, call.min);
                try std.testing.expectEqual(vxfw.MaxSize{ .width = 8, .height = rows -| @as(u16, @intCast(step)) }, call.max);
            }
            for (surface.children, &probes, origins) |child, *probe, row| {
                try std.testing.expect(child.surface.widget.eql(probe.widget()));
                try std.testing.expectEqual(vxfw.RelativePoint{ .col = 0, .row = row }, child.origin);
                try std.testing.expect(row + child.surface.size.height <= rows);
            }
        }
        calls.clearRetainingCapacity();
        const zero_width = try column.widget().draw(ctx.withConstraints(.{}, .{ .width = 0, .height = 3 }));
        try std.testing.expectEqual(vxfw.Size{}, zero_width.size);
        try std.testing.expectEqual(0, zero_width.children.len);
        try std.testing.expectEqual(0, calls.items.len);
    }
}

test "keeps child metadata after the cell arena resets" {
    const vaxis = @import("../main.zig");
    const top: vxfw.Text = .{ .text = "a" };
    const body: vxfw.Text = .{ .text = "b" };
    const bottom: vxfw.Text = .{ .text = "c" };
    const column: BoundedColumn = .{ .before = &.{top.widget()}, .fill = body.widget(), .after = &.{bottom.widget()} };
    var storage: [8]vaxis.Cell = undefined;
    var cells = std.heap.FixedBufferAllocator.init(std.mem.sliceAsBytes(&storage));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = cells.allocator(), .min = .{}, .max = .{ .width = 1, .height = 3 }, .cell_size = .{} };
    const surface = try column.widget().draw(ctx);
    try std.testing.expectEqual(0, surface.buffer.len);
    const start = @intFromPtr(&storage);
    const end = start + @sizeOf(@TypeOf(storage));
    for (surface.children) |child| {
        try std.testing.expectEqual(1, child.surface.buffer.len);
        const address = @intFromPtr(child.surface.buffer.ptr);
        try std.testing.expect(address >= start and address + @sizeOf(vaxis.Cell) <= end);
    }
    cells.reset();
    @memset(std.mem.sliceAsBytes(&storage), 0xaa);
    try std.testing.expectEqual(3, surface.children.len);
    try std.testing.expectEqual(2, surface.children[2].origin.row);
    try std.testing.expect(surface.children[2].surface.widget.eql(bottom.widget()));
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}

test "BoundedColumn clips over-height natural and fill surfaces" {
    const vaxis = @import("../main.zig");
    const child: vxfw.Text = .{ .text = "body" };
    const border: vxfw.Border = .{ .child = child.widget() };
    const Probe = struct {
        fn widget(self: *const @This()) vxfw.Widget {
            return .{ .userdata = @constCast(self), .drawFn = drawProbe, .eventHandler = event };
        }

        fn event(_: *anyopaque, _: *vxfw.EventContext, _: vxfw.Event) !void {}

        fn drawProbe(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = ctx.max.width.?, .height = 2 });
            @memset(surface.buffer, .{ .char = .{ .grapheme = "x", .width = 1 } });
            return surface;
        }
    };
    const probe: Probe = .{};
    const padding: vxfw.Padding = .{ .child = probe.widget(), .padding = vxfw.Padding.vertical(1) };
    const footer: vxfw.Text = .{ .text = "footer" };
    const width = 8;
    for ([_]vxfw.Widget{ border.widget(), padding.widget() }) |oversized| {
        for ([_]bool{ false, true }) |fill| {
            const column: BoundedColumn = .{
                .before = if (fill) &.{} else &.{oversized},
                .fill = if (fill) oversized else null,
                .after = &.{footer.widget()},
            };
            for ([_]u16{ 0, 1, 2, 3 }) |height| {
                var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer arena.deinit();
                const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} };
                const surface = try column.widget().draw(ctx);
                try std.testing.expectEqual(height, surface.size.height);
                try std.testing.expectEqual(height -| 1, surface.children[0].surface.size.height);
                try std.testing.expectEqual(height -| 1, surface.children[1].origin.row);
                if (height == 0) continue;
                var screen = try vaxis.Screen.init(std.testing.allocator, .{ .cols = width, .rows = height, .x_pixel = 0, .y_pixel = 0 });
                defer screen.deinit(std.testing.allocator);
                try surface.render(.{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &screen }, footer.widget());
                try std.testing.expectEqualStrings("f", screen.readCell(0, height - 1).?.char.grapheme);
                try std.testing.expect(!std.mem.eql(u8, "x", screen.readCell(width - 1, height - 1).?.char.grapheme));
                var hits: std.ArrayList(vxfw.HitResult) = .empty;
                try surface.hitTest(arena.allocator(), &hits, .{ .row = height - 1, .col = width - 1 });
                try std.testing.expectEqual(0, hits.items.len);
                if (height == 3 and oversized.eql(padding.widget())) {
                    try std.testing.expectEqualStrings("x", screen.readCell(width - 1, 1).?.char.grapheme);
                    try surface.hitTest(arena.allocator(), &hits, .{ .row = 1, .col = width - 1 });
                    try std.testing.expectEqual(1, hits.items.len);
                    try std.testing.expect(hits.items[0].widget.eql(probe.widget()));
                }
            }
        }
    }
}
