const std = @import("std");

/// The selection a reply is for
pub const Location = enum { clipboard, primary };

/// A borrowed view of an OSC 5522 offer. Valid while selecting a representation.
pub const Types = struct {
    location: Location = .clipboard,
    /// A one-time password. A read that sends it gets the pasted data without
    /// a permission prompt.
    password: ?[]const u8 = null,
    /// The MIME types, separated by whitespace
    list: []const u8,

    pub fn iterator(self: Types) std.mem.TokenIterator(u8, .any) {
        return std.mem.tokenizeAny(u8, self.list, " \t\r\n\x0b\x0c");
    }
};
