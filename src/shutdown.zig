const std = @import("std");

pub const Shutdown = struct {
    requested: std.atomic.Value(bool) = .init(false),
    event: std.Io.Event = .unset,

    pub fn request(self: *Shutdown, io: std.Io) void {
        if (self.requested.swap(true, .release)) return;
        self.event.set(io);
    }

    pub fn isRequested(self: *const Shutdown) bool {
        return self.requested.load(.acquire);
    }
};
