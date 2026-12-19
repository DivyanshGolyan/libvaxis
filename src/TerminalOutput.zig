const std = @import("std");
const Output = @This();
const Writer = std.Io.Writer;

stream: std.Io.File.Writer,
queue: ?Queue = null,

pub const Queue = struct {
    context: *anyopaque,
    enqueue: *const fn (*anyopaque, []const u8) std.Io.File.Writer.Error!void,
};

pub fn init(file: std.Io.File, io: std.Io, buffer: []u8) Output {
    return .{ .stream = file.writerStreaming(io, buffer) };
}

pub fn writer(self: *Output) *Writer {
    return &self.stream.interface;
}

/// Switch on the producer thread. Buffered bytes follow the next drain. Join
/// the consumer before restoring direct writes. The observer's finish argument
/// reports progress on the file only, never admission to the queue.
pub fn route(self: *Output, queue: ?Queue, comptime begin: anytype) void {
    self.queue = queue;
    const Handler = struct {
        fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
            const stream: *std.Io.File.Writer = @fieldParentPtr("interface", w);
            const output: *Output = @fieldParentPtr("stream", stream);
            const observation = begin(output.queue != null);
            var wrote = false;
            defer observation.finish(wrote);
            if (output.queue) |sink| {
                try output.send(sink, w.buffered());
                w.end = 0;
                for (data[0 .. data.len - 1]) |bytes| try output.send(sink, bytes);
                const pattern = data[data.len - 1];
                if (pattern.len != 0) for (0..splat) |_| try output.send(sink, pattern);
                return Writer.countSplat(data, splat);
            }
            const buffered = w.end;
            const n = try std.Io.File.Writer.drain(w, data, splat);
            wrote = n != 0 or w.end < buffered;
            return n;
        }
    };
    self.writer().vtable = if (queue != null) &.{ .drain = Handler.drain } else &.{ .drain = Handler.drain, .sendFile = std.Io.File.Writer.sendFile };
}

fn send(self: *Output, sink: Queue, bytes: []const u8) Writer.Error!void {
    if (bytes.len == 0) return;
    sink.enqueue(sink.context, bytes) catch |err| {
        self.stream.err = err;
        return error.WriteFailed;
    };
}

/// Only the consumer may call this while queued output is active.
pub fn writeAll(self: *Output, bytes: []const u8) std.Io.File.Writer.Error!void {
    try self.stream.file.writeStreamingAll(self.stream.io, bytes);
}

test "queued drain preserves pending bytes, vectors, splats and the underlying write error" {
    const Sink = struct {
        fn enqueue(raw: *anyopaque, bytes: []const u8) std.Io.File.Writer.Error!void {
            const dest: *Writer = @ptrCast(@alignCast(raw));
            dest.writeAll(bytes) catch return error.InputOutput;
        }

        fn begin(queued: bool) @This() {
            std.debug.assert(queued);
            return .{};
        }

        pub fn finish(_: @This(), wrote: bool) void {
            std.debug.assert(!wrote);
        }
    };
    var storage: [8]u8 = undefined;
    var dest = Writer.fixed(&storage);
    var buffer: [2]u8 = undefined;
    var output = Output.init(.stdout(), std.testing.io, &buffer);
    const w = output.writer();
    try w.writeAll("ab");
    output.route(.{ .context = &dest, .enqueue = Sink.enqueue }, Sink.begin);
    var data = [_][]const u8{ "cd", "ef" };
    try w.writeSplatAll(&data, 2);
    try w.flush();
    try std.testing.expectEqualStrings("abcdefef", dest.buffered());
    try w.writeAll("g");
    try std.testing.expectError(error.WriteFailed, w.flush());
    try std.testing.expectEqual(error.InputOutput, output.stream.err.?);
    try std.testing.expectEqualStrings("g", w.buffered());
}
