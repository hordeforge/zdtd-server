//! Stock buff wire (V3.5.0 b16): NetPackageAddRemoveBuff body and the
//! EntityBuffs blob carried by NetPackageEntityStatsBuff and PlayerDataFile.buffData.
//! Codec only, no server state. Field order comes from the client IL, never from
//! this encoder: encode and decode share the file, so a wrong order round-trips.

const std = @import("std");
const binary = @import("binary.zig");

/// EntityBuffs::Version (asm.il 738343). v3 is the only version we emit;
/// v2 wrote updateTicks as a byte and had no instigatorPos (asm.il 733631).
pub const entity_buffs_version: u8 = 3;

/// Longest buff name accepted off the wire. Stock names are catalog keys
/// (buffs.xml `name`), the longest in V3.1.0 is well under this.
pub const max_buff_name: usize = 64;

/// Longest instigator item name accepted off the wire (V3.5.0 b16 trailing
/// `instigatorItemName`). Stock items.xml names top out at 51 bytes.
pub const max_instigator_item_name: usize = 64;

/// BuffValue/BuffFlags bit values (asm.il 733040). Same bit order as
/// ecs/components.BuffFlags, which is what callers @bitCast into `flags`.
/// Only `flag_started` is written here; other bits live on `BuffFlags` in ecs.
pub const flag_started: u8 = 0x01;

/// One BuffValue as it appears inside the EntityBuffs blob (asm.il 733588).
pub const BuffValueWire = struct {
    name: []const u8,
    /// BuffValue::.ctor starts this at 1 (asm.il 733486), not 0.
    stack_mult: u8 = 1,
    duration_ticks: u32 = 0,
    instigator_id: i32 = -1,
    flags: u8 = 0,
    update_ticks: u16 = 0,
    instigator_x: i32 = 0,
    instigator_y: i32 = 0,
    instigator_z: i32 = 0,
};

/// BuffValue::Write (asm.il 733588): string, u8, u32, i32, u8, u16, Vector3i.
pub fn writeBuffValue(w: *binary.Writer, v: BuffValueWire) !void {
    try w.writeString(v.name);
    try w.writeByte(v.stack_mult);
    try w.writeU32(v.duration_ticks);
    try w.writeI32(v.instigator_id);
    try w.writeByte(v.flags);
    try w.writeU16(v.update_ticks);
    try w.writeI32(v.instigator_x);
    try w.writeI32(v.instigator_y);
    try w.writeI32(v.instigator_z);
}

/// EntityBuffs::Write (`il/full-v3.2.0/_global/EntityBuffs.il.txt`, IL=135):
/// u8 Version | u16 ActiveBuffs count | BuffValue.Write each | u16 cvar count |
/// (string, f32) pairs.
///
/// The cvar section is empty here because zdtd holds no cvars: the client runs
/// the triggered_effect graph locally. That is a smaller set than stock's even
/// when cvars exist, and deliberately so: stock filters the dictionary before
/// writing, skipping any name whose first character is `.` (IL_0088 compares
/// against char 46) and, on a netSync write, any name whose value equals its
/// `CVarsLastNetSync` entry. An empty section is a legal outcome of that same
/// filter, not a shape stock never emits.
pub fn writeEntityBuffs(buf: []u8, values: []const BuffValueWire) ![]u8 {
    var w: binary.Writer = .{ .buf = buf };
    try w.writeByte(entity_buffs_version);
    try w.writeU16(@intCast(values.len));
    for (values) |v| try writeBuffValue(&w, v);
    try w.writeU16(0);
    return w.written();
}

/// NetPackageEntityStatsBuff body (asm.il 202222): i32 entityId, i32 len, bytes.
/// Unreliable in stock (get_ReliableDelivery false, asm.il 202144) and applied
/// only to remote entities (asm.il 202268), so it never drives the local player.
pub fn buildEntityStatsBuffBody(buf: []u8, entity_id: i32, blob: []const u8) ![]u8 {
    var w: binary.Writer = .{ .buf = buf };
    try w.writeI32(entity_id);
    try w.writeI32(@intCast(blob.len));
    try w.writeBytes(blob);
    return w.written();
}

/// NetPackageAddRemoveBuff (asm.il 202415; V3.5.0 b16 added the trailing
/// `instigatorItemName` string at il/full-v3.5.0/_global/NetPackageAddRemoveBuff.il.txt:55-96).
/// Reliable (inherits NetPackage get_ReliableDelivery) and the only S2C path
/// that touches a client's own buffs (ProcessPackage asm.il 202531 applies to
/// any EntityAlive).
pub const AddRemoveBuff = struct {
    entity_id: i32,
    /// Slice into the caller's name buffer.
    name: []const u8,
    /// -1 means "use the client's own BuffClass duration". Any value >= 0 calls
    /// BuffClass::set_DurationMax (asm.il 736259 IL_00cf / IL_0246), which
    /// retunes the SHARED BuffClass for every entity on that client for the rest
    /// of the session. The server always sends -1.
    duration: f32,
    adding: bool,
    instigator_id: i32,
    instigator_x: i32,
    instigator_y: i32,
    instigator_z: i32,
    /// V3.5.0 b16 trailing field: the triggering item's internal name from
    /// MinEventActionAddBuff (read by EntityPlayer.Kill for CauseOfDeathItemId).
    /// Empty when the buff did not come from an item.
    instigator_item_name: []const u8 = "",
};

/// write() at asm.il 202497, V3.5.0 b16 trailing string: i32, string, f32,
/// bool, i32, Vector3i, string.
pub fn buildAddRemoveBuffBody(buf: []u8, v: AddRemoveBuff) ![]u8 {
    var w: binary.Writer = .{ .buf = buf };
    try w.writeI32(v.entity_id);
    try w.writeString(v.name);
    try w.writeF32(v.duration);
    try w.writeBool(v.adding);
    try w.writeI32(v.instigator_id);
    try w.writeI32(v.instigator_x);
    try w.writeI32(v.instigator_y);
    try w.writeI32(v.instigator_z);
    try w.writeString(v.instigator_item_name);
    return w.written();
}

/// read() at asm.il 202464 plus the V3.5.0 b16 trailing string. `name_buf` and
/// `item_buf` receive the buff name and instigator item name; the returned
/// slices borrow them. Untrusted input: every field is bounds-checked and each
/// string length is capped by its caller buffer. A pre-b16 body ends before the
/// trailing string and returns `EndOfStream`.
pub fn parseAddRemoveBuff(body: []const u8, name_buf: []u8, item_buf: []u8) !AddRemoveBuff {
    var r: binary.Reader = .{ .data = body };
    const entity_id = try r.readI32();
    const name = try r.readString(name_buf);
    const duration = try r.readF32();
    const adding = try r.readBool();
    const instigator_id = try r.readI32();
    return .{
        .entity_id = entity_id,
        .name = name,
        .duration = duration,
        .adding = adding,
        .instigator_id = instigator_id,
        .instigator_x = try r.readI32(),
        .instigator_y = try r.readI32(),
        .instigator_z = try r.readI32(),
        .instigator_item_name = try r.readString(item_buf),
    };
}

test "AddRemoveBuff body matches the stock write field order" {
    var buf: [64]u8 = undefined;
    const body = try buildAddRemoveBuffBody(&buf, .{
        .entity_id = 171,
        .name = "buffShocked",
        .duration = -1,
        .adding = true,
        .instigator_id = 200,
        .instigator_x = 1,
        .instigator_y = -2,
        .instigator_z = 3,
        .instigator_item_name = "gunHandgunT1Pistol",
    });
    // Hand-built from asm.il 202497 plus the V3.5.0 b16 trailing string, not
    // from the encoder above.
    const expect = [_]u8{
        0xAB, 0x00, 0x00, 0x00, // entityId 171
        11, 'b', 'u', 'f', 'f', 'S', 'h', 'o', 'c', 'k', 'e', 'd', // 7-bit len + name
        0x00, 0x00, 0x80, 0xBF, // duration -1.0f
        0x01, // adding
        0xC8, 0x00, 0x00, 0x00, // instigatorId 200
        0x01, 0x00, 0x00, 0x00, // instigatorPos.x
        0xFE, 0xFF, 0xFF, 0xFF, // instigatorPos.y
        0x03, 0x00, 0x00, 0x00, // instigatorPos.z
        18, 'g', 'u', 'n', 'H', 'a', 'n', 'd', 'g', 'u', 'n', 'T', '1', 'P', 'i', 's', 't', 'o', 'l', // 7-bit len + instigatorItemName
    };
    try std.testing.expectEqualSlices(u8, &expect, body);

    var nbuf: [max_buff_name]u8 = undefined;
    var ibuf: [max_instigator_item_name]u8 = undefined;
    const back = try parseAddRemoveBuff(body, &nbuf, &ibuf);
    try std.testing.expectEqual(@as(i32, 171), back.entity_id);
    try std.testing.expectEqualStrings("buffShocked", back.name);
    try std.testing.expectEqual(@as(f32, -1), back.duration);
    try std.testing.expect(back.adding);
    try std.testing.expectEqual(@as(i32, 200), back.instigator_id);
    try std.testing.expectEqual(@as(i32, -2), back.instigator_y);
    try std.testing.expectEqualStrings("gunHandgunT1Pistol", back.instigator_item_name);
}

test "AddRemoveBuff rejects the pre-b16 body and pins the trailing field order" {
    var buf: [128]u8 = undefined;
    const item_name = "gunHandgunT1Pistol";
    const body = try buildAddRemoveBuffBody(&buf, .{
        .entity_id = 7,
        .name = "buffShocked",
        .duration = -1,
        .adding = true,
        .instigator_id = 7,
        .instigator_x = 0,
        .instigator_y = 0,
        .instigator_z = 0,
        .instigator_item_name = item_name,
    });
    var nbuf: [max_buff_name]u8 = undefined;
    var ibuf: [max_instigator_item_name]u8 = undefined;
    // A V3.4.0/b18 body stops after instigatorPos; V3.5.0 requires the string.
    const old_len = body.len - (1 + item_name.len);
    try std.testing.expectError(error.EndOfStream, parseAddRemoveBuff(body[0..old_len], &nbuf, &ibuf));
    // The string is after the vector, not before it: moving it ahead of
    // instigatorId leaves the vector bytes as the trailing string.
    var r: binary.Reader = .{ .data = body };
    try std.testing.expectEqual(@as(i32, 7), try r.readI32());
    _ = try r.readString(&nbuf);
    _ = try r.readF32();
    _ = try r.readBool();
    try std.testing.expectEqual(@as(i32, 7), try r.readI32());
    try std.testing.expectEqual(@as(i32, 0), try r.readI32());
    try std.testing.expectEqual(@as(i32, 0), try r.readI32());
    try std.testing.expectEqual(@as(i32, 0), try r.readI32());
    try std.testing.expectEqualStrings(item_name, try r.readString(&ibuf));
    try std.testing.expectEqual(@as(usize, body.len), r.pos);
}

test "EntityBuffs blob matches the stock write field order" {
    var buf: [128]u8 = undefined;
    const blob = try writeEntityBuffs(&buf, &.{.{
        .name = "buffIsOnFire",
        .stack_mult = 2,
        .duration_ticks = 0x0102,
        .instigator_id = -1,
        .flags = flag_started,
        .update_ticks = 7,
        .instigator_x = 0,
        .instigator_y = 64,
        .instigator_z = 0,
    }});
    // Hand-built from asm.il 737940 (header) + 733588 (value).
    const expect = [_]u8{
        3, // EntityBuffs::Version
        0x01, 0x00, // ActiveBuffs.Count
        12,   'b',
        'u',  'f',
        'f',  'I',
        's',  'O',
        'n',  'F',
        'i',  'r',
        'e',
        0x02, // stackEffectMultiplier
        0x02, 0x01, 0x00, 0x00, // durationTicks
        0xFF, 0xFF, 0xFF, 0xFF, // instigatorId
        0x01, // buffFlags (Started)
        0x07, 0x00, // updateTicks
        0x00, 0x00, 0x00, 0x00, // instigatorPos.x
        0x40, 0x00, 0x00, 0x00, // instigatorPos.y
        0x00, 0x00, 0x00, 0x00, // instigatorPos.z
        0x00, 0x00, // cvar count
    };
    try std.testing.expectEqualSlices(u8, &expect, blob);
}

test "empty EntityBuffs blob is version + two zero counts" {
    var buf: [16]u8 = undefined;
    const blob = try writeEntityBuffs(&buf, &.{});
    try std.testing.expectEqualSlices(u8, &[_]u8{ 3, 0, 0, 0, 0 }, blob);

    var body_buf: [32]u8 = undefined;
    const body = try buildEntityStatsBuffBody(&body_buf, 171, blob);
    try std.testing.expectEqualSlices(u8, &[_]u8{
        0xAB, 0x00, 0x00, 0x00, // entityId
        0x05, 0x00, 0x00, 0x00, // blob length
        3,    0,    0,    0,
        0,
    }, body);
}

test "parseAddRemoveBuff rejects truncated and oversized input" {
    var nbuf: [max_buff_name]u8 = undefined;
    var ibuf: [max_instigator_item_name]u8 = undefined;
    try std.testing.expectError(error.EndOfStream, parseAddRemoveBuff(&.{}, &nbuf, &ibuf));
    // Full body minus one byte of the trailing Vector3i.
    var buf: [64]u8 = undefined;
    const body = try buildAddRemoveBuffBody(&buf, .{
        .entity_id = 1,
        .name = "buffIsOnFire",
        .duration = -1,
        .adding = false,
        .instigator_id = -1,
        .instigator_x = 0,
        .instigator_y = 0,
        .instigator_z = 0,
    });
    try std.testing.expectError(error.EndOfStream, parseAddRemoveBuff(body[0 .. body.len - 1], &nbuf, &ibuf));
    // A name longer than the caller's buffer must not overflow it.
    var tiny: [4]u8 = undefined;
    try std.testing.expectError(error.Overflow, parseAddRemoveBuff(body, &tiny, &ibuf));
}

/// `NetPackageModifyCVar` (read IL=17 / write IL=21): `m_entityId` i32,
/// `cvarName` string, `value` f32, `operation` i16 (`CVarOperation`). The
/// client's `EntityBuffs.SetCustomVar` write for a cvar it owns; the server's
/// `ProcessPackage` (IL=26) resolves the entity as `EntityAlive` and applies it
/// with `_netSync = IsServer` (true), which is why a truthy name is net-synced
/// on the stock server.
pub const max_cvar_name: usize = 64;

pub const ModifyCVar = struct {
    entity_id: i32,
    name: []const u8,
    value: f32,
    operation: i16,
};

/// Parse a C2S `NetPackageModifyCVar` body. `name_buf` receives the cvar name;
/// the returned slice borrows it. Untrusted input: the name length is capped by
/// the caller's buffer.
pub fn parseModifyCVar(body: []const u8, name_buf: []u8) !ModifyCVar {
    var r: binary.Reader = .{ .data = body };
    const entity_id = try r.readI32();
    const name = try r.readString(name_buf);
    return .{
        .entity_id = entity_id,
        .name = name,
        .value = try r.readF32(),
        .operation = try r.readI16(),
    };
}

/// Build a `NetPackageModifyCVar` body in the stock `write` order (IL=21:
/// i32 entityId, string cvarName, f32 value, i16 operation, `conv.i2` on the
/// enum) so a test or a future relay emits exactly what `read` IL=17 consumes.
pub fn buildModifyCVarBody(buf: []u8, v: ModifyCVar) ![]u8 {
    var w: binary.Writer = .{ .buf = buf };
    try w.writeI32(v.entity_id);
    try w.writeString(v.name);
    try w.writeF32(v.value);
    try w.writeI16(v.operation);
    return w.written();
}

test "ModifyCVar round-trips and refuses a truncated body" {
    var buf: [64]u8 = undefined;
    const body = try buildModifyCVarBody(&buf, .{
        .entity_id = 77,
        .name = "%staminaRegen",
        .value = 2.5,
        .operation = 2,
    });
    var name_buf: [max_cvar_name]u8 = undefined;
    const v = try parseModifyCVar(body, &name_buf);
    try std.testing.expectEqual(@as(i32, 77), v.entity_id);
    try std.testing.expectEqualStrings("%staminaRegen", v.name);
    try std.testing.expectEqual(@as(f32, 2.5), v.value);
    try std.testing.expectEqual(@as(i16, 2), v.operation);
    try std.testing.expectError(error.EndOfStream, parseModifyCVar(body[0 .. body.len - 1], &name_buf));
}
