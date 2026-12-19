const std = @import("std");
const Widget = @import("../vxfw.zig").Widget;

pub const Options = struct {
    /// Called with the App root on the event thread. Return null when no paste is accepted.
    /// Otherwise return a generation that changes whenever the destination is invalidated,
    /// even if the same destination becomes eligible again within one event handler.
    currentTarget: *const fn (Widget) ?u64,
    /// In descending order of preference. Keep choices and MIME names immutable and alive
    /// until App.run returns. Names match whole offer tokens exactly. Names longer
    /// than 255 bytes and the reserved list token "." are ignored. Reads of
    /// "text/plain" require UTF-8. Other representations deliver binary data.
    choices: []const Choice,
    /// Maximum idle interval between frames of a pending offer or read.
    idle_timeout: std.Io.Duration,
};

pub const max_mime_len = 255;

pub const Choice = union(enum) {
    read: struct { mime: []const u8, max_bytes: usize },
    /// Let the application read this representation from the system clipboard.
    /// Only applies to clipboard offers, never primary selection offers.
    delegate: []const u8,
};

pub const Failure = enum { invalid, unavailable, timed_out, text_too_long, binary_too_large };

/// Delivered synchronously to the App root. Both the result and text bytes borrow
/// storage through the handler. MIME names borrow from Options.
/// Binary bytes transfer only through takeBinary.
pub const Result = struct {
    generation: u64,
    outcome: union(enum) {
        text: []const u8,
        binary: Binary,
        delegated: []const u8,
        failure: Failure,
    },

    pub const Binary = struct {
        mime: []const u8,
        bytes: ?[]u8,
    };

    /// Transfers the bytes once. Free it with the allocator provided to App.init.
    pub fn takeBinary(self: *Result) ?[]u8 {
        if (self.outcome != .binary) return null;
        const bytes = self.outcome.binary.bytes;
        self.outcome.binary.bytes = null;
        return bytes;
    }
};
