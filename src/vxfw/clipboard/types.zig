const std = @import("std");
const Widget = @import("../vxfw.zig").Widget;

pub const Options = struct {
    /// Called with the App root on the event thread. Return null when no paste is accepted.
    /// Otherwise return a generation that changes whenever the destination is invalidated,
    /// even if the same destination becomes eligible again within one event handler.
    currentTarget: *const fn (Widget) ?u64,
    /// In descending order of preference. Keep the slice alive until App.run returns.
    choices: []const Choice,
    /// Maximum idle interval between frames of a pending offer or read.
    idle_timeout: std.Io.Duration,
};

pub const Mime = enum { png, jpeg, text, tiff };

pub const Choice = union(enum) {
    read: struct { mime: Mime, max_bytes: usize },
    /// Let the application read this representation from the system clipboard.
    /// Only applies to clipboard offers, never primary selection offers.
    delegate: Mime,
};

pub const Failure = enum { invalid, unavailable, timed_out, text_too_long, image_too_large };

/// Delivered synchronously to the App root. Both the result and text bytes borrow
/// storage through the handler. Image bytes transfer only through takeImage.
pub const Result = struct {
    generation: u64,
    outcome: union(enum) {
        text: []const u8,
        image: Image,
        delegated: Mime,
        failure: Failure,
    },

    pub const Image = struct {
        mime: Mime,
        bytes: ?[]u8,
    };

    /// Transfers the image once. Free it with the allocator provided to App.init.
    pub fn takeImage(self: *Result) ?[]u8 {
        if (self.outcome != .image) return null;
        const bytes = self.outcome.image.bytes;
        self.outcome.image.bytes = null;
        return bytes;
    }
};
