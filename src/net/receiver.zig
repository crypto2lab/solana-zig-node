const std = @import("std");
const net = std.Io.net;

const packet = @import("./packet.zig");
const channel = @import("../channel.zig");

const Packet = packet.Packet;
const PacketPool = packet.PacketPool;
const PacketChannel = channel.Channel(*Packet);

const Socket = net.Socket;

pub const Role = enum {
    /// UDP, bincode-framed CRDS traffic
    gossip,

    turbine,

    /// UDP, responses to repair requests we sent
    repair,

    /// UDP, repair requests other nodes sent us
    serve_repair,
};

pub const Receiver = struct {
    io: std.Io,
    sock: Socket,
    local: net.IpAddress,
    role: Role,

    pool: *PacketPool,
    out: *PacketChannel,

    recv_timeout_ms: std.Io.Timeout,
    running: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    scratch: [packet.PACKET_DATA_SIZE]u8 = undefined,

    pub fn bind(
        io: std.Io,
        addr: net.IpAddress,
        role: Role,
        pool: *PacketPool,
        out: *PacketChannel,
    ) !Receiver {
        const sock = try addr.bind(io, .{ .mode = .dgram, .protocol = .udp });
        errdefer sock.close(io);

        return .{
            .io = io,
            .sock = sock,
            .local = addr,
            .role = role,
            .pool = pool,
            .out = out,
            .recv_timeout_ms = std.Io.Timeout{
                .duration = .{
                    .raw = .fromMilliseconds(100),
                    .clock = .awake,
                },
            },
        };
    }

    pub fn start(self: *Receiver) !void {
        self.running.store(true, .release);

        errdefer self.running.store(false, .release);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    pub fn signalStop(self: *Receiver) void {
        self.running.store(false, .release);
    }

    pub fn join(self: *Receiver) void {
        if (self.thread == null) return;

        self.thread.?.join();
        self.thread = null;
    }

    pub fn stop(self: *Receiver) void {
        self.signalStop();
        self.join();
    }

    pub fn deinit(self: *Receiver) void {
        self.stop();
        self.sock.close(self.io);
    }

    fn run(self: *Receiver) void {
        while (self.running.load(.acquire)) {
            const pkt = self.pool.acquire(self.io) catch |e| {
                std.debug.print(
                    "failed to acquire pool packet slot: {any}",
                    .{e},
                );
                self.drain_sckt(self.recv_timeout_ms);
                continue;
            } orelse {
                std.debug.print(
                    "no more packet slots available",
                    .{},
                );
                self.drain_sckt(self.recv_timeout_ms);
                continue;
            };

            const msg = self.sock.receiveTimeout(
                self.io,
                &pkt.buf,
                self.recv_timeout_ms,
            ) catch |e| {
                self.pool.release(self.io, pkt) catch {
                    std.debug.print(
                        "receiver: error to release incoming message\n",
                        .{},
                    );
                };

                switch (e) {
                    net.Socket.ReceiveTimeoutError.Canceled => break,
                    net.Socket.ReceiveTimeoutError.Timeout => {},
                    else => {
                        std.debug.print(
                            "while receiving messages from socket: {any}",
                            .{e},
                        );
                    },
                }
                continue;
            };

            if (msg.data.len == 0 or msg.flags.trunc or msg.flags.ctrunc) {
                std.debug.print(
                    "receiver: message truncated discarding\n",
                    .{},
                );

                self.pool.release(self.io, pkt) catch {
                    std.debug.print(
                        "receiver: error to release incoming message\n",
                        .{},
                    );
                };
                continue;
            }

            pkt.len = @intCast(msg.data.len);
            pkt.from = msg.from;

            const ts = std.Io.Timestamp.now(self.io, .awake);
            pkt.recv_ns = @intCast(@max(0, ts.nanoseconds));

            const sent = self.out.trySend(self.io, pkt) catch |e| {
                std.debug.print(
                    "receiver: error to send packet through channel: {any}\n",
                    .{e},
                );

                self.pool.release(self.io, pkt) catch {
                    std.debug.print(
                        "receiver: error to release incoming message\n",
                        .{},
                    );
                };
                continue;
            };

            if (!sent) {
                self.pool.release(self.io, pkt) catch {
                    std.debug.print(
                        "receiver: error to release incoming message\n",
                        .{},
                    );
                };
            }
        }
    }

    fn drain_sckt(self: *Receiver, recvTimeout: std.Io.Timeout) void {
        _ = self.sock.receiveTimeout(
            self.io,
            &self.scratch,
            recvTimeout,
        ) catch |e| {
            std.debug.print(
                "failed to receive packet: {any}",
                .{e},
            );
        };
    }
};
