const std = @import("std");
const Io = std.Io;
const net = Io.net;

const solana_zig_node = @import("solana_zig_node");

const Supervisor = solana_zig_node.supervisor.Supervisor;

pub fn main(init: std.process.Init) !void {
    const sup = try Supervisor.init(init.gpa, init.io, .{});
    defer sup.deinit();

    try sup.start();
    sup.hold();
}
