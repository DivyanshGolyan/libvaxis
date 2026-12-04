const std = @import("std");
const vaxis = @import("../main.zig");

const Allocator = std.mem.Allocator;

const vxfw = @import("vxfw.zig");

const FlexColumn = @This();

children: []const vxfw.FlexItem,

pub fn widget(self: *const FlexColumn) vxfw.Widget {
    return .{
        .userdata = @constCast(self),
        .drawFn = typeErasedDrawFn,
    };
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const self: *const FlexColumn = @ptrCast(@alignCast(ptr));
    return self.draw(ctx);
}

pub fn draw(self: *const FlexColumn, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const max_size = ctx.max.size();
    if (self.children.len == 0) return vxfw.Surface.init(ctx.cell_arena, self.widget(), ctx.min);

    const natural_heights = try ctx.arena.alloc(u16, self.children.len);
    var natural_height: u32 = 0;
    var total_flex: u32 = 0;
    {
        var layout_arena = std.heap.ArenaAllocator.init(ctx.arena);
        defer layout_arena.deinit();
        var layout_cells = std.heap.ArenaAllocator.init(ctx.cell_arena);
        defer layout_cells.deinit();
        const layout_ctx: vxfw.DrawContext = .{
            .min = .{},
            .max = .{ .width = max_size.width },
            .arena = layout_arena.allocator(),
            .cell_arena = layout_cells.allocator(),
            .cell_size = ctx.cell_size,
        };
        for (self.children, natural_heights) |child, *height| {
            const surface = try child.widget.draw(layout_ctx);
            height.* = surface.size.height;
            natural_height +|= height.*;
            total_flex +|= child.flex;
        }
    }

    const children = try ctx.arena.alloc(vxfw.SubSurface, self.children.len);
    const constrained = natural_height > max_size.height;
    const surplus = max_size.height -| natural_height;
    var used_height: u16 = 0;
    var width = ctx.min.width;
    for (self.children, natural_heights, children, 1..) |child, height, *subsurface, i| {
        const available = max_size.height - used_height;
        const requested: u16 = if (child.flex == 0 or constrained)
            height
        else if (i == self.children.len)
            available
        else
            height + @as(u16, @intCast((surplus * child.flex) / total_flex));
        const child_height = @min(requested, available);

        const child_ctx = ctx.withConstraints(
            .{ .width = ctx.min.width, .height = child_height },
            .{ .width = max_size.width, .height = child_height },
        );
        var surface = if (available == 0 and constrained)
            vxfw.Surface.empty(child.widget)
        else
            try child.widget.draw(child_ctx);
        // Some widgets have a minimum drawable height of their own.
        if (surface.size.height > child_height) {
            surface.size.height = child_height;
            if (surface.cursor) |cursor| {
                if (cursor.row >= child_height) surface.cursor = null;
            }
            if (surface.buffer.len != 0)
                surface.buffer = surface.buffer[0 .. @as(usize, surface.size.width) * child_height];
        }

        subsurface.* = .{ .origin = .{ .col = 0, .row = used_height }, .surface = surface };
        width = @max(width, surface.size.width);
        used_height += surface.size.height;
    }

    return .{
        .size = .{ .width = width, .height = @max(ctx.min.height, used_height) },
        .widget = self.widget(),
        .buffer = &.{},
        .children = children,
    };
}

test FlexColumn {
    // Create child widgets
    const Text = @import("Text.zig");
    // Will be height=1, width=3
    const abc: Text = .{ .text = "abc" };
    const def: Text = .{ .text = "def" };
    const ghi: Text = .{ .text = "ghi" };
    const jklmno: Text = .{ .text = "jkl\nmno" };

    // Create the flex column
    const flex_column: FlexColumn = .{
        .children = &.{
            .{ .widget = abc.widget(), .flex = 0 }, // flex=0 means we are our inherent size
            .{ .widget = def.widget(), .flex = 1 },
            .{ .widget = ghi.widget(), .flex = 1 },
            .{ .widget = jklmno.widget(), .flex = 1 },
        },
    };

    // Boiler plate draw context
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    const flex_widget = flex_column.widget();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .cell_arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 16, .height = 16 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const surface = try flex_widget.draw(ctx);
    // FlexColumn expands to max height and widest child
    try std.testing.expectEqual(16, surface.size.height);
    try std.testing.expectEqual(3, surface.size.width);
    // We have four children
    try std.testing.expectEqual(4, surface.children.len);

    // We will track the row we are on to confirm the origins
    var row: u16 = 0;
    // First child has flex=0, it should be it's inherent height
    try std.testing.expectEqual(1, surface.children[0].surface.size.height);
    try std.testing.expectEqual(row, surface.children[0].origin.row);
    // Add the child height each time
    row += surface.children[0].surface.size.height;
    // Let's do some math
    // - We have 4 children to fit into 16 rows. 3 children will be 1 row tall, one will be 2 rows
    //   tall for a total height of 5 rows.
    // - The first child is 1 row and no flex. The rest of the height gets distributed evenly among
    //   the remaining 3 children. The remainder height is 16 - 5 = 11, so each child should get 11 /
    //   3 = 3 extra rows, and the last will receive the remainder
    try std.testing.expectEqual(1 + 3, surface.children[1].surface.size.height);
    try std.testing.expectEqual(row, surface.children[1].origin.row);
    row += surface.children[1].surface.size.height;

    try std.testing.expectEqual(1 + 3, surface.children[2].surface.size.height);
    try std.testing.expectEqual(row, surface.children[2].origin.row);
    row += surface.children[2].surface.size.height;

    try std.testing.expectEqual(2 + 3 + 2, surface.children[3].surface.size.height);
    try std.testing.expectEqual(row, surface.children[3].origin.row);
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}

test "FlexColumn fits natural children into a short viewport" {
    const Text = @import("Text.zig");
    const first: Text = .{ .text = "first\nsecond" };
    const last: Text = .{ .text = "last" };
    const column: FlexColumn = .{ .children = &.{
        .{ .widget = first.widget(), .flex = 0 },
        .{ .widget = last.widget(), .flex = 1 },
    } };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const drawn = try column.widget().draw(.{
        .arena = arena.allocator(),
        .cell_arena = arena.allocator(),
        .min = .{ .width = 6 },
        .max = .{ .width = 10, .height = 1 },
        .cell_size = .{},
    });
    try std.testing.expectEqual(vxfw.Size{ .width = 6, .height = 1 }, drawn.size);
    try std.testing.expectEqual(0, drawn.children[0].origin.row);
    try std.testing.expectEqual(1, drawn.children[0].surface.size.height);
    try std.testing.expectEqualStrings("f", drawn.children[0].surface.buffer[0].char.grapheme);
    try std.testing.expectEqual(1, drawn.children[1].origin.row);
    try std.testing.expectEqual(0, drawn.children[1].surface.size.height);
}

test "FlexColumn crops tall surfaces and respects its minimum size" {
    const Text = @import("Text.zig");
    const Border = @import("Border.zig");
    const text: Text = .{ .text = "inside" };
    const border: Border = .{ .child = text.widget() };
    const column: FlexColumn = .{ .children = &.{.{ .widget = border.widget(), .flex = 0 }} };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .cell_arena = arena.allocator(),
        .min = .{ .width = 6, .height = 1 },
        .max = .{ .width = 10, .height = 1 },
        .cell_size = .{},
    };
    const cropped = try column.draw(ctx);
    try std.testing.expectEqual(1, cropped.size.height);
    const child = cropped.children[0].surface;
    try std.testing.expectEqual(vxfw.Size{ .width = 6, .height = 1 }, child.size);
    try std.testing.expectEqual(6, child.buffer.len);
    try std.testing.expectEqualStrings("╭", child.readCell(0, 0).char.grapheme);

    ctx.min = .{ .width = 9, .height = 4 };
    ctx.max.height = 6;
    const padded = try column.draw(ctx);
    try std.testing.expectEqual(vxfw.Size{ .width = 9, .height = 4 }, padded.size);
    try std.testing.expectEqual(3, padded.children[0].surface.size.height);
}

test "FlexColumn handles large natural heights and flex weights" {
    const Text = @import("Text.zig");
    const SizedBox = @import("SizedBox.zig");
    const text: Text = .{ .text = "" };
    const tall: SizedBox = .{ .child = text.widget(), .size = .{ .height = 256 } };
    const short: SizedBox = .{ .child = text.widget(), .size = .{ .height = 1 } };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .cell_arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 0, .height = 513 },
        .cell_size = .{},
    };

    var tall_items: [258]vxfw.FlexItem = undefined;
    @memset(&tall_items, .{ .widget = tall.widget(), .flex = 255 });
    const crowded: FlexColumn = .{ .children = &tall_items };
    const cropped = try crowded.draw(ctx);
    try std.testing.expectEqual(513, cropped.size.height);
    try std.testing.expectEqual(512, cropped.children[2].origin.row);
    try std.testing.expectEqual(1, cropped.children[2].surface.size.height);
    try std.testing.expectEqual(513, cropped.children[3].origin.row);
    try std.testing.expectEqual(0, cropped.children[3].surface.size.height);

    var short_items: [259]vxfw.FlexItem = undefined;
    @memset(&short_items, .{ .widget = short.widget(), .flex = 255 });
    short_items[258].flex = 0;
    const roomy: FlexColumn = .{ .children = &short_items };
    ctx.max.height = 32_000;
    const expanded = try roomy.draw(ctx);
    try std.testing.expectEqual(124, expanded.children[0].surface.size.height);
    try std.testing.expectEqual(31_992, expanded.children[258].origin.row);
    try std.testing.expectEqual(1, expanded.children[258].surface.size.height);
    try std.testing.expectEqual(31_993, expanded.size.height);
}
