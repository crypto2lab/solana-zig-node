const std = @import("std");

const Ed25519 = std.crypto.sign.Ed25519;
const PubKey = Ed25519.PublicKey;
const Signature = Ed25519.Signature;

const KeySecret = opaque {};

pub const Keystore = struct {
    pubkey: PubKey,
    secret: *KeySecret,

    pub fn generate(gpa: std.mem.Allocator, io: std.Io) !Keystore {
        const pair = try gpa.create(Ed25519.KeyPair);
        errdefer gpa.destroy(pair);

        var seed: [Ed25519.KeyPair.seed_length]u8 = undefined;
        defer std.crypto.secureZero(u8, &seed);

        try io.randomSecure(&seed);
        pair.* = try Ed25519.KeyPair.generateDeterministic(seed);

        return .{
            .pubkey = .fromBytes(pair.public_key.toBytes()),
            .secret = @ptrCast(pair),
        };
    }

    pub fn deinit(ks: *Keystore, gpa: std.mem.Allocator) void {
        const pair = ks.identityPair();
        std.crypto.secureZero(u8, &pair.secret_key.bytes);
        gpa.destroy(pair);
        ks.* = undefined;
    }

    pub fn pubKey(ks: *const Keystore) PubKey {
        return ks.pubkey;
    }

    pub fn sign(ks: *const Keystore, msg: []const u8) !Signature {
        const sig = try ks.identityPair().sign(msg, null);
        return sig.toBytes();
    }

    fn identityPair(ks: *const Keystore) *Ed25519.KeyPair {
        return @ptrCast(@alignCast(ks.secret));
    }
};
