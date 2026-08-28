const std = @import("std");
const clap = @import("clap");

const Io = std.Io;
const net = Io.net;

const solana_zig_node = @import("solana_zig_node");

const Supervisor = solana_zig_node.supervisor.Supervisor;

pub fn main(init: std.process.Init) !void {
    const params = comptime clap.parseParamsComptime(
        \\-h, --help                        Display this help and exit.
        \\    --entrypoint <str>...         Solana entrypoint address
    );

    var diag = clap.Diagnostic{};
    var res = clap.parse(
        clap.Help,
        &params,
        clap.parsers.default,
        init.minimal.args,
        .{
            .diagnostic = &diag,
            .allocator = init.gpa,
        },
    ) catch |err| {
        try diag.reportToFile(init.io, .stderr(), err);
        return err;
    };
    defer res.deinit();

    for (res.args.entrypoint) |ep| {
        std.debug.print("entrypoint: {s}\n", .{ep});
    }

    const ipEchoInfo = try init.gpa.create(solana_zig_node.IpEchoInfoResponse);
    defer init.gpa.destroy(ipEchoInfo);

    const request: solana_zig_node.IpEchoInfoRequest = .{};
    try solana_zig_node.ip_echo.ip_echo_exchange(
        init.io,
        res.args.entrypoint[0],
        request,
        ipEchoInfo,
    );

    std.debug.print("{any}\n", .{ipEchoInfo.*});

    // const sup = try Supervisor.init(init.gpa, init.io, .{});
    // defer sup.deinit();

    // try sup.start();
    // sup.hold();
}
