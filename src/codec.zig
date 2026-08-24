const std = @import("std");
const testing = std.testing;

// enum discriminants are 4 bytes
const DefaultTag = u32;

// dynamic arrays has a 8 bytes header for length
const LenPrefix = u64;

pub const DecodeError = error{};

const endianess: std.builtin.Endian = .little;

fn isContainer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => true,
        else => false,
    };
}

// check if a given struct contains a given prop name
fn hasProp(comptime T: type, comptime name: []const u8) bool {
    return isContainer(T) and @hasDecl(T, name);
}

// byteWidth returns the amount of bytes required to encode
// a number as raw bytes
fn intByteWidth(comptime T: type) usize {
    const bits = @typeInfo(T).int.bits;
    if (bits == 0 or bits % 8 != 0) {
        @compileError("'" ++ @typeName(T) ++ "' cannot be encoded as a number");
    }
    return @as(usize, @divExact(bits, 8));
}

fn tagType(comptime T: type) type {
    if (comptime hasProp(T, "_repr")) return T._repr;
    return DefaultTag;
}

const Writer = struct {
    b: []u8,
    len: usize = 0,
    onlyCount: bool = false,

    fn byte(self: *Writer, c: u8) !void {
        if (self.onlyCount) {
            self.len += 1;
            return;
        }

        if (self.len >= self.b.len) return error.NoSpaceLeft;
        self.b[self.len] = c;
        self.len += 1;
    }

    fn bytes(self: *Writer, src: []const u8) !void {
        if (self.onlyCount) {
            self.len += src.len;
            return;
        }

        if (self.b.len - self.len < src.len) return error.NoSpaceLeft;
        @memcpy(self.b[self.len..][0..src.len], src);
        self.len += src.len;
    }

    fn int(self: *Writer, comptime T: type, v: T) !void {
        // required to be a number
        const n = comptime intByteWidth(T);
        var tmp: [n]u8 = undefined;
        std.mem.writeInt(T, &tmp, v, endianess);
        try self.bytes(&tmp);
    }
};

// bitvector
pub fn BitVec(comptime Block: type) type {
    return struct {
        const Self = @This();

        // marker so encode/decode can work properly
        pub const _bitvec = {};

        pub const BlockType = Block;
        pub const BitsPerBlock = @bitSizeOf(Block);

        blocks: ?[]const Block = null,
        bit_len: u64 = 0,

        pub fn isSet(self: Self, i: u64) bool {
            const blocks = self.blocks orelse return false;
            const block_idx = i / BitsPerBlock;
            if (i >= self.bit_len or block_idx >= blocks.len) return false;

            return (blocks[block_idx] >> @intCast(i % BitsPerBlock)) & 1 == 1;
        }
    };
}

pub fn encode(comptime T: type, value: T, out: []u8) ![]u8 {
    var w = Writer{ .b = out };
    try encodeValue(T, value, &w);
    return w.b[0..w.len];
}

pub fn encodeLen(comptime T: type, value: T) usize {
    var w = Writer{ .b = &.{}, .onlyCount = true };
    encodeValue(T, value, &w) catch unreachable;
    return w.len;
}

pub fn encodeValue(comptime T: type, value: T, w: *Writer) !void {
    if (comptime hasProp(T, "_bitvec")) {
        if (value.blocks) |blocks| {
            try w.byte(1);
            try w.int(LenPrefix, @intCast(blocks.len));
            try encodeSeq(T.BlockType, blocks, w);
        } else {
            try w.byte(1);
            try w.int(LenPrefix, 0);
        }
        return;
    }

    switch (@typeInfo(T)) {
        .void => {},
        .bool => try w.byte(@intFromBool(value)),
        .int => try w.int(T, value),
        .array => |a| try encodeSeq(a.child, &value, w),

        .optional => |o| {
            if (value) |v| {
                try w.byte(1);
                try encodeValue(o.child, v, w);
            } else {
                try w.byte(0);
            }
        },

        .pointer => |p| {
            if (p.size != .slice) {
                @compileError("only slices are encodable, not '" ++ @typeName(T) ++ "'");
            }

            try w.int(LenPrefix, @intCast(value.len));
            try encodeSeq(p.child, value, w);
        },

        .@"struct" => |s| {
            inline for (s.fields) |f| try encodeValue(
                f.type,
                @field(value, f.name),
                w,
            );
        },

        .@"enum" => {
            const Tag = comptime tagType(T);
            try w.int(Tag, @intCast(@intFromEnum(value)));
        },

        .@"union" => |u| {
            if (u.tag_type == null) {
                @compileError("untagged union '" ++ @typeName(T) ++ "' has no representation");
            }

            const Tag = tagType(T);
            switch (value) {
                inline else => |payload, tag| {
                    try w.int(Tag, @intCast(@intFromEnum(tag)));
                    try encodeValue(@TypeOf(payload), payload, w);
                },
            }
        },

        else => @compileError("cannot encode '" ++ @typeName(T) ++ "'"),
    }
}

fn encodeSeq(comptime E: type, items: []const E, w: *Writer) !void {
    if (comptime E == u8) {
        try w.bytes(items);
        return;
    }

    for (items) |item| try encodeValue(E, item, w);
}

const Reader = struct {
    b: []const u8,
    len: usize = 0,

    fn byte(self: *Reader) !u8 {
        if (self.len >= self.b.len) return error.UnexpectedEOF;
        defer self.len += 1;
        return self.b[self.len];
    }

    fn slice(self: *Reader, n: usize) ![]const u8 {
        if (self.b.len - self.len < n) return error.UnexpectedEOF;
        defer self.len += n;
        return self.b[self.len..][0..n];
    }

    fn int(self: *Reader, comptime T: type) !T {
        const n = comptime intByteWidth(T);
        const s = try self.slice(n);
        return std.mem.readInt(T, s[0..n], endianess);
    }
};

pub fn decode(comptime T: type, gpa: std.mem.Allocator, bytes: []const u8) !T {
    var r = Reader{ .b = bytes };
    const v = try decodeValue(T, gpa, &r);
    if (r.len != r.b.len) return error.TrailingBytes;
    return v;
}

fn decodeValue(comptime T: type, gpa: std.mem.Allocator, r: *Reader) !T {
    if (comptime hasProp(T, "_bitvec")) {
        var out: T = .{};
        switch (try r.byte()) {
            0 => {
                const n = try r.int(LenPrefix);
                if (n != 0) error.EmptyBitvecWithLenGreaterThanZero;
            },
            1 => {
                const n = try r.int(LenPrefix);
                out.blocks = try decodeSeq(T.BlockType, gpa, r, n);
            },
            else => return error.InvalidBitvecTag,
        }
        return out;
    }

    switch (@typeInfo(T)) {
        .void => return {},
        .bool => return switch (try r.byte()) {
            0 => false,
            1 => true,
            else => error.InvalidBool,
        },

        .int => return r.int(T),
        .array => |a| {
            var out: T = undefined;
            if (comptime a.child == u8) {
                @memcpy(&out, try r.slice(a.len));
                return out;
            }

            for (&out) |*slot| slot.* = try decodeValue(a.child, gpa, r);
            return out;
        },

        .optional => |o| return switch (try r.byte()) {
            0 => null,
            1 => try decodeValue(o.child, gpa, r),
            else => error.InvalidOptionalTag,
        },

        .pointer => |p| {
            if (p.size != .slice) {
                @compileError("only slices are decodable, not '" ++ @typeName(T) ++ "'");
            }

            const n = try r.int(LenPrefix);
            return decodeSeq(p.child, gpa, r, n);
        },

        .@"struct" => |s| {
            var out: T = undefined;
            inline for (s.fields) |f| {
                @field(out, f.name) = try decodeValue(f.type, gpa, r);
            }

            return out;
        },

        .@"enum" => |e| {
            const raw = try r.int(comptime tagType(T));
            inline for (e.fields) |f| {
                if (raw == f.value) return @field(T, f.name);
            }
            return error.InvalidTag;
        },
        .@"union" => |u| {
            if (u.tag_type == null) {
                @compileError("untagged union '" ++ @typeName(T) ++ "' has no representation");
            }
            const raw = try r.int(comptime tagType(T));
            inline for (u.fields) |f| {
                if (raw == @intFromEnum(@field(u.tag_type.?, f.name))) {
                    return @unionInit(
                        T,
                        f.name,
                        try decodeValue(f.type, gpa, r),
                    );
                }
            }
            return error.InvalidTag;
        },
        else => @compileError("no wire representation for '" ++ @typeName(T) ++ "'"),
    }
}

fn decodeSeq(
    comptime E: type,
    gpa: std.mem.Allocator,
    r: *Reader,
    n: usize,
) []const E {
    // to prevent problems by allocating the size that is stated in
    // the incoming bytes header we allocate just the min size
    // for the give type E
    const min = comptime minEncodedSize(E);
    if (comptime min > 0) {
        const needed = @mulAdd(usize, n, min, 0);
        if (r.b.len - r.len < needed) return error.UnexpectedEOF;
    }

    if (comptime E == u8) {
        const src = try r.slice(n);
        const out = try gpa.alloc(u8, n);
        @memcpy(out, src);
        return out;
    }

    const out = try gpa.alloc(E, n);
    for (out) |*slot| slot.* = try decodeValue(E, gpa, r);
    return out;
}

// minEncodedSize returns the min amount of bytes needed
// to allocate a given type
fn minEncodedSize(comptime E: type) usize {
    if (comptime hasProp(E, "_bitvec")) return 1 + 8; // flag + length

    return switch (@typeInfo(E)) {
        .void => 0,
        .bool => 1,
        .int => intByteWidth(E),
        .array => |a| a.len * minEncodedSize(a.child),
        .optional => 1,
        .pointer => @sizeOf(LenPrefix),
        .@"enum" => intByteWidth(tagType(E)),
        .@"struct" => |s| blk: {
            var n: usize = 0;
            for (s.fields) |f| n += minEncodedSize(f.type);
            break :blk n;
        },
        .@"union" => |u| blk: {
            var smallest: usize = std.math.maxInt(usize);
            for (u.fields) |f| smallest = @min(smallest, minEncodedSize(f.type));
            if (u.fields.len == 0) smallest = 0;
            break :blk intByteWidth(tagType(E)) + smallest;
        },
    };
}

test "encode/decode Ping-Pong messages" {
    const pubkey = [32]u8;

    // messages are defined at
    // https://github.com/solana-foundation/specs/blob/main/gossip/gossip-protocol-spec.md#vote
    const Ping = struct {
        from: pubkey,
        token: [32]u8,
        signature: [64]u8,
    };

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const ping = Ping{
        .from = @splat(0xA1),
        .token = @splat(0xA2),
        .signature = @splat(0xA3),
    };

    var buf: [128]u8 = undefined;
    const enc = try encode(Ping, ping, &buf);
    const encLen = encodeLen(Ping, ping);

    try testing.expectEqual(@as(usize, 128), enc.len);
    try testing.expectEqual(@as(usize, 128), encLen);

    const dec = try decode(Ping, arena, enc);
    try testing.expectEqualSlices(u8, &ping.from, &dec.from);
    try testing.expectEqualSlices(u8, &ping.token, &dec.token);
    try testing.expectEqualSlices(u8, &ping.signature, &dec.signature);
}
