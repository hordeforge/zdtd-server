//! Vehicle seat + positions S2C helpers - extracted verbatim from game.zig.
//! seatRider / unseatRider (NetPackageEntityAttach) and the periodic
//! NetPackageVehiclePositions broadcast.

const std = @import("std");
const game_mod = @import("../game.zig");
const Game = game_mod.Game;
const ln_peer = @import("../../litenet/peer.zig");
const packages = @import("../../wire/packages.zig");
const ecs = @import("../../ecs/root.zig");
const systems = @import("../../ecs/systems.zig");
const weather_mod = @import("weather.zig");

/// Seat a rider and tell every client which seat it landed in. The stock
/// server answers a mount request with AttachType 1 carrying the RESOLVED
/// slot (NetPackageEntityAttach::ProcessPackage, asm.il:844722 IL_008d) and
/// the client applies that index verbatim, so this number is the whole of
/// "passengers render in the right seat".
pub fn seatRider(self: *Game, rider_id: i32, vslot: ecs.Slot, requested: i16) !void {
    const seat = systems.vehicleAttach(&self.sim, vslot, rider_id, requested) orelse return;
    const body = packages.buildEntityAttach(
        self.body_buf[0..11],
        .attach_client,
        rider_id,
        self.sim.network_id[vslot].id,
        seat,
    ) catch return;
    try self.broadcast("NetPackageEntityAttach", body);
}

/// Unseat a rider and broadcast AttachType 3 with vehicleId and slot both
/// -1, matching the server branch of Entity::SendDetach (asm.il:406816).
/// Sim seat is freed even if the wire body cannot be built; encode failure
/// is logged so a silent ghost seat on remotes is not invisible.
pub fn unseatRider(self: *Game, rider_id: i32) !void {
    _ = systems.vehicleDetach(&self.sim, rider_id) orelse return;
    const body = packages.buildEntityAttach(
        self.body_buf[0..11],
        .detach_client,
        rider_id,
        -1,
        packages.slot_any,
    ) catch |err| {
        std.debug.print(
            "zdtd: unseat encode failed entity={d}: {s}\n",
            .{ rider_id, @errorName(err) },
        );
        return;
    };
    try self.broadcast("NetPackageEntityAttach", body);
}

/// Replay current occupancy to one peer so a late joiner draws riders in
/// their seats instead of standing on the hull.
pub fn sendSeatedRiders(self: *Game, peer: *ln_peer.Peer) !void {
    for (ecs.groupSlice(&self.sim, .vehicle)) |i| {
        if (!self.sim.mask[i].vehicle or !self.sim.mask[i].network_id) continue;
        const v = self.sim.vehicle[i];
        for (v.seats[0..v.usableSeats()], 0..) |rider, seat| {
            if (rider < 0) continue;
            const body = packages.buildEntityAttach(
                self.body_buf[0..11],
                .attach_client,
                rider,
                self.sim.network_id[i].id,
                @intCast(seat),
            ) catch continue;
            try self.sendGame(peer, "NetPackageEntityAttach", body);
        }
    }
}

/// Ship one player their parked vehicles for the map
/// (`VehicleManager.UpdateVehicleWaypointsForPlayer` IL=69): the (id, pos)
/// pairs of every vehicle whose owner_slot is this client's slot, as
/// `NetPackageEntityWaypointList` with listType Vehicle (0). Stock sends on
/// channel 192 to the remote owner; unowned vehicles are nobody's waypoints.
pub fn sendVehicleWaypoints(self: *Game, peer: *ln_peer.Peer, slot: usize) !void {
    var entries: [64]packages.WaypointEntry = undefined;
    var n: usize = 0;
    for (ecs.groupSlice(&self.sim, .vehicle)) |i| {
        if (!self.sim.mask[i].vehicle or !self.sim.mask[i].network_id) continue;
        if (!self.sim.mask[i].transform) continue;
        if (self.sim.vehicle[i].owner_slot != @as(i16, @intCast(slot))) continue;
        if (n >= entries.len) break;
        entries[n] = .{
            .entity_id = self.sim.network_id[i].id,
            .x = self.sim.transform[i].x,
            .y = self.sim.transform[i].y,
            .z = self.sim.transform[i].z,
        };
        n += 1;
    }
    if (n == 0) return;
    const body = packages.buildEntityWaypointListBody(self.body_buf[0..4096], 0, entries[0..n]) catch return;
    // A map marker is advisory: a full reliable window drops this refresh (the counter and the
    // sampled log already record it) and the next one carries it. Returning the error here used
    // to end the whole run when a client stopped acking.
    self.sendGame(peer, "NetPackageEntityWaypointList", body) catch |err| switch (err) {
        error.WindowFull => return,
        else => return err,
    };
}

/// Ship one player their own junk drone for the map, the sibling of the vehicle
/// list: `NetPackageEntityWaypointList` with listType Drone (1)
/// (`eWayPointListType` Vehicle=0 / Drone=1, RE vehicles-drones-turrets.md 1173).
/// A drone is per-session and owned by exactly one client slot, so the owner is
/// the only recipient; nothing is sent when there is no drone.
pub fn sendDroneWaypoints(self: *Game, peer: *ln_peer.Peer, slot: usize) !void {
    if (slot >= self.clients.len) return;
    const c = &self.clients[slot];
    if (c.drone_net_id == 0) return;
    const ds = self.sim.slotOfNetId(c.drone_net_id) orelse return;
    if (!self.sim.mask[ds].transform) return;
    var entries: [1]packages.WaypointEntry = undefined;
    entries[0] = .{
        .entity_id = c.drone_net_id,
        .x = self.sim.transform[ds].x,
        .y = self.sim.transform[ds].y,
        .z = self.sim.transform[ds].z,
    };
    const body = packages.buildEntityWaypointListBody(self.body_buf[0..4096], 1, entries[0..1]) catch return;
    // Advisory like the vehicle list above: drop a refresh that cannot fit the window.
    self.sendGame(peer, "NetPackageEntityWaypointList", body) catch |err| switch (err) {
        error.WindowFull => return,
        else => return err,
    };
}

/// Re-send every owner's drone marker on the same cadence as the vehicle
/// positions, so the map marker follows a drone that moves: stock re-runs
/// `DroneManager.UpdateWaypointsForPlayer` (`VehicleManager`'s sibling) whenever
/// the list changes, and a following drone changes constantly.
pub fn broadcastDroneWaypoints(self: *Game) !void {
    for (&self.clients) |*c| {
        if (!c.joined) continue;
        const p = c.peer orelse continue;
        try self.sendDroneWaypoints(p, c.slot);
    }
}

pub fn broadcastVehiclePositions(self: *Game) !void {
    // Do not flood pre-enter stock clients (World still null / reader dies on short bodies).
    if (!weather_mod.anyEnteredClient(self)) return;
    // Stock NetPackageVehiclePositions: count:i32, then (entityId:i32 + Vector3:f32*3)*count
    var o: usize = 4;
    var n: i32 = 0;
    for (ecs.groupSlice(&self.sim, .vehicle)) |i| {
        if (!self.sim.mask[i].vehicle) continue;
        if (o + 16 > 1024) break;
        std.mem.writeInt(i32, self.body_buf[o..][0..4], self.sim.network_id[i].id, .little);
        o += 4;
        inline for (.{ self.sim.transform[i].x, self.sim.transform[i].y, self.sim.transform[i].z }) |f| {
            std.mem.writeInt(u32, self.body_buf[o..][0..4], @as(u32, @bitCast(f)), .little);
            o += 4;
        }
        n += 1;
    }
    if (n == 0) return;
    std.mem.writeInt(i32, self.body_buf[0..4], n, .little);
    try self.broadcast("NetPackageVehiclePositions", self.body_buf[0..o]);
}

pub fn broadcastTurretSync(self: *Game) !void {
    // Disabled: stock NetPackageTurretSync is per-entity (id, target, isOn, ItemValue).
    // Our multi-entity blob breaks ItemValue.Read and kills the client reader thread.
    _ = self;
}

/// Broadcast the server's tracked counts (`NetPackageVehicleCount`, body
/// `vehicleCount | turretCount | droneCount`). Stock sends it whenever a
/// tracked vehicle or turret is added or removed: `VehicleManager` IL_004B,
/// `TurretTracker` IL_002D and `NetPackageVehicleSpawn::ProcessPackage`
/// IL_00E5 (right after a placed vehicle spawns). The client stores it as the
/// server-side counts behind its limit UI, which otherwise stays at zero for
/// the whole session. Drones have no sim entity, so that count is 0.
pub fn broadcastVehicleCount(self: *Game) void {
    const body = packages.buildVehicleCountBody(
        &self.body_buf,
        self.sim.countKind(.vehicle),
        self.sim.countKind(.turret),
        0,
    ) catch return;
    self.broadcast("NetPackageVehicleCount", body) catch {};
}
