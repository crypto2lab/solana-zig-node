const std = @import("std");
const net = std.Io.net;

pub const ProtocolError = error{
    MissingEntrypointPort,
    InvalidPort,
    InvalidIpTag,
    InvalidShredVersionTag,
};

/// The request written to an entrypoint's ip-echo port.
///
/// Wire format, 21 bytes total: a 4-byte zero header, `port_count`
/// little-endian u16 TCP ports, `port_count` little-endian u16 UDP ports, and
/// a trailing '\n' that terminates the request.
pub const IpEchoInfoRequest = struct {
    tcp_ports: [port_count]u16 = @splat(0),
    udp_ports: [port_count]u16 = @splat(0),

    pub const port_count = 4;
    pub const header_len = 4;
    pub const encoded_len = header_len + 2 * port_count * @sizeOf(u16) + 1;

    comptime {
        std.debug.assert(encoded_len == 21);
    }

    pub fn encode(request: IpEchoInfoRequest) [encoded_len]u8 {
        var buf: [encoded_len]u8 = undefined;
        @memset(buf[0..header_len], 0);
        var i: usize = header_len;
        for (request.tcp_ports ++ request.udp_ports) |port| {
            std.mem.writeInt(u16, buf[i..][0..2], port, .little);
            i += 2;
        }
        buf[encoded_len - 1] = '\n';
        return buf;
    }
};

pub const IpEchoInfoResponse = struct {
    self_ip: net.IpAddress,
    shred_v: ?u16,
};

pub fn ip_echo_exchange(
    io: std.Io,
    entrypoint: []const u8,
    request: IpEchoInfoRequest,
    ipEchoInfo: *IpEchoInfoResponse,
) !void {
    const colon = std.mem.findLast(u8, entrypoint, ":") orelse
        return error.MissingEntrypointPort;
    const host = entrypoint[0..colon];
    const port = std.fmt.parseInt(u16, entrypoint[colon + 1 ..], 10) catch
        return error.InvalidPort;

    const options: net.IpAddress.ConnectOptions = .{
        .mode = .stream,
        .protocol = .tcp,
    };

    var stream: net.Stream = undefined;

    if (net.IpAddress.parse(host, port)) |addr| {
        stream = try addr.connect(io, options);
    } else |_| {
        const host_name: net.HostName = try .init(host);
        stream = try host_name.connect(io, port, options);
    }

    defer stream.close(io);

    const payload = request.encode();
    var wbuf: [IpEchoInfoRequest.encoded_len]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(&payload);
    try w.interface.flush();

    var rbuf: [27]u8 = undefined;
    var r = stream.reader(io, &rbuf);

    // header (00 00 00 00)
    try r.interface.discardAll(4);

    const ip_tag = try r.interface.takeInt(u32, .little);
    const self_ip: net.IpAddress = switch (ip_tag) {
        0 => .{ .ip4 = .{ .bytes = (try r.interface.takeArray(4)).*, .port = 0 } },
        1 => .{ .ip6 = .{ .bytes = (try r.interface.takeArray(16)).*, .port = 0 } },
        else => return error.InvalidIpTag,
    };

    const shred_v: ?u16 = switch (try r.interface.takeByte()) {
        0 => null,
        1 => try r.interface.takeInt(u16, .little),
        else => return error.InvalidShredVersionTag,
    };

    ipEchoInfo.* = .{ .self_ip = self_ip, .shred_v = shred_v };
}

test "encode matches the all-zero reference request" {
    // b"\x00" * 4 + struct.pack("<8H", *([0] * 8)) + b"\n"
    const expected = "\x00" ** 20 ++ "\n";
    const request: IpEchoInfoRequest = .{};
    try std.testing.expectEqual(21, IpEchoInfoRequest.encoded_len);
    try std.testing.expectEqualSlices(u8, expected, &request.encode());
}

test "encode lays out ports little-endian after the header" {
    const request: IpEchoInfoRequest = .{
        .tcp_ports = .{ 8000, 8001, 0, 0 },
        .udp_ports = .{ 8002, 0, 0, 0 },
    };
    const encoded = request.encode();

    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, encoded[0..4]);
    try std.testing.expectEqual(@as(u16, 8000), std.mem.readInt(u16, encoded[4..6], .little));
    try std.testing.expectEqual(@as(u16, 8001), std.mem.readInt(u16, encoded[6..8], .little));
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, encoded[8..10], .little));
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, encoded[10..12], .little));
    try std.testing.expectEqual(@as(u16, 8002), std.mem.readInt(u16, encoded[12..14], .little));
    try std.testing.expectEqual(@as(u8, '\n'), encoded[20]);
}

test "encode is byte-identical regardless of host endianness" {
    const request: IpEchoInfoRequest = .{ .tcp_ports = .{ 0x0102, 0, 0, 0 } };
    try std.testing.expectEqualSlices(u8, &.{ 0x02, 0x01 }, request.encode()[4..6]);
}
