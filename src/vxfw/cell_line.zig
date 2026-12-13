const std = @import("std");
const vaxis = @import("../main.zig");
const vxfw = @import("vxfw.zig");
const cell_line = @This();

const Fit = struct { text: []const u8, width: u16 };

const ClipUnit = enum { codepoint, grapheme };
pub const Viewport = struct { text: []const u8, caret: u16 };

/// Cursor is a byte offset at a boundary of unit. Return the suffix that
/// leaves room for the caret, including text past the right edge.
pub fn viewport(ctx: vxfw.DrawContext, text: []const u8, cursor: usize, width: u16, unit: ClipUnit) Viewport {
    if (width == 0) return .{ .text = text[cursor..], .caret = 0 };
    const prefix = text[0..cursor];
    if (printableAscii(prefix)) {
        const caret: u16 = @intCast(@min(cursor, width - 1));
        return .{ .text = text[cursor - caret ..], .caret = caret };
    }

    var start: usize = 0;
    var graphemes = ctx.graphemeIterator(text);
    var cells = ctx.stringWidth(prefix);
    while (start < cursor and cells >= width) {
        start += switch (unit) {
            .codepoint => std.unicode.utf8ByteSequenceLength(text[start]) catch 1,
            .grapheme => (graphemes.next() orelse break).len,
        };
        cells = ctx.stringWidth(text[start..cursor]);
    }
    return .{ .text = text[start..], .caret = @intCast(@min(cells, width - 1)) };
}

fn printableAscii(text: []const u8) bool {
    for (text) |byte| if (!std.ascii.isPrint(byte)) return false;
    return true;
}

/// Borrow the longest prefix of whole graphemes that fit the line and Cell width.
pub fn fit(ctx: vxfw.DrawContext, text: []const u8, limit: u16) Fit {
    return walk(ctx, text, limit, null);
}

/// Paint up to the exclusive column limit and return the next column.
/// The surface borrows graphemes from text.
pub fn paint(ctx: vxfw.DrawContext, surface: vxfw.Surface, text: []const u8, start: u16, row: u16, style: vaxis.Style, limit: u16) u16 {
    const col = @min(start, limit);
    return col + walk(ctx, text, limit - col, .{ .surface = surface, .row = row, .col = col, .style = style }).width;
}

const Target = struct { surface: vxfw.Surface, row: u16, col: u16, style: vaxis.Style };

fn walk(ctx: vxfw.DrawContext, text: []const u8, limit: u16, target: ?Target) Fit {
    var iter = vaxis.gwidth.ClipIterator.init(text, limit, ctx.widthMethod());
    var width: u16 = 0;
    var end: usize = 0;
    while (iter.next()) |part| {
        if (part.width > std.math.maxInt(@TypeOf((vaxis.Cell{}).char.width))) break;
        if (target) |into| if (part.width != 0) into.surface.writeCell(into.col + width, into.row, .{ .char = .{ .grapheme = part.text, .width = @intCast(part.width) }, .style = into.style });
        width += @intCast(part.width);
        end += part.text.len;
    }
    return .{ .text = text[0..end], .width = width };
}

test cell_line {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 6, .height = 1 }, .cell_size = .{} };
    try std.testing.expectEqualStrings("ab", fit(ctx, "ab\ncd", 6).text);
    const wide = fit(ctx, "a界b", 2);
    try std.testing.expectEqualStrings("a", wide.text);
    try std.testing.expectEqual(@as(u16, 1), wide.width);
    try std.testing.expectEqual(@as(u16, 4), fit(ctx, "a界b", 4).width);
    const surface = try vxfw.Surface.init(arena.allocator(), undefined, .{ .width = 6, .height = 1 });
    @memset(surface.buffer, .{});
    try std.testing.expectEqual(@as(u16, 5), paint(ctx, surface, "a界bcd", 1, 0, .{}, 5));
    try std.testing.expectEqualStrings("a", surface.readCell(1, 0).char.grapheme);
    try std.testing.expectEqualStrings("界", surface.readCell(2, 0).char.grapheme);
    try std.testing.expectEqualStrings("b", surface.readCell(4, 0).char.grapheme);
    try std.testing.expectEqualStrings(" ", surface.readCell(5, 0).char.grapheme);
    try std.testing.expectEqual(@as(u16, 5), paint(ctx, surface, "x", 7, 0, .{}, 5));
    defer vxfw.DrawContext.init(.unicode);
    for ([_]struct { method: vaxis.gwidth.Method, emoji_width: u16 }{
        .{ .method = .unicode, .emoji_width = 2 },
        .{ .method = .wcwidth, .emoji_width = 4 },
        .{ .method = .no_zwj, .emoji_width = 4 },
    }) |case| {
        vxfw.DrawContext.init(case.method);
        const text = "a👩‍🚀b\nignored";
        const limit = 1 + case.emoji_width;
        const fitted = fit(ctx, text, limit);
        try std.testing.expectEqualStrings("a👩‍🚀", fitted.text);
        try std.testing.expectEqual(limit, fitted.width);
        @memset(surface.buffer, .{});
        try std.testing.expectEqual(limit, paint(ctx, surface, text, 0, 0, .{}, limit));
        try std.testing.expectEqualStrings("a", surface.readCell(0, 0).char.grapheme);
        try std.testing.expectEqualStrings("👩‍🚀", surface.readCell(1, 0).char.grapheme);
    }
}

test "an editor viewport leaves a caret cell and preserves the suffix at every clip boundary" {
    const ctx: vxfw.DrawContext = .{ .arena = undefined, .cell_arena = undefined, .min = .{}, .max = .{}, .cell_size = .{} };
    const cases = [_][]const u8{ "", "https://example.com/v1", "a界b", "a\u{301}界", "♥️👩‍🚀🇮🇳", "a\tb" };
    for (cases) |text| {
        for (std.enums.values(ClipUnit)) |unit| {
            var cursor: usize = 0;
            var cursors = ctx.graphemeIterator(text);
            while (true) {
                for (0..text.len + 2) |width| {
                    const got = viewport(ctx, text, cursor, @intCast(width), unit);
                    var start: usize = 0;
                    var graphemes = ctx.graphemeIterator(text);
                    while (start < cursor and ctx.stringWidth(text[start..cursor]) >= width) {
                        start += switch (unit) {
                            .codepoint => std.unicode.utf8ByteSequenceLength(text[start]) catch 1,
                            .grapheme => (graphemes.next() orelse break).len,
                        };
                    }
                    try std.testing.expectEqualStrings(text[start..], got.text);
                    try std.testing.expectEqual(@min(ctx.stringWidth(text[start..cursor]), width -| 1), got.caret);
                }
                if (cursor == text.len) break;
                cursor += switch (unit) {
                    .codepoint => try std.unicode.utf8ByteSequenceLength(text[cursor]),
                    .grapheme => cursors.next().?.len,
                };
            }
        }
    }

    const full_url: [2048]u8 = @splat('x');
    const got = viewport(ctx, &full_url, full_url.len - 5, 24, .codepoint);
    try std.testing.expectEqualStrings(full_url[full_url.len - 28 ..], got.text);
    try std.testing.expectEqual(23, got.caret);
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}

test "a cluster wider than one cell record stops both fitting and painting" {
    defer vxfw.DrawContext.init(.unicode);
    vxfw.DrawContext.init(.no_zwj);
    const ctx: vxfw.DrawContext = .{ .arena = undefined, .cell_arena = undefined, .min = .{}, .max = .{}, .cell_size = .{} };
    const piece = "👩‍";
    var text: [1 + 128 * piece.len + "👩".len]u8 = undefined;
    text[0] = 'a';
    for (0..128) |i| @memcpy(text[1 + i * piece.len ..][0..piece.len], piece);
    @memcpy(text[1 + 128 * piece.len ..], "👩");
    var cells: [300]vaxis.Cell = @splat(.{});
    const surface: vxfw.Surface = .{ .size = .{ .width = cells.len, .height = 1 }, .buffer = &cells, .widget = undefined, .children = &.{} };
    try std.testing.expectEqualStrings("a", fit(ctx, &text, cells.len).text);
    try std.testing.expectEqual(1, paint(ctx, surface, &text, 0, 0, .{}, cells.len));
    try std.testing.expectEqualStrings("a", surface.readCell(0, 0).char.grapheme);
    try std.testing.expectEqualStrings(" ", surface.readCell(1, 0).char.grapheme);
}
