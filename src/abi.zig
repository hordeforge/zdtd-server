//! Embeddable C ABI for the zdtd simulation (libzdtd).
//!
//! The exported surface is deliberately small: create a world, tick it, destroy
//! it, and read the last error. The world handle is opaque to C; state accessors
//! and snapshots are a later slice.
//!
//! Scope: a world here is the ECS simulation (`ecs.World` plus the schedule
//! pipeline). Networking, block storage, persistence and plugins belong to the
//! server executable and are not reachable from this ABI. The tick is the same
//! simulation tick the server runs, without the I/O around it.
//!
//! ABI rules:
//! - Every exported function is `callconv(.c)` and returns C-compatible types.
//! - `abi_version` must match `ZDTD_ABI_VERSION` in include/zdtd.h.
//! - Calls that cannot do their job return a nonzero status (or null) and set
//!   the last-error text. No exported call is a silent no-op.

const std = @import("std");
const ecs = @import("ecs/root.zig");
const frame = @import("wire/frame.zig");
const stock_frame = @import("wire/stock_frame.zig");
const stock_ids = @import("wire/stock_ids.zig");
const stock_login = @import("wire/stock_login.zig");
const stock_playerid = @import("wire/stock_playerid.zig");
const stock_motion = @import("wire/stock_motion.zig");
const stock_remove = @import("wire/stock_remove.zig");
const stock_estats = @import("wire/stock_estats.zig");
const binary = @import("wire/binary.zig");
const stock_loginanswer = @import("wire/stock_loginanswer.zig");
const stock_entity = @import("wire/stock_entity.zig");
const stock_world = @import("wire/stock_world.zig");
const packet = @import("litenet/packet.zig");
const litenet_peer = @import("litenet/peer.zig");
const udp = @import("litenet/udp_socket.zig");

/// Version of the exported surface. Bump whenever a signature, a status value
/// or the ownership contract changes; include/zdtd.h states the same number.
pub const abi_version: u32 = 21; // Z: zdtd-owned C ABI contract; mirrors ZDTD_ABI_VERSION

/// Status values returned by `zdtd_tick`. Must match the ZDTD_* constants in
/// include/zdtd.h.
pub const Status = enum(i32) {
    ok = 0,
    invalid_argument = 1,
    unknown_package = 2,
    buffer_too_small = 3,
};

/// Opaque world handle. C only sees the forward declaration in include/zdtd.h.
pub const World = struct {
    allocator: std.mem.Allocator,
    sim: ecs.World,
};

/// Most recent error text for the calling thread. The C API has no world
/// argument on `zdtd_last_error`, so this is per-thread rather than per-world;
/// a caller that ticks several worlds on one thread reads the error for the
/// call that failed most recently on that thread.
const LastError = struct {
    const max_bytes = 256;
    threadlocal var text: [max_bytes]u8 = @splat(0);
    threadlocal var len: usize = 0;

    fn clear() void {
        len = 0;
        text[0] = 0;
    }

    fn set(comptime fmt: []const u8, args: anytype) void {
        // Reserve the last byte for the NUL: bufPrint does not add one.
        const msg = std.fmt.bufPrint(text[0 .. text.len - 1], fmt, args) catch {
            const fallback = "zdtd: error text truncated";
            @memcpy(text[0..fallback.len], fallback);
            len = fallback.len;
            text[len] = 0;
            return;
        };
        len = msg.len;
        text[len] = 0;
    }
};

/// Return the ABI version this archive was built with. Callers compare it with
/// ZDTD_ABI_VERSION from the header before using any other call.
pub export fn zdtd_abi_version() callconv(.c) u32 {
    return abi_version;
}

/// Create an empty simulation world. Returns null on allocation failure; the
/// reason is available from `zdtd_last_error`.
///
/// The library owns its allocator: C has no portable allocator ABI, so a caller
/// pointer could not be used safely. A later ABI version can add an explicit
/// allocator-vtable variant.
pub export fn zdtd_create() callconv(.c) ?*World {
    LastError.clear();
    const allocator = std.heap.page_allocator;
    const world = allocator.create(World) catch {
        LastError.set("zdtd_create: out of memory allocating the world", .{});
        return null;
    };
    world.* = .{ .allocator = allocator, .sim = .{} };
    world.sim.ensureNetMap(allocator) catch {
        allocator.destroy(world);
        LastError.set("zdtd_create: out of memory allocating the net id map", .{});
        return null;
    };
    return world;
}

/// Destroy a world created by `zdtd_create`. A null handle is ignored.
pub export fn zdtd_destroy(world: ?*World) callconv(.c) void {
    const w = world orelse return;
    w.sim.deinit();
    w.allocator.destroy(w);
}

/// Advance the simulation one tick with `delta_seconds` of simulated time.
///
/// Returns ZDTD_OK (0) on success. A null handle, or a delta that is not
/// finite, is not greater than zero, or exceeds one second, returns
/// ZDTD_ERR_INVALID_ARGUMENT (1) and sets the error text; the world is not
/// advanced in that case. The one-second cap is twenty fixed 50 ms ticks, far
/// wider than any honest caller needs, and keeps absurd input out of the sim.
pub export fn zdtd_tick(world: ?*World, delta_seconds: f32) callconv(.c) i32 {
    const max_tick_seconds: f32 = 1.0;
    const w = world orelse {
        LastError.set("zdtd_tick: world handle is NULL", .{});
        return @intFromEnum(Status.invalid_argument);
    };
    if (!std.math.isFinite(delta_seconds) or delta_seconds <= 0 or delta_seconds > max_tick_seconds) {
        LastError.set(
            "zdtd_tick: delta_seconds must be finite, greater than zero and at most one second (got {d})",
            .{delta_seconds},
        );
        return @intFromEnum(Status.invalid_argument);
    }
    _ = ecs.schedule.run(&w.sim, delta_seconds);
    LastError.clear();
    return @intFromEnum(Status.ok);
}

/// Copy the last error text for the calling thread into `buffer`, NUL
/// terminated when `length` is nonzero. Returns the full message length
/// excluding the terminator, so a caller can size a retry buffer. Returns 0
/// when the last call succeeded. With a null `buffer` or `length == 0` nothing
/// is written and the required length is still returned.
pub export fn zdtd_last_error(buffer: ?[*]u8, length: usize) callconv(.c) usize {
    const msg = LastError.text[0..LastError.len];
    const out = buffer orelse return msg.len;
    if (length == 0) return msg.len;
    const n = @min(msg.len, length - 1);
    @memcpy(out[0..n], msg[0..n]);
    out[n] = 0;
    return msg.len;
}

/// The id the server advertises for a package name. Ids are the indices of the
/// advertised mapping table, so id 0 is a real package. Returns 1 and writes the
/// id when the name is known, 0 with the error text set otherwise.
pub export fn zdtd_package_id(name: ?[*]const u8, name_length: usize, id_out: ?*u16) callconv(.c) i32 {
    const out = id_out orelse {
        LastError.set("zdtd_package_id: id_out is NULL", .{});
        return 0;
    };
    const bytes = name orelse {
        LastError.set("zdtd_package_id: name is NULL", .{});
        return 0;
    };
    const id = stock_ids.idOf(bytes[0..name_length]) orelse {
        LastError.set("zdtd_package_id: no package is named '{s}'", .{bytes[0..name_length]});
        return 0;
    };
    out.* = id;
    LastError.clear();
    return 1;
}

/// Frame one package into stock's channel envelope. Returns the bytes written,
/// or 0 with the error text set: an unknown name, or an output buffer too small
/// for the envelope. The channel is the package's own `get_Channel` override, so
/// a chunk rides channel 1 and control traffic channel 0.
pub export fn zdtd_frame_encode(
    name: ?[*]const u8,
    name_length: usize,
    body: ?[*]const u8,
    body_length: usize,
    out: ?[*]u8,
    out_capacity: usize,
) callconv(.c) usize {
    const target = out orelse {
        LastError.set("zdtd_frame_encode: out is NULL", .{});
        return 0;
    };
    const name_bytes = name orelse {
        LastError.set("zdtd_frame_encode: name is NULL", .{});
        return 0;
    };
    const body_bytes: []const u8 = if (body) |b| b[0..body_length] else &[_]u8{};
    const framed = stock_frame.framed(target[0..out_capacity], name_bytes[0..name_length], body_bytes) catch |err| {
        switch (err) {
            error.UnknownPackage => LastError.set(
                "zdtd_frame_encode: no package is named '{s}'",
                .{name_bytes[0..name_length]},
            ),
            error.Overflow => LastError.set(
                "zdtd_frame_encode: an envelope for {d} body byte(s) does not fit {d}",
                .{ body_length, out_capacity },
            ),
        }
        return 0;
    };
    LastError.clear();
    return framed.len;
}

/// Decode the first package of one channel envelope: its name into `name_out`
/// (NUL terminated when it fits) and its body into `body_out`. Returns the body
/// length, or 0 with the error text set when the envelope carries no package, is
/// encrypted, does not parse, or the buffers are too small.
pub export fn zdtd_frame_decode(
    data: ?[*]const u8,
    length: usize,
    name_out: ?[*]u8,
    name_capacity: usize,
    name_length_out: ?*usize,
    body_out: ?[*]u8,
    body_capacity: usize,
) callconv(.c) usize {
    const bytes_in = data orelse {
        LastError.set("zdtd_frame_decode: data is NULL", .{});
        return 0;
    };
    const name_target = name_out orelse {
        LastError.set("zdtd_frame_decode: name_out is NULL", .{});
        return 0;
    };
    const body_target = body_out orelse {
        LastError.set("zdtd_frame_decode: body_out is NULL", .{});
        return 0;
    };
    var state: frame.ParseState = .{};
    var packages: [1]frame.Package = undefined;
    const count = frame.parseChannelPayload(&state, bytes_in[0..length], &packages);
    if (count == 0) {
        LastError.set("zdtd_frame_decode: the envelope carries no package this build reads", .{});
        return 0;
    }
    const pkg = packages[0];
    if (pkg.id >= stock_ids.default_mappings.len) {
        LastError.set("zdtd_frame_decode: package id {d} is outside the advertised table", .{pkg.id});
        return 0;
    }
    const pkg_name = stock_ids.default_mappings[pkg.id];
    if (pkg_name.len + 1 > name_capacity or pkg.body.len > body_capacity) {
        LastError.set(
            "zdtd_frame_decode: '{s}' needs {d} name and {d} body byte(s), the buffers hold {d} and {d}",
            .{ pkg_name, pkg_name.len + 1, pkg.body.len, name_capacity, body_capacity },
        );
        return 0;
    }
    @memcpy(name_target[0..pkg_name.len], pkg_name);
    name_target[pkg_name.len] = 0;
    if (name_length_out) |n| n.* = pkg_name.len;
    @memcpy(body_target[0..pkg.body.len], pkg.body);
    LastError.clear();
    return pkg.body.len;
}

/// Decode one envelope whose body may be larger than the plain decoder's scratch. A deflated
/// body inflates to more than it arrived as, and the block id mapping that opens a join is
/// ~953 KB from a ~260 KB envelope, which the fixed 512 KiB scratch refuses. The body is copied
/// into an allocation the caller owns; release it with zdtd_frame_bytes_free. Returns 1 on
/// success, or 0 with the error text set. The name buffer is the same fixed size the plain call
/// takes.
pub export fn zdtd_frame_decode_alloc(
    data: ?[*]const u8,
    length: usize,
    name_out: ?[*]u8,
    name_capacity: usize,
    name_length_out: ?*usize,
    body_out: ?*?[*]u8,
    body_length_out: ?*usize,
) callconv(.c) i32 {
    const bytes_in = data orelse {
        LastError.set("zdtd_frame_decode_alloc: data is NULL", .{});
        return 0;
    };
    const name_target = name_out orelse {
        LastError.set("zdtd_frame_decode_alloc: name_out is NULL", .{});
        return 0;
    };
    const body_target = body_out orelse {
        LastError.set("zdtd_frame_decode_alloc: body_out is NULL", .{});
        return 0;
    };
    const body_len_out = body_length_out orelse {
        LastError.set("zdtd_frame_decode_alloc: body_length_out is NULL", .{});
        return 0;
    };
    const allocator = std.heap.page_allocator;
    // A stock chunk's compressed envelope is about 120 bytes and inflates to about 8.4 KB
    // (ratio ~71), past the plain parser's 64x guard, so this path carries a floor: the
    // largest single chunk fits 256 KiB, and the 4 MiB absolute cap is the real bound. The
    // guard still stops a tiny datagram from forcing a huge allocation.
    const cap = @min(@as(usize, 4) << 20, @max(length *| frame.max_inflate_ratio, 256 * 1024));
    const scratch = allocator.alloc(u8, @max(cap, 1)) catch {
        LastError.set("zdtd_frame_decode_alloc: out of memory for {d} byte(s)", .{cap});
        return 0;
    };
    defer allocator.free(scratch);

    var packages: [1]frame.Package = undefined;
    const count = frame.parseChannelPayloadInto(scratch, bytes_in[0..length], &packages);
    if (count == 0) {
        LastError.set(
            "zdtd_frame_decode_alloc: the envelope carries no package this build reads",
            .{},
        );
        return 0;
    }
    const pkg = packages[0];
    if (pkg.id >= stock_ids.default_mappings.len) {
        LastError.set(
            "zdtd_frame_decode_alloc: package id {d} is outside the advertised table",
            .{pkg.id},
        );
        return 0;
    }
    const pkg_name = stock_ids.default_mappings[pkg.id];
    if (pkg_name.len + 1 > name_capacity) {
        LastError.set(
            "zdtd_frame_decode_alloc: '{s}' needs {d} name byte(s), the buffer holds {d}",
            .{ pkg_name, pkg_name.len + 1, name_capacity },
        );
        return 0;
    }
    @memcpy(name_target[0..pkg_name.len], pkg_name);
    name_target[pkg_name.len] = 0;
    if (name_length_out) |n| n.* = pkg_name.len;
    body_len_out.* = pkg.body.len;
    if (pkg.body.len == 0) {
        body_target.* = null;
    } else {
        const copy = allocator.alloc(u8, pkg.body.len) catch {
            LastError.set(
                "zdtd_frame_decode_alloc: out of memory for the {d}-byte body",
                .{pkg.body.len},
            );
            return 0;
        };
        @memcpy(copy, pkg.body);
        body_target.* = copy.ptr;
    }
    LastError.clear();
    return 1;
}

/// Release a body returned by zdtd_frame_decode_alloc. A NULL pointer or a zero length is
/// ignored, so a caller may free whatever the decode left behind.
pub export fn zdtd_frame_bytes_free(bytes: ?[*]u8, length: usize) callconv(.c) void {
    const p = bytes orelse return;
    if (length == 0) return;
    std.heap.page_allocator.free(p[0..length]);
}

test "a compressed body larger than the plain scratch decodes through the alloc call" {
    const id = stock_ids.idOf("NetPackageIdMapping").?;
    const body_len = 600 * 1024;
    const body = try std.testing.allocator.alloc(u8, body_len);
    defer std.testing.allocator.free(body);
    // Incompressible-ish bytes keep the stream near its raw size, so the ratio guard is not
    // what this test exercises; the size above the plain scratch is.
    var seed: u32 = 0x12345678;
    for (body) |*byte| {
        seed = seed *% 1664525 +% 1013904223;
        byte.* = @truncate(seed >> 24);
    }
    const frame_buf = try std.testing.allocator.alloc(u8, body_len + 4096);
    defer std.testing.allocator.free(frame_buf);

    var window: [frame.DeflateFramer.window_len]u8 = undefined;
    var framer: frame.DeflateFramer = undefined;
    try framer.begin(frame_buf, &window, 1, id, body.len);
    try framer.writer().writeAll(body);
    const framed = try framer.finish();

    // The plain call cannot hold the inflated body and says so; the alloc call reads it.
    var small: [16]u8 = undefined;
    var tiny: [1024]u8 = undefined;
    var name_len: usize = 0;
    try std.testing.expectEqual(@as(usize, 0), zdtd_frame_decode(
        framed.ptr,
        framed.len,
        &small,
        small.len,
        &name_len,
        &tiny,
        tiny.len,
    ));

    var name_buf: [64]u8 = undefined;
    var body_ptr: ?[*]u8 = null;
    var body_read: usize = 0;
    const ok = zdtd_frame_decode_alloc(
        framed.ptr,
        framed.len,
        &name_buf,
        name_buf.len,
        &name_len,
        &body_ptr,
        &body_read,
    );
    try std.testing.expectEqual(@as(i32, 1), ok);
    try std.testing.expectEqualStrings("NetPackageIdMapping", name_buf[0..name_len]);
    try std.testing.expectEqual(body_len, body_read);
    const read = body_ptr.?[0..body_read];
    try std.testing.expectEqualSlices(u8, body, read);
    zdtd_frame_bytes_free(body_ptr, body_read);
    zdtd_frame_bytes_free(null, 0);
}

test "a small envelope that inflates past the ratio guard decodes through the alloc call" {
    // The shape a stock S2C chunk has: a highly compressible body, so the envelope is tiny
    // and the ratio is far past 64x. 8 KiB of one value compresses to a few dozen bytes.
    const id = stock_ids.idOf("NetPackageChunk").?;
    const body_len = 8 * 1024;
    const body = try std.testing.allocator.alloc(u8, body_len);
    defer std.testing.allocator.free(body);
    @memset(body, 0x07);
    const frame_buf = try std.testing.allocator.alloc(u8, body_len + 4096);
    defer std.testing.allocator.free(frame_buf);

    var window: [frame.DeflateFramer.window_len]u8 = undefined;
    var framer: frame.DeflateFramer = undefined;
    try framer.begin(frame_buf, &window, 1, id, body.len);
    try framer.writer().writeAll(body);
    const framed = try framer.finish();
    try std.testing.expect(framed.len * frame.max_inflate_ratio < body_len);

    var name_buf: [64]u8 = undefined;
    var name_len: usize = 0;
    var body_ptr: ?[*]u8 = null;
    var body_read: usize = 0;
    const ok = zdtd_frame_decode_alloc(
        framed.ptr,
        framed.len,
        &name_buf,
        name_buf.len,
        &name_len,
        &body_ptr,
        &body_read,
    );
    try std.testing.expectEqual(@as(i32, 1), ok);
    try std.testing.expectEqualStrings("NetPackageChunk", name_buf[0..name_len]);
    try std.testing.expectEqual(body_len, body_read);
    try std.testing.expectEqualSlices(u8, body, body_ptr.?[0..body_read]);
    zdtd_frame_bytes_free(body_ptr, body_read);
}

/// `NetPackagePlayerLogin`'s body, read into fixed buffers. The struct is part of the ABI:
/// fields are in this order, `usize` and `u64` are native-width, and the two char arrays are
/// NUL-terminated when the value fits (the length field is authoritative).
pub const Login = extern struct {
    name: [64]u8,
    name_length: usize,
    version: [24]u8,
    version_length: usize,
    comp_version: [24]u8,
    comp_version_length: usize,
    discord_user_id: u64,
};

/// Parse a stock client's login body. Returns ZDTD_OK and fills `out`, or
/// ZDTD_ERR_INVALID_ARGUMENT with the error text when the body is short or malformed.
/// The name is the raw (unsanitized) name stock sends; the caller owns sanitizing it.
pub export fn zdtd_login_parse(body: ?[*]const u8, length: usize, out: ?*Login) callconv(.c) i32 {
    const target = out orelse {
        LastError.set("zdtd_login_parse: out is NULL", .{});
        return @intFromEnum(Status.invalid_argument);
    };
    const bytes = body orelse {
        LastError.set("zdtd_login_parse: body is NULL", .{});
        return @intFromEnum(Status.invalid_argument);
    };
    var name_buf: [64]u8 = undefined;
    const login = stock_login.parsePlayerLogin(bytes[0..length], &name_buf) catch |err| {
        LastError.set("zdtd_login_parse: {s}", .{@errorName(err)});
        return @intFromEnum(Status.invalid_argument);
    };
    target.* = std.mem.zeroes(Login);
    const name = login.name[0..@min(login.name.len, target.name.len - 1)];
    @memcpy(target.name[0..name.len], name);
    target.name_length = name.len;
    const version = login.version();
    @memcpy(target.version[0..version.len], version);
    target.version_length = version.len;
    const comp = login.compVersion();
    @memcpy(target.comp_version[0..comp.len], comp);
    target.comp_version_length = comp.len;
    target.discord_user_id = login.discord_user_id;
    LastError.clear();
    return @intFromEnum(Status.ok);
}

/// `NetPackageEntityPosAndRot`'s body, read out of the wire. `wire_length` is where the stock
/// body ends: a quaternion rotation branch makes the length variable, and a peer may append
/// trailing bytes, so a relay forwards `body[0..wire_length]`, never the raw slice.
pub const Motion = extern struct {
    entity_id: i32,
    x: f32,
    y: f32,
    z: f32,
    /// `rotation.y` from the euler branch, in degrees; zero for a quaternion body.
    yaw: f32,
    on_ground: u8,
    wire_length: usize,
};

/// Read a `NetPackageEntityPosAndRot` body (NetPackageEntityTeleport rides the same wire).
/// Returns 1 and fills `out`, or 0 with the error text set when the body is short or a
/// coordinate is outside the world bound.
pub export fn zdtd_entity_pos_and_rot_parse(
    body: ?[*]const u8,
    length: usize,
    out: ?*Motion,
) callconv(.c) i32 {
    const target = out orelse {
        LastError.set("zdtd_entity_pos_and_rot_parse: out is NULL", .{});
        return 0;
    };
    const bytes = body orelse {
        LastError.set("zdtd_entity_pos_and_rot_parse: body is NULL", .{});
        return 0;
    };
    const motion = stock_motion.parsePosAndRotBody(bytes[0..length]) catch |err| {
        LastError.set("zdtd_entity_pos_and_rot_parse: not a pos-and-rot body ({s})", .{@errorName(err)});
        return 0;
    };
    target.* = .{
        .entity_id = motion.entity_id,
        .x = motion.x,
        .y = motion.y,
        .z = motion.z,
        .yaw = motion.yaw,
        .on_ground = if (motion.on_ground) 1 else 0,
        .wire_length = motion.wire_len,
    };
    LastError.clear();
    return 1;
}

/// The head of a `NetPackageEntitySpawn` body: the targeted entity's id, its file version,
/// its class, its creation id and where it stands. The class-specific tail behind it is not
/// read; `wire_head_len` is the head's length, not the body's.
pub const SpawnHead = extern struct {
    entity_id: i32,
    entity_class: i32,
    creation_id: i32,
    file_version: u8,
    x: f32,
    y: f32,
    z: f32,
    wire_head_len: usize,
};

/// Read a NetPackageEntitySpawn body's head. Returns 1 and fills `out`, or 0 with the error
/// text set when the body is short.
pub export fn zdtd_entity_spawn_parse(
    body: ?[*]const u8,
    length: usize,
    out: ?*SpawnHead,
) callconv(.c) i32 {
    const target = out orelse {
        LastError.set("zdtd_entity_spawn_parse: out is NULL", .{});
        return 0;
    };
    const bytes = body orelse {
        LastError.set("zdtd_entity_spawn_parse: body is NULL", .{});
        return 0;
    };
    const head = stock_entity.parseEntitySpawnHead(bytes[0..length]) catch |err| {
        LastError.set("zdtd_entity_spawn_parse: not an entity spawn body ({s})", .{@errorName(err)});
        return 0;
    };
    target.* = .{
        .entity_id = head.entity_id,
        .entity_class = head.entity_class,
        .creation_id = head.creation_id,
        .file_version = head.file_version,
        .x = head.x,
        .y = head.y,
        .z = head.z,
        .wire_head_len = head.wire_head_len,
    };
    LastError.clear();
    return 1;
}

/// The head of a `NetPackagePlayerId` body: the player's entity id and team, the first two
/// fields of the package's write order. The player-data blob behind them is not read.
pub const PlayerId = extern struct {
    entity_id: i32,
    team: i16,
};

/// Read a NetPackagePlayerId body's head. Returns 1 and fills `out`, or 0 with the error text
/// set when the body is short.
pub export fn zdtd_player_id_parse(
    body: ?[*]const u8,
    length: usize,
    out: ?*PlayerId,
) callconv(.c) i32 {
    const target = out orelse {
        LastError.set("zdtd_player_id_parse: out is NULL", .{});
        return 0;
    };
    const bytes = body orelse {
        LastError.set("zdtd_player_id_parse: body is NULL", .{});
        return 0;
    };
    const head = stock_playerid.parsePlayerIdHead(bytes[0..length]) catch |err| {
        LastError.set("zdtd_player_id_parse: not a player id body ({s})", .{@errorName(err)});
        return 0;
    };
    target.* = .{ .entity_id = head.entity_id, .team = head.team };
    LastError.clear();
    return 1;
}

/// Build a `NetPackageEntityPosAndRot` body for a client's own movement: the entity id, its
/// position, a zero euler rotation (the `bUseQRotation` false branch) and the ground flag.
/// Returns the bytes written, or 0 with the error text set when `out` is too small.
pub export fn zdtd_entity_pos_and_rot_build(
    entity_id: i32,
    x: f32,
    y: f32,
    z: f32,
    on_ground: u8,
    out: ?[*]u8,
    out_capacity: usize,
) callconv(.c) usize {
    const target = out orelse {
        LastError.set("zdtd_entity_pos_and_rot_build: out is NULL", .{});
        return 0;
    };
    const body = stock_motion.buildPosAndRotBody(
        target[0..out_capacity],
        entity_id,
        x,
        y,
        z,
        0,
        0,
        0,
        on_ground != 0,
    ) catch {
        LastError.set(
            "zdtd_entity_pos_and_rot_build: a body does not fit {d} byte(s)",
            .{out_capacity},
        );
        return 0;
    };
    LastError.clear();
    return body.len;
}

/// `NetPackagePlayerSpawnedInWorld`'s body: the respawn reason, the spawn point and the entity
/// that now exists there (write order: reason i32 | x,y,z i32 | entityId i32).
pub const Spawned = extern struct {
    reason: i32,
    x: i32,
    y: i32,
    z: i32,
    entity_id: i32,
};

/// Read a NetPackagePlayerSpawnedInWorld body. Returns 1 and fills `out`, or 0 with the error
/// text set when the body is short.
pub export fn zdtd_spawned_parse(
    body: ?[*]const u8,
    length: usize,
    out: ?*Spawned,
) callconv(.c) i32 {
    const target = out orelse {
        LastError.set("zdtd_spawned_parse: out is NULL", .{});
        return 0;
    };
    const bytes = body orelse {
        LastError.set("zdtd_spawned_parse: body is NULL", .{});
        return 0;
    };
    const parsed = stock_playerid.parseSpawnedBody(bytes[0..length]) catch |err| {
        LastError.set("zdtd_spawned_parse: not a spawned body ({s})", .{@errorName(err)});
        return 0;
    };
    target.* = .{
        .reason = parsed.reason,
        .x = parsed.x,
        .y = parsed.y,
        .z = parsed.z,
        .entity_id = parsed.entity_id,
    };
    LastError.clear();
    return 1;
}

/// `NetPackageEntityRemove`'s body: the entity that left and why (stock's
/// `EnumRemoveEntityReason`: 0 undef, 1 unloaded, 2 killed, 3 despawned, 4 captured).
pub const Removed = extern struct {
    entity_id: i32,
    reason: u8,
};

/// Read a NetPackageEntityRemove body. Returns 1 and fills `out`, or 0 with the error text set
/// when the body is short.
pub export fn zdtd_entity_remove_parse(
    body: ?[*]const u8,
    length: usize,
    out: ?*Removed,
) callconv(.c) i32 {
    const target = out orelse {
        LastError.set("zdtd_entity_remove_parse: out is NULL", .{});
        return 0;
    };
    const bytes = body orelse {
        LastError.set("zdtd_entity_remove_parse: body is NULL", .{});
        return 0;
    };
    const parsed = stock_remove.parseRemoveBody(bytes[0..length]) catch |err| {
        LastError.set("zdtd_entity_remove_parse: not a remove body ({s})", .{@errorName(err)});
        return 0;
    };
    target.* = .{ .entity_id = parsed.entity_id, .reason = parsed.reason };
    LastError.clear();
    return 1;
}

/// `NetPackageEntityStatChanged`'s body: the entity, the instigator, the stat kind
/// (`0` health, `1` stamina, ...) and its value, maximum and maximum modifier.
pub const StatChanged = extern struct {
    entity_id: i32,
    instigator_id: i32,
    kind: u8,
    value: f32,
    max: f32,
    max_modifier: f32,
};

/// Read a NetPackageEntityStatChanged body. Returns 1 and fills `out`, or 0 with the error text
/// set when the body is short.
pub export fn zdtd_entity_stat_parse(
    body: ?[*]const u8,
    length: usize,
    out: ?*StatChanged,
) callconv(.c) i32 {
    const target = out orelse {
        LastError.set("zdtd_entity_stat_parse: out is NULL", .{});
        return 0;
    };
    const bytes = body orelse {
        LastError.set("zdtd_entity_stat_parse: body is NULL", .{});
        return 0;
    };
    const parsed = stock_estats.parseStatChangedBody(bytes[0..length]) catch |err| {
        LastError.set("zdtd_entity_stat_parse: not a stat body ({s})", .{@errorName(err)});
        return 0;
    };
    target.* = .{
        .entity_id = parsed.entity_id,
        .instigator_id = parsed.instigator_id,
        .kind = parsed.kind,
        .value = parsed.value,
        .max = parsed.max,
        .max_modifier = parsed.max_modifier,
    };
    LastError.clear();
    return 1;
}

/// `NetPackageSetAttackTarget`'s body: which entity attacks, and its target (-1 is none).
pub const AttackTarget = extern struct {
    entity_id: i32,
    target_id: i32,
};

/// Read a NetPackageSetAttackTarget body. Returns 1 and fills `out`, or 0 with the error text
/// set when the body is short.
pub export fn zdtd_entity_attack_target_parse(
    body: ?[*]const u8,
    length: usize,
    out: ?*AttackTarget,
) callconv(.c) i32 {
    const target = out orelse {
        LastError.set("zdtd_entity_attack_target_parse: out is NULL", .{});
        return 0;
    };
    const bytes = body orelse {
        LastError.set("zdtd_entity_attack_target_parse: body is NULL", .{});
        return 0;
    };
    const parsed = stock_estats.parseSetAttackTargetBody(bytes[0..length]) catch |err| {
        LastError.set(
            "zdtd_entity_attack_target_parse: not an attack-target body ({s})",
            .{@errorName(err)},
        );
        return 0;
    };
    target.* = .{ .entity_id = parsed.entity_id, .target_id = parsed.target_id };
    LastError.clear();
    return 1;
}

/// Build a `NetPackagePlayerLoginAnswer` body: allowed, the data string, and the null lobby
/// and identity pairs zdtd sends (it runs no platform lobby). Returns the bytes written, or 0
/// with the error text set when the output is too small.
pub export fn zdtd_login_answer_build(
    allowed: u8,
    data: ?[*]const u8,
    data_length: usize,
    out: ?[*]u8,
    out_capacity: usize,
) callconv(.c) usize {
    const target = out orelse {
        LastError.set("zdtd_login_answer_build: out is NULL", .{});
        return 0;
    };
    const body_bytes: []const u8 = if (data) |d| d[0..data_length] else &[_]u8{};
    const built = stock_loginanswer.buildLoginAnswerBody(target[0..out_capacity], allowed != 0, body_bytes) catch {
        LastError.set("zdtd_login_answer_build: a body for {d} data byte(s) does not fit {d}", .{ data_length, out_capacity });
        return 0;
    };
    LastError.clear();
    return built.len;
}

test "a login body parses back with its name, versions and discord id" {
    // The field order is the spec: name | native user | token | cross user | token | version |
    // compVersion | discord id. Strings carry .NET's 7-bit length prefix, and an absent
    // platform identity is one zero byte.
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const name = "Survivor";
    w.writeByte(@intCast(name.len)) catch unreachable;
    w.writeAll(name) catch unreachable;
    w.writeAll(&[_]u8{0}) catch unreachable; // native identity: null
    w.writeAll(&[_]u8{0}) catch unreachable; // native token: empty string
    w.writeAll(&[_]u8{0}) catch unreachable; // crossplatform identity: null
    w.writeAll(&[_]u8{0}) catch unreachable; // cross token: empty string
    for ([_][]const u8{ "V 3.3.0", "V.3.30.18" }) |text| {
        w.writeByte(@intCast(text.len)) catch unreachable;
        w.writeAll(text) catch unreachable;
    }
    w.writeAll(&[_]u8{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 }) catch unreachable;
    const body = w.buffered();

    var login: Login = undefined;
    try std.testing.expectEqual(@intFromEnum(Status.ok), zdtd_login_parse(body.ptr, body.len, &login));
    try std.testing.expectEqualStrings(name, login.name[0..login.name_length]);
    try std.testing.expectEqualStrings("V 3.3.0", login.version[0..login.version_length]);
    try std.testing.expectEqualStrings("V.3.30.18", login.comp_version[0..login.comp_version_length]);
    try std.testing.expectEqual(@as(u64, 0x8877665544332211), login.discord_user_id);
}

test "a login answer body carries the flag and the data string" {
    var buf: [128]u8 = undefined;
    const data = "welcome";
    const n = zdtd_login_answer_build(1, data.ptr, data.len, &buf, buf.len);
    try std.testing.expect(n > data.len);
    try std.testing.expectEqual(@as(u8, 1), buf[0]);
    // The data string is one 7-bit length byte then its bytes.
    try std.testing.expectEqual(@as(u8, data.len), buf[1]);
    try std.testing.expectEqualStrings(data, buf[2 .. 2 + data.len]);
    // The lobby and both identity pairs are null: the null identity is one zero byte.
    try std.testing.expectEqual(@as(u8, 0), buf[n - 1]);

    try std.testing.expectEqual(@as(usize, 0), zdtd_login_answer_build(1, data.ptr, data.len, &buf, 4));
    var msg: [256]u8 = undefined;
    const msg_len = zdtd_last_error(&msg, msg.len);
    try std.testing.expect(std.mem.indexOf(u8, msg[0..msg_len], "does not fit") != null);
}

test "a short login body is refused by name" {
    const short = [_]u8{ 0, 0 };
    var login: Login = undefined;
    try std.testing.expectEqual(@intFromEnum(Status.invalid_argument), zdtd_login_parse(&short, short.len, &login));
    var msg: [256]u8 = undefined;
    const n = zdtd_last_error(&msg, msg.len);
    try std.testing.expect(std.mem.startsWith(u8, msg[0..n], "zdtd_login_parse:"));
}

/// Build a `NetPackagePackageIds` body from the table this build advertises: the version
/// numbers, the count, every name in id order, then the two flags (EAC off, no host token).
/// Returns the bytes written, or 0 with the error text set when `out` is too small.
///
/// This is the first package after the challenge, and the client must take its ids from it
/// rather than hardcoding them; a gateway relaying to a stock client builds it the same way.
pub export fn zdtd_package_ids_build(
    release_type: u8,
    major: i32,
    minor: i32,
    build: i32,
    out: ?[*]u8,
    out_capacity: usize,
) callconv(.c) usize {
    const target = out orelse {
        LastError.set("zdtd_package_ids_build: out is NULL", .{});
        return 0;
    };
    const ver: stock_ids.VersionInfo = .{
        .release_type = release_type,
        .major = major,
        .minor = minor,
        .build = build,
    };
    const body = stock_ids.buildPackageIdsBody(
        target[0..out_capacity],
        ver,
        &stock_ids.default_mappings,
    ) catch {
        LastError.set(
            "zdtd_package_ids_build: the {d} names do not fit {d} byte(s)",
            .{ stock_ids.default_mappings.len, out_capacity },
        );
        return 0;
    };
    LastError.clear();
    return body.len;
}

test "the package ids body names every advertised package in id order" {
    var buf: [16384]u8 = undefined;
    const n = zdtd_package_ids_build(1, 3, 30, 18, &buf, buf.len);
    try std.testing.expect(n > 0);
    var r: @import("wire/binary.zig").Reader = .{ .data = buf[0..n] };
    try std.testing.expectEqual(@as(u8, 1), try r.readByte());
    try std.testing.expectEqual(@as(i32, 3), try r.readI32());
    try std.testing.expectEqual(@as(i32, 30), try r.readI32());
    try std.testing.expectEqual(@as(i32, 18), try r.readI32());
    const count = try r.readI32();
    try std.testing.expectEqual(@as(i32, @intCast(stock_ids.default_mappings.len)), count);
    var name_buf: [256]u8 = undefined;
    for (stock_ids.default_mappings) |expected| {
        const read = try r.readString(&name_buf);
        try std.testing.expectEqualStrings(expected, read);
    }
    try std.testing.expectEqual(false, try r.readBool());
    try std.testing.expectEqual(false, try r.readBool());
    try std.testing.expectEqual(@as(usize, 0), zdtd_last_error(null, 0));

    // A buffer that cannot hold the names is refused by size, not truncated.
    var tiny: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), zdtd_package_ids_build(1, 3, 30, 18, &tiny, tiny.len));
    var msg: [256]u8 = undefined;
    const msg_len = zdtd_last_error(&msg, msg.len);
    try std.testing.expect(std.mem.indexOf(u8, msg[0..msg_len], "do not fit") != null);
}

/// One world spawn point, as `SpawnPointList` carries it.
pub const SpawnPoint = extern struct {
    x: f32,
    y: f32,
    z: f32,
    heading: f32,
    team: i32,
    /// -1 means every game mode, which is stock's default for world spawns.
    active_in_game_mode: i32,
};

/// Build a `NetPackageWorldSpawnPoints` body: the list version byte, the count, then each
/// point (a zero `u16`, the position, the heading, the team and the game-mode field).
/// Returns the bytes written, or 0 with the error text set when the output is too small.
pub export fn zdtd_spawn_points_build(
    points: ?[*]const SpawnPoint,
    count: usize,
    out: ?[*]u8,
    out_capacity: usize,
) callconv(.c) usize {
    const target = out orelse {
        LastError.set("zdtd_spawn_points_build: out is NULL", .{});
        return 0;
    };
    const entries: []const stock_entity.SpawnPointEntry = if (points) |p| blk: {
        var converted: [256]stock_entity.SpawnPointEntry = undefined;
        if (count > converted.len) {
            LastError.set("zdtd_spawn_points_build: {d} point(s) exceed the {d} this call takes", .{ count, converted.len });
            return 0;
        }
        for (p[0..count], 0..) |point, i| {
            converted[i] = .{
                .x = point.x,
                .y = point.y,
                .z = point.z,
                .heading = point.heading,
                .team = point.team,
                .active_in_game_mode = point.active_in_game_mode,
            };
        }
        break :blk converted[0..count];
    } else &[_]stock_entity.SpawnPointEntry{};
    const body = stock_entity.buildWorldSpawnPointsBody(target[0..out_capacity], entries) catch {
        LastError.set(
            "zdtd_spawn_points_build: {d} point(s) do not fit {d} byte(s)",
            .{ count, out_capacity },
        );
        return 0;
    };
    LastError.clear();
    return body.len;
}

test "the world spawn points body carries every point in order" {
    var buf: [256]u8 = undefined;
    const points = [_]SpawnPoint{
        .{ .x = 100, .y = 70, .z = -200, .heading = 90, .team = 0, .active_in_game_mode = -1 },
        .{ .x = -5.5, .y = 64.25, .z = 3, .heading = 180, .team = 2, .active_in_game_mode = 1 },
    };
    const n = zdtd_spawn_points_build(&points, points.len, &buf, buf.len);
    try std.testing.expect(n > 0);
    var r: @import("wire/binary.zig").Reader = .{ .data = buf[0..n] };
    try std.testing.expectEqual(@as(u8, 2), try r.readByte());
    try std.testing.expectEqual(@as(i32, 2), try r.readI32());
    for (points) |expected| {
        try std.testing.expectEqual(@as(u16, 0), try r.readU16());
        try std.testing.expectEqual(expected.x, try r.readF32());
        try std.testing.expectEqual(expected.y, try r.readF32());
        try std.testing.expectEqual(expected.z, try r.readF32());
        try std.testing.expectEqual(expected.heading, try r.readF32());
        try std.testing.expectEqual(expected.team, try r.readI32());
        try std.testing.expectEqual(expected.active_in_game_mode, try r.readI32());
    }
    try std.testing.expectEqual(@as(usize, 0), zdtd_last_error(null, 0));

    var tiny: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), zdtd_spawn_points_build(&points, points.len, &tiny, tiny.len));
    var msg: [256]u8 = undefined;
    const msg_len = zdtd_last_error(&msg, msg.len);
    try std.testing.expect(std.mem.indexOf(u8, msg[0..msg_len], "do not fit") != null);
}

/// Build a `NetPackageChunkClusterInfo` body: the cluster's name, its chunk bounds, the
/// infinite flag and its position. `b_infinite` false means a fixed-size world, whose bounds
/// are the provider's. Returns the bytes written, or 0 with the error text set when the output
/// is too small or the name is NULL.
pub export fn zdtd_chunk_cluster_build(
    name: ?[*]const u8,
    name_length: usize,
    min_x: i32,
    min_y: i32,
    max_x: i32,
    max_y: i32,
    b_infinite: u8,
    pos_x: f32,
    pos_y: f32,
    pos_z: f32,
    out: ?[*]u8,
    out_capacity: usize,
) callconv(.c) usize {
    const target = out orelse {
        LastError.set("zdtd_chunk_cluster_build: out is NULL", .{});
        return 0;
    };
    const name_bytes = name orelse {
        LastError.set("zdtd_chunk_cluster_build: name is NULL", .{});
        return 0;
    };
    const body = stock_world.buildChunkClusterInfoBody(
        target[0..out_capacity],
        name_bytes[0..name_length],
        .{ min_x, min_y },
        .{ max_x, max_y },
        b_infinite != 0,
        .{ pos_x, pos_y, pos_z },
    ) catch {
        LastError.set(
            "zdtd_chunk_cluster_build: '{s}' with {d} bound(s) does not fit {d} byte(s)",
            .{ name_bytes[0..name_length], 4, out_capacity },
        );
        return 0;
    };
    LastError.clear();
    return body.len;
}

test "the chunk cluster body carries its name, bounds, flag and position" {
    var buf: [128]u8 = undefined;
    const name = "Navezgane";
    const n = zdtd_chunk_cluster_build(name.ptr, name.len, -195, -198, 195, 195, 0, 0, 0, 0, &buf, buf.len);
    try std.testing.expect(n > 0);
    var r: @import("wire/binary.zig").Reader = .{ .data = buf[0..n] };
    var read_name: [64]u8 = undefined;
    try std.testing.expectEqualStrings(name, try r.readString(&read_name));
    try std.testing.expectEqual(@as(i32, -195), try r.readI32());
    try std.testing.expectEqual(@as(i32, -198), try r.readI32());
    try std.testing.expectEqual(@as(i32, 195), try r.readI32());
    try std.testing.expectEqual(@as(i32, 195), try r.readI32());
    try std.testing.expectEqual(false, try r.readBool());
    try std.testing.expectEqual(@as(f32, 0), try r.readF32());
    try std.testing.expectEqual(@as(f32, 0), try r.readF32());
    try std.testing.expectEqual(@as(f32, 0), try r.readF32());
    try std.testing.expectEqual(@as(usize, n), r.pos);

    var tiny: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), zdtd_chunk_cluster_build(name.ptr, name.len, 0, 0, 1, 1, 1, 0, 0, 0, &tiny, tiny.len));
    var msg: [256]u8 = undefined;
    const msg_len = zdtd_last_error(&msg, msg.len);
    try std.testing.expect(std.mem.indexOf(u8, msg[0..msg_len], "does not fit") != null);
}

/// Build a `NetPackageWorldInfo` body: the game mode, the level and game names `name`, the
/// all-zero-guid form this build sends, no player list, zero ticks, a fixed-size flag of false
/// (a stock map loads its own splat files), no first-time join, an empty hash table and a zero
/// world-data size. Returns the bytes written, or 0 with the error text set when `out` is too
/// small or `name` is NULL.
pub export fn zdtd_world_info_build(
    name: ?[*]const u8,
    name_length: usize,
    out: ?[*]u8,
    out_capacity: usize,
) callconv(.c) usize {
    const target = out orelse {
        LastError.set("zdtd_world_info_build: out is NULL", .{});
        return 0;
    };
    const name_bytes = name orelse {
        LastError.set("zdtd_world_info_build: name is NULL", .{});
        return 0;
    };
    const body = stock_world.buildWorldInfoBody(
        target[0..out_capacity],
        name_bytes[0..name_length],
        0,
        0,
        0,
        0,
        0,
        0,
    ) catch {
        LastError.set(
            "zdtd_world_info_build: '{s}' does not fit {d} byte(s)",
            .{ name_bytes[0..name_length], out_capacity },
        );
        return 0;
    };
    LastError.clear();
    return body.len;
}

test "the world info body carries its name and the flags a stock map needs" {
    var buf: [256]u8 = undefined;
    const name = "Navezgane";
    const n = zdtd_world_info_build(name.ptr, name.len, &buf, buf.len);
    try std.testing.expect(n > 0);
    var r: @import("wire/binary.zig").Reader = .{ .data = buf[0..n] };
    var text: [64]u8 = undefined;
    try std.testing.expectEqualStrings("GameModeSurvival", try r.readString(&text));
    try std.testing.expectEqualStrings(name, try r.readString(&text));
    try std.testing.expectEqualStrings(name, try r.readString(&text));
    try std.testing.expectEqualStrings("00000000-0000-0000-0000-000000000001", try r.readString(&text));
    try std.testing.expectEqual(false, try r.readBool());
    try std.testing.expectEqual(@as(u64, 0), try r.readU64());
    // fixedSizeCC false: true installs the dummy chunk provider and the terrain goes grey.
    try std.testing.expectEqual(false, try r.readBool());
    try std.testing.expectEqual(false, try r.readBool());
    try std.testing.expectEqual(@as(i32, 0), try r.readI32());
    try std.testing.expectEqual(@as(i64, 0), try r.readI64());
    try std.testing.expectEqual(@as(usize, n), r.pos);

    var tiny: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), zdtd_world_info_build(name.ptr, name.len, &tiny, tiny.len));
    var msg: [256]u8 = undefined;
    const msg_len = zdtd_last_error(&msg, msg.len);
    try std.testing.expect(std.mem.indexOf(u8, msg[0..msg_len], "does not fit") != null);
}

/// A LiteNet connect request's fixed part, as `parseConnectRequest` reads it: the peer's
/// connection time, its connection number (the low bits of the first byte) and its peer id.
/// `data_length` counts the bytes after the target address, which is where the connect key and
/// the peer's own payload live.
pub const ConnectRequest = extern struct {
    connection_time: i64,
    connection_number: u8,
    peer_id: i32,
    data_length: usize,
};

/// Parse the first packet a client sends. Returns 1 and fills `out` when it is a connect
/// request for this build's protocol id, or 0 with the error text set: not a connect request,
/// another protocol, or a truncated packet.
pub export fn zdtd_connect_request_parse(
    raw: ?[*]const u8,
    length: usize,
    out: ?*ConnectRequest,
) callconv(.c) i32 {
    const target = out orelse {
        LastError.set("zdtd_connect_request_parse: out is NULL", .{});
        return 0;
    };
    const bytes = raw orelse {
        LastError.set("zdtd_connect_request_parse: raw is NULL", .{});
        return 0;
    };
    const request = packet.parseConnectRequest(bytes[0..length]) orelse {
        LastError.set(
            "zdtd_connect_request_parse: not a connect request for protocol {d}",
            .{packet.protocol_id},
        );
        return 0;
    };
    target.* = .{
        .connection_time = request.connection_time,
        .connection_number = request.connection_number,
        .peer_id = request.peer_id,
        .data_length = request.data.len,
    };
    LastError.clear();
    return 1;
}

/// Build the accept a server answers a connect request with: the connection number echoed in
/// both places, the peer's connection time and the local peer id it was given. Returns the
/// bytes written, or 0 with the error text set when `out` is too small.
pub export fn zdtd_connect_accept_build(
    connection_number: u8,
    connection_time: i64,
    connect_num: u8,
    local_peer_id: i32,
    out: ?[*]u8,
    out_capacity: usize,
) callconv(.c) usize {
    const target = out orelse {
        LastError.set("zdtd_connect_accept_build: out is NULL", .{});
        return 0;
    };
    const accept = packet.writeConnectAcceptParts(
        target[0..out_capacity],
        connection_time,
        connection_number,
        connect_num,
        local_peer_id,
    ) catch {
        LastError.set(
            "zdtd_connect_accept_build: an accept does not fit {d} byte(s)",
            .{out_capacity},
        );
        return 0;
    };
    return accept.len;
}

/// Build the request a client dials with, the counterpart of `zdtd_connect_request_parse`:
/// the connection time and number the server echoes, this client's peer id, the 16 or 28 byte
/// target address the packet carries, and the connect key the server compares against its
/// password (empty for a server with none). Returns the bytes written, or 0 with the error text
/// set when the address size is not 16 or 28, a pointer is NULL, or `out` is too small.
pub export fn zdtd_connect_request_build(
    connection_time: i64,
    connection_number: u8,
    peer_id: i32,
    address: ?[*]const u8,
    address_length: usize,
    connect_key: ?[*]const u8,
    connect_key_length: usize,
    out: ?[*]u8,
    out_capacity: usize,
) callconv(.c) usize {
    const target = out orelse {
        LastError.set("zdtd_connect_request_build: out is NULL", .{});
        return 0;
    };
    if (address_length != 16 and address_length != 28) {
        LastError.set(
            "zdtd_connect_request_build: the target address is {d} byte(s), not 16 or 28",
            .{address_length},
        );
        return 0;
    }
    const addr = address orelse {
        LastError.set("zdtd_connect_request_build: address is NULL", .{});
        return 0;
    };
    const key: []const u8 = if (connect_key_length == 0)
        ""
    else
        (connect_key orelse {
            LastError.set("zdtd_connect_request_build: connect_key is NULL", .{});
            return 0;
        })[0..connect_key_length];
    const request = packet.writeConnectRequest(
        target[0..out_capacity],
        connection_time,
        connection_number,
        peer_id,
        addr[0..address_length],
        key,
    ) catch {
        LastError.set(
            "zdtd_connect_request_build: a request does not fit {d} byte(s)",
            .{out_capacity},
        );
        return 0;
    };
    return request.len;
}

/// The answer as the client reads it: the connection time the server echoed, the connection
/// number on the accept's first byte, the id the server gave itself in that connection and the
/// peer id of the other side. `reused` is LiteNetLib's reused-connection flag.
pub const ConnectAccept = extern struct {
    connection_time: i64,
    connection_number: u8,
    connect_num: u8,
    reused: u8,
    local_peer_id: i32,
};

/// Read the accept a server answers a connect request with. Returns 1 and fills `out` when the
/// bytes are one, or 0 with the error text set when they are short or carry another property.
pub export fn zdtd_connect_accept_parse(
    raw: ?[*]const u8,
    length: usize,
    out: ?*ConnectAccept,
) callconv(.c) i32 {
    const target = out orelse {
        LastError.set("zdtd_connect_accept_parse: out is NULL", .{});
        return 0;
    };
    const bytes = raw orelse {
        LastError.set("zdtd_connect_accept_parse: raw is NULL", .{});
        return 0;
    };
    const accept = packet.parseConnectAccept(bytes[0..length]) orelse {
        LastError.set("zdtd_connect_accept_parse: not a connect accept", .{});
        return 0;
    };
    target.* = .{
        .connection_time = accept.connection_time,
        .connection_number = accept.connection_number,
        .connect_num = accept.connect_num,
        .reused = if (accept.reused) 1 else 0,
        .local_peer_id = accept.local_peer_id,
    };
    LastError.clear();
    return 1;
}

test "a connect request for this protocol parses, and another protocol does not" {
    var raw: [64]u8 = undefined;
    raw[0] = packet.makeByte0(.connect_request, 1);
    std.mem.writeInt(i32, raw[1..5], packet.protocol_id, .little);
    std.mem.writeInt(i64, raw[5..13], 123456789, .little);
    std.mem.writeInt(i32, raw[13..17], 7, .little);
    raw[17] = 16;
    @memset(raw[18..34], 0);
    raw[34] = 0xAA;

    var request: ConnectRequest = undefined;
    try std.testing.expectEqual(@as(i32, 1), zdtd_connect_request_parse(&raw, 35, &request));
    try std.testing.expectEqual(@as(i64, 123456789), request.connection_time);
    try std.testing.expectEqual(@as(u8, 1), request.connection_number);
    try std.testing.expectEqual(@as(i32, 7), request.peer_id);
    try std.testing.expectEqual(@as(usize, 1), request.data_length);

    // Another protocol id is a refusal, which is what makes a mismatched build not join.
    std.mem.writeInt(i32, raw[1..5], packet.protocol_id + 1, .little);
    try std.testing.expectEqual(@as(i32, 0), zdtd_connect_request_parse(&raw, 35, &request));
    var msg: [256]u8 = undefined;
    const n = zdtd_last_error(&msg, msg.len);
    try std.testing.expect(std.mem.indexOf(u8, msg[0..n], "not a connect request") != null);

    // A packet of another property is refused too.
    raw[0] = packet.makeByte0(.connect_accept, 1);
    try std.testing.expectEqual(@as(i32, 0), zdtd_connect_request_parse(&raw, 35, &request));
}

test "the connect accept echoes the numbers and carries the local peer id" {
    var buf: [32]u8 = undefined;
    const n = zdtd_connect_accept_build(3, 987654321, 42, 11, &buf, buf.len);
    try std.testing.expectEqual(packet.connect_accept_size, n);
    try std.testing.expectEqual(packet.Property.connect_accept, packet.propertyOf(buf[0]));
    // Byte0's high bits are the peer's connection number; offset 9 is the accept's own.
    try std.testing.expectEqual(@as(u8, 3), packet.connectionNumberOf(buf[0]));
    try std.testing.expectEqual(@as(u8, 42), buf[9]);
    try std.testing.expectEqual(@as(i64, 987654321), std.mem.readInt(i64, buf[1..9], .little));
    try std.testing.expectEqual(@as(i32, 11), std.mem.readInt(i32, buf[11..15], .little));

    var tiny: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), zdtd_connect_accept_build(3, 1, 42, 11, &tiny, tiny.len));
    var msg: [256]u8 = undefined;
    const msgl = zdtd_last_error(&msg, msg.len);
    try std.testing.expect(std.mem.indexOf(u8, msg[0..msgl], "does not fit") != null);
}

test "a built connect request is the one the parser reads back" {
    var address: [16]u8 = @splat(0);
    address[10] = 0xff;
    address[11] = 0xff;
    address[12] = 127;
    address[15] = 1;
    var buf: [64]u8 = undefined;
    const n = zdtd_connect_request_build(123456789, 2, 7, &address, address.len, "hunter2", 7, &buf, buf.len);
    try std.testing.expect(n > 0);

    var request: ConnectRequest = undefined;
    try std.testing.expectEqual(@as(i32, 1), zdtd_connect_request_parse(&buf, n, &request));
    try std.testing.expectEqual(@as(i64, 123456789), request.connection_time);
    try std.testing.expectEqual(@as(u8, 2), request.connection_number);
    try std.testing.expectEqual(@as(i32, 7), request.peer_id);
    const parsed = packet.parseConnectRequest(buf[0..n]).?;
    try std.testing.expectEqualStrings("hunter2", packet.readNetString(parsed.data).?);

    // A request with no key is the open server's join, and a wrong address size is refused.
    const open = zdtd_connect_request_build(1, 0, 2, &address, address.len, null, 0, &buf, buf.len);
    try std.testing.expect(open > 0);
    try std.testing.expectEqual(@as(usize, 0), zdtd_connect_request_build(1, 0, 2, &address, 4, null, 0, &buf, buf.len));
    var msg: [256]u8 = undefined;
    const msgl = zdtd_last_error(&msg, msg.len);
    try std.testing.expect(std.mem.indexOf(u8, msg[0..msgl], "not 16 or 28") != null);
}

test "a built accept parses back with its four fields" {
    var buf: [64]u8 = undefined;
    const n = zdtd_connect_accept_build(3, 987654321, 42, 11, &buf, buf.len);
    var accept: ConnectAccept = undefined;
    try std.testing.expectEqual(@as(i32, 1), zdtd_connect_accept_parse(&buf, n, &accept));
    try std.testing.expectEqual(@as(i64, 987654321), accept.connection_time);
    try std.testing.expectEqual(@as(u8, 3), accept.connection_number);
    try std.testing.expectEqual(@as(u8, 42), accept.connect_num);
    try std.testing.expectEqual(@as(u8, 0), accept.reused);
    try std.testing.expectEqual(@as(i32, 11), accept.local_peer_id);

    // A request is not an accept, and an accept shorter than its fixed part is refused.
    var address: [16]u8 = @splat(0);
    const rn = zdtd_connect_request_build(1, 0, 2, &address, address.len, null, 0, &buf, buf.len);
    try std.testing.expect(rn > 0);
    try std.testing.expectEqual(@as(i32, 0), zdtd_connect_accept_parse(&buf, rn, &accept));
    const an = zdtd_connect_accept_build(3, 1, 42, 11, &buf, buf.len);
    try std.testing.expectEqual(@as(i32, 0), zdtd_connect_accept_parse(&buf, an - 1, &accept));
}

test "a pos-and-rot body parses to its entity, position and ground flag" {
    var buf: [64]u8 = undefined;
    const body = try stock_motion.buildPosAndRotBody(&buf, 107, 12.5, 70.25, -3.75, 0, 90, 0, true);
    var motion: Motion = undefined;
    try std.testing.expectEqual(@as(i32, 1), zdtd_entity_pos_and_rot_parse(body.ptr, body.len, &motion));
    try std.testing.expectEqual(@as(i32, 107), motion.entity_id);
    try std.testing.expectEqual(@as(f32, 12.5), motion.x);
    try std.testing.expectEqual(@as(f32, 70.25), motion.y);
    try std.testing.expectEqual(@as(f32, -3.75), motion.z);
    try std.testing.expectEqual(@as(f32, 90.0), motion.yaw);
    try std.testing.expectEqual(@as(u8, 1), motion.on_ground);
    try std.testing.expectEqual(body.len, motion.wire_length);

    // A quaternion body is longer; the parser reports where the body ends.
    var q: [34]u8 = @splat(0);
    std.mem.writeInt(i32, q[0..4], 11, .little);
    std.mem.writeInt(u32, q[4..8], @bitCast(@as(f32, 1)), .little);
    std.mem.writeInt(u32, q[8..12], @bitCast(@as(f32, 2)), .little);
    std.mem.writeInt(u32, q[12..16], @bitCast(@as(f32, 3)), .little);
    q[16] = 1; // quaternion branch
    for (0..4) |part| {
        const at = 17 + part * 4;
        std.mem.writeInt(u32, q[at..][0..4], @bitCast(@as(f32, 0.5)), .little);
    }
    q[33] = 0; // not on the ground
    try std.testing.expectEqual(@as(i32, 1), zdtd_entity_pos_and_rot_parse(&q, q.len, &motion));
    try std.testing.expectEqual(@as(i32, 11), motion.entity_id);
    try std.testing.expectEqual(@as(usize, 34), motion.wire_length);

    try std.testing.expectEqual(@as(i32, 0), zdtd_entity_pos_and_rot_parse(body.ptr, 10, &motion));
    var msg: [256]u8 = undefined;
    const n = zdtd_last_error(&msg, msg.len);
    try std.testing.expect(std.mem.indexOf(u8, msg[0..n], "not a pos-and-rot body") != null);
}

test "an entity spawn body's head parses to its id, class and position" {
    var buf: [512]u8 = undefined;
    const body = try stock_entity.buildEntitySpawnStock(&buf, .{
        .entity_id = 122,
        .x = 259.9,
        .y = 65.0,
        .z = 203.2,
    });
    var head: SpawnHead = undefined;
    try std.testing.expectEqual(@as(i32, 1), zdtd_entity_spawn_parse(body.ptr, body.len, &head));
    try std.testing.expectEqual(@as(i32, 122), head.entity_id);
    try std.testing.expectEqual(@as(i32, 122), head.creation_id);
    try std.testing.expectEqual(@as(u8, 36), head.file_version);
    try std.testing.expectEqual(@as(f32, 259.9), head.x);
    try std.testing.expectEqual(@as(f32, 65.0), head.y);
    try std.testing.expectEqual(@as(f32, 203.2), head.z);
    try std.testing.expectEqual(@as(usize, 29), head.wire_head_len);

    try std.testing.expectEqual(@as(i32, 0), zdtd_entity_spawn_parse(body.ptr, 10, &head));
    var msg: [256]u8 = undefined;
    const n = zdtd_last_error(&msg, msg.len);
    try std.testing.expect(std.mem.indexOf(u8, msg[0..n], "not an entity spawn body") != null);
}

test "a player id body's head parses to its entity and team" {
    var buf: [64 * 1024]u8 = undefined;
    const body = try stock_playerid.buildPlayerIdBody(&buf, 120, 1, 7, 256, 64, 256);
    var head: PlayerId = undefined;
    try std.testing.expectEqual(@as(i32, 1), zdtd_player_id_parse(body.ptr, body.len, &head));
    try std.testing.expectEqual(@as(i32, 120), head.entity_id);
    try std.testing.expectEqual(@as(i16, 1), head.team);
    try std.testing.expectEqual(@as(i32, 0), zdtd_player_id_parse(body.ptr, 4, &head));
}

test "a built pos-and-rot body parses back to the same entity and position" {
    var buf: [64]u8 = undefined;
    const n = zdtd_entity_pos_and_rot_build(107, 12.5, 70.25, -3.75, 1, &buf, buf.len);
    try std.testing.expectEqual(@as(usize, 30), n);
    var motion: Motion = undefined;
    try std.testing.expectEqual(@as(i32, 1), zdtd_entity_pos_and_rot_parse(&buf, n, &motion));
    try std.testing.expectEqual(@as(i32, 107), motion.entity_id);
    try std.testing.expectEqual(@as(f32, 12.5), motion.x);
    try std.testing.expectEqual(@as(f32, 70.25), motion.y);
    try std.testing.expectEqual(@as(f32, -3.75), motion.z);
    try std.testing.expectEqual(@as(u8, 1), motion.on_ground);
    try std.testing.expectEqual(n, motion.wire_length);
    try std.testing.expectEqual(@as(usize, 0), zdtd_entity_pos_and_rot_build(107, 0, 0, 0, 1, &buf, 10));
}

test "a spawned body parses to its reason, position and entity" {
    var buf: [20]u8 = undefined;
    const body = try stock_playerid.buildSpawnedBody(&buf, 0, 256, 65, 256, 107);
    var spawned: Spawned = undefined;
    try std.testing.expectEqual(@as(i32, 1), zdtd_spawned_parse(body.ptr, body.len, &spawned));
    try std.testing.expectEqual(@as(i32, 0), spawned.reason);
    try std.testing.expectEqual(@as(i32, 256), spawned.x);
    try std.testing.expectEqual(@as(i32, 65), spawned.y);
    try std.testing.expectEqual(@as(i32, 256), spawned.z);
    try std.testing.expectEqual(@as(i32, 107), spawned.entity_id);
    try std.testing.expectEqual(@as(i32, 0), zdtd_spawned_parse(body.ptr, 10, &spawned));
}

test "a remove body parses to its entity and reason" {
    var buf: [8]u8 = undefined;
    const body = try stock_remove.buildRemoveBodyReason(&buf, 122, .despawned);
    var removed: Removed = undefined;
    try std.testing.expectEqual(@as(i32, 1), zdtd_entity_remove_parse(body.ptr, body.len, &removed));
    try std.testing.expectEqual(@as(i32, 122), removed.entity_id);
    try std.testing.expectEqual(@as(u8, 3), removed.reason);
    try std.testing.expectEqual(@as(i32, 0), zdtd_entity_remove_parse(body.ptr, 4, &removed));
}

test "a stat-changed body parses to its entity, kind and value" {
    var buf: [32]u8 = undefined;
    const body = try stock_estats.buildEntityStatChangedBody(&buf, 122, 107, .health, 0, 150, 0);
    var stat: StatChanged = undefined;
    try std.testing.expectEqual(@as(i32, 1), zdtd_entity_stat_parse(body.ptr, body.len, &stat));
    try std.testing.expectEqual(@as(i32, 122), stat.entity_id);
    try std.testing.expectEqual(@as(i32, 107), stat.instigator_id);
    try std.testing.expectEqual(@as(u8, 0), stat.kind);
    try std.testing.expectEqual(@as(f32, 0), stat.value);
    try std.testing.expectEqual(@as(f32, 150), stat.max);
    try std.testing.expectEqual(@as(i32, 0), zdtd_entity_stat_parse(body.ptr, 10, &stat));
}

test "an attack-target body parses to its entity and target" {
    var buf: [8]u8 = undefined;
    const body = try stock_estats.buildSetAttackTargetBody(&buf, 122, 107);
    var attack: AttackTarget = undefined;
    try std.testing.expectEqual(@as(i32, 1), zdtd_entity_attack_target_parse(body.ptr, body.len, &attack));
    try std.testing.expectEqual(@as(i32, 122), attack.entity_id);
    try std.testing.expectEqual(@as(i32, 107), attack.target_id);
    const clear = try stock_estats.buildSetAttackTargetBody(&buf, 122, -1);
    try std.testing.expectEqual(@as(i32, 1), zdtd_entity_attack_target_parse(clear.ptr, clear.len, &attack));
    try std.testing.expectEqual(@as(i32, -1), attack.target_id);
    try std.testing.expectEqual(@as(i32, 0), zdtd_entity_attack_target_parse(body.ptr, 4, &attack));
}

/// The shape of one LiteNet datagram, which is what a receive loop reads before it looks at a
/// payload: the property in the first byte, the peer's connection number in its high bits, and
/// for a channeled packet its sequence, channel, fragment identity and where the user bytes
/// start. `user_offset` and `user_length` are the payload's own span in the input.
pub const PacketHeader = extern struct {
    /// `PacketProperty`'s ordinal: 0 unreliable, 1 channeled, 2 ack, 5 connect request, ...
    property: u8,
    connection_number: u8,
    sequence: u16,
    channel: u8,
    fragmented: u8,
    fragment_id: u16,
    fragment_part: u16,
    fragment_total: u16,
    /// Where the payload starts and how many bytes it holds; zero-length is a header-only packet.
    user_offset: usize,
    user_length: usize,
};

/// Read one datagram's header. Returns 1 and fills `out` when the bytes are a packet this build
/// reads, or 0 with the error text set when they are short or a framing this build refuses
/// (a merged or fragmented packet it cannot parse).
pub export fn zdtd_packet_parse(
    raw: ?[*]const u8,
    length: usize,
    out: ?*PacketHeader,
) callconv(.c) i32 {
    const target = out orelse {
        LastError.set("zdtd_packet_parse: out is NULL", .{});
        return 0;
    };
    const bytes = raw orelse {
        LastError.set("zdtd_packet_parse: raw is NULL", .{});
        return 0;
    };
    if (length < packet.header_size) {
        LastError.set("zdtd_packet_parse: {d} byte(s) is shorter than a packet header", .{length});
        return 0;
    }
    target.* = std.mem.zeroes(PacketHeader);
    target.property = @intFromEnum(packet.propertyOf(bytes[0]));
    target.connection_number = packet.connectionNumberOf(bytes[0]);
    const info = packet.parseChanneled(bytes[0..length]) orelse {
        // Not channeled: the property and connection number are all a caller routes on, and the
        // payload is what follows the one header byte.
        target.user_offset = packet.header_size;
        target.user_length = length - packet.header_size;
        LastError.clear();
        return 1;
    };
    target.sequence = info.seq;
    target.channel = info.channel_id;
    target.fragmented = if (info.fragmented) 1 else 0;
    target.fragment_id = info.frag_id;
    target.fragment_part = info.frag_part;
    target.fragment_total = info.frag_total;
    target.user_offset = length - info.user.len;
    target.user_length = info.user.len;
    LastError.clear();
    return 1;
}

test "a channeled packet's header names its channel, sequence and payload" {
    var buf: [64]u8 = undefined;
    const user = [_]u8{ 0xCA, 0xFE };
    const packet_bytes = try packet.writeChanneled(&buf, 321, 1, 2, &user);
    var header_out: PacketHeader = undefined;
    try std.testing.expectEqual(@as(i32, 1), zdtd_packet_parse(packet_bytes.ptr, packet_bytes.len, &header_out));
    try std.testing.expectEqual(@as(u8, @intFromEnum(packet.Property.channeled)), header_out.property);
    try std.testing.expectEqual(@as(u8, 2), header_out.connection_number);
    try std.testing.expectEqual(@as(u16, 321), header_out.sequence);
    try std.testing.expectEqual(@as(u8, 1), header_out.channel);
    try std.testing.expectEqual(@as(u8, 0), header_out.fragmented);
    try std.testing.expectEqual(@as(usize, packet.channeled_header_size), header_out.user_offset);
    try std.testing.expectEqual(@as(usize, user.len), header_out.user_length);
    try std.testing.expectEqualSlices(u8, &user, packet_bytes[header_out.user_offset..][0..header_out.user_length]);
}

test "a non-channeled packet keeps its property and the payload after the one byte" {
    var raw = [_]u8{ 0, 0x11, 0x22, 0x33 };
    raw[0] = packet.makeByte0(.pong, 3);
    var header_out: PacketHeader = undefined;
    try std.testing.expectEqual(@as(i32, 1), zdtd_packet_parse(&raw, raw.len, &header_out));
    try std.testing.expectEqual(@as(u8, @intFromEnum(packet.Property.pong)), header_out.property);
    try std.testing.expectEqual(@as(u8, 3), header_out.connection_number);
    try std.testing.expectEqual(@as(u8, 0), header_out.channel);
    try std.testing.expectEqual(@as(usize, 1), header_out.user_offset);
    try std.testing.expectEqual(@as(usize, 3), header_out.user_length);
}

test "a header-only packet and an empty one are told apart by length" {
    var one = [_]u8{0};
    one[0] = packet.makeByte0(.ping, 0);
    var header_out: PacketHeader = undefined;
    try std.testing.expectEqual(@as(i32, 1), zdtd_packet_parse(&one, one.len, &header_out));
    try std.testing.expectEqual(@as(usize, 0), header_out.user_length);
    try std.testing.expectEqual(@as(i32, 0), zdtd_packet_parse(&one, 0, &header_out));
    var msg: [256]u8 = undefined;
    const n = zdtd_last_error(&msg, msg.len);
    try std.testing.expect(std.mem.indexOf(u8, msg[0..n], "shorter than a packet header") != null);
}

/// How many datagrams a peer queues before the caller polls: one window's worth, which is the
/// most the engine can put on the wire without an ack.
const peer_queue: usize = 64;

/// One peer the host drives with bytes: the reliability engine from `litenet/peer.zig` with a
/// queue on both sides instead of a socket. The engine's sends land in `out`, one datagram each;
/// its delivered payload lands in `delivered`. One thread owns a peer, like the world handle.
pub const Peer = struct {
    allocator: std.mem.Allocator,
    engine: litenet_peer.Peer,
    /// A null socket: the engine never sends through it, because its sink is set.
    sock: udp.Socket = .{},
    out: [][packet.max_packet_size]u8 = &.{},
    out_len: []usize = &.{},
    out_n: usize = 0,
    delivered: []u8 = &.{},
    delivered_len: usize = 0,

    fn sinkOf(ctx: ?*anyopaque, raw: []const u8) void {
        const self: *Peer = @ptrCast(@alignCast(ctx.?));
        if (self.out_n >= self.out.len or raw.len > self.out[0].len) return;
        @memcpy(self.out[self.out_n][0..raw.len], raw);
        self.out_len[self.out_n] = raw.len;
        self.out_n += 1;
    }
};

/// Create a peer for one connection: the connection number the peer's first byte carries, and
/// the two ids the engine reports on the wire. Returns null on allocation failure.
pub export fn zdtd_peer_create(
    connection_number: u8,
    remote_id: i32,
    local_id: i32,
    out_peer: ?*?*Peer,
) callconv(.c) i32 {
    const slot = out_peer orelse {
        LastError.set("zdtd_peer_create: out_peer is NULL", .{});
        return 0;
    };
    const allocator = std.heap.page_allocator;
    const p = allocator.create(Peer) catch {
        LastError.set("zdtd_peer_create: out of memory allocating the peer", .{});
        return 0;
    };
    p.* = .{ .allocator = allocator, .engine = .{}, .sock = .{} };
    p.out = allocator.alloc([packet.max_packet_size]u8, peer_queue) catch {
        allocator.destroy(p);
        LastError.set("zdtd_peer_create: out of memory allocating the send queue", .{});
        return 0;
    };
    p.out_len = allocator.alloc(usize, peer_queue) catch {
        allocator.free(p.out);
        allocator.destroy(p);
        LastError.set("zdtd_peer_create: out of memory allocating the send queue", .{});
        return 0;
    };
    p.delivered = allocator.alloc(u8, litenet_peer.max_payload) catch {
        allocator.free(p.out_len);
        allocator.free(p.out);
        allocator.destroy(p);
        LastError.set("zdtd_peer_create: out of memory allocating the delivery buffer", .{});
        return 0;
    };
    p.engine.conn_num = connection_number;
    p.engine.remote_id = remote_id;
    p.engine.local_id = local_id;
    p.engine.alive = true;
    p.engine.sink = Peer.sinkOf;
    p.engine.sink_ctx = p;
    slot.* = p;
    LastError.clear();
    return 1;
}

/// Release a peer. A null handle is ignored. The engine owns no resources beyond the buffers
/// this handle holds.
pub export fn zdtd_peer_release(peer_in: ?*Peer) callconv(.c) void {
    const p = peer_in orelse return;
    p.allocator.free(p.delivered);
    p.allocator.free(p.out_len);
    p.allocator.free(p.out);
    p.allocator.destroy(p);
}

/// Hand one received datagram to the peer. Returns 1 when a user payload was delivered (read it
/// with `zdtd_peer_deliver` before the next receive), 0 when the datagram was an ack, a probe or
/// a part of a larger message, or -1 with the error text when the peer refused it.
pub export fn zdtd_peer_receive(peer_in: ?*Peer, datagram: ?[*]const u8, length: usize) callconv(.c) i32 {
    const p = peer_in orelse {
        LastError.set("zdtd_peer_receive: peer is NULL", .{});
        return -1;
    };
    const bytes = datagram orelse {
        LastError.set("zdtd_peer_receive: datagram is NULL", .{});
        return -1;
    };
    const payload = p.engine.handlePacket(&p.sock, bytes[0..length]) catch |err| {
        LastError.set("zdtd_peer_receive: {s}", .{@errorName(err)});
        return -1;
    };
    if (payload) |user| {
        if (user.len > p.delivered.len) {
            LastError.set(
                "zdtd_peer_receive: a {d} byte payload exceeds the {d} this peer holds",
                .{ user.len, p.delivered.len },
            );
            return -1;
        }
        @memcpy(p.delivered[0..user.len], user);
        p.delivered_len = user.len;
        LastError.clear();
        return 1;
    }
    LastError.clear();
    return 0;
}

/// Copy the payload the last `zdtd_peer_receive` delivered into `out`, and clear it. Returns its
/// length, or 0 when there is none or `out` is too small (with the error text set).
pub export fn zdtd_peer_deliver(peer_in: ?*Peer, out: ?[*]u8, capacity: usize) callconv(.c) usize {
    const p = peer_in orelse return 0;
    if (p.delivered_len == 0) return 0;
    const target = out orelse {
        LastError.set("zdtd_peer_deliver: out is NULL", .{});
        return 0;
    };
    if (capacity < p.delivered_len) {
        LastError.set(
            "zdtd_peer_deliver: a {d} byte payload does not fit {d}",
            .{ p.delivered_len, capacity },
        );
        return 0;
    }
    @memcpy(target[0..p.delivered_len], p.delivered[0..p.delivered_len]);
    const n = p.delivered_len;
    p.delivered_len = 0;
    LastError.clear();
    return n;
}

/// Run the engine's timers: retransmits that are due and ack flushes. Call it once a frame; the
/// engine keeps its own clock.
pub export fn zdtd_peer_tick(peer_in: ?*Peer) callconv(.c) i32 {
    const p = peer_in orelse {
        LastError.set("zdtd_peer_tick: peer is NULL", .{});
        return 0;
    };
    p.engine.resendPending(&p.sock) catch |err| {
        LastError.set("zdtd_peer_tick: {s}", .{@errorName(err)});
        return 0;
    };
    LastError.clear();
    return 1;
}

/// Copy one queued datagram into `out` and drop it from the queue. Returns its length, or 0 when
/// the queue is empty or `out` is too small (with the error text set).
pub export fn zdtd_peer_poll(peer_in: ?*Peer, out: ?[*]u8, capacity: usize) callconv(.c) usize {
    const p = peer_in orelse return 0;
    if (p.out_n == 0) return 0;
    const target = out orelse {
        LastError.set("zdtd_peer_poll: out is NULL", .{});
        return 0;
    };
    if (capacity < p.out_len[0]) {
        LastError.set(
            "zdtd_peer_poll: a {d} byte datagram does not fit {d}",
            .{ p.out_len[0], capacity },
        );
        return 0;
    }
    const n = p.out_len[0];
    @memcpy(target[0..n], p.out[0][0..n]);
    // Shift the queue down: the head is the oldest datagram, and 64 slots is not worth a ring.
    var i: usize = 1;
    while (i < p.out_n) : (i += 1) {
        p.out[i - 1] = p.out[i];
        p.out_len[i - 1] = p.out_len[i];
    }
    p.out_n -= 1;
    LastError.clear();
    return n;
}

/// Queue one reliable message, fragmenting it to the peer's packet size. Returns 1 when the
/// engine took it (its datagrams are then in `zdtd_peer_poll`), or 0 with the error text set.
pub export fn zdtd_peer_send_reliable(peer_in: ?*Peer, data: ?[*]const u8, length: usize) callconv(.c) i32 {
    const p = peer_in orelse {
        LastError.set("zdtd_peer_send_reliable: peer is NULL", .{});
        return 0;
    };
    const bytes: []const u8 = if (data) |d| d[0..length] else &[_]u8{};
    p.engine.sendReliable(&p.sock, bytes) catch |err| {
        LastError.set("zdtd_peer_send_reliable: {s}", .{@errorName(err)});
        return 0;
    };
    LastError.clear();
    return 1;
}

/// Queue one unreliable datagram. Returns 1 when it was queued, or 0 with the error text set.
pub export fn zdtd_peer_send_unreliable(peer_in: ?*Peer, data: ?[*]const u8, length: usize) callconv(.c) i32 {
    const p = peer_in orelse {
        LastError.set("zdtd_peer_send_unreliable: peer is NULL", .{});
        return 0;
    };
    const bytes: []const u8 = if (data) |d| d[0..length] else &[_]u8{};
    p.engine.sendUnreliable(&p.sock, bytes) catch |err| {
        LastError.set("zdtd_peer_send_unreliable: {s}", .{@errorName(err)});
        return 0;
    };
    LastError.clear();
    return 1;
}

/// Move every datagram one peer queued into the other, the way a host's socket would, and return
/// how many payloads arrived. This is the in-process link the tests use; a host runs the same
/// loop against its socket.
fn pump(from: *Peer, to: *Peer, delivered_count: *usize) void {
    var buf: [packet.max_packet_size]u8 = undefined;
    while (true) {
        const n = zdtd_peer_poll(from, &buf, buf.len);
        if (n == 0) break;
        const rc = zdtd_peer_receive(to, &buf, n);
        if (rc == 1) delivered_count.* += 1;
    }
}

test "two peers carry a reliable message, and its payload arrives whole" {
    var a: ?*Peer = null;
    var b: ?*Peer = null;
    try std.testing.expectEqual(@as(i32, 1), zdtd_peer_create(0, 1, 2, &a));
    defer zdtd_peer_release(a);
    try std.testing.expectEqual(@as(i32, 1), zdtd_peer_create(0, 2, 1, &b));
    defer zdtd_peer_release(b);

    const message = "the quick brown fox jumps over the lazy dog";
    try std.testing.expectEqual(@as(i32, 1), zdtd_peer_send_reliable(a, message.ptr, message.len));
    var delivered: usize = 0;
    pump(a.?, b.?, &delivered);

    var out: [128]u8 = undefined;
    const n = zdtd_peer_deliver(b, &out, out.len);
    try std.testing.expectEqual(message.len, n);
    try std.testing.expectEqualStrings(message, out[0..n]);
    try std.testing.expectEqual(@as(usize, 0), zdtd_last_error(null, 0));
}

test "a message larger than one datagram is fragmented and reassembled" {
    var a: ?*Peer = null;
    var b: ?*Peer = null;
    try std.testing.expectEqual(@as(i32, 1), zdtd_peer_create(0, 1, 2, &a));
    defer zdtd_peer_release(a);
    try std.testing.expectEqual(@as(i32, 1), zdtd_peer_create(0, 2, 1, &b));
    defer zdtd_peer_release(b);

    var big: [4000]u8 = undefined;
    for (&big, 0..) |*byte, i| byte.* = @truncate(i);
    try std.testing.expectEqual(@as(i32, 1), zdtd_peer_send_reliable(a, &big, big.len));
    var delivered: usize = 0;
    pump(a.?, b.?, &delivered);
    try std.testing.expectEqual(@as(usize, 1), delivered);

    var out: [4096]u8 = undefined;
    const n = zdtd_peer_deliver(b, &out, out.len);
    try std.testing.expectEqual(big.len, n);
    try std.testing.expectEqualSlices(u8, &big, out[0..n]);
}

test "an unreliable message rides one datagram and carries no retransmit" {
    var a: ?*Peer = null;
    var b: ?*Peer = null;
    try std.testing.expectEqual(@as(i32, 1), zdtd_peer_create(0, 1, 2, &a));
    defer zdtd_peer_release(a);
    try std.testing.expectEqual(@as(i32, 1), zdtd_peer_create(0, 2, 1, &b));
    defer zdtd_peer_release(b);

    const message = "one datagram";
    try std.testing.expectEqual(@as(i32, 1), zdtd_peer_send_unreliable(a, message.ptr, message.len));
    var buf: [packet.max_packet_size]u8 = undefined;
    const queued = zdtd_peer_poll(a, &buf, buf.len);
    try std.testing.expectEqual(message.len + 1, queued);
    try std.testing.expectEqual(@as(i32, 1), zdtd_peer_receive(b, &buf, queued));
    var out: [64]u8 = undefined;
    const n = zdtd_peer_deliver(b, &out, out.len);
    try std.testing.expectEqualStrings(message, out[0..n]);
}

test "a peer refuses a null handle and an oversized delivery" {
    var out: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), zdtd_peer_poll(null, &out, out.len));
    try std.testing.expectEqual(@as(i32, -1), zdtd_peer_receive(null, &out, out.len));
    var a: ?*Peer = null;
    try std.testing.expectEqual(@as(i32, 1), zdtd_peer_create(0, 1, 2, &a));
    defer zdtd_peer_release(a);
    try std.testing.expectEqual(@as(usize, 0), zdtd_peer_poll(a, &out, out.len));
    try std.testing.expectEqual(@as(usize, 0), zdtd_peer_deliver(a, &out, out.len));
    zdtd_peer_release(null);
}

test "abi version is the value the header promises" {
    try std.testing.expectEqual(@as(u32, 21), zdtd_abi_version());
}

test "a package name maps to the id the table advertises" {
    var id: u16 = 0;
    const login = "NetPackagePlayerLogin";
    try std.testing.expectEqual(@as(i32, 1), zdtd_package_id(login.ptr, login.len, &id));
    try std.testing.expectEqual(stock_ids.idOf(login).?, id);
    const nope = "NetPackageNope";
    try std.testing.expectEqual(@as(i32, 0), zdtd_package_id(nope.ptr, nope.len, &id));
    try std.testing.expectEqual(@as(i32, 0), zdtd_package_id(nope.ptr, nope.len, null));
}

test "a framed package decodes back with its name, body and channel" {
    var buf: [256]u8 = undefined;
    const body = "login-body";
    const login = "NetPackagePlayerLogin";
    const n = zdtd_frame_encode(login.ptr, login.len, body.ptr, body.len, &buf, buf.len);
    try std.testing.expect(n > body.len);
    // Channel 0 for a control package; the chunk carriers are the override set.
    try std.testing.expectEqual(@as(u8, 0), buf[0]);
    var name: [128]u8 = undefined;
    var name_len: usize = 0;
    var out: [64]u8 = undefined;
    const body_len = zdtd_frame_decode(&buf, n, &name, name.len, &name_len, &out, out.len);
    try std.testing.expectEqual(body.len, body_len);
    try std.testing.expectEqualStrings(login, name[0..name_len]);
    try std.testing.expectEqualStrings(body, out[0..body_len]);

    const chunk_name = "NetPackageChunk";
    const chunk = zdtd_frame_encode(chunk_name.ptr, chunk_name.len, body.ptr, body.len, &buf, buf.len);
    try std.testing.expect(chunk > 0);
    try std.testing.expectEqual(@as(u8, 1), buf[0]);
}

test "the frame calls refuse what they cannot do, by name" {
    var buf: [8]u8 = undefined;
    const nope = "NetPackageNope";
    const login = "NetPackagePlayerLogin";
    try std.testing.expectEqual(@as(usize, 0), zdtd_frame_encode(nope.ptr, nope.len, null, 0, &buf, buf.len));
    var msg: [256]u8 = undefined;
    var n = zdtd_last_error(&msg, msg.len);
    try std.testing.expect(std.mem.indexOf(u8, msg[0..n], "no package is named") != null);

    var ok: [256]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), zdtd_frame_encode(login.ptr, login.len, null, 0, &ok, 4));
    n = zdtd_last_error(&msg, msg.len);
    try std.testing.expect(std.mem.indexOf(u8, msg[0..n], "does not fit") != null);

    const garbage = [_]u8{ 9, 0, 0, 0, 0, 0, 0, 1 };
    var name: [64]u8 = undefined;
    var body: [64]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), zdtd_frame_decode(&garbage, garbage.len, &name, name.len, null, &body, body.len));
    n = zdtd_last_error(&msg, msg.len);
    try std.testing.expect(n > 0);
}

test "create, tick, destroy" {
    const world = zdtd_create() orelse return error.OutOfMemory;
    defer zdtd_destroy(world);
    try std.testing.expectEqual(@intFromEnum(Status.ok), zdtd_tick(world, 0.05));
    try std.testing.expectEqual(@intFromEnum(Status.ok), zdtd_tick(world, 0.05));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), zdtd_last_error(&buf, buf.len));
}

test "tick rejects invalid delta and explains why" {
    const world = zdtd_create() orelse return error.OutOfMemory;
    defer zdtd_destroy(world);

    try std.testing.expectEqual(@intFromEnum(Status.invalid_argument), zdtd_tick(world, 0));
    var buf: [256]u8 = undefined;
    const n = zdtd_last_error(&buf, buf.len);
    try std.testing.expect(n > 0);
    try std.testing.expect(std.mem.startsWith(
        u8,
        buf[0..n],
        "zdtd_tick: delta_seconds must be finite, greater than zero and at most one second",
    ));

    try std.testing.expectEqual(@intFromEnum(Status.invalid_argument), zdtd_tick(world, std.math.nan(f32)));
    try std.testing.expectEqual(@intFromEnum(Status.invalid_argument), zdtd_tick(world, -0.05));
    try std.testing.expectEqual(@intFromEnum(Status.invalid_argument), zdtd_tick(world, 1.5));
}

test "last error reports the required length and truncates safely" {
    const world = zdtd_create() orelse return error.OutOfMemory;
    defer zdtd_destroy(world);
    try std.testing.expectEqual(@intFromEnum(Status.invalid_argument), zdtd_tick(world, 0));

    var tiny: [4]u8 = undefined;
    const needed = zdtd_last_error(&tiny, tiny.len);
    try std.testing.expect(needed > tiny.len - 1);
    try std.testing.expectEqual(@as(u8, 0), tiny[tiny.len - 1]);
    try std.testing.expectEqual(needed, zdtd_last_error(&tiny, 0));
    try std.testing.expectEqual(needed, zdtd_last_error(null, 0));
}

test "destroy accepts a null handle" {
    zdtd_destroy(null);
}
