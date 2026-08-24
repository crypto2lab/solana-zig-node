const std = @import("std");
const net = std.Io.net;

const channel = @import("./channel.zig");
const packet = @import("./net/packet.zig");
const receiver = @import("./net/receiver.zig");
const shutdown = @import("./shutdown.zig");

const gossip = @import("./gossip/gossip.zig");

const PacketChannel = channel.Channel(*packet.Packet);

var signal_requested: std.atomic.Value(bool) = .init(false);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    if (signal_requested.swap(true, .release)) std.process.exit(130);
}

fn installSignalHandlers() void {
    var act: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };

    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}

pub const Config = struct {
    gossip_host: []const u8 = "0.0.0.0",
    gossip_port: u16 = 8001,
    pool_cap: usize = 8192,
    gossip_ch_cap: usize = 1024,
    pool_interval_ms: i64 = 100,
    install_sighandlers: bool = true,
};

pub const GossipPipiline = struct {
    recv: receiver.Receiver,
    ch: PacketChannel,
    gossip: gossip.Gossip,
    thread: ?std.Thread = null,

    pub fn init(
        self: *GossipPipiline,
        gpa: std.mem.Allocator,
        io: std.Io,
        pool: *packet.PacketPool,
        config: Config,
    ) !void {
        self.thread = null;

        self.ch = try PacketChannel.init(gpa, config.gossip_ch_cap);
        errdefer self.ch.deinit(gpa);

        const addr = try net.IpAddress.parse(config.gossip_host, config.gossip_port);
        self.recv = try receiver.Receiver.bind(
            io,
            addr,
            .gossip,
            pool,
            &self.ch,
        );

        self.gossip = gossip.Gossip.init(
            &self.ch,
            pool,
        );
    }

    pub fn start(
        self: *GossipPipiline,
        io: std.Io,
        sd: *shutdown.Shutdown,
    ) !void {
        try self.recv.start();
        errdefer self.recv.stop();

        self.thread = try std.Thread.spawn(
            .{},
            gossip.Gossip.run,
            .{ &self.gossip, io, sd },
        );

        // Unsupported on macOS, fine
        if (self.thread) |t| t.setName(io, "gossip") catch {};
    }

    pub fn stop(self: *GossipPipiline, io: std.Io) void {
        self.signalStop(io);
        self.join(io);
    }

    pub fn signalStop(
        self: *GossipPipiline,
        io: std.Io,
    ) void {
        self.recv.signalStop();
        self.ch.close(io) catch {};
    }

    pub fn join(
        self: *GossipPipiline,
        io: std.Io,
    ) void {
        _ = io;
        self.recv.join();
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    pub fn drain(
        self: *GossipPipiline,
        io: std.Io,
        pool: *packet.PacketPool,
    ) void {
        var leftover: [64]*packet.Packet = undefined;
        while (true) {
            const n = self.ch.recvBatch(io, &leftover) catch break;
            if (n == 0) break;
            _ = pool.releaseBatch(io, leftover[0..n]);
        }
    }

    pub fn deinit(
        self: *GossipPipiline,
        gpa: std.mem.Allocator,
        io: std.Io,
    ) void {
        _ = io;
        self.recv.deinit();
        self.ch.deinit(gpa);
    }
};

pub const Supervisor = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    config: Config,

    shutdown: shutdown.Shutdown = .{},

    pool: packet.PacketPool,
    gossip: GossipPipiline,
    stopped: bool = false,

    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        config: Config,
    ) !*Supervisor {
        const spv = try gpa.create(Supervisor);
        errdefer gpa.destroy(spv);

        spv.* = .{
            .gpa = gpa,
            .io = io,
            .config = config,
            .pool = undefined,
            .gossip = undefined,
        };

        spv.pool = try packet.PacketPool.init(gpa, config.pool_cap);
        errdefer spv.pool.deinit(gpa);

        try spv.gossip.init(gpa, io, &spv.pool, config);
        return spv;
    }

    pub fn deinit(self: *Supervisor) void {
        self.stop();
        const gpa = self.gpa; // about to free self
        self.gossip.deinit(gpa, self.io);
        self.pool.deinit(gpa);
        gpa.destroy(self);
    }

    pub fn start(self: *Supervisor) !void {
        if (self.config.install_sighandlers) {
            installSignalHandlers();
        }

        try self.gossip.start(self.io, &self.shutdown);
        errdefer self.gossip.stop(self.io);
    }

    pub fn hold(self: *Supervisor) void {
        const poll: std.Io.Timeout = .{
            .duration = .{
                .raw = .fromMilliseconds(self.config.pool_interval_ms),
                .clock = .awake,
            },
        };

        while (!self.shutdown.isRequested() and !signal_requested.load(.acquire)) {
            self.shutdown.event.waitTimeout(self.io, poll) catch {};
        }

        self.stop();
    }

    pub fn stop(self: *Supervisor) void {
        if (self.stopped) return;
        self.stopped = true;
        self.shutdown.request(self.io);

        self.gossip.signalStop(self.io);
        self.gossip.join(self.io);
        self.gossip.drain(self.io, &self.pool);

        const avail = self.pool.available(self.io) catch return;
        if (avail != self.config.pool_cap) {
            std.debug.print(
                "pool leak at shutdown: {d}/{d} slots\n",
                .{ avail, self.config.pool_cap },
            );
        }
    }
};
