// Gossip Subsystem

const std = @import("std");
const net = std.Io.net;

const shutdown = @import("../shutdown.zig");
const channel = @import("../channel.zig");
const packet = @import("../net/packet.zig");
const receiver = @import("../net/receiver.zig");

const PacketChannel = channel.Channel(*packet.Packet);

pub const Gossip = struct {
    ch: *PacketChannel,
    pool: *packet.PacketPool,

    pub fn init(gossip_ch: *PacketChannel, pool: *packet.PacketPool) Gossip {
        return .{
            .ch = gossip_ch,
            .pool = pool,
        };
    }

    pub fn stop(self: *Gossip) void {
        self.recv.stop();
    }

    pub fn deinit(self: *Gossip) void {
        self.recv.deinit();
    }

    pub fn run(self: *Gossip, io: std.Io, sd: *shutdown.Shutdown) void {
        defer sd.request(io);

        std.debug.print("Gossip Subsystem running (0.0.0.0:8001)\n", .{});

        while (!sd.isRequested()) {
            const pkt = (self.ch.recv(io) catch |e| {
                std.debug.print("fail to recv packet from channel {any}", .{e});
                break;
            }) orelse break;

            self.pool.release(io, pkt) catch |e| {
                std.debug.print("fail to release packet {any}", .{e});
            };

            std.debug.print(
                "gossip: {s}\n{d} bytes from {any}\n",
                .{ pkt.buf, pkt.len, pkt.from },
            );
        }
    }
};
