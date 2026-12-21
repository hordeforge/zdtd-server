//! Game channel envelope + inner packages (stock NetConnectionSimple layout).

const std = @import("std");
const binary = @import("binary.zig");
const protocol = @import("../protocol.zig");
const flate = std.compress.flate;

/// Re-export wire constants (single source of truth in protocol.zig).
pub const challenge_marker = protocol.challenge_marker;
pub const challenge_size = protocol.challenge_size;

/// Inflate window for C2S compressed envelopes (stock Noemax deflate).
const inflate_cap: usize = 512 * 1024;

/// Expansion ceiling per envelope. Without it a ~1.3 KiB datagram can force a
/// full 512 KiB inflate plus a package-stream scan, ~400x amplification per
/// packet. Stock package streams compress nowhere near this ratio.
pub const max_inflate_ratio: usize = 64;

/// Per-context parse state: the inflate scratch plus its nesting depth, so
/// Package.body slices from one owner's parse stay valid until that SAME
/// owner's next parse, and two parse sessions can never clobber each other
/// through process scope (paper: shared mutable state belongs to a context).
/// Owners: the Game dispatch (Game.frame_state), the fuzz entry (a local)
/// and the peer test Capture (one per capture instance). Nested parse
/// through one context still fails closed (depth), and Game.onData still
/// holds its `pumping` guard outside this layer.
pub const ParseState = struct {
    storage: [inflate_cap]u8 = undefined,
    depth: u8 = 0,
};

/// Module-scope scratch backing parseChannelPayloadForTest. Test builds only:
/// the production entry point requires a caller-owned ParseState, and the
/// test-only entry compile-errors outside a test build, so this ambient
/// scratch cannot serve a production parse.
var for_test_state: ParseState = .{};

pub const Package = struct {
    id: u16,
    body: []const u8,
};

pub fn isChallenge(data: []const u8) bool {
    return protocol.challengeEchoValid(data);
}

/// Connect-challenge echo, **not a stock NetPackage body**: this is the LiteNet
/// connect-request payload the server echoes back, carried by the transport
/// rather than by the package registry (RE protocol-frames.md).
pub fn buildChallenge(out: *[challenge_size]u8, guid: [16]u8) void {
    out.*[0] = challenge_marker;
    @memcpy(out.*[1..17], &guid);
}

/// Inflate stock C2S compressed payload into `scratch`. Header-sniff picks the
/// container so the common case decompresses in one pass; the others stay as
/// fallback. The caller owns the scratch, so a body larger than `inflate_cap`
/// (the block id mapping is ~953 KB) only needs a larger slice, not a second
/// decompressor.
fn inflateInto(scratch: []u8, src: []const u8) ?[]const u8 {
    // `scratch` is already the effective output bound: the plain path passes a slot the
    // ratio guard has capped, the allocating path a buffer its own caller sized.
    const first: flate.Container = if (src.len >= 2 and src[0] == 0x1f and src[1] == 0x8b)
        .gzip
    else if (src.len >= 2 and src[0] & 0x0f == 8 and (@as(u16, src[0]) << 8 | src[1]) % 31 == 0)
        .zlib
    else
        .raw;
    // A confident sniff (gzip magic / valid zlib header) is authoritative: a
    // late failure means the stream is malformed, and re-inflating it as the
    // other containers costs up to 3 more full passes over attacker-controlled
    // input. Only the inconclusive .raw sniff keeps the fallback attempts
    // (their header checks fail immediately on genuine raw-deflate data).
    const containers: []const flate.Container = if (first == .raw)
        &.{ .raw, .zlib, .gzip }
    else
        &.{first};
    const cap = scratch.len;
    for (containers) |container| {
        var in: std.Io.Reader = .fixed(src);
        var out: std.Io.Writer = .fixed(scratch[0..cap]);
        var dec: flate.Decompress = .init(&in, container, &.{});
        const n = dec.reader.streamRemaining(&out) catch continue;
        if (n == 0) continue;
        return scratch[0..n];
    }
    return null;
}

fn parsePackageStream(payload: []const u8, count: u16, out: []Package) usize {
    var po: usize = 0;
    var n: usize = 0;
    var i: u16 = 0;
    while (i < count and n < out.len) : (i += 1) {
        if (po + 6 > payload.len) break;
        const content_len: i32 = std.mem.readInt(i32, payload[po..][0..4], .little);
        if (content_len < 2) break;
        const cl: usize = @intCast(content_len);
        if (po + 4 + cl > payload.len) break;
        const id = std.mem.readInt(u16, payload[po + 4 ..][0..2], .little);
        const body = payload[po + 6 .. po + 4 + cl];
        out[n] = .{ .id = id, .body = body };
        n += 1;
        po += 4 + cl;
    }
    return n;
}

/// Parse a channel-prefixed game message into packages. This is the channel
/// envelope, **not a NetPackage body**: channel u8 | payloadSize i32 |
/// compressed u8 | encrypted u8 | count u16, then the packages themselves.
/// Supports stock uncompressed and deflate-compressed (Noemax) envelopes.
/// Encrypted payloads are still rejected.
/// Not reentrant through one state: nested calls that need inflate return 0
/// so outer Package.body slices into `st.storage` stay valid. `st` is the
/// owner's context; the returned bodies alias its storage for that owner's
/// whole dispatch.
pub fn parseChannelPayload(st: *ParseState, data: []const u8, out: []Package) usize {
    st.depth +%= 1;
    defer st.depth -%= 1;
    // Nested parse through one context would overwrite st.storage while an
    // outer Package.body still aliases it. A nested compressed envelope fails
    // closed; an uncompressed one needs no scratch and has always been read.
    return parseChannelPayloadShared(st.storage[0..], true, st.depth > 1, data, out);
}

/// Parse one envelope with an inflate scratch the caller owns. This is the path
/// for a compressed body larger than `inflate_cap`; the returned bodies alias
/// `scratch` until the caller's next parse. Same wire layout and inflate flag as
/// `parseChannelPayload` (RE protocol-frames.md; the client picks the inflate
/// path off the per-envelope `compressed` byte, asm.il 792605).
pub fn parseChannelPayloadInto(scratch: []u8, data: []const u8, out: []Package) usize {
    // The caller owns the bound; the attacker-facing ratio guard belongs to the
    // plain path's fixed slot, not to a buffer someone sized deliberately.
    return parseChannelPayloadShared(scratch, false, false, data, out);
}

fn parseChannelPayloadShared(scratch: []u8, ratio_capped: bool, nested: bool, data: []const u8, out: []Package) usize {
    if (data.len < 9) return 0;
    var o: usize = 1; // skip channel
    const payload_size: i32 = std.mem.readInt(i32, data[o..][0..4], .little);
    o += 4;
    const compressed = data[o];
    o += 1;
    const encrypted = data[o];
    o += 1;
    const count = std.mem.readInt(u16, data[o..][0..2], .little);
    o += 2;
    if (payload_size < 0) return 0;
    const ps: usize = @intCast(payload_size);
    if (o + ps > data.len) return 0;
    if (encrypted != 0) return 0;
    if (count == 0) return 0;

    const raw = data[o .. o + ps];
    const stream: []const u8 = if (compressed != 0) blk: {
        if (nested) return 0;
        const cap = if (ratio_capped) @min(scratch.len, raw.len *| max_inflate_ratio) else scratch.len;
        const inflated = inflateInto(scratch[0..cap], raw) orelse return 0;
        break :blk inflated;
    } else raw;

    return parsePackageStream(stream, count, out);
}

/// Test-only entry over a module-scope scratch: a test reads bodies right
/// after one call and never shares state with another session, so this keeps
/// test call sites one-liners. Same channel-envelope contract as
/// `parseChannelPayload` (RE protocol-frames.md); calling it outside a test
/// build is a compile error, and every production owner passes its own
/// ParseState.
pub fn parseChannelPayloadForTest(data: []const u8, out: []Package) usize {
    if (!@import("builtin").is_test)
        @compileError("frame.parseChannelPayloadForTest is test-only; pass a *frame.ParseState");
    return parseChannelPayload(&for_test_state, data, out);
}

/// Bytes before the (possibly compressed) package stream: channel + payload
/// size + compressed + encrypted + package count.
pub const envelope_len: usize = 9;

/// Single-package envelope with the stock `compressed` flag set. The package
/// stream is raw-deflated the way `NetConnectionAbs::Compress` does it
/// (asm.il 788600-788684, Noemax DeflateOutputStream), and the client picks the
/// inflate path off the same per-envelope flag (asm.il 792605); `payload_size`
/// counts the compressed bytes, since that is what the receive loop slices
/// before handing the buffer to `Decompress` (asm.il 788690-788728).
///
/// Streaming rather than body-in, bytes-out: the only package that needs this is
/// the full "blocks" NameIdMapping, ~950 KB uncompressed, which fits no body
/// buffer. `body_len` must therefore be known before the first byte is pushed.
///
/// Pinned between `begin` and `finish`: `comp` holds a pointer to `sink`, so the
/// struct must not be copied or moved once begun.
pub const DeflateFramer = struct {
    buf: []u8,
    sink: std.Io.Writer,
    comp: flate.Compress,

    /// Window the deflate matcher needs; callers own the storage.
    ///
    /// This is 64 KiB while stock's `DeflateOutputStream` is constructed with
    /// 32768 (`NetConnectionSteam.il.txt` IL_00E1), which looks like a wire
    /// divergence and is not: `flate.max_window_len` is `history_len * 2`
    /// because the buffer holds lookahead as well as history, and
    /// `Compress.drain` preserves exactly `flate.history_len` = 32768 across a
    /// rebase. The back-reference distance a client must resolve is therefore
    /// the same 32 KiB stock emits; only zdtd's buffer is larger.
    pub const window_len: usize = flate.max_window_len;

    pub fn begin(
        self: *DeflateFramer,
        buf: []u8,
        window: []u8,
        channel: u8,
        pkg_id: u16,
        body_len: usize,
    ) error{Overflow}!void {
        // `Compress.init` asserts both of these; turn them into errors so a
        // mis-sized caller buffer cannot panic a live server.
        if (buf.len <= envelope_len + 8) return error.Overflow;
        if (window.len < window_len) return error.Overflow;
        const content_len: usize = 2 + body_len;
        if (content_len > std.math.maxInt(i32)) return error.Overflow;

        buf[0] = channel;
        // payload_size is patched by `finish` once the deflate size is known.
        @memset(buf[1..5], 0);
        buf[5] = 1; // compressed
        buf[6] = 0; // encrypted
        std.mem.writeInt(u16, buf[7..9], 1, .little); // count

        self.buf = buf;
        self.sink = .fixed(buf[envelope_len..]);
        self.comp = flate.Compress.init(&self.sink, window, .raw, .default) catch return error.Overflow;

        var head: [6]u8 = undefined;
        std.mem.writeInt(i32, head[0..4], @intCast(content_len), .little);
        std.mem.writeInt(u16, head[4..6], pkg_id, .little);
        self.comp.writer.writeAll(&head) catch return error.Overflow;
    }

    /// Sink for the package body. Bytes pushed here must total exactly the
    /// `body_len` passed to `begin`, or the client's package stream is short.
    pub fn writer(self: *DeflateFramer) *std.Io.Writer {
        return &self.comp.writer;
    }

    pub fn finish(self: *DeflateFramer) error{Overflow}![]u8 {
        self.comp.finish() catch return error.Overflow;
        const n = self.sink.end;
        std.mem.writeInt(i32, self.buf[1..5], @intCast(n), .little);
        return self.buf[0 .. envelope_len + n];
    }
};

/// Frame one package: channel + envelope + single inner package (uncompressed).
pub fn framePackage(buf: []u8, channel: u8, pkg_id: u16, body: []const u8) error{Overflow}![]u8 {
    const content_len: usize = 2 + body.len;
    const payload_size: usize = 4 + content_len;
    const total: usize = 1 + 8 + payload_size;
    if (total > buf.len) return error.Overflow;

    var w: binary.Writer = .{ .buf = buf };
    try w.writeByte(channel);
    try w.writeI32(@intCast(payload_size));
    try w.writeByte(0); // compressed
    try w.writeByte(0); // encrypted
    try w.writeU16(1); // count
    try w.writeI32(@intCast(content_len));
    try w.writeU16(pkg_id);
    try w.writeBytes(body);
    return w.written();
}

test "frame roundtrip pos body size" {
    var body: [30]u8 = undefined;
    @memset(&body, 0);
    // minimal pos body
    var bw: binary.Writer = .{ .buf = &body };
    try bw.writeI32(42);
    try bw.writeF32(1.5);
    try bw.writeF32(2.5);
    try bw.writeF32(3.5);
    try bw.writeBool(false);
    try bw.writeF32(10);
    try bw.writeF32(20);
    try bw.writeF32(30);
    try bw.writeBool(true);
    try std.testing.expectEqual(@as(usize, 30), bw.pos);

    var frame_buf: [128]u8 = undefined;
    const framed = try framePackage(&frame_buf, 0, 99, bw.written());
    var pkgs: [4]Package = undefined;
    const n = parseChannelPayloadForTest(framed, &pkgs);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(u16, 99), pkgs[0].id);
    try std.testing.expectEqual(@as(usize, 30), pkgs[0].body.len);
}

test "channel envelope matches the documented byte offsets" {
    // A roundtrip cannot see this: builder and parser can shift a header field
    // together and still agree. RE protocol.md §3 pins the offsets - channel:u8
    // | payloadSize:i32 (bytes AFTER this header) | compressed:u8 |
    // encrypted:u8 | pkgCount:u16, then per package contentLen:i32 covering
    // only (pkgId + body), pkgId:u16, body.
    const body: [10]u8 = @splat(0xEE);
    // 99 is the fixture id lint-wire allows in this file; the id is arbitrary
    // here, only its position in the frame is under test.
    const fixture_id: u16 = 99;
    var frame_buf: [64]u8 = undefined;
    const framed = try framePackage(&frame_buf, 1, 99, &body);

    try std.testing.expectEqual(@as(u8, 1), framed[0]); // channel
    try std.testing.expectEqual(@as(u8, 0), framed[5]); // compressed
    try std.testing.expectEqual(@as(u8, 0), framed[6]); // encrypted
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, framed[7..9], .little));

    // payloadSize counts everything after the 9-byte header, and the frame is
    // exactly that long. Asserting both is what catches an off-by-one-field
    // reading of "payload size".
    const payload_size = std.mem.readInt(i32, framed[1..5], .little);
    try std.testing.expectEqual(@as(i32, 4 + 2 + body.len), payload_size);
    try std.testing.expectEqual(envelope_len + @as(usize, @intCast(payload_size)), framed.len);

    // contentLen covers pkgId + body only, not itself.
    try std.testing.expectEqual(@as(i32, 2 + body.len), std.mem.readInt(i32, framed[9..13], .little));
    try std.testing.expectEqual(fixture_id, std.mem.readInt(u16, framed[13..15], .little));
    try std.testing.expectEqualSlices(u8, &body, framed[15..]);

    // The deflate framer writes the same header; its payloadSize is likewise
    // the byte count after the header, measured post-compression.
    var zwindow: [DeflateFramer.window_len]u8 = undefined;
    var zout: [256]u8 = undefined;
    var fr: DeflateFramer = undefined;
    try fr.begin(&zout, &zwindow, 1, fixture_id, body.len);
    try fr.writer().writeAll(&body);
    const zipped = try fr.finish();
    try std.testing.expectEqual(@as(u8, 1), zipped[5]); // compressed flag set
    const zsize = std.mem.readInt(i32, zipped[1..5], .little);
    try std.testing.expectEqual(envelope_len + @as(usize, @intCast(zsize)), zipped.len);
}

test "DeflateFramer roundtrips through the inbound parser" {
    var window: [DeflateFramer.window_len]u8 = undefined;
    var out: [8192]u8 = undefined;
    var pkgs: [2]Package = undefined;

    // Empty body: the envelope still has to carry one parseable package.
    var fr: DeflateFramer = undefined;
    try fr.begin(&out, &window, 0, 77, 0);
    const empty = try fr.finish();
    try std.testing.expectEqual(@as(u8, 1), empty[5]);
    try std.testing.expectEqual(@as(i32, @intCast(empty.len - envelope_len)), std.mem.readInt(i32, empty[1..5], .little));
    try std.testing.expectEqual(@as(usize, 1), parseChannelPayloadForTest(empty, &pkgs));
    try std.testing.expectEqual(@as(u16, 77), pkgs[0].id);
    try std.testing.expectEqual(@as(usize, 0), pkgs[0].body.len);

    // One byte.
    try fr.begin(&out, &window, 0, 5, 1);
    try fr.writer().writeByte(0xab);
    const one = try fr.finish();
    try std.testing.expectEqual(@as(usize, 1), parseChannelPayloadForTest(one, &pkgs));
    try std.testing.expectEqualSlices(u8, &.{0xab}, pkgs[0].body);
}

test "DeflateFramer keeps a body far larger than the frame buffer" {
    var window: [DeflateFramer.window_len]u8 = undefined;
    // 200 KiB body through a 128 KiB frame buffer, at a compression ratio in the
    // same band the mapping blob lands in (~6x). That is the whole point of the
    // streaming framer: the payload never fits a body buffer uncompressed, and
    // the inbound parser's `max_inflate_ratio` guard still has to accept it.
    const body_len: usize = 200 * 1024;
    var out: [128 * 1024]u8 = undefined;
    var fr: DeflateFramer = undefined;
    try fr.begin(&out, &window, 0, 123, body_len);
    var i: usize = 0;
    while (i < body_len) : (i += 1) {
        try fr.writer().writeByte(bodyByte(i));
    }
    const framed = try fr.finish();
    try std.testing.expect(framed.len < out.len);
    try std.testing.expect(framed.len * max_inflate_ratio > body_len);

    var pkgs: [2]Package = undefined;
    try std.testing.expectEqual(@as(usize, 1), parseChannelPayloadForTest(framed, &pkgs));
    try std.testing.expectEqual(@as(u16, 123), pkgs[0].id);
    try std.testing.expectEqual(body_len, pkgs[0].body.len);
    i = 0;
    while (i < body_len) : (i += 1) {
        try std.testing.expectEqual(bodyByte(i), pkgs[0].body[i]);
    }
}

test "deflate back-references stay inside the stock 32 KiB history" {
    // Stock builds its DeflateOutputStream with a 32768 window
    // (`NetConnectionSteam.il.txt` IL_00E1), so a match reaching further back
    // would be a distance the client cannot resolve. zdtd's window buffer is
    // twice that, which is a buffer-size difference and not a wire one:
    // `flate.max_window_len` is `history_len * 2` to hold lookahead beside
    // history. Pin the number that actually bounds the emitted distances.
    try std.testing.expectEqual(@as(usize, 32768), flate.history_len);
    try std.testing.expectEqual(flate.history_len * 2, DeflateFramer.window_len);

    // A body whose only long match is further back than 32 KiB: identical
    // marker runs at 0 and at 48 KiB, noise between. It has to round-trip
    // whatever the matcher decides, which is the property that matters.
    var window: [DeflateFramer.window_len]u8 = undefined;
    const gap: usize = 48 * 1024;
    const body_len: usize = gap + 4096;
    var out: [128 * 1024]u8 = undefined;
    var fr: DeflateFramer = undefined;
    try fr.begin(&out, &window, 0, 77, body_len);
    var i: usize = 0;
    while (i < body_len) : (i += 1) {
        const b: u8 = if (i < 4096 or i >= gap) 0xAB else bodyByte(i);
        try fr.writer().writeByte(b);
    }
    const framed = try fr.finish();

    var pkgs: [2]Package = undefined;
    try std.testing.expectEqual(@as(usize, 1), parseChannelPayloadForTest(framed, &pkgs));
    try std.testing.expectEqual(body_len, pkgs[0].body.len);
    i = 0;
    while (i < body_len) : (i += 1) {
        const want: u8 = if (i < 4096 or i >= gap) 0xAB else bodyByte(i);
        try std.testing.expectEqual(want, pkgs[0].body[i]);
    }
}

/// Partly incompressible filler: one noisy byte in four, the rest constant.
/// Wraps are deliberate: `@truncate(i)` folds a usize counter mod 2^32 before
/// the hash multiply, and taking the top byte of `h` keeps the output noisy.
fn bodyByte(i: usize) u8 {
    if (i % 4 != 0) return 0;
    const h: u32 = @as(u32, @truncate(i)) *% 2654435761;
    return @truncate(h >> 24);
}

test "DeflateFramer rejects undersized buffers and overflows instead of truncating" {
    var window: [DeflateFramer.window_len]u8 = undefined;
    var tiny: [16]u8 = undefined;
    var fr: DeflateFramer = undefined;
    try std.testing.expectError(error.Overflow, fr.begin(&tiny, &window, 0, 1, 0));

    var small_window: [8]u8 = undefined;
    var out: [4096]u8 = undefined;
    try std.testing.expectError(error.Overflow, fr.begin(&out, &small_window, 0, 1, 0));

    // Incompressible body larger than the frame buffer must fail, not truncate.
    var noise: [4096]u8 = undefined;
    var seed: u32 = 0x9e3779b9;
    for (&noise) |*b| {
        seed = seed *% 1664525 +% 1013904223;
        b.* = @truncate(seed >> 24);
    }
    var frame_buf: [256]u8 = undefined;
    try fr.begin(&frame_buf, &window, 0, 9, noise.len);
    const pushed = fr.writer().writeAll(&noise);
    const finished = if (pushed) |_| fr.finish() else |_| error.Overflow;
    try std.testing.expectError(error.Overflow, finished);
}

test "challenge detect" {
    var ch: [17]u8 = undefined;
    buildChallenge(&ch, @splat(0));
    try std.testing.expect(isChallenge(&ch));
    try std.testing.expect(!isChallenge(ch[0..16]));
}

test "compressed zlib package stream parses" {
    // Uncompressed package stream: content_len=7, id=42, body="hello"
    // LE: 07 00 00 00 2a 00 68 65 6c 6c 6f
    // zlib (default) of that stream, captured via python zlib.compress:
    // python: zlib.compress(struct.pack('<IH',7,42)+b'hello')
    const compressed = [_]u8{
        0x78, 0x9c, 0x63, 0x67, 0x60, 0x60, 0xd0, 0x62, 0xc8, 0x48, 0xcd, 0xc9,
        0xc9, 0x07, 0x00, 0x07, 0xa5, 0x02, 0x46,
    };

    var env: [64]u8 = undefined;
    env[0] = 0;
    std.mem.writeInt(i32, env[1..5], @intCast(compressed.len), .little);
    env[5] = 1;
    env[6] = 0;
    std.mem.writeInt(u16, env[7..9], 1, .little);
    @memcpy(env[9 .. 9 + compressed.len], &compressed);
    const framed = env[0 .. 9 + compressed.len];

    var pkgs: [4]Package = undefined;
    const n = parseChannelPayloadForTest(framed, &pkgs);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(u16, 42), pkgs[0].id);
    try std.testing.expectEqualStrings("hello", pkgs[0].body);
}

test "channel parser rejects malformed envelope and package lengths" {
    var pkgs: [2]Package = undefined;

    var envelope: [32]u8 = @splat(0);
    envelope[0] = 0;
    std.mem.writeInt(u16, envelope[7..9], 1, .little);

    std.mem.writeInt(i32, envelope[1..5], -1, .little);
    try std.testing.expectEqual(@as(usize, 0), parseChannelPayloadForTest(envelope[0..9], &pkgs));

    std.mem.writeInt(i32, envelope[1..5], 6, .little);
    try std.testing.expectEqual(@as(usize, 0), parseChannelPayloadForTest(envelope[0..14], &pkgs));

    std.mem.writeInt(i32, envelope[1..5], 6, .little);
    std.mem.writeInt(i32, envelope[9..13], 1, .little);
    try std.testing.expectEqual(@as(usize, 0), parseChannelPayloadForTest(envelope[0..15], &pkgs));

    envelope[6] = 1;
    std.mem.writeInt(i32, envelope[9..13], 2, .little);
    try std.testing.expectEqual(@as(usize, 0), parseChannelPayloadForTest(envelope[0..15], &pkgs));
}

test "two parse states keep their inflated bodies independent" {
    // The module-scope scratch this replaced let one session's parse clobber
    // another session's live Package.body slices: validity was global
    // discipline ("valid until the next parse") instead of a property of the
    // owning context. Interleave two owners and both bodies must survive.
    var sa: ParseState = .{};
    var sb: ParseState = .{};

    const body_a_len: usize = 700;
    var out_a: [8192]u8 = undefined;
    var win_a: [DeflateFramer.window_len]u8 = undefined;
    var fra: DeflateFramer = undefined;
    try fra.begin(&out_a, &win_a, 0, 77, body_a_len);
    var i: usize = 0;
    while (i < body_a_len) : (i += 1) try fra.writer().writeByte(bodyByte(i));
    const msg_a = try fra.finish();

    const body_b_len: usize = 512;
    var out_b: [8192]u8 = undefined;
    var win_b: [DeflateFramer.window_len]u8 = undefined;
    var frb: DeflateFramer = undefined;
    try frb.begin(&out_b, &win_b, 0, 88, body_b_len);
    i = 0;
    while (i < body_b_len) : (i += 1) try frb.writer().writeByte(@truncate(i *% 7 +% 3));
    const msg_b = try frb.finish();

    var pk_a: [2]Package = undefined;
    var pk_b: [2]Package = undefined;
    try std.testing.expectEqual(@as(usize, 1), parseChannelPayload(&sa, msg_a, &pk_a));
    // B's parse lands after A's body is still live; under the shared scratch
    // it would overwrite A's inflated bytes.
    try std.testing.expectEqual(@as(usize, 1), parseChannelPayload(&sb, msg_b, &pk_b));
    try std.testing.expectEqual(@as(usize, body_a_len), pk_a[0].body.len);
    i = 0;
    while (i < body_a_len) : (i += 1) try std.testing.expectEqual(bodyByte(i), pk_a[0].body[i]);
    try std.testing.expectEqual(@as(usize, body_b_len), pk_b[0].body.len);
    i = 0;
    while (i < body_b_len) : (i += 1)
        try std.testing.expectEqual(@as(u8, @truncate(i *% 7 +% 3)), pk_b[0].body[i]);
}
