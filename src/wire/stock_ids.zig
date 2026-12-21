//! Package id subsystem: PackageName enum, the stable
//! default_mappings table, idOf lookup, VersionInfo, and the
//! PackageIds body builder.
//!
//! Split out of the packages.zig facade (same code, moved verbatim);
//! re-exported so existing `packages.idOf` / `packages.PackageName`
//! call sites keep working.

const std = @import("std");
const binary = @import("binary.zig");

pub const PackageName = enum {
    NetPackagePackageIds,
    NetPackagePlayerLogin,
    NetPackagePlayerLoginAnswer,
    NetPackagePlayerId,
    NetPackagePlayerSpawnedInWorld,
    NetPackageRequestToSpawnPlayer,
    NetPackageEntityPosAndRot,
    NetPackageEntityRelPosAndRot,
    NetPackageEntityAliveFlags,
    NetPackageDamageEntity,
    NetPackageEntityRemove,
    NetPackageSetBlock,
    NetPackageChunk,
    NetPackageWorldTime,
    NetPackageSimpleChat,
    NetPackageEntityLookAt,
    // Extended systems (appended so join ids 0..15 stay stable for fixtures).
    NetPackageQuestObjectiveUpdate,
    NetPackageNPCQuestList,
    NetPackageTraderData,
    NetPackageEntitySpawn,
    NetPackageVehicleSpawn,
    NetPackageVehiclePositions,
    NetPackageVehicleDataSync,
    NetPackageTurretSpawn,
    NetPackageTurretSync,
    NetPackageWireActions,
    NetPackageWireToolActions,
    NetPackageWorldInfo,
    NetPackagePlayerInventory,
    NetPackageHoldingItem,
    NetPackageEntityStatChanged,
    NetPackageEntitySpawnResponse,
    NetPackageChunkRemove,
    NetPackageGameStats,
    NetPackageIdMapping,
    NetPackageEntityCollect,
    NetPackageItemDrop,
    NetPackageBag,
    NetPackageDropItemsContainer,
    NetPackageTileEntity,
};

/// Stock V3.5.0 b16 registration order: index = id 0..189 (190 names). Source:
/// the measured V3.5.0 b16 table
/// (`../7dtd-engine-research/workspace/outputs/wire/netpackage-ids-v3.5.0.json`);
/// it is identical to the measured V3.4.0 b10 table and to the IL probe
/// (changelog-3.5.0 §3, findings-35-wire §1). V3.4.0 added
/// NetPackageDroneRecoveryRequest/Response at 45/46, shifting every later id
/// +2 above V3.3.0 b18. The client adopts this advertised name->id map.
pub const default_mappings = [_][]const u8{
    "NetPackagePackageIds",
    "NetPackageEntityStatChanged",
    "NetPackageEntityStatsBuff",
    "NetPackageAddRemoveBuff",
    "NetPackageModifyCVar",
    "NetPackageDiscordIdMappings",
    "NetPackageDiscordLobbySecret",
    "NetPackageRegionMetaData",
    "NetPackageDynamicClientArrive",
    "NetPackageDynamicMesh",
    "NetPackageDroneParticleEffect",
    "NetPackageDroneDataSync",
    "NetPackageTreeFade",
    "NetPackageAnimateBlock",
    "NetPackageEncryptionRequest",
    "NetPackageEncryptionPublicKey",
    "NetPackageEncryptionSharedKey",
    "NetPackageKeyExchangeComplete",
    "NetPackageLandClaimRepair",
    "NetPackageAudioPlayInHead",
    "NetPackageAuthConfirmation",
    "NetPackageAuthState",
    "NetPackageBag",
    "NetPackageBiomeIntensity",
    "NetPackageBlockLimitTracking",
    "NetPackageBlockTrigger",
    "NetPackageBloodmoonMusic",
    "NetPackageBossEvent",
    "NetPackageChat",
    "NetPackageChunk",
    "NetPackageChunkClusterInfo",
    "NetPackageChunkRemove",
    "NetPackageChunkRemoveAll",
    "NetPackageClientInfo",
    "NetPackageCloseAllWindows",
    "NetPackageConfigFile",
    "NetPackageConfirmSpawnEntity",
    "NetPackageConsoleCmdClient",
    "NetPackageConsoleCmdServer",
    "NetPackageDamageEntity",
    "NetPackageDebug",
    "NetPackageDecoResetWorldChunk",
    "NetPackageDecoResetWorldRect",
    "NetPackageDecoUpdate",
    "NetPackageDeleteChunkData",
    "NetPackageDroneRecoveryRequest",
    "NetPackageDroneRecoveryResponse",
    "NetPackageDropItemsContainer",
    "NetPackageEAC",
    "NetPackageEditorAddVolumeFromClient",
    "NetPackageEditorPrefabInstance",
    "NetPackageEditorUpdateVolume",
    "NetPackageEmitSmell",
    "NetPackageEntityAddExpClient",
    "NetPackageEntitySetSkillLevelClient",
    "NetPackageEntityAddExpServer",
    "NetPackageEntitySetSkillLevelServer",
    "NetPackageEntityAddScoreClient",
    "NetPackageEntityAddScoreServer",
    "NetPackageEntityAddVelocity",
    "NetPackageEntityAliveFlags",
    "NetPackageEntityAnimationData",
    "NetPackageEntityAwardKillServer",
    "NetPackageEntityCollect",
    "NetPackageEntityLookAt",
    "NetPackageEntityMapMarkerRemove",
    "NetPackageEntityPhysics",
    "NetPackageEntityPosAndRot",
    "NetPackageEntityPrimeDetonator",
    "NetPackageEntityRagdoll",
    "NetPackageEntityRelPosAndRot",
    "NetPackageEntityRemove",
    "NetPackageEntityRotation",
    "NetPackageEntitySetPartActive",
    "NetPackageEntitySpawn",
    "NetPackageEntitySpawnResponse",
    "NetPackageEntitySpeeds",
    "NetPackageEntityStealth",
    "NetPackageEntityTeleport",
    "NetPackageEntityVelocity",
    "NetPackageEntityWaypointList",
    "NetPackageEventPrefab",
    "NetPackageExplosionClient",
    "NetPackageExplosionInitiate",
    "NetPackageGameEventRequest",
    "NetPackageGameEventResponse",
    "NetPackageGameMessage",
    "NetPackageGameStats",
    "NetPackageHoldingItem",
    "NetPackageHordeEvent",
    "NetPackageIdMapping",
    "NetPackageInventoryKeepOpen",
    "NetPackageItemActionEffects",
    "NetPackageItemDrop",
    "NetPackageItemReload",
    "NetPackageLobbyJoin",
    "NetPackageLobbyRegisterClient",
    "NetPackageLocalization",
    "NetPackageLockTarget",
    "NetPackageMapChunks",
    "NetPackageMapPosition",
    "NetPackageMinEventFire",
    "NetPackageNavObject",
    "NetPackageNetMetrics",
    "NetPackageNPCQuestList",
    "NetPackageOwnedEntitySync",
    "NetPackageParticleEffect",
    "NetPackagePartyActions",
    "NetPackagePartyData",
    "NetPackagePartyQuestChange",
    "NetPackagePickupBlock",
    "NetPackagePlayerData",
    "NetPackagePlayerDenied",
    "NetPackagePlayerDisconnect",
    "NetPackagePlayerEquipment",
    "NetPackagePlayerId",
    "NetPackagePlayerInventory",
    "NetPackagePlayerInventoryForAI",
    "NetPackagePlayerLaserSight",
    "NetPackagePlayerLogin",
    "NetPackagePlayerLoginAnswer",
    "NetPackagePlayerQuestPositions",
    "NetPackagePlayerSetBackpackPosition",
    "NetPackagePlayerSpawnedInWorld",
    "NetPackagePlayerStats",
    "NetPackagePlayerTwitchStats",
    "NetPackagePlayerVendingMachine",
    "NetPackagePOIMetadataRequest",
    "NetPackagePOIMetadataResponse",
    "NetPackagePOIWaypoint",
    "NetPackageQuestEntitySpawn",
    "NetPackageQuestEvent",
    "NetPackageQuestGotoPoint",
    "NetPackageQuestObjectiveUpdate",
    "NetPackageQuestTreasurePoint",
    "NetPackageRangeCheckDamageEntity",
    "NetPackageRequestToEnterGame",
    "NetPackageRequestToSpawnEntity",
    "NetPackageRequestToSpawnPlayer",
    "NetPackageSetAttackTarget",
    "NetPackageSetBlock",
    "NetPackageSetBlockResponse",
    "NetPackageSetBlockTexture",
    "NetPackageSetProp",
    "NetPackageSharedPartyKill",
    "NetPackageSharedQuest",
    "NetPackageShowToolbeltMessage",
    "NetPackageSignDataRequest",
    "NetPackageSignDataResponse",
    "NetPackageSingleSignData",
    "NetPackageSignDelete",
    "NetPackageSimpleChat",
    "NetPackageSimpleRPC",
    "NetPackageSleeperPassiveChange",
    "NetPackageSleeperPose",
    "NetPackageSleeperWakeup",
    "NetPackageSoundAtPosition",
    "NetPackageTeleportPlayer",
    "NetPackageTileEntity",
    "NetPackageTraderData",
    "NetPackageTurretSpawn",
    "NetPackageTurretSync",
    "NetPackageTwitchAccess",
    "NetPackageTwitchVoteScheduling",
    "NetPackageVehicleCount",
    "NetPackageVehicleDataSync",
    "NetPackageEntityAttach",
    "NetPackageVehiclePositions",
    "NetPackageVehicleSpawn",
    "NetPackageWallVolume",
    "NetPackageWallVolumeRemove",
    "NetPackageWaterSet",
    "NetPackageWaterSimChunkUpdate",
    "NetPackageWaypoint",
    "NetPackageWireActions",
    "NetPackageWireToolActions",
    "NetPackageWorldAreas",
    "NetPackageWorldFolder",
    "NetPackageWorldInfo",
    "NetPackageWorldInitInfo",
    "NetPackageWorldInitInfoRequest",
    "NetPackageWorldSpawnPoints",
    "NetPackageWorldTime",
    "NetPackageAllyRequest",
    "NetPackageAllyResponse",
    "NetPackagePersistentPlayerPositions",
    "NetPackagePersistentPlayerState",
    "NetPackageLight",
    "NetPackageWeather",
    "NetPackageAudio",
};

const id_map = blk: {
    // A repeated name is a silent wire fault, not a typo: the index in
    // default_mappings *is* the negotiated package id, StaticStringMap keeps
    // only one of the two entries, and every id after the duplicate shifts by
    // one. The server would then advertise ids it never dispatches on. Reject
    // it where it costs nothing to notice. The pairwise scan is n^2 over 190
    // names, so it needs a branch budget; it runs once at compile time.
    @setEvalBranchQuota(default_mappings.len * default_mappings.len * 4);
    for (default_mappings, 0..) |a, i| {
        for (default_mappings[i + 1 ..]) |b| {
            if (std.mem.eql(u8, a, b)) {
                @compileError("duplicate package name in default_mappings: " ++ a);
            }
        }
    }
    var kvs: [default_mappings.len]struct { []const u8, u16 } = undefined;
    for (default_mappings, 0..) |m, i| kvs[i] = .{ m, @intCast(i) };
    break :blk std.StaticStringMap(u16).initComptime(kvs);
};

pub fn idOf(name: []const u8) ?u16 {
    return id_map.get(name);
}

pub const VersionInfo = struct {
    release_type: u8 = 1,
    major: i32 = 3,
    /// Raw Minor for the 3.5.0 wire (changelog-3.5.0 §4: Constants..cctor
    /// becomes (1, 3, 50, 16), so minor 30->50 and build 18->16;
    /// version.zig `stock_wire_gsi_version` = "V.3.50.16").
    /// The client derives the display form ("V 3.5.0") from these numbers and
    /// echoes it back in the login package, so the PackageIds numeric
    /// version must match the login gate (`stock_wire_comp`) exactly.
    minor: i32 = 50,
    build: i32 = 16,

    pub fn write(self: VersionInfo, w: *binary.Writer) !void {
        try w.writeByte(self.release_type);
        try w.writeI32(self.major);
        try w.writeI32(self.minor);
        try w.writeI32(self.build);
    }
};

/// NetPackagePackageIds (RE inventories/netpackage-bodies.md write IL=62,
/// protocol.md §4): `VersionInformation.Write` | mapping count i32 | count x
/// name string | `serverUseEAC` bool | `hasHostUserAndToken` bool, then the
/// host identity pair only when that bool is true. zdtd runs EAC-off with no
/// host token, so both bools are false and the pair is correctly absent.
/// Index = package id; the client must use these server-advertised ids.
pub fn buildPackageIdsBody(buf: []u8, ver: VersionInfo, mappings: []const []const u8) ![]u8 {
    var w: binary.Writer = .{ .buf = buf };
    try ver.write(&w);
    try w.writeI32(@intCast(mappings.len));
    for (mappings) |m| try w.writeString(m);
    try w.writeBool(false); // useEac
    try w.writeBool(false); // hasHost
    return w.written();
}

test "package ids body" {
    var buf: [8192]u8 = undefined;
    const body = try buildPackageIdsBody(&buf, .{}, &default_mappings);
    var r: binary.Reader = .{ .data = body };
    try std.testing.expectEqual(@as(u8, 1), try r.readByte());
    try std.testing.expectEqual(@as(i32, 3), try r.readI32());
    // 3.5.0 raw numbers (changelog-3.5.0 §4: Constants..cctor = (1, 3, 50, 16)).
    // A client derives "V 3.5.0" from these and echoes it in the login.
    try std.testing.expectEqual(@as(i32, 50), try r.readI32());
    try std.testing.expectEqual(@as(i32, 16), try r.readI32());
    try std.testing.expectEqual(@as(i32, @intCast(default_mappings.len)), try r.readI32());
}
