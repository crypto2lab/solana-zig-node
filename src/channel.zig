//! Bounded multi-producer / single-consumer channel,
//!
//! The producer never blocks but drops instead of waiting the slow consumer
//! The Channel structure holds the items like in a ring, tracking the
//! header and tail, the pop operation removes from the header

const std = @import("std");

pub fn Channel(comptime T: type) type {
    return struct {
        const Self = @This();

        items: []T,
        mask: usize = 0,
        head: usize = 0,
        count: usize = 0,

        mutex: std.Io.Mutex = .init,
        not_empty: std.Io.Condition = .init,
        closed: bool = false,

        pub fn init(gpa: std.mem.Allocator, cap: usize) !Self {
            if (cap == 0 or !std.math.isPowerOfTwo(cap)) return error.EmptyOrNotPowerOfTwo;

            const items = try gpa.alloc(T, cap);
            return .{
                .items = items,
                .mask = cap - 1,
            };
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            gpa.free(self.items);
            self.* = undefined;
        }

        pub fn trySend(self: *Self, io: std.Io, item: T) !bool {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);

            if (self.closed or self.count == self.items.len) {
                return false;
            }

            const tail = (self.head + self.count) & self.mask;
            self.items[tail] = item;
            self.count += 1;
            self.not_empty.signal(io);
            return true;
        }

        pub fn trySendBatch(self: *Self, io: std.Io, items: []const T) !usize {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);

            // channel closed or full of items
            if (self.closed or self.count == self.items.len) {
                return 0;
            }

            const free_space = self.items.len - self.count;
            const sent = @min(free_space, items.len);

            var tail = (self.head + self.count) & self.mask;
            for (items[0..sent]) |item| {
                self.items[tail] = item;
                tail = (tail + 1) & self.mask;
            }
            self.count += sent;

            if (sent > 0) self.not_empty.signal(io);

            return sent;
        }

        pub fn recv(self: *Self, io: std.Io) !?T {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);

            while (self.count == 0) {
                if (self.closed) return null;
                try self.not_empty.wait(io, &self.mutex);
            }

            return self.pop();
        }

        pub fn recvBatch(self: *Self, io: std.Io, out: []T) !usize {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);

            while (self.count == 0) {
                if (self.closed) return 0;
                try self.not_empty.wait(io, &self.mutex);
            }

            const max_items_to_recv = @min(self.count, out.len);
            for (0..max_items_to_recv) |idx| {
                out[idx] = self.pop();
            }

            return max_items_to_recv;
        }

        fn pop(self: *Self) T {
            const item = self.items[self.head];
            self.head = (self.head + 1) & self.mask;
            self.count -= 1;
            return item;
        }

        pub fn close(self: *Self, io: std.Io) !void {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);

            self.closed = true;
            self.not_empty.broadcast(io);
        }

        pub fn len(self: *Self, io: std.Io) !usize {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);
            return self.count;
        }
    };
}

test "channel is FIFO and drops on full instead of blocking" {
    var ch = try Channel(u32).init(std.testing.allocator, 2);
    defer ch.deinit(std.testing.allocator);

    try std.testing.expect(try ch.trySend(std.testing.io, 1));
    try std.testing.expect(try ch.trySend(std.testing.io, 2));
    try std.testing.expect(!(try ch.trySend(std.testing.io, 3)));

    try ch.close(std.testing.io);

    try std.testing.expectEqual(@as(?u32, 1), try ch.recv(std.testing.io));
    try std.testing.expectEqual(@as(?u32, 2), try ch.recv(std.testing.io));

    // since channel is closed and all the items was drained, recv
    // should return null
    try std.testing.expectEqual(null, try ch.recv(std.testing.io));
}

test "trySendBatch fills an empty channel" {
    var ch = try Channel(u32).init(std.testing.allocator, 4);
    defer ch.deinit(std.testing.allocator);

    const items = [_]u32{ 1, 2, 3 };
    try std.testing.expectEqual(@as(usize, 3), try ch.trySendBatch(std.testing.io, &items));
    try std.testing.expectEqual(@as(usize, 3), try ch.len(std.testing.io));
}

test "trySendBatch clamps to remaining capacity and reports the accepted count" {
    var ch = try Channel(u32).init(std.testing.allocator, 4);
    defer ch.deinit(std.testing.allocator);

    const items = [_]u32{ 1, 2, 3, 4, 5, 6 };
    try std.testing.expectEqual(@as(usize, 4), try ch.trySendBatch(std.testing.io, &items));
    try std.testing.expectEqual(@as(usize, 4), try ch.len(std.testing.io));

    // the caller is responsible for the rejected tail; a full channel takes none
    try std.testing.expectEqual(@as(usize, 0), try ch.trySendBatch(std.testing.io, &items));
}

test "trySendBatch tops up a partially filled channel" {
    var ch = try Channel(u32).init(std.testing.allocator, 4);
    defer ch.deinit(std.testing.allocator);

    try std.testing.expect(try ch.trySend(std.testing.io, 1));

    const items = [_]u32{ 2, 3, 4, 5 };
    try std.testing.expectEqual(@as(usize, 3), try ch.trySendBatch(std.testing.io, &items));
    try std.testing.expectEqual(@as(usize, 4), try ch.len(std.testing.io));
}

test "trySendBatch preserves FIFO order" {
    var ch = try Channel(u32).init(std.testing.allocator, 4);
    defer ch.deinit(std.testing.allocator);

    const items = [_]u32{ 10, 20, 30 };
    try std.testing.expectEqual(@as(usize, 3), try ch.trySendBatch(std.testing.io, &items));

    try std.testing.expectEqual(@as(?u32, 10), try ch.recv(std.testing.io));
    try std.testing.expectEqual(@as(?u32, 20), try ch.recv(std.testing.io));
    try std.testing.expectEqual(@as(?u32, 30), try ch.recv(std.testing.io));
}

test "trySendBatch wraps around the ring" {
    var ch = try Channel(u32).init(std.testing.allocator, 4);
    defer ch.deinit(std.testing.allocator);

    const first = [_]u32{ 1, 2, 3 };
    try std.testing.expectEqual(@as(usize, 3), try ch.trySendBatch(std.testing.io, &first));

    // drain two, moving head to 2 so the next batch must wrap past the end
    try std.testing.expectEqual(@as(?u32, 1), try ch.recv(std.testing.io));
    try std.testing.expectEqual(@as(?u32, 2), try ch.recv(std.testing.io));

    const second = [_]u32{ 4, 5, 6 };
    try std.testing.expectEqual(@as(usize, 3), try ch.trySendBatch(std.testing.io, &second));
    try std.testing.expectEqual(@as(usize, 4), try ch.len(std.testing.io));

    try std.testing.expectEqual(@as(?u32, 3), try ch.recv(std.testing.io));
    try std.testing.expectEqual(@as(?u32, 4), try ch.recv(std.testing.io));
    try std.testing.expectEqual(@as(?u32, 5), try ch.recv(std.testing.io));
    try std.testing.expectEqual(@as(?u32, 6), try ch.recv(std.testing.io));
}

// trySendBatch carries its own `tail` across the loop instead of deriving it
// from head/count per item. Lapping the ring many times is what catches that
// carried value drifting out of step with head/count.
test "trySendBatch stays in step with the ring across many laps" {
    var ch = try Channel(u32).init(std.testing.allocator, 4);
    defer ch.deinit(std.testing.allocator);

    var out: [3]u32 = undefined;
    var next: u32 = 0;
    for (0..64) |_| {
        const batch = [_]u32{ next, next + 1, next + 2 };
        try std.testing.expectEqual(@as(usize, 3), try ch.trySendBatch(std.testing.io, &batch));
        try std.testing.expectEqual(@as(usize, 3), try ch.recvBatch(std.testing.io, &out));
        try std.testing.expectEqualSlices(u32, &batch, &out);
        next += 3;
    }
    try std.testing.expectEqual(@as(usize, 0), try ch.len(std.testing.io));
}

// mask == 0 for a single-slot ring, so every index folds to 0 and an off-by-one
// in the carried tail cannot show up as a wrong index -- only as a wrong count.
test "trySendBatch handles a single-slot ring" {
    var ch = try Channel(u32).init(std.testing.allocator, 1);
    defer ch.deinit(std.testing.allocator);

    const items = [_]u32{ 1, 2, 3 };
    try std.testing.expectEqual(@as(usize, 1), try ch.trySendBatch(std.testing.io, &items));
    try std.testing.expectEqual(@as(usize, 0), try ch.trySendBatch(std.testing.io, &items));

    try std.testing.expectEqual(@as(?u32, 1), try ch.recv(std.testing.io));
    try std.testing.expectEqual(@as(usize, 1), try ch.trySendBatch(std.testing.io, items[1..]));
    try std.testing.expectEqual(@as(?u32, 2), try ch.recv(std.testing.io));
}

test "init rejects a capacity that is not a power of two" {
    try std.testing.expectError(
        error.EmptyOrNotPowerOfTwo,
        Channel(u32).init(std.testing.allocator, 3),
    );
    try std.testing.expectError(
        error.EmptyOrNotPowerOfTwo,
        Channel(u32).init(std.testing.allocator, 0),
    );
}

test "trySendBatch takes nothing once closed" {
    var ch = try Channel(u32).init(std.testing.allocator, 4);
    defer ch.deinit(std.testing.allocator);

    try ch.close(std.testing.io);

    const items = [_]u32{ 1, 2 };
    try std.testing.expectEqual(@as(usize, 0), try ch.trySendBatch(std.testing.io, &items));
    try std.testing.expectEqual(@as(usize, 0), try ch.len(std.testing.io));
}

test "trySendBatch accepts an empty slice" {
    var ch = try Channel(u32).init(std.testing.allocator, 4);
    defer ch.deinit(std.testing.allocator);

    const items = [_]u32{};
    try std.testing.expectEqual(@as(usize, 0), try ch.trySendBatch(std.testing.io, &items));
    try std.testing.expectEqual(@as(usize, 0), try ch.len(std.testing.io));
}

test "recvBatch drains in FIFO order up to out.len" {
    var ch = try Channel(u32).init(std.testing.allocator, 4);
    defer ch.deinit(std.testing.allocator);

    // populated with trySend so this test isolates recvBatch
    try std.testing.expect(try ch.trySend(std.testing.io, 1));
    try std.testing.expect(try ch.trySend(std.testing.io, 2));
    try std.testing.expect(try ch.trySend(std.testing.io, 3));

    var out: [2]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 2), try ch.recvBatch(std.testing.io, &out));
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, &out);
    try std.testing.expectEqual(@as(usize, 1), try ch.len(std.testing.io));
}

test "recvBatch returns fewer than out.len when the channel holds fewer" {
    var ch = try Channel(u32).init(std.testing.allocator, 4);
    defer ch.deinit(std.testing.allocator);

    try std.testing.expect(try ch.trySend(std.testing.io, 7));

    var out: [8]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try ch.recvBatch(std.testing.io, &out));
    try std.testing.expectEqual(@as(u32, 7), out[0]);
    try std.testing.expectEqual(@as(usize, 0), try ch.len(std.testing.io));
}

test "recvBatch drains a closed channel before reporting it closed" {
    var ch = try Channel(u32).init(std.testing.allocator, 4);
    defer ch.deinit(std.testing.allocator);

    try std.testing.expect(try ch.trySend(std.testing.io, 1));
    try std.testing.expect(try ch.trySend(std.testing.io, 2));
    try ch.close(std.testing.io);

    var out: [4]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 2), try ch.recvBatch(std.testing.io, &out));
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, out[0..2]);

    // 0 is the closed-and-drained sentinel
    try std.testing.expectEqual(@as(usize, 0), try ch.recvBatch(std.testing.io, &out));
}

test "recvBatch reads back what trySendBatch wrote" {
    var ch = try Channel(u32).init(std.testing.allocator, 8);
    defer ch.deinit(std.testing.allocator);

    const items = [_]u32{ 1, 2, 3, 4, 5 };
    try std.testing.expectEqual(@as(usize, 5), try ch.trySendBatch(std.testing.io, &items));

    var out: [8]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 5), try ch.recvBatch(std.testing.io, &out));
    try std.testing.expectEqualSlices(u32, &items, out[0..5]);
    try std.testing.expectEqual(@as(usize, 0), try ch.len(std.testing.io));
}
