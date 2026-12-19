const std = @import("std");
const protocol = @import("../../clipboard.zig");
const clipboard = @import("types.zig");
const Choice = clipboard.Choice;
const Failure = clipboard.Failure;
const Result = clipboard.Result;

const base64 = std.base64.standard;
const chunk_limit = 4096;
const offer_limit = 4096;
const password_limit = base64.Encoder.calcSize(128);
const header_limit = 512;

const encoded_mime_limit = base64.Encoder.calcSize(clipboard.max_mime_len);

pub const Request = struct {
    buffer: [header_limit + encoded_mime_limit]u8 = undefined,
    len: usize = 0,

    pub fn bytes(self: *const Request) []const u8 {
        return self.buffer[0..self.len];
    }
};

pub const Effect = union(enum) {
    read: Request,
    deliver: Result,
};

pub const Transaction = struct {
    choices: []const Choice,
    phase: union(enum) {
        idle,
        offer: Offer,
        read: Read,
    } = .idle,
    next_id: u64 = 0,
    require_reply_ids: bool = false,

    const Offer = struct {
        epoch: u64,
        location: protocol.Location,
        password: [password_limit]u8 = undefined,
        password_len: usize = 0,
        list: [offer_limit]u8 = undefined,
        list_len: usize = 0,
        discarded: bool = false,

        fn append(self: *Offer, payload: []const u8) bool {
            const end = @min(self.list_len + chunk_limit, self.list.len);
            const chunk = decodeChunk(self.list[self.list_len..end], payload) orelse return false;
            for (chunk) |byte| {
                if (!std.ascii.isPrint(byte) and !std.ascii.isWhitespace(byte)) return false;
            }
            self.list_len += chunk.len;
            return true;
        }

        fn token(self: *const Offer) []const u8 {
            return self.password[0..self.password_len];
        }
    };

    const Read = struct {
        epoch: u64,
        id: u64,
        mime: []const u8,
        limit: usize,
        content: std.ArrayList(u8) = .empty,
        started: bool = false,
        untagged: enum { idle, opening, offer } = .idle,
        outcome: union(enum) { receiving, cancelled, failure: Failure } = .receiving,

        fn clearPayload(self: *Read, allocator: std.mem.Allocator) void {
            self.content.deinit(allocator);
            self.content = .empty;
        }

        fn cancel(self: *Read, allocator: std.mem.Allocator) void {
            self.clearPayload(allocator);
            self.outcome = .cancelled;
        }

        fn fail(self: *Read, allocator: std.mem.Allocator, reason: Failure) void {
            if (self.outcome != .receiving) return;
            self.clearPayload(allocator);
            self.outcome = .{ .failure = reason };
        }

        fn finish(self: *Read, allocator: std.mem.Allocator) ?Effect {
            defer self.clearPayload(allocator);
            switch (self.outcome) {
                .cancelled => return null,
                .failure => |reason| return self.refusal(reason),
                .receiving => {},
            }
            if (!self.started or self.content.items.len == 0) return null;
            if (eql(self.mime, "text/plain") and !std.unicode.utf8ValidateSlice(self.content.items)) return self.refusal(.invalid);
            const bytes = self.content.toOwnedSlice(allocator) catch return self.refusal(.unavailable);
            return .{ .deliver = .{
                .generation = self.epoch,
                .outcome = if (eql(self.mime, "text/plain")) .{ .text = bytes } else .{ .binary = .{ .mime = self.mime, .bytes = bytes } },
            } };
        }

        fn refusal(self: *const Read, reason: Failure) Effect {
            return .{ .deliver = .{ .generation = self.epoch, .outcome = .{ .failure = reason } } };
        }

        fn start(self: *Read, allocator: std.mem.Allocator) void {
            if (self.started) self.fail(allocator, .invalid);
            self.started = true;
        }

        fn skipUntaggedOffer(self: *Read, allocator: std.mem.Allocator, frame: Frame) bool {
            if (self.untagged == .offer) {
                if (frame.status == .DONE) self.untagged = .idle;
                return true;
            }
            if (frame.valid and frame.status == .OK) {
                if (self.untagged == .opening) self.start(allocator);
                // A passwordless opening also starts a legacy response. The next
                // MIME tells us which stream owns it.
                self.untagged = if (frame.password != null) .offer else .opening;
                return true;
            }
            if (self.untagged == .opening) {
                if (frame.status == .DATA and eql(frame.mime orelse "", "Lg==")) {
                    self.untagged = .offer;
                    return true;
                }
                self.untagged = .idle;
                self.start(allocator);
            }
            return false;
        }

        fn append(self: *Read, allocator: std.mem.Allocator, frame: Frame) ?Failure {
            var mime_encoded: [encoded_mime_limit]u8 = undefined;
            const expected = base64.Encoder.encode(&mime_encoded, self.mime);
            if (!eql(frame.mime orelse return .invalid, expected)) return .invalid;
            const size = decodedSize(frame.payload, chunk_limit) orelse return .invalid;
            const old_len = self.content.items.len;
            const limit = self.limit;
            if (size > limit - old_len) return if (eql(self.mime, "text/plain")) .text_too_long else .binary_too_large;
            const needed = old_len + size;
            if (needed > self.content.capacity) {
                const capacity = @min(limit, @max(needed, @max(chunk_limit, self.content.capacity *| 2)));
                self.content.ensureTotalCapacityPrecise(allocator, capacity) catch return .unavailable;
            }
            const dest = self.content.addManyAsSliceAssumeCapacity(size);
            base64.Decoder.decode(dest, frame.payload) catch return .invalid;
            return null;
        }
    };

    pub fn pending(self: *const Transaction) bool {
        return self.phase != .idle;
    }

    pub fn abort(self: *Transaction, allocator: std.mem.Allocator) void {
        switch (self.phase) {
            .idle => {},
            .offer => |*offer| offer.discarded = true,
            .read => |*read| read.cancel(allocator),
        }
    }

    pub fn deinit(self: *Transaction, allocator: std.mem.Allocator) void {
        self.abort(allocator);
        self.phase = .idle;
    }

    pub fn invalidFrame(self: *Transaction, allocator: std.mem.Allocator) void {
        switch (self.phase) {
            .idle => {},
            .offer => |*offer| offer.discarded = true,
            .read => |*read| read.fail(allocator, .invalid),
        }
    }

    pub fn expire(self: *Transaction, allocator: std.mem.Allocator, epoch: ?u64) ?Effect {
        defer self.deinit(allocator);
        return switch (self.phase) {
            .idle => null,
            .offer => |offer| if (offer.epoch == epoch and !offer.discarded)
                .{ .deliver = .{ .generation = offer.epoch, .outcome = .{ .failure = .timed_out } } }
            else
                null,
            .read => |*read| blk: {
                // A late untagged reply cannot be distinguished from the next read.
                self.require_reply_ids = true;
                break :blk if (read.epoch == epoch and read.outcome != .cancelled) read.refusal(.timed_out) else null;
            },
        };
    }

    pub fn receive(self: *Transaction, allocator: std.mem.Allocator, payload: []const u8, epoch: ?u64) ?Effect {
        const frame = Frame.parse(payload);
        if (!frame.is_read) return null;

        switch (self.phase) {
            .idle => if (epoch) |generation| self.beginOffer(frame, generation),
            .offer => return self.receiveOffer(frame, epoch),
            .read => return self.receiveRead(allocator, frame, epoch),
        }
        return null;
    }

    fn beginOffer(self: *Transaction, frame: Frame, epoch: u64) void {
        if (frame.id != null or frame.status != .OK) return;
        self.phase = .{ .offer = .{ .epoch = epoch, .location = frame.location } };
        const offer = &self.phase.offer;
        if (!frame.valid) {
            offer.discarded = true;
            return;
        }
        if (frame.password) |password| {
            @memcpy(offer.password[0..password.len], password);
            offer.password_len = password.len;
        }
    }

    fn receiveOffer(self: *Transaction, frame: Frame, epoch: ?u64) ?Effect {
        if (frame.id != null) return null;
        const offer = &self.phase.offer;
        if (!frame.valid or epoch != offer.epoch or
            (frame.password != null and !eql(frame.password.?, offer.token()))) offer.discarded = true;

        switch (frame.status orelse return null) {
            .OK => {
                if (self.require_reply_ids and offer.password_len == 0 and frame.valid and frame.password != null and epoch != null) {
                    self.beginOffer(frame, epoch.?);
                } else offer.discarded = true;
            },
            .DATA => {
                if (!offer.discarded and (!eql(frame.mime orelse "", "Lg==") or !offer.append(frame.payload))) {
                    offer.discarded = true;
                }
            },
            .DONE => {
                const types: protocol.Types = .{
                    .location = offer.location,
                    .list = offer.list[0..offer.list_len],
                    .password = if (offer.password_len == 0) null else offer.token(),
                };
                const choice = if (offer.discarded) null else preferredChoice(self.choices, types);
                const generation = offer.epoch;
                switch (choice orelse {
                    self.phase = .idle;
                    return null;
                }) {
                    .delegate => |mime| {
                        self.phase = .idle;
                        return .{ .deliver = .{ .generation = generation, .outcome = .{ .delegated = mime } } };
                    },
                    .read => |read| {
                        self.next_id +%= 1;
                        const request = makeRequest(self.next_id, types, read.mime);
                        self.phase = .{ .read = .{ .epoch = generation, .id = self.next_id, .mime = read.mime, .limit = read.max_bytes } };
                        return .{ .read = request };
                    },
                }
            },
            else => self.phase = .idle,
        }
        return null;
    }

    fn receiveRead(self: *Transaction, allocator: std.mem.Allocator, frame: Frame, epoch: ?u64) ?Effect {
        const read = &self.phase.read;
        if (epoch != read.epoch) read.cancel(allocator);
        if (frame.id) |id| {
            var expected: [20]u8 = undefined;
            if (!eql(id, std.fmt.bufPrint(&expected, "{d}", .{read.id}) catch unreachable)) return null;
        } else if (self.require_reply_ids or read.skipUntaggedOffer(allocator, frame)) return null;

        if (!frame.valid or frame.password != null) read.fail(allocator, .invalid);
        switch (frame.status orelse return null) {
            .OK => read.start(allocator),
            .DATA => {
                if (read.outcome != .receiving) return null;
                const failure = if (!read.started) .invalid else read.append(allocator, frame);
                if (failure) |reason| read.fail(allocator, reason);
            },
            .DONE => {
                defer self.phase = .idle;
                return read.finish(allocator);
            },
            else => {
                read.fail(allocator, .unavailable);
                // A valid terminal refusal in place of OK has no DONE.
                if (frame.valid and !read.started) {
                    defer self.phase = .idle;
                    return read.finish(allocator);
                }
            },
        }
        return null;
    }
};

const Status = enum { OK, DATA, DONE, ENOSYS, EPERM, EBUSY, EIO, EINVAL, EFBIG };
const Field = enum { type, status, id, pw, mime, loc };

const Frame = struct {
    is_read: bool = false,
    status: ?Status = null,
    id: ?[]const u8 = null,
    password: ?[]const u8 = null,
    mime: ?[]const u8 = null,
    payload: []const u8 = "",
    location: protocol.Location = .clipboard,
    valid: bool = true,

    fn parse(bytes: []const u8) Frame {
        var result: Frame = .{};
        const first = bytes[0..@min(bytes.len, header_limit + 1)];
        const sep = std.mem.indexOfScalar(u8, first, ';');
        const metadata = if (sep) |i| first[0..i] else first;
        if (sep) |i| result.payload = bytes[i + 1 ..];
        result.valid = metadata.len <= header_limit;
        var fields = std.mem.splitScalar(u8, metadata, ':');
        var seen: std.EnumSet(Field) = .{};
        while (fields.next()) |entry| {
            const i = std.mem.indexOfScalar(u8, entry, '=') orelse {
                result.valid = false;
                continue;
            };
            const key = entry[0..i];
            const value = entry[i + 1 ..];
            if (key.len == 0 or !metadataValue(key) or !metadataValue(value)) result.valid = false;
            const field = std.meta.stringToEnum(Field, key) orelse continue;
            if (seen.contains(field)) {
                result.valid = false;
                continue;
            }
            seen.insert(field);
            switch (field) {
                .type => result.is_read = eql(value, "read"),
                .status => result.status = std.meta.stringToEnum(Status, value),
                .id => result.id = value,
                .pw => {
                    result.password = value;
                    if (!validPassword(value)) result.valid = false;
                },
                .mime => result.mime = value,
                .loc => {
                    if (eql(value, "primary")) result.location = .primary else result.valid = false;
                },
            }
        }
        const data = result.status == .DATA;
        if (result.status == null or data != (result.mime != null) or (!data and result.payload.len != 0)) {
            result.valid = false;
        }
        return result;
    }
};

fn metadataValue(bytes: []const u8) bool {
    for (bytes) |byte| if (byte < '!' or byte > '~') return false;
    return true;
}

fn validPassword(encoded: []const u8) bool {
    if (encoded.len == 0 or encoded.len > password_limit) return false;
    var decoded: [128]u8 = undefined;
    const bytes = decodeChunk(&decoded, encoded) orelse return false;
    return std.unicode.utf8ValidateSlice(bytes);
}

fn decodedSize(encoded: []const u8, limit: usize) ?usize {
    if (encoded.len > base64.Encoder.calcSize(limit)) return null;
    const size = base64.Decoder.calcSizeForSlice(encoded) catch return null;
    if (size > limit) return null;
    return size;
}

fn decodeChunk(buffer: []u8, encoded: []const u8) ?[]const u8 {
    const size = decodedSize(encoded, buffer.len) orelse return null;
    const dest = buffer[0..size];
    base64.Decoder.decode(dest, encoded) catch return null;
    return dest;
}

fn preferredChoice(choices: []const Choice, types: protocol.Types) ?Choice {
    for (choices) |choice| {
        const mime = switch (choice) {
            .read => |read| read.mime,
            .delegate => |mime| if (types.location == .primary) continue else mime,
        };
        if (mime.len > clipboard.max_mime_len or eql(mime, ".")) continue;
        var tokens = types.iterator();
        while (tokens.next()) |token| if (eql(token, mime)) return choice;
    }
    return null;
}

fn makeRequest(id: u64, types: protocol.Types, mime: []const u8) Request {
    var request: Request = .{};
    var writer = std.Io.Writer.fixed(&request.buffer);
    writer.print("\x1b]5522;type=read:id={d}", .{id}) catch unreachable;
    if (types.location == .primary) writer.writeAll(":loc=primary") catch unreachable;
    if (types.password) |password| writer.print(":pw={s}:name=UGFzdGUgZXZlbnQ=", .{password}) catch unreachable;
    var encoded: [encoded_mime_limit]u8 = undefined;
    writer.print(";{s}\x1b\\", .{base64.Encoder.encode(&encoded, mime)}) catch unreachable;
    request.len = writer.end;
    return request;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const testing = std.testing;
const test_choices: []const Choice = &.{
    .{ .read = .{ .mime = "image/png", .max_bytes = 16 * 1024 * 1024 } },
    .{ .read = .{ .mime = "image/jpeg", .max_bytes = 16 * 1024 * 1024 } },
    .{ .read = .{ .mime = "text/plain", .max_bytes = 65_537 } },
    .{ .delegate = "image/tiff" },
};

fn testInput(transaction: *Transaction, epoch: u64, payload: []const u8) !void {
    try testing.expectEqual(null, transaction.receive(testing.allocator, payload, epoch));
}

fn testOffer(transaction: *Transaction, epoch: u64, list: []const u8) !?Effect {
    try testInput(transaction, epoch, "type=read:status=OK");
    try testChunk(transaction, epoch, "type=read:status=DATA:mime=Lg==;", list);
    return transaction.receive(testing.allocator, "type=read:status=DONE", epoch);
}

fn testChunk(transaction: *Transaction, epoch: u64, header: []const u8, data: []const u8) !void {
    var packet: [header_limit + 1 + base64.Encoder.calcSize(chunk_limit + 1)]u8 = undefined;
    @memcpy(packet[0..header.len], header);
    const body = base64.Encoder.encode(packet[header.len..], data);
    try testInput(transaction, epoch, packet[0 .. header.len + body.len]);
}

test "SUI-122 OSC 5522 clipboard offers request only a supported representation" {
    {
        const suffix: [clipboard.max_mime_len - "application/".len]u8 = @splat('x');
        const name = "application/" ++ suffix;
        var transaction: Transaction = .{ .choices = &.{
            .{ .read = .{ .mime = ".", .max_bytes = 1 } },
            .{ .read = .{ .mime = name ++ "y", .max_bytes = 1 } },
            .{ .read = .{ .mime = name, .max_bytes = 1 } },
        } };
        defer transaction.deinit(testing.allocator);
        const request = (try testOffer(&transaction, 1, ". " ++ name ++ "y " ++ name)).?.read;
        var encoded: [encoded_mime_limit]u8 = undefined;
        _ = base64.Encoder.encode(&encoded, name);
        try testing.expectEqualStrings("\x1b]5522;type=read:id=1;" ++ encoded ++ "\x1b\\", request.bytes());
        try testInput(&transaction, 1, "type=read:status=OK:id=1");
        try testInput(&transaction, 1, "type=read:status=DATA:id=1:mime=" ++ encoded ++ ";/w==");
        var result = transaction.receive(testing.allocator, "type=read:status=DONE:id=1", 1).?.deliver;
        const bytes = result.takeBinary().?;
        defer testing.allocator.free(bytes);
        try testing.expectEqualStrings(name, result.outcome.binary.mime);
        try testing.expectEqualStrings("\xff", bytes);
    }
    {
        const cases = [_]struct { list: []const u8, type_payload: ?[]const u8 = null, local: bool = false }{
            .{ .list = "text/plain image/jpeg image/tiff image/png\n", .type_payload = "aW1hZ2UvcG5n" },
            .{ .list = "image/tiff\x0bimage/png\x0ctext/plain", .type_payload = "aW1hZ2UvcG5n" },
            .{ .list = "image/png\timage/jpeg", .type_payload = "aW1hZ2UvcG5n" },
            .{ .list = "image/tiff text/plain image/jpeg\r\n", .type_payload = "aW1hZ2UvanBlZw==" },
            .{ .list = "image/tiff text/plain blah\n", .type_payload = "dGV4dC9wbGFpbg==" },
            .{ .list = "text/html image/tiff", .local = true },
            .{ .list = "text/uri-list text/html text/plain-extra" },
            .{ .list = "" },
        };
        for (cases) |case| {
            var transaction: Transaction = .{ .choices = test_choices };
            defer transaction.deinit(testing.allocator);
            const result = try testOffer(&transaction, 17, case.list);
            if (case.type_payload) |encoded| {
                var output: [128]u8 = undefined;
                const expected = try std.fmt.bufPrint(&output, "\x1b]5522;type=read:id=1;{s}\x1b\\", .{encoded});
                try testing.expectEqualStrings(expected, result.?.read.bytes());
            } else if (case.local) {
                try testing.expectEqual(@as(u64, 17), result.?.deliver.generation);
                try testing.expectEqualStrings("image/tiff", result.?.deliver.outcome.delegated);
            } else {
                try testing.expectEqual(null, result);
            }
        }
    }
    for ([_]usize{ offer_limit, offer_limit + 1 }) |size| {
        var transaction: Transaction = .{ .choices = test_choices };
        defer transaction.deinit(testing.allocator);
        var storage: [offer_limit + 1]u8 = @splat(' ');
        const list = storage[0..size];
        @memcpy(list[0.."text/plain".len], "text/plain");
        @memcpy(list[size - "image/png".len ..], "image/png");
        const png_suffix = "/png";
        const split = size - png_suffix.len;
        try testInput(&transaction, 25, "type=read:status=OK");
        try testChunk(&transaction, 25, "type=read:status=DATA:mime=Lg==;", list[0..split]);
        try testChunk(&transaction, 25, "type=read:status=DATA:mime=Lg==;", list[split..]);
        const effect = transaction.receive(testing.allocator, "type=read:status=DONE", 25);
        if (size == offer_limit) {
            const read = (effect orelse return error.TestExpectedClipboardRead).read;
            try testing.expectEqualStrings("\x1b]5522;type=read:id=1;aW1hZ2UvcG5n\x1b\\", read.bytes());
        } else try testing.expectEqual(null, effect);
    }
    {
        var transaction: Transaction = .{ .choices = test_choices };
        defer transaction.deinit(testing.allocator);
        try testInput(&transaction, 41, "type=read:status=OK:loc=primary:pw=c2VjcmV0NDU2");
        try testChunk(&transaction, 41, "type=read:status=DATA:mime=Lg==:pw=c2VjcmV0NDU2;", "text/html text/plain\n");
        const read = transaction.receive(testing.allocator, "type=read:status=DONE:pw=c2VjcmV0NDU2", 41).?.read;
        try testing.expectEqualStrings("\x1b]5522;type=read:id=1:loc=primary:pw=c2VjcmV0NDU2:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\", read.bytes());
        try testInput(&transaction, 41, "type=read:status=OK:loc=primary");
        try testInput(&transaction, 41, "type=read:status=DATA:mime=dGV4dC9wbGFpbg==;SGVsbG8sIA==");
        try testInput(&transaction, 41, "type=read:status=DATA:mime=dGV4dC9wbGFpbg==;d29ybGQh");
        const text = transaction.receive(testing.allocator, "type=read:status=DONE", 41).?.deliver;
        defer testing.allocator.free(text.outcome.text);
        try testing.expectEqual(@as(u64, 41), text.generation);
        try testing.expectEqualStrings("Hello, world!", text.outcome.text);
    }
    {
        var transaction: Transaction = .{ .choices = test_choices };
        defer transaction.deinit(testing.allocator);
        try testChunk(&transaction, 1, "type=read:status=DATA:mime=Lg==;", "text/plain");
        try testInput(&transaction, 1, "type=read:status=DONE");
        for ([_][]const u8{
            "type=read:status=OK:pw=YWJj\x1b\\",
            "type=read:status=OK:pw=YWJj:pw=YWJj",
            "type=read:status=OK:pw=/w==",
            "type=read:status=OK:pw=YR==",
            "type=read:status=OK:loc=invalid",
            "type=read:status=OK:pw=b3RoZXI=",
        }) |frame| {
            try testInput(&transaction, 1, frame);
            try testChunk(&transaction, 1, "type=read:status=DATA:mime=Lg==:pw=YWJj;", "text/plain");
            try testInput(&transaction, 1, "type=read:status=DONE");
        }
        try testInput(&transaction, 2, "type=read:status=OK");
        try testChunk(&transaction, 2, "type=read:status=DATA:mime=Lg==;", "text/plain");
        try testInput(&transaction, 3, "type=read:status=DONE");
        try testing.expect((try testOffer(&transaction, 3, "text/plain")) != null);
    }
    {
        var transaction: Transaction = .{ .choices = test_choices };
        defer transaction.deinit(testing.allocator);
        try testInput(&transaction, 1, "type=read:status=OK:loc=primary");
        try testChunk(&transaction, 1, "type=read:status=DATA:mime=Lg==;", "image/tiff");
        try testInput(&transaction, 1, "type=read:status=DONE");
        try testInput(&transaction, 1, "type=read:status=OK");
        transaction.abort(testing.allocator);
        try testChunk(&transaction, 1, "type=read:status=DATA:mime=Lg==;", "image/tiff");
        try testInput(&transaction, 1, "type=read:status=DONE");
    }
    {
        var transaction: Transaction = .{ .choices = test_choices, .next_id = std.math.maxInt(u64) - 1 };
        defer transaction.deinit(testing.allocator);
        const password: [128]u8 = @splat('p');
        var encoded: [password_limit]u8 = undefined;
        const token = base64.Encoder.encode(&encoded, &password);
        var ok_frame: [header_limit]u8 = undefined;
        try testInput(&transaction, 7, try std.fmt.bufPrint(&ok_frame, "type=read:status=OK:loc=primary:pw={s}", .{token}));
        try testChunk(&transaction, 7, "type=read:status=DATA:mime=Lg==;", "text/plain");
        const request = transaction.receive(testing.allocator, "type=read:status=DONE", 7).?.read;
        try testing.expect(std.mem.startsWith(u8, request.bytes(), "\x1b]5522;type=read:id=18446744073709551615:loc=primary:pw="));
        try testing.expect(std.mem.endsWith(u8, request.bytes(), ":name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\"));
    }
}

test "SUI-117 OSC 5522 clipboard reads settle only the live transaction" {
    {
        var transaction: Transaction = .{ .choices = test_choices };
        defer transaction.deinit(testing.allocator);
        _ = (try testOffer(&transaction, 6, "image/jpeg")).?.read;
        try testInput(&transaction, 6, "type=read:status=OK:id=99");
        try testInput(&transaction, 6, "type=read:status=DATA:id=99:mime=aW1hZ2UvanBlZw==;broken");
        try testInput(&transaction, 6, "type=read:status=DONE:id=99");
        try testInput(&transaction, 6, "type=read:status=OK:id=1");
        try testInput(&transaction, 6, "type=read:status=OK:pw=c2VjcmV0");
        try testChunk(&transaction, 6, "type=read:status=DATA:mime=Lg==;", "text/plain\n");
        try testInput(&transaction, 6, "type=read:status=DONE");
        try testInput(&transaction, 6, "type=read:status=DATA:id=1:mime=aW1hZ2UvanBlZw==;/9j/2Q==");
        var image = transaction.receive(testing.allocator, "type=read:status=DONE:id=1", 6).?.deliver;
        const bytes = image.takeBinary().?;
        defer testing.allocator.free(bytes);
        try testing.expectEqual(@as(u64, 6), image.generation);
        try testing.expectEqualStrings("image/jpeg", image.outcome.binary.mime);
        try testing.expectEqualSlices(u8, &.{ 0xff, 0xd8, 0xff, 0xd9 }, bytes);
        try testing.expectEqual(null, image.takeBinary());
        const request = (try testOffer(&transaction, 7, "image/png")).?.read;
        try testing.expectEqualStrings("\x1b]5522;type=read:id=2;aW1hZ2UvcG5n\x1b\\", request.bytes());
    }
    const OfferOrder = enum { before_read, after_open, after_data };
    for ([_]bool{ false, true }) |tagged| for (std.enums.values(OfferOrder)) |order| {
        var transaction: Transaction = .{ .choices = test_choices };
        defer transaction.deinit(testing.allocator);
        _ = (try testOffer(&transaction, 2, "text/plain")).?.read;
        const ok = if (tagged) "type=read:status=OK:id=1" else "type=read:status=OK";
        const data = if (tagged) "type=read:status=DATA:id=1:mime=dGV4dC9wbGFpbg==;" else "type=read:status=DATA:mime=dGV4dC9wbGFpbg==;";
        const done = if (tagged) "type=read:status=DONE:id=1" else "type=read:status=DONE";
        if (order != .before_read) try testInput(&transaction, 2, ok);
        if (order == .after_data) try testChunk(&transaction, 2, data, "first ");
        try testInput(&transaction, 2, "type=read:status=OK");
        try testChunk(&transaction, 2, "type=read:status=DATA:mime=Lg==;", "image/png");
        try testInput(&transaction, 2, "type=read:status=DONE");
        if (order == .before_read) try testInput(&transaction, 2, ok);
        try testChunk(&transaction, 2, data, "response");
        const result = (transaction.receive(testing.allocator, done, 2) orelse return error.TestExpectedClipboardRead).deliver;
        const text = result.outcome.text;
        defer testing.allocator.free(text);
        try testing.expectEqualStrings(if (order == .after_data) "first response" else "response", text);
    };
    {
        const cases = [_]enum { focus, abort, missing_ok, bad_data, bad_mime, bad_utf8, bad_done, unexpected_offer }{
            .focus, .abort, .missing_ok, .bad_data, .bad_mime, .bad_utf8, .bad_done, .unexpected_offer,
        };
        for (cases) |case| {
            var transaction: Transaction = .{ .choices = test_choices };
            defer transaction.deinit(testing.allocator);
            _ = (try testOffer(&transaction, 1, "text/plain")).?.read;
            if (case != .missing_ok) try testInput(&transaction, 1, "type=read:status=OK:id=1");
            switch (case) {
                .abort => {
                    try testChunk(&transaction, 1, "type=read:status=DATA:id=1:mime=dGV4dC9wbGFpbg==;", "discarded bytes");
                    transaction.abort(testing.allocator);
                },
                .bad_data => try testInput(&transaction, 1, "type=read:status=DATA:id=1:mime=dGV4dC9wbGFpbg==;e!=="),
                .bad_mime => try testInput(&transaction, 1, "type=read:status=DATA:id=1:mime=aW1hZ2UvcG5n;eA=="),
                .bad_utf8 => try testChunk(&transaction, 1, "type=read:status=DATA:id=1:mime=dGV4dC9wbGFpbg==;", "\xff"),
                .unexpected_offer => try testChunk(&transaction, 1, "type=read:status=DATA:mime=Lg==;", "text/plain"),
                else => {},
            }
            try testChunk(&transaction, if (case == .focus) 2 else 1, "type=read:status=DATA:id=1:mime=dGV4dC9wbGFpbg==;", "tail");
            try testInput(&transaction, 1, "type=read:status=DONE:id=99");
            const done = transaction.receive(testing.allocator, if (case == .bad_done) "type=read:status=DONE:id=1;bad" else "type=read:status=DONE:id=1", 1);
            if (case == .focus or case == .abort) {
                try testing.expectEqual(null, done);
            } else {
                try testing.expectEqual(Failure.invalid, done.?.deliver.outcome.failure);
                try testing.expectEqual(@as(u64, 1), done.?.deliver.generation);
            }
            const request = (try testOffer(&transaction, 2, "text/plain")).?.read;
            try testing.expectEqualStrings("\x1b]5522;type=read:id=2;dGV4dC9wbGFpbg==\x1b\\", request.bytes());
        }
    }
    {
        var transaction: Transaction = .{ .choices = test_choices };
        defer transaction.deinit(testing.allocator);
        _ = (try testOffer(&transaction, 1, "text/plain")).?.read;
        try testing.expectEqual(Failure.unavailable, transaction.receive(testing.allocator, "type=read:status=EPERM:id=1", 1).?.deliver.outcome.failure);
        try testing.expect((try testOffer(&transaction, 1, "text/plain")) != null);
    }
    for ([_]bool{ false, true }) |cancelled| {
        var transaction: Transaction = .{ .choices = test_choices };
        defer transaction.deinit(testing.allocator);
        _ = (try testOffer(&transaction, 1, "text/plain")).?.read;
        try testInput(&transaction, 1, "type=read:status=OK:id=1");
        try testChunk(&transaction, 1, "type=read:status=DATA:id=1:mime=dGV4dC9wbGFpbg==;", "timed out");
        if (cancelled) transaction.abort(testing.allocator);
        const expired = transaction.expire(testing.allocator, 1);
        if (cancelled) {
            try testing.expectEqual(null, expired);
        } else {
            try testing.expectEqual(Failure.timed_out, expired.?.deliver.outcome.failure);
            try testing.expectEqual(@as(u64, 1), expired.?.deliver.generation);
        }
        try testing.expect(!transaction.pending());
        try testInput(&transaction, 2, "type=read:status=OK");
        try testInput(&transaction, 2, "type=read:status=OK:pw=dG9rZW4=");
        try testChunk(&transaction, 2, "type=read:status=DATA:mime=Lg==;", "text/plain");
        const next = transaction.receive(testing.allocator, "type=read:status=DONE", 2).?.read;
        try testing.expect(std.mem.indexOf(u8, next.bytes(), "id=2:") != null);
        try testInput(&transaction, 2, "type=read:status=OK:id=2");
        try testInput(&transaction, 2, "type=read:status=DONE:id=1");
        try testChunk(&transaction, 2, "type=read:status=DATA:mime=dGV4dC9wbGFpbg==;", "stale");
        try testInput(&transaction, 2, "type=read:status=DONE");
        try testChunk(&transaction, 2, "type=read:status=DATA:id=2:mime=dGV4dC9wbGFpbg==;", "next");
        const pasted = transaction.receive(testing.allocator, "type=read:status=DONE:id=2", 2).?.deliver;
        defer testing.allocator.free(pasted.outcome.text);
        try testing.expectEqualStrings("next", pasted.outcome.text);
        try testing.expectEqual(@as(u64, 2), pasted.generation);
    }
}

test "SUI-118 OSC 5522 clipboard reads keep data within their byte bounds" {
    {
        const cases = [_]struct { mime: []const u8, wire: []const u8, limit: usize }{
            .{ .mime = "text/plain", .wire = "dGV4dC9wbGFpbg==", .limit = 65_537 },
            .{ .mime = "image/png", .wire = "aW1hZ2UvcG5n", .limit = 16 * 1024 * 1024 },
        };
        for (cases) |case| for ([_]bool{ false, true }) |overflow| {
            var transaction: Transaction = .{ .choices = test_choices };
            defer transaction.deinit(testing.allocator);
            _ = (try testOffer(&transaction, 4, case.mime)).?.read;
            try testInput(&transaction, 4, "type=read:status=OK");
            var header: [128]u8 = undefined;
            const frame = try std.fmt.bufPrint(&header, "type=read:status=DATA:mime={s};", .{case.wire});
            const chunk: [chunk_limit]u8 = @splat('z');
            for (0..case.limit / chunk_limit) |_| try testChunk(&transaction, 4, frame, &chunk);
            if (case.limit % chunk_limit != 0) try testChunk(&transaction, 4, frame, chunk[0 .. case.limit % chunk_limit]);
            if (overflow) try testChunk(&transaction, 4, frame, "x");
            const result = transaction.receive(testing.allocator, "type=read:status=DONE", 4);
            if (overflow) {
                try testing.expectEqual(if (eql(case.mime, "text/plain")) Failure.text_too_long else Failure.binary_too_large, result.?.deliver.outcome.failure);
            } else {
                const bytes = switch (result.?.deliver.outcome) {
                    .binary => |image| image.bytes.?,
                    .text => |text| text,
                    else => return error.UnexpectedEffect,
                };
                defer testing.allocator.free(bytes);
                try testing.expectEqual(case.limit, bytes.len);
                try testing.expectEqual(@as(u8, 'z'), bytes[case.limit - 1]);
            }
            try testing.expect((try testOffer(&transaction, 4, "text/plain")) != null);
        };
    }
    {
        var transaction: Transaction = .{ .choices = test_choices };
        defer transaction.deinit(testing.allocator);
        _ = (try testOffer(&transaction, 4, "text/plain")).?.read;
        try testInput(&transaction, 4, "type=read:status=OK");
        const chunk: [chunk_limit + 1]u8 = @splat('z');
        try testChunk(&transaction, 4, "type=read:status=DATA:mime=dGV4dC9wbGFpbg==;", &chunk);
        try testing.expectEqual(Failure.invalid, transaction.receive(testing.allocator, "type=read:status=DONE", 4).?.deliver.outcome.failure);
    }
    for (0..3) |invalid_at| {
        var transaction: Transaction = .{ .choices = test_choices };
        defer transaction.deinit(testing.allocator);
        _ = (try testOffer(&transaction, 4, "text/plain")).?.read;
        try testInput(&transaction, 4, "type=read:status=OK");
        for (0..3) |index| {
            if (index == invalid_at) transaction.invalidFrame(testing.allocator);
            if (index < 2) try testChunk(&transaction, 4, "type=read:status=DATA:mime=dGV4dC9wbGFpbg==;", "partial");
        }
        try testing.expectEqual(Failure.invalid, transaction.receive(testing.allocator, "type=read:status=DONE", 4).?.deliver.outcome.failure);
    }

    {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        const allocator = failing.allocator();
        var transaction: Transaction = .{ .choices = test_choices };
        defer transaction.deinit(allocator);
        _ = (try testOffer(&transaction, 1, "text/plain")).?.read;
        try testing.expectEqual(null, transaction.receive(allocator, "type=read:status=OK", 1));
        try testing.expectEqual(null, transaction.receive(allocator, "type=read:status=DATA:mime=dGV4dC9wbGFpbg==;eA==", 1));
        try testing.expect(transaction.pending());
        try testing.expectEqual(Failure.unavailable, transaction.receive(allocator, "type=read:status=DONE", 1).?.deliver.outcome.failure);
        try testing.expect(!transaction.pending());
    }
}
