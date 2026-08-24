//! Fixed-size datagram buffers and the pool that owns them.
//!
//! Solana exchanged informations fits on one MTU-bounded datagram
//! Buffers are allocated once at startup and recycled forever

const std = @import("std");
const net = std.Io.net;

/// IPV6 min link MTU (1280) minus 48 bytes (reserved for IPV6 + UDP headers)
pub const PACKET_DATA_SIZE: usize = 1232;

/// A received datagram owned by the pool, borrowed by exactly one
/// subsystem at a time.
pub const Packet = struct {
    buf: [PACKET_DATA_SIZE]u8 align(64),
    recv_ns: u64,
    from: net.IpAddress,
    len: u16,

    pub fn data(self: *const Packet) []const u8 {
        return self.buf[0..self.len];
    }
};

/// PacketPool is the ring which holds the received packets, it borrows
/// packets to the subystem that should call `release` when done.
pub const PacketPool = struct {
    slots: []Packet,
    free: []u32,
    in_use: []bool,
    free_count: usize,
    mutex: std.Io.Mutex = .init,

    pub const ReleaseError = error{ ForeignPacket, NotAcquired };
    pub const InitError = std.mem.Allocator.Error || error{InvalidCapacity};

    pub fn init(gpa: std.mem.Allocator, cap: usize) InitError!PacketPool {
        if (cap == 0 or cap > std.math.maxInt(u32)) return error.InvalidCapacity;

        const slots = try gpa.alloc(Packet, cap);
        errdefer gpa.free(slots);

        const free = try gpa.alloc(u32, cap);
        errdefer gpa.free(free);

        const in_use = try gpa.alloc(bool, cap);
        errdefer gpa.free(in_use);

        for (free, 0..) |*slot, i| slot.* = @intCast(i);
        @memset(in_use, false);

        return .{
            .slots = slots,
            .free = free,
            .in_use = in_use,
            .free_count = cap,
        };
    }

    pub fn deinit(self: *PacketPool, gpa: std.mem.Allocator) void {
        gpa.free(self.slots);
        gpa.free(self.free);
        gpa.free(self.in_use);
        self.* = undefined;
    }

    // acquire returns null when there is no free slot, the caller
    // should not block & wait, just drop and proceed
    pub fn acquire(self: *PacketPool, io: std.Io) std.Io.Cancelable!?*Packet {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);

        if (self.free_count == 0) return null;

        self.free_count -= 1;
        const idx = self.free[self.free_count];
        self.in_use[idx] = true;

        const pkt = &self.slots[idx];
        pkt.len = 0;
        pkt.recv_ns = 0;
        pkt.from = .{ .ip6 = .unspecified(0) };
        return pkt;
    }

    // acquireBatch returns the number of packet slots acquired
    pub fn acquireBatch(self: *PacketPool, io: std.Io, out: []*Packet) !usize {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);

        if (self.free_count == 0) return 0;

        const qty_slots_to_acquire = @min(self.free_count, out.len);
        self.free_count -= qty_slots_to_acquire;

        for (0..qty_slots_to_acquire) |free_idx| {
            const slot_idx = self.free[self.free_count + free_idx];
            self.in_use[slot_idx] = true;

            const pkt = &self.slots[slot_idx];
            pkt.len = 0;
            pkt.recv_ns = 0;
            pkt.from = .{ .ip6 = .unspecified(0) };
            out[free_idx] = pkt;
        }

        return qty_slots_to_acquire;
    }

    pub fn release(self: *PacketPool, io: std.Io, pkt: *Packet) ReleaseError!void {
        const idx = try self.indexOf(pkt);

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (!self.in_use[idx]) return error.NotAcquired;
        self.in_use[idx] = false;

        self.free[self.free_count] = idx;
        self.free_count += 1;
    }

    pub fn releaseBatch(self: *PacketPool, io: std.Io, in: []const *Packet) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        var qty_release: u32 = 0;
        for (in) |slot_to_release| {
            const idx = self.indexOf(slot_to_release) catch return qty_release;

            if (!self.in_use[idx]) {
                return qty_release;
            }

            self.in_use[idx] = false;

            self.free[self.free_count] = idx;
            self.free_count += 1;
            qty_release += 1;
        }

        return qty_release;
    }

    fn indexOf(self: *PacketPool, pkt: *Packet) ReleaseError!u32 {
        const base = @intFromPtr(self.slots.ptr);
        const addr = @intFromPtr(pkt);
        if (addr < base) return error.ForeignPacket;
        const offset = addr - base;
        if (offset % @sizeOf(Packet) != 0) return error.ForeignPacket;
        const idx = offset / @sizeOf(Packet);
        if (idx >= self.slots.len) return error.ForeignPacket;
        return @intCast(idx);
    }

    pub fn available(self: *PacketPool, io: std.Io) !usize {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);

        return self.free_count;
    }
};

test "pool acquire and release" {
    var pool = try PacketPool.init(std.testing.allocator, 4);
    defer pool.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 4), pool.available(std.testing.io));

    const a = (try pool.acquire(std.testing.io)).?;
    const b = (try pool.acquire(std.testing.io)).?;
    try std.testing.expectEqual(@as(usize, 2), try pool.available(std.testing.io));
    try std.testing.expect(a != b);

    try pool.release(std.testing.io, a);
    try pool.release(std.testing.io, b);
    try std.testing.expectEqual(@as(usize, 4), pool.available(std.testing.io));
}

test "pool exhausted returns null" {
    var pool = try PacketPool.init(std.testing.allocator, 2);
    defer pool.deinit(std.testing.allocator);

    _ = (try pool.acquire(std.testing.io)).?;
    _ = (try pool.acquire(std.testing.io)).?;
    try std.testing.expect((try pool.acquire(std.testing.io)) == null);
}

test "acquireBatch fills out and returns distinct packets" {
    var pool = try PacketPool.init(std.testing.allocator, 8);
    defer pool.deinit(std.testing.allocator);

    var out: [4]*Packet = undefined;
    try std.testing.expectEqual(@as(usize, 4), try pool.acquireBatch(std.testing.io, &out));
    try std.testing.expectEqual(@as(usize, 4), try pool.available(std.testing.io));

    for (out, 0..) |a, i| {
        for (out[i + 1 ..]) |b| try std.testing.expect(a != b);
    }
}

test "acquireBatch clamps to the free count" {
    var pool = try PacketPool.init(std.testing.allocator, 3);
    defer pool.deinit(std.testing.allocator);

    var out: [8]*Packet = undefined;
    try std.testing.expectEqual(@as(usize, 3), try pool.acquireBatch(std.testing.io, &out));
    try std.testing.expectEqual(@as(usize, 0), try pool.available(std.testing.io));

    var more: [2]*Packet = undefined;
    try std.testing.expectEqual(@as(usize, 0), try pool.acquireBatch(std.testing.io, &more));
}

test "acquireBatch does not hand out a slot already loaned by acquire" {
    var pool = try PacketPool.init(std.testing.allocator, 4);
    defer pool.deinit(std.testing.allocator);

    const single = (try pool.acquire(std.testing.io)).?;

    var out: [3]*Packet = undefined;
    try std.testing.expectEqual(@as(usize, 3), try pool.acquireBatch(std.testing.io, &out));
    for (out) |p| try std.testing.expect(p != single);

    try std.testing.expectEqual(@as(usize, 0), try pool.available(std.testing.io));
}

test "acquireBatch resets recycled packet fields" {
    var pool = try PacketPool.init(std.testing.allocator, 2);
    defer pool.deinit(std.testing.allocator);

    const a = (try pool.acquire(std.testing.io)).?;
    a.len = 60000;
    a.recv_ns = 12345;
    a.from = .{ .ip4 = .loopback(8001) };
    try pool.release(std.testing.io, a);

    var out: [2]*Packet = undefined;
    try std.testing.expectEqual(@as(usize, 2), try pool.acquireBatch(std.testing.io, &out));
    for (out) |p| {
        try std.testing.expectEqual(@as(u16, 0), p.len);
        try std.testing.expectEqual(@as(u64, 0), p.recv_ns);
        try std.testing.expectEqual(@as(usize, 0), p.data().len);
    }
}

test "releaseBatch returns every packet to the pool" {
    var pool = try PacketPool.init(std.testing.allocator, 8);
    defer pool.deinit(std.testing.allocator);

    var out: [5]*Packet = undefined;
    try std.testing.expectEqual(@as(usize, 5), try pool.acquireBatch(std.testing.io, &out));
    try std.testing.expectEqual(@as(usize, 3), try pool.available(std.testing.io));

    try std.testing.expectEqual(@as(usize, 5), pool.releaseBatch(std.testing.io, &out));
    try std.testing.expectEqual(@as(usize, 8), try pool.available(std.testing.io));

    // and the whole pool is acquirable again
    var again: [8]*Packet = undefined;
    try std.testing.expectEqual(@as(usize, 8), try pool.acquireBatch(std.testing.io, &again));
}

test "releaseBatch accepts an empty slice" {
    var pool = try PacketPool.init(std.testing.allocator, 2);
    defer pool.deinit(std.testing.allocator);

    const empty: []const *Packet = &.{};
    try std.testing.expectEqual(@as(usize, 0), pool.releaseBatch(std.testing.io, empty));
    try std.testing.expectEqual(@as(usize, 2), try pool.available(std.testing.io));
}

test "releaseBatch stops at a foreign packet without releasing it" {
    var pool = try PacketPool.init(std.testing.allocator, 4);
    defer pool.deinit(std.testing.allocator);

    var stack_pkt: Packet = undefined;
    const batch = [_]*Packet{&stack_pkt};
    try std.testing.expectEqual(@as(usize, 0), pool.releaseBatch(std.testing.io, &batch));
    try std.testing.expectEqual(@as(usize, 4), try pool.available(std.testing.io));
}

test "releaseBatch stops at a double release" {
    var pool = try PacketPool.init(std.testing.allocator, 4);
    defer pool.deinit(std.testing.allocator);

    var out: [2]*Packet = undefined;
    try std.testing.expectEqual(@as(usize, 2), try pool.acquireBatch(std.testing.io, &out));
    try std.testing.expectEqual(@as(usize, 2), pool.releaseBatch(std.testing.io, &out));

    // second pass releases nothing and leaves the free count untouched
    try std.testing.expectEqual(@as(usize, 0), pool.releaseBatch(std.testing.io, &out));
    try std.testing.expectEqual(@as(usize, 4), try pool.available(std.testing.io));
}

// releaseBatch is partial-with-a-count, not all-or-nothing: it releases the
// prefix it can and returns how far it got. A returned count < in.len means
// the caller still owns in[count..] and must deal with the tail itself.
test "releaseBatch reports the prefix it released before stopping" {
    var pool = try PacketPool.init(std.testing.allocator, 4);
    defer pool.deinit(std.testing.allocator);

    var out: [2]*Packet = undefined;
    try std.testing.expectEqual(@as(usize, 2), try pool.acquireBatch(std.testing.io, &out));
    try std.testing.expectEqual(@as(usize, 2), try pool.available(std.testing.io));

    var stack_pkt: Packet = undefined;
    const batch = [_]*Packet{ out[0], &stack_pkt, out[1] };

    // out[0] goes back, then the foreign pointer halts the run
    try std.testing.expectEqual(@as(usize, 1), pool.releaseBatch(std.testing.io, &batch));
    try std.testing.expectEqual(@as(usize, 3), try pool.available(std.testing.io));

    // out[1] was never reached, so it is still on loan and still releasable
    try pool.release(std.testing.io, out[1]);
    try std.testing.expectEqual(@as(usize, 4), try pool.available(std.testing.io));
}

test "batch and single acquire/release share one free list" {
    var pool = try PacketPool.init(std.testing.allocator, 4);
    defer pool.deinit(std.testing.allocator);

    var out: [3]*Packet = undefined;
    try std.testing.expectEqual(@as(usize, 3), try pool.acquireBatch(std.testing.io, &out));

    const single = (try pool.acquire(std.testing.io)).?;
    try std.testing.expectEqual(@as(usize, 0), try pool.available(std.testing.io));
    try std.testing.expect((try pool.acquire(std.testing.io)) == null);

    // release the batch one at a time, and the single one in a batch
    for (out) |p| try pool.release(std.testing.io, p);
    const single_batch = [_]*Packet{single};
    try std.testing.expectEqual(@as(usize, 1), pool.releaseBatch(std.testing.io, &single_batch));

    try std.testing.expectEqual(@as(usize, 4), try pool.available(std.testing.io));
}
