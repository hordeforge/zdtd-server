//! C2S dispatch extracted verbatim from game.zig handlePackage.
//! Phase gate + c2s/* fanout; game.zig keeps a one-line forwarder.

const std = @import("std");
const game_mod = @import("../game.zig");
const Game = game_mod.Game;
const Client = game_mod.Client;
const ln_peer = @import("../../litenet/peer.zig");
const packages = @import("../../wire/packages.zig");
const phase_gate = @import("../phase_gate.zig");
const clock = @import("../../util/clock.zig");
const c2s_join = @import("join.zig");
const c2s_move = @import("move.zig");
const c2s_inv = @import("inv.zig");
const c2s_blocks = @import("blocks.zig");
const c2s_blocks_props = @import("blocks_props.zig");
const c2s_quest = @import("quest.zig");
const c2s_misc = @import("misc.zig");
const c2s_signs = @import("signs.zig");
const log = @import("../../util/log.zig");

pub fn handlePackage(self: *Game, c: *Client, peer: *ln_peer.Peer, id: u16, body: []const u8) !void {
    if (id >= packages.default_mappings.len) {
        // Metric so an unmapped-id flood moves c2s_malformed (and the webui
        // error panel) instead of only a rate-limited stderr line.
        self.harness.counters.inc(.c2s_malformed);
        const n = self.harness.counters.get(.c2s_malformed);
        log.warnEvery(n, "unmapped package local_id={d} package_id={d} body_len={d} n={d}\n", .{ peer.local_id, id, body.len, n });
        return;
    }
    const name = packages.default_mappings[id];
    {
        const phase = phase_gate.phaseOf(c.joined, c.entered);
        if (!phase_gate.allowed(phase, name)) {
            self.harness.counters.inc(.phase_rejects);
            self.noteEvidence(c, peer.local_id, c.entity_id, -1, .phase, .hard, .none, 1, 0);
            const n = self.harness.counters.get(.phase_rejects);
            log.warnEvery(n, "phase reject n={d} pkg={s} joined={} entered={} local_id={d}\n", .{ n, name, c.joined, c.entered, peer.local_id });
            return;
        }
    }
    if (try c2s_join.handle(self, c, peer, name, body)) return;
    if (try c2s_move.handle(self, c, peer, name, body)) return;
    if (try c2s_inv.handle(self, c, peer, name, body)) return;
    if (try c2s_blocks.handle(self, c, peer, name, body)) return;
    if (try c2s_blocks_props.handle(self, c, peer, name, body)) return;
    if (try c2s_quest.handle(self, c, peer, name, body)) return;
    if (try c2s_misc.handle(self, c, peer, name, body)) return;
    if (try c2s_signs.handle(self, c, peer, name, body)) return;
    // Stock ignores these two outright: DynamicMesh's read() returns on the
    // server unless the dynamic-mesh content is installed, and Debug has no
    // ProcessPackage branch at all. Count them separately so an operator sees
    // they are answered by design, not a coverage hole.
    if (std.mem.eql(u8, name, "NetPackageDynamicMesh") or
        std.mem.eql(u8, name, "NetPackageDebug"))
    {
        self.harness.counters.inc(.c2s_noop);
        return;
    }
    // NetPackageDroneRecoveryRequest reaches no arm: zdtd keeps no drone
    // session state to recover, and it never emits NetPackageDroneRecoveryResponse
    // (DIVERGENCES 3).
    self.harness.counters.inc(.c2s_unhandled);
    const un = self.harness.counters.get(.c2s_unhandled);
    log.warnEvery(un, "unhandled C2S pkg={s} local_id={d} n={d}\n", .{ name, peer.local_id, un });
}
