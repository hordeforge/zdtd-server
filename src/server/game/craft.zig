//! Crafting and workstation helpers, extracted verbatim from game.zig:
//! tryCraft/tryCraftRecipe (InvTx craft op), getScrapableRecipe/tryScrap
//! (InvTx scrap op, RE GetScrapableRecipe IL=77), tickWorkstations (burn/craft +
//! heat map feed), tryRefuelGenerator (InvTx refuel), eatProps / itemIsArmor
//! (items.xml ItemActionEat + armor checks), resolveWorkstationOutput, and
//! handItemDamage (entity damage from the hand item).

const std = @import("std");
const assets_blocks = @import("../../assets/blocks.zig");
const sandbox = @import("../../assets/sandbox.zig");
const game_tick = @import("tick.zig");
const game_player_mod = @import("player.zig");
const collectors_mod = @import("../../world/collectors.zig");
const test_tmp = @import("../../util/test_tmp.zig");
const ecs = @import("../../ecs/root.zig");
const components = @import("../../ecs/components.zig");
const assets_buffs = @import("../../assets/buffs.zig");
const game_mod = @import("../game.zig");
const packages = @import("../../wire/packages.zig");
const wire_binary = @import("../../wire/binary.zig");
const stock_inv = @import("../../wire/stock_inv.zig");
const Game = game_mod.Game;
const Client = game_mod.Client;
const assets_items = @import("../../assets/items.zig");
const assets_recipes = @import("../../assets/recipes.zig");
const assets_item_parse = @import("../../assets/item_parse.zig");
const assets_progression = @import("../../assets/progression.zig");
const assets_requirements = @import("../../assets/requirements.zig");
const requirements = assets_requirements;
const assets_sandbox = @import("../../assets/sandbox.zig");
const invsys = @import("../../ecs/inventory.zig");
const hooks = @import("hooks.zig");
const systems = @import("../../ecs/systems.zig");
const replicate_te = @import("replicate_te.zig");
const workstations_mod = @import("../../world/workstations.zig");
const plugin_compose = @import("plugin_compose.zig");
const game_social = @import("social.zig");

/// Vehicle tank cap and the InvTx refuel pickup reach are
/// rules.vehicle (fuel_cap / refuel_reach).
/// ECS armor-PDR hook: the equipped item's PhysicalDamageResist percent at
/// `quality` (1..6), evaluated from the items.xml quality curve (RE
/// PassiveEffect.ModValue IL=796; GetTotalPhysicalArmorRating sums passive
/// 41 on the wearer, combat-damage.md).
pub fn armorPdr(ctx: ?*anyopaque, item_id: u16, quality: u8) f32 {
    const g: *Game = @ptrCast(@alignCast(ctx.?));
    if (g.items.source == .builtin and !g.stock_catalogs_requested)
        return g.sim.rules.combat.armor_mitigation_per_piece * 100.0;
    if (g.items.byId(item_id)) |d| {
        if (d.phys_resist_n > 0) {
            const qmax = g.items.max_quality_tier;
            const q: u8 = @max(1, @min(quality, qmax));
            return assets_buffs.curveValueAt(q, qmax, d.phys_resist_curve[0..d.phys_resist_n]);
        }
    }
    return 0;
}

/// Foreign-gated armor PDR (ctx, item_id, quality, attacker_slot): the
/// piece's `target="other"` PhysicalDamageResist rows (Preacher vs zombies),
/// folded at the slot's quality with the attacker's tags as `other`. Only
/// rows carrying a foreign gate fold here; the untagged base rows already
/// join the rating through `armorPdr`.
pub fn armorPdrForeign(ctx: ?*anyopaque, item_id: u16, quality: u8, attacker: u16) f32 {
    const g: *Game = @ptrCast(@alignCast(ctx.?));
    const as: ecs.Slot = attacker;
    if (as >= ecs.world.max_entities or !g.sim.alive[as]) return 0;
    const def = g.items.byId(item_id) orelse return 0;
    if (def.passives.len == 0) return 0;
    const hash = if (g.sim.class_id[as].hash != 0) g.sim.class_id[as].hash else return 0;
    const adef = g.entities.byHash(hash) orelse return 0;
    const qmax = g.items.max_quality_tier;
    const q: u8 = @max(1, @min(quality, qmax));
    var counts: assets_requirements.Counts = .{};
    const ctxr = assets_requirements.Ctx{
        .other_tags = adef.tags,
        .entity_tags = "",
    };
    // Foreign rows only: fold each gated row alone so the untagged base rows
    // (already counted via armorPdr) do not double up.
    var total: f32 = 0;
    for (def.passives) |p| {
        var foreign = false;
        for (p.reqs) |r| {
            if (r.target != .self) {
                foreign = true;
                break;
            }
        }
        if (!foreign) continue;
        total += assets_buffs.trackedDeltasAt(&.{p}, .{ .quality = .{ .level = q, .max = qmax } }, ctxr, &counts).phys_resist;
    }
    g.harness.counters.add(.requirement_gates, counts.resolved);
    g.harness.counters.add(.requirement_unsupported, counts.unsupported);
    return total;
}

/// ECS degradation hook: the held item's DegradationPerUse (per-use
/// durability wear; stock ItemValue.UseTimes). 0 = no row.
pub fn itemDegradation(ctx: ?*anyopaque, item_id: u16) f32 {
    const g: *Game = @ptrCast(@alignCast(ctx.?));
    if (g.items.byId(item_id)) |d| return d.degradation_per_use;
    return 0;
}

/// ECS penetration hook: the held item's TargetArmor fraction (negative
/// perc_add; GetTotalPhysicalArmorRating IL=47 applies passive 163 on the
/// attacking item to the wearer's passive-41 rating base). Perk-tag-gated
/// rows (perkJavelinMaster etc.) add their value only when the attacker owns
/// the tagged perk (level >= 1).
pub fn itemPenetration(ctx: ?*anyopaque, item_id: u16, attacker_peer: ?usize) f32 {
    const g: *Game = @ptrCast(@alignCast(ctx.?));
    if (g.items.byId(item_id)) |d| {
        var pen = d.target_armor;
        if (d.target_armor_tag.len > 0 and pen == 0) {
            if (attacker_peer) |slot| {
                if (g.skillLevelOf(slot, d.target_armor_tag) >= 1) pen = d.target_armor_tagged;
            }
        }
        return pen;
    }
    return 0;
}

/// ECS armor hook: stock/builtin name starts with "armor".
pub fn itemIsArmor(ctx: ?*anyopaque, item_id: u16) bool {
    const g: *Game = @ptrCast(@alignCast(ctx.?));
    if (g.items.byId(item_id)) |d| {
        if (std.mem.startsWith(u8, d.name, "armor")) return true;
        // XML catalog: the loaded name is the authority. Offline aliases
        // must not reclassify a catalog row after a game-dir load.
        if (g.items.source != .builtin or g.stock_catalogs_requested) return false;
    }
    if (g.items.source == .builtin and !g.stock_catalogs_requested) {
        if (invsys.builtinStockNameFallback(item_id)) |n| {
            if (std.mem.startsWith(u8, n, "armor")) return true;
        }
        return invsys.isArmorOffline(item_id);
    }
    return false;
}

/// Refuel generator at world pos if peer is in range. amount = items.xml FuelValue.
pub fn tryRefuelGenerator(self: *Game, c: *const Client, x: i32, y: i32, z: i32, amount: f32) bool {
    if (amount <= 0) return false;
    if (c.entity_id <= 0) return false;
    const ps = self.sim.slotOfNetId(c.entity_id) orelse return false;
    if (!self.sim.mask[ps].transform) return false;
    const t = self.sim.transform[ps];
    if (!self.withinEditReach(t.x, t.y, t.z, @floatFromInt(x), @floatFromInt(y), @floatFromInt(z))) return false;
    return self.sim.power.refuelAt(x, y, z, amount);
}

/// Refuel a vehicle the peer targets: the InvTx place coords point at the
/// body, so find the nearest vehicle within refuel_reach blocks and add the
/// item's FuelValue units, capped at the vehicle's tank. Returns false when
/// nothing is near or the tank is already full (the caller refunds the can).
pub fn tryRefuelVehicle(self: *Game, c: *const Client, x: i32, y: i32, z: i32, amount: f32) bool {
    if (amount <= 0) return false;
    if (c.entity_id <= 0) return false;
    const ps = self.sim.slotOfNetId(c.entity_id) orelse return false;
    if (!self.sim.mask[ps].transform) return false;
    const t = self.sim.transform[ps];
    if (!self.withinEditReach(t.x, t.y, t.z, @floatFromInt(x), @floatFromInt(y), @floatFromInt(z))) return false;
    var best: ?ecs.Slot = null;
    const reach = self.sim.rules.vehicle.refuel_reach;
    var best_d = reach * reach;
    for (ecs.groupSlice(&self.sim, .vehicle)) |vs| {
        if (!self.sim.mask[vs].transform) continue;
        const vx = self.sim.transform[vs].x - @as(f32, @floatFromInt(x));
        const vz = self.sim.transform[vs].z - @as(f32, @floatFromInt(z));
        const d2 = vx * vx + vz * vz;
        if (d2 < best_d) {
            best_d = d2;
            best = vs;
        }
    }
    const vs = best orelse return false;
    const v = &self.sim.vehicle[vs];
    // Tank cap: vehicles.xml fuelTank capacity when known (Game table);
    // else the `[rules.vehicle] fuel_cap` floor. A known kind with no
    // `fuelTank` block has no tank at all - stock's bicycle declares none -
    // so it refuses fuel instead of drinking the rules-floor 100; the floor
    // only stands in when the table itself is absent (no game-dir).
    var fuel_cap = self.sim.rules.vehicle.fuel_cap;
    if (self.vehicles.byKind(v.kind)) |vd| {
        if (vd.tank_capacity <= 0) return false;
        fuel_cap = vd.tank_capacity;
    }
    if (v.fuel >= fuel_cap) return false;
    v.fuel = @min(fuel_cap, v.fuel + amount);
    // Fuel is a vehicle payload; pos flags the vehicle for the periodic
    // position broadcast without forcing a motion relay.
    self.sim.markDirty(vs, .{ .pos = true });
    return true;
}

/// items.xml ItemActionEat props for InvTx use (ItemActionEat.consume).
pub fn eatProps(ctx: ?*anyopaque, item_id: u16) invsys.EatProps {
    const g: *Game = @ptrCast(@alignCast(ctx.?));
    return .{
        .is_eat = g.items.isEat(item_id),
        .food_amount = g.items.foodAmountFor(item_id),
        .food_health = g.items.foodHealthFor(item_id),
        .water_amount = g.items.waterAmountFor(item_id),
    };
}

/// `Recipe::GetName()`, i.e. the output ItemClass name (asm.il ~274245).
/// The name only feeds the client's `_craftCount_` XP scaling, so an unknown
/// type still crafts, just without a per-recipe counter.
fn resolveWorkstationOutput(ctx: ?*anyopaque, stock_type: i32) workstations_mod.ResolvedOutput {
    const g: *Game = @ptrCast(@alignCast(ctx.?));
    var out: workstations_mod.ResolvedOutput = .{ .item_id = g.items.ecsIdFromStockType(stock_type) };
    for (g.items.stock_types, 0..) |st, i| {
        if (st != stock_type or i >= g.items.stock_names.len) continue;
        out.stock_name = g.items.stock_names[i];
        return out;
    }
    if (out.item_id != 0) {
        if (assets_items.builtinStockName(out.item_id)) |sn| out.stock_name = sn;
    }
    return out;
}

/// Burn time per fuel item from items.xml FuelValue (RE items.md GetFuelValue;
/// 0 = not a fuel item, workstation falls back to the offline flat rate).
fn resolveWorkstationFuel(ctx: ?*anyopaque, item_id: u16) f32 {
    const g: *Game = @ptrCast(@alignCast(ctx.?));
    return g.items.fuelValueFor(item_id);
}

/// items.xml Weight for forge melt (units produced per scrap consumed).
fn resolveWorkstationWeight(ctx: ?*anyopaque, item_id: u16) u16 {
    const g: *Game = @ptrCast(@alignCast(ctx.?));
    return g.items.weightFor(item_id);
}

/// items.xml Stacknumber for a forged `unit_*` item: the ceiling on how much
/// material one forge slot holds.
fn resolveWorkstationUnitStack(ctx: ?*anyopaque, item_id: u16) u16 {
    const g: *Game = @ptrCast(@alignCast(ctx.?));
    return g.items.stackFor(item_id);
}

/// items.xml MeltTimePerUnit (seconds per weight unit; 0 → stock default 1).
fn resolveWorkstationMeltTime(ctx: ?*anyopaque, item_id: u16) f32 {
    const g: *Game = @ptrCast(@alignCast(ctx.?));
    return g.items.meltTimePerUnitFor(item_id);
}

/// blocks.xml InputMaterials comma list for a workstation block.
fn resolveWorkstationInputMaterials(ctx: ?*anyopaque, block_id: i32) []const u8 {
    const g: *Game = @ptrCast(@alignCast(ctx.?));
    if (block_id <= 0 or block_id > 65535) return "";
    return g.blocks.inputMaterials(@intCast(block_id));
}

/// unit_* item id for a material name ("iron" → unit_iron); 0 if unknown.
fn resolveWorkstationUnitItem(ctx: ?*anyopaque, material_name: []const u8) u16 {
    const g: *Game = @ptrCast(@alignCast(ctx.?));
    var buf: [64]u8 = undefined;
    if (material_name.len + 5 > buf.len) return 0;
    const name = std.fmt.bufPrint(&buf, "unit_{s}", .{material_name}) catch return 0;
    if (g.items.byName(name)) |d| return d.id;
    return 0;
}

/// Stock MadeOfMaterial → materials.xml forge_category (AcceptsMaterial).
fn resolveWorkstationForgeCategory(ctx: ?*anyopaque, item_id: u16) []const u8 {
    const g: *Game = @ptrCast(@alignCast(ctx.?));
    const mat = g.items.materialFor(item_id);
    if (mat.len == 0) return "";
    return g.maxdamage.forgeCategoryForMaterial(mat);
}

/// Stock HandleMaterialInput tools path: PassiveEffects 95 (CraftingSmeltTime).
/// Fold every occupied tool slot's perc_add curve into a multiplicative scale
/// (ItemValue.ModifyValue then duration *= perc). Empty tools → identity 1.
fn resolveWorkstationSmeltScale(ctx: ?*anyopaque, tools: []const components.InvSlot) f32 {
    const g: *Game = @ptrCast(@alignCast(ctx.?));
    var scale: f32 = 1.0;
    for (tools) |t| {
        if (t.item_id == 0 or t.count == 0) continue;
        scale *= g.items.craftingSmeltTimeScale(t.item_id, t.quality);
    }
    return scale;
}

/// Craft recipe by index into recipes.defs (InvTx craft op). Consumes ingredients, grants output.
/// Sandbox option 96 `CraftingProgression` (stock `XUiM_Recipes.CraftingProgression`).
/// The decoded server code wins; an option the code does not carry keeps its
/// stock default (Yes).
fn craftingProgressionOn(self: *const Game) bool {
    const o = assets_sandbox.optionByName("CraftingProgression") orelse return true;
    var groups: [assets_sandbox.max_groups]assets_sandbox.Group = undefined;
    const n = assets_sandbox.decode(self.sandbox_code, &groups);
    for (groups[0..n]) |g| {
        if (g.option_id == o.id) return assets_sandbox.valueB(o, g.index);
    }
    return o.default_i != 0;
}

/// Fold one class's `passive_name` rows at `lvl` over the running value.
fn foldCraftingPassive(passive_name: []const u8, passives: []const assets_buffs.Passive, lvl: u8, ctx: assets_requirements.Ctx, v: *f32, counts: *assets_requirements.Counts) void {
    for (passives) |p| {
        if (!std.mem.eql(u8, p.name, passive_name)) continue;
        if (!assets_buffs.tagsMatch(p.tags, ctx.tags)) continue;
        if (p.reqs.len > 0 and assets_requirements.evaluate(p.reqs, ctx, counts) != .pass) continue;
        const amount = if (p.value_cvar.len > 0)
            assets_requirements.cvarValue(ctx, p.value_cvar)
        else
            assets_buffs.curveAtAxis(p, @floatFromInt(lvl));
        switch (p.op) {
            .base_set, .set => v.* = amount,
            .base_add, .add => v.* += amount,
            .base_subtract, .subtract => v.* -= amount,
            .perc_add => v.* *= 1.0 + amount,
            .perc_subtract => v.* *= 1.0 - amount,
            else => {},
        }
    }
}

/// Stock `Recipe.GetCraftingTier(player)` (IL=22): flat 6 when
/// CraftingProgression is off, else `EffectManager.GetValue(CraftingTier = 91,
/// null, base 1, player, recipe, recipe.tags)` folded over the player's crafting
/// skill and perk rows whose tags intersect the recipe's tag set (which stock
/// builds as `tags + "," + recipe name`), evaluated at the class's purchased
/// level. The folded float truncates (`conv.i4`) and the item clamps to its own
/// max quality tier; zdtd clamps 1..ItemClass.MaxQualityTier.
/// Stock `Recipe::Init` (IL=79): resolve a recipe's effective craft time in
/// seconds. A declared `craft_time` (>= 0) is kept; the -1 sentinel derives
/// from the live item table's `CraftComponentTime` sum. Passed to the
/// workstation queue validator so a modlet's CraftTimeValue rows change the
/// derivation with no code change.
pub fn craftTimeFor(self: *Game, recipe: assets_recipes.RecipeDef) f32 {
    return craftTimeForPlayer(self, null, recipe);
}

/// As `craftTimeFor`, but through stock's `XUiM_Recipes.GetRecipeCraftTime`
/// (IL=29): the recipe time is folded with the player's `CraftingTime` (90)
/// rows and scaled by the sandbox `CraftingTime`, then floored at 0. The
/// workstation queue stores the result, so the option and the perk both change
/// the real (server-run) duration.
pub fn craftTimeForPlayer(self: *Game, peer_slot: ?usize, recipe: assets_recipes.RecipeDef) f32 {
    var total: f32 = blk: {
        if (recipe.craft_time >= 0) break :blk recipe.craft_time;
        var sum: f32 = 0;
        var i: usize = 0;
        while (i < recipe.ingredient_n) : (i += 1) {
            const ing = recipe.ingredients[i];
            const id = self.items.ecsIdByName(ing.name);
            const per: f32 = if (id != 0) (if (self.items.byId(id)) |d| d.craft_component_time else 0) else 0;
            sum += per * @as(f32, @floatFromInt(ing.count));
        }
        break :blk sum;
    };
    if (peer_slot) |slot| {
        const as = self.sim.playerByPeer(slot);
        const delta = game_player_mod.namedPassiveFold(self, slot, as, "CraftingTime");
        total += delta;
        total *= self.craftingTimeScale();
    }
    if (!(total >= 0)) return 0;
    return total;
}

/// Context for the `RecipeUnlocked` requirement callback: the craft paths know
/// the Game and the player, which a bare `Ctx` does not.
const RecipeUnlockCtx = struct {
    g: *Game,
    peer_slot: usize,
};

fn recipeUnlockedCb(ctx: *const anyopaque, item_name: []const u8) bool {
    const c: *const RecipeUnlockCtx = @ptrCast(@alignCast(ctx));
    const recipe = c.g.recipes.byName(item_name) orelse return false;
    return craftUnlocked(c.g, c.peer_slot, recipe);
}

/// `Recipe.IsUnlocked` (IL_0000-003E): with crafting progression on, a recipe
/// carrying the `learnable` tag is locked until the player's CVar named after the
/// recipe is positive (`GetValue(RecipeTagUnlocked = 73, base = that CVar)`).
/// Stock calls it from the `RecipeUnlocked` requirement, `XUiM_ItemStack` and
/// `XUiM_Recipes.GetRecipeIsUnlocked` - all client-side, so the vanilla server
/// would accept a learnable craft from a modified client. zdtd validates it in
/// both craft paths (rule 17: the request is a request), which a stock client
/// never notices because its own UI gates the same recipes. The magazine read
/// reaches the store through `NetPackageModifyCVar`, and ZPV18 persists it.
pub fn craftUnlocked(self: *Game, peer_slot: usize, recipe: assets_recipes.RecipeDef) bool {
    if (!craftingProgressionOn(self)) return true;
    if (!assets_recipes.isLearnable(recipe.tags)) return true;
    if (peer_slot >= self.clients.len) return false;
    const base = self.clients[peer_slot].cvars.get(recipe.name);
    const as = self.sim.playerByPeer(peer_slot);
    const fold = game_player_mod.namedPassiveFold(self, peer_slot, as, "RecipeTagUnlocked");
    return base + fold > 0;
}

pub fn craftingTierFor(self: *Game, peer_slot: usize, recipe: assets_recipes.RecipeDef) u8 {
    const qmax = self.items.max_quality_tier;
    // `Recipe.GetCraftingTier` (IL_0000-0008): with CraftingProgression off the
    // tier is a flat 6, not the item table's ceiling.
    if (!craftingProgressionOn(self)) return 6;
    var v: f32 = 1;
    var counts: assets_requirements.Counts = .{};
    var unlock_ctx: RecipeUnlockCtx = .{ .g = self, .peer_slot = peer_slot };
    const ctx: assets_requirements.Ctx = .{
        .tags = recipe.tags,
        .recipe_unlocked_ctx = &unlock_ctx,
        .recipe_unlocked = recipeUnlockedCb,
    };
    for (self.progression_table.crafting_skills) |sk| {
        foldCraftingPassive("CraftingTier", sk.passives, self.skillLevelOf(peer_slot, sk.name), ctx, &v, &counts);
    }
    for (self.progression_table.perks) |pk| {
        foldCraftingPassive("CraftingTier", pk.passives, self.skillLevelOf(peer_slot, pk.name), ctx, &v, &counts);
    }
    const tier: f32 = @trunc(v);
    if (!(tier >= 1)) return 1;
    // Stock's GetCraftingTier returns the folded value unclamped (IL_0026-0027);
    // zdtd clamps to the item table's MaxQualityTier here because the crafted
    // ItemValue write has no clamp of its own yet. ponytail: move this to the
    // quality write when that path grows one.
    return @trunc(@min(tier, @as(f32, @floatFromInt(qmax))));
}

/// Stock `XUiM_Recipes.GetRecipeCraftOutputCount` (IL=35): the per-craft output
/// is `GetValue(CraftingOutput = 92, base = recipe.count, player, recipe,
/// recipe.tags)` truncated and floored at 1, times the sandbox
/// `CraftingOutput` modifier - except for a recipe carrying the `sandboxignore`
/// tag, which ignores the modifier. The server grants what that helper makes the
/// client's UI show, so a `CraftingOutput` perk cannot silently cost the player
/// items.
pub fn craftingOutputFor(self: *Game, peer_slot: usize, recipe: assets_recipes.RecipeDef) u16 {
    var v: f32 = @floatFromInt(if (recipe.count == 0) 1 else recipe.count);
    var counts: assets_requirements.Counts = .{};
    var unlock_ctx: RecipeUnlockCtx = .{ .g = self, .peer_slot = peer_slot };
    const ctx: assets_requirements.Ctx = .{
        .tags = recipe.tags,
        .recipe_unlocked_ctx = &unlock_ctx,
        .recipe_unlocked = recipeUnlockedCb,
    };
    for (self.progression_table.crafting_skills) |sk| {
        foldCraftingPassive("CraftingOutputCount", sk.passives, self.skillLevelOf(peer_slot, sk.name), ctx, &v, &counts);
    }
    for (self.progression_table.perks) |pk| {
        foldCraftingPassive("CraftingOutputCount", pk.passives, self.skillLevelOf(peer_slot, pk.name), ctx, &v, &counts);
    }
    const mod: f32 = if (assets_recipes.tagsContain(recipe.tags, "sandboxignore")) 1.0 else self.craftingOutputScale();
    const out: f32 = @trunc(v * mod);
    if (!(out >= 1)) return 1;
    return @intFromFloat(@min(out, 65535.0));
}

/// Deposit a crafted output. A HasQuality item carries the crafting tier as its
/// quality (stock TileEntityWorkstation builds the output ItemValue with
/// RecipeQueueItem.Quality; the inventory craft has no queue item and uses
/// GetCraftingTier). A quality item never merges into a different tier, so it
/// takes a free slot; a stackable keeps the plain merge path.
fn depositCrafted(self: *Game, ps: ecs.Slot, item_id: u16, count: u16, quality: u8) bool {
    const has_quality = if (self.items.byId(item_id)) |d| d.has_quality else false;
    if (!has_quality) return self.sim.depositItem(ps, item_id, count);
    const inv = &self.sim.inventory[ps];
    const max_stack = self.items.stackFor(item_id);
    if (max_stack > 1) {
        for (inv.slots[0..components.inv_equip_start]) |*sl| {
            if (sl.item_id != item_id or sl.quality != quality or sl.count == 0) continue;
            if (@as(u32, sl.count) + count > max_stack) continue;
            sl.count += count;
            return true;
        }
    }
    var fi: usize = 0;
    while (fi < components.inv_equip_start and inv.slots[fi].count != 0) : (fi += 1) {}
    if (fi >= components.inv_equip_start) return false;
    inv.slots[fi] = .{ .item_id = item_id, .count = count, .quality = quality };
    return true;
}

pub fn tryCraft(self: *Game, peer_slot: usize, recipe_index: u16, times: u16) bool {
    if (recipe_index >= self.recipes.defs.len) return false;
    return tryCraftRecipe(self, peer_slot, self.recipes.defs[recipe_index], times);
}

/// The general inventory craft path only handles recipes with no
/// workstation/tool/material requirements - the stock player inventory
/// never offers those, and accepting them here would bypass the workstation
/// gate (craft_area/craft_tool) or mint items from nothing (zero-ingredient
/// material_based / wildcard_forge_category scrap stubs). GAP "Server craft
/// execution" / "Scrapping". The workstation craft path (inv.zig) enforces
/// craft_area against the station block.
pub fn generalCraftAllowed(self: *const Game, recipe: assets_recipes.RecipeDef) bool {
    if (!(recipe.craft_area.len == 0 and recipe.craft_tool.len == 0 and !recipe.material_based and !recipe.wildcard_forge_category)) return false;
    // Sandbox `BackpackCrafting` (`XUiM_Recipes.FilterByBackpackSandboxSetting`
    // IL=73, the authoritative filter): Disabled (0) rejects an empty-area
    // recipe; WorkbenchOnly (3) keeps only an `isworkbench`-tagged one
    // (IL_0116-0120); BasicsOnly (2) keeps only an output whose group list has
    // `limited` case-insensitively; Enabled (1) keeps all of them.
    return switch (self.backpack_crafting) {
        1 => true,
        // BasicsOnly reads the OUTPUT's group list: `ItemClass.Groups` for an
        // item, `Block.GroupNames` for a block (`FilterByBackpackSandboxSetting`
        // IL_004E-0070 splits on the output's class).
        2 => blk: {
            if (self.items.byName(recipe.name)) |d| break :blk assets_item_parse.isLimitedItem(d.groups);
            if (self.blocks.byName(recipe.name)) |b| break :blk assets_item_parse.isLimitedItem(b.groups);
            break :blk false;
        },
        3 => assets_recipes.tagsContain(recipe.tags, "isworkbench"),
        else => false,
    };
}

fn tryCraftRecipe(self: *Game, peer_slot: usize, recipe: assets_recipes.RecipeDef, times: u16) bool {
    const ps = self.sim.playerByPeer(peer_slot) orelse return false;
    if (!self.sim.mask[ps].inventory) return false;
    if (!generalCraftAllowed(self, recipe)) return false;
    if (assets_progression.unlockRequirement(&self.progression_table, recipe.name)) |req| {
        if (self.skillLevelOf(peer_slot, req[0]) < req[1]) return false;
    }
    if (!craftUnlocked(self, peer_slot, recipe)) return false;
    // Crafting tier (Recipe.GetCraftingTier): the ingredient modifier level
    // and the crafted item's quality tier.
    const craft_tier: u8 = craftingTierFor(self, peer_slot, recipe);
    var n: u16 = if (times == 0) 1 else @min(times, self.craft_max_times);
    // Wasm-first (AGENTS rule 29): crafting passes the on_craft_request
    // verdict (<0 deny, 0 keep, >0 caps the batch). The recipe name is the
    // stable key. Plugins gate which recipes a player may craft / how many.
    {
        const pid: i32 = if (self.sim.mask[ps].network_id) self.sim.network_id[ps].id else -1;
        const v = plugin_compose.craftRequest(self, pid, recipe.name, n);
        if (v < 0) return false;
        if (v > 0) n = @intCast(@min(@as(u32, n), @as(u32, @intCast(v))));
    }
    // Aggregate by ECS id so duplicate ingredient lines (or aliases that
    // resolve to the same id) do not double-count inventory room.
    var need: [assets_recipes.max_ingredients]struct { id: u16, count: u32 } = undefined;
    var nn: usize = 0;
    var i: u8 = 0;
    while (i < recipe.ingredient_n) : (i += 1) {
        const ing = recipe.ingredients[i];
        // Recipe.CanCraft IL_0041: with UseIngredientModifier the count is
        // EffectManager.GetValue(CraftingIngredientCount = 198) at the crafting
        // tier, truncated; a non-positive result means the ingredient is not
        // required at all - IL_0083 skips the scan before the item is ever
        // resolved - while a positive one is floored to 1 by FastMax (IL_0097).
        var mod_count = assets_recipes.ingredientCount(recipe, ing.name, ing.count, craft_tier);
        if (mod_count == 0) continue;
        // `Recipe.CanCraft` IL_0087-0097: a positive count is multiplied by
        // `XUiM_Recipes.GetCraftingInputModifier(recipe)` (the sandbox
        // `CraftingInput`, default 1.0) and floored to 1 by FastMax. A recipe
        // carrying the `sandboxIgnore` tag keeps its authored count
        // (`GetCraftingInputModifier` returns 1 for it).
        const input_scale = if (assets_recipes.tagsContain(recipe.tags, "sandboxIgnore"))
            1.0
        else
            self.craftingInputScale();
        if (input_scale != 1.0) {
            mod_count = @intFromFloat(@max(@as(f32, @floatFromInt(mod_count)) * input_scale, 1.0));
        }
        const id = self.ecsIdFromItemName(ing.name);
        if (id == 0) return false;
        const need_count = @max(1, mod_count);
        const add: u32 = @as(u32, need_count) * n;
        var merged = false;
        var k: usize = 0;
        while (k < nn) : (k += 1) {
            if (need[k].id == id) {
                need[k].count += add;
                merged = true;
                break;
            }
        }
        if (!merged) {
            if (nn >= need.len) return false;
            need[nn] = .{ .id = id, .count = add };
            nn += 1;
        }
    }
    var j: usize = 0;
    while (j < nn) : (j += 1) {
        if (need[j].count > std.math.maxInt(u16)) return false;
        if (self.sim.inventory[ps].countItem(need[j].id) < need[j].count) return false;
    }
    const out_id = self.ecsIdFromItemName(recipe.name);
    if (out_id == 0) return false;
    const out_u32: u32 = @as(u32, craftingOutputFor(self, peer_slot, recipe)) * n;
    if (out_u32 == 0 or out_u32 > std.math.maxInt(u16)) return false;
    const out_count: u16 = @intCast(out_u32);
    // Snapshot so any remove/add failure restores the exact pre-craft bag.
    const inventory_before = self.sim.inventory[ps];
    j = 0;
    while (j < nn) : (j += 1) {
        if (!self.sim.inventory[ps].removeItem(need[j].id, @intCast(need[j].count))) {
            self.sim.inventory[ps] = inventory_before;
            return false;
        }
    }
    const out_quality: u8 = if (self.items.byId(out_id)) |d|
        (if (d.has_quality) craft_tier else 1)
    else
        1;
    if (!depositCrafted(self, ps, out_id, out_count, out_quality)) {
        self.sim.inventory[ps] = inventory_before;
        return false;
    }
    const p: u16 = if (peer_slot > std.math.maxInt(u16)) std.math.maxInt(u16) else @intCast(peer_slot);
    const d: i16 = @intCast(@min(out_count, std.math.maxInt(i16)));
    self.sim.inv_ledger.record(p, out_id, d, .craft);
    // Quest craft progress when objective matches recipe name.
    systems.questOnCraft(&self.sim, peer_slot, recipe.name);
    // Craft-complete XP (EntityPlayerLocal.GiveExp(CraftCompleteData);
    // crafting-recipes.md section 2). Only the recipes that declare
    // craft_exp_gain grant anything: verified against the shipped V3.1.0
    // recipes.xml that every declared value is 0 and 622 of 639 recipes
    // declare nothing at all, so an undeclared recipe (-1 sentinel) stays at
    // no grant rather than a guessed derivation. The stock diminishing-return
    // divisor (per-recipe cumulative craft count) has no observable effect
    // while every known value is 0 and is not implemented until a non-zero
    // declared value exists to prove it against.
    if (recipe.craft_exp_gain > 0) {
        self.awardXp(peer_slot, @as(u64, @intCast(recipe.craft_exp_gain)) * n);
    }
    return true;
}

/// Stock CraftingManager.GetScrapableRecipe(itemValue, count) (RE crafting-recipes.md
/// IL=77): MadeOfMaterial must carry a ForgeCategory, item must not be NoScrapping,
/// then the first wildcard_forge_category recipe whose output material shares that
/// ForgeCategory (output type != input type) and whose output weight is
/// <= itemWeight * count wins. Null when no match.
pub fn getScrapableRecipe(
    self: *Game,
    item_id: u16,
    count: u16,
) ?assets_recipes.RecipeDef {
    if (item_id == 0 or count == 0) return null;
    const def = self.items.byId(item_id) orelse return null;
    if (def.no_scrapping) return null;
    const mat = def.material;
    if (mat.len == 0) return null;
    const forge_cat = self.maxdamage.forgeCategoryForMaterial(mat);
    if (forge_cat.len == 0) return null;
    const item_weight = def.weight;
    if (item_weight == 0) return null;
    const budget: u32 = @as(u32, item_weight) * @as(u32, count);

    for (self.recipes.defs) |recipe| {
        if (!recipe.wildcard_forge_category) continue;
        const out_id = self.ecsIdFromItemName(recipe.name);
        if (out_id == 0 or out_id == item_id) continue;
        const out_def = self.items.byId(out_id) orelse continue;
        const out_mat = out_def.material;
        if (out_mat.len == 0) continue;
        const out_cat = self.maxdamage.forgeCategoryForMaterial(out_mat);
        if (out_cat.len == 0 or !std.mem.eql(u8, out_cat, forge_cat)) continue;
        const out_count: u16 = if (recipe.count == 0) 1 else recipe.count;
        const out_weight: u32 = @as(u32, out_def.weight) * @as(u32, out_count);
        if (out_weight == 0 or out_weight > budget) continue;
        return recipe;
    }
    return null;
}

/// InvTx scrap op: bag slot `a`, qty = input count (min 1). Resolves scrap via
/// GetScrapableRecipe, consumes the slot's input, deposits `recipe.count` of
/// the scrap output (one craft of the selected stub; the RE weight gate only
/// selects which recipe is legal). Snapshot/restore mirrors tryCraftRecipe;
/// ledger cause reuses .craft (no scrap-specific cause yet).
pub fn tryScrap(self: *Game, peer_slot: usize, bag_slot: u16, qty: u16) bool {
    const ps = self.sim.playerByPeer(peer_slot) orelse return false;
    if (!self.sim.mask[ps].inventory) return false;
    if (bag_slot >= components.max_inv_slots) return false;
    const slot = self.sim.inventory[ps].slots[bag_slot];
    if (slot.item_id == 0 or slot.count == 0) return false;
    var n: u16 = if (qty == 0) 1 else qty;
    if (n > slot.count) n = slot.count;

    const recipe = getScrapableRecipe(self, slot.item_id, n) orelse return false;
    const out_id = self.ecsIdFromItemName(recipe.name);
    if (out_id == 0) return false;
    // `ItemActionEntryScrap` IL_010A-0133: the yield is the recipe count times
    // 0.75 for an item without the `scrap100` tag (1.0 with it) times the
    // sandbox `ScrappingOutput`, truncated and floored at 1.
    const base_count: f32 = @floatFromInt(if (recipe.count == 0) 1 else recipe.count);
    const scrap_factor: f32 = if (self.items.byId(slot.item_id)) |idef|
        (if (assets_item_parse.tagsIntersect("scrap100", idef.tags)) 1.0 else 0.75)
    else
        0.75;
    const scaled = base_count * scrap_factor * self.scrapping_output;
    // IL_0127-012D floors the TRUNCATED value at 1, so a scrap always yields at
    // least one unit.
    const truncated: i64 = if (scaled > 0) @intFromFloat(@min(scaled, 65535.0)) else 0;
    const out_count: u16 = if (truncated <= 0) 1 else @intCast(truncated);

    const inventory_before = self.sim.inventory[ps];
    if (self.sim.inventory[ps].takeFromSlot(bag_slot, n) == null) {
        self.sim.inventory[ps] = inventory_before;
        return false;
    }
    if (!self.sim.depositItem(ps, out_id, out_count)) {
        self.sim.inventory[ps] = inventory_before;
        return false;
    }
    const p: u16 = if (peer_slot > std.math.maxInt(u16)) std.math.maxInt(u16) else @intCast(peer_slot);
    const d: i16 = @intCast(@min(out_count, std.math.maxInt(i16)));
    self.sim.inv_ledger.record(p, out_id, d, .craft);
    systems.questOnCraft(&self.sim, peer_slot, recipe.name);
    return true;
}

/// Repair-by-combine (stock ItemValue.MergeBest, RE items.md): dragging
/// one damaged tool onto another of the same item + quality sums both
/// remaining durabilities against the larger MaxUseTimes:
/// `UseTimes = max(0, maxMax - (myRemaining + otherRemaining))`.
/// Only when both carry durability (use_times MaxUseTimes model); plain
/// stacks keep the existing merge path. Returns true when combined.
pub fn tryCombineTools(self: *Game, peer_slot: usize, from: u16, to: u16) bool {
    const ps = self.sim.playerByPeer(peer_slot) orelse return false;
    if (!self.sim.mask[ps].inventory) return false;
    if (from >= components.max_inv_slots or to >= components.max_inv_slots or from == to) return false;
    const a = self.sim.inventory[ps].slots[from];
    const b = self.sim.inventory[ps].slots[to];
    if (a.item_id == 0 or a.item_id != b.item_id or a.count == 0 or b.count == 0) return false;
    if (a.quality != b.quality) return false;
    const def = self.items.byId(a.item_id) orelse return false;
    // Stock clones the donor's mods/cosmetics on combine; zdtd has no donor
    // merge for those, so a modded pair refuses rather than eating mods.
    if (a.mod_n > 0 or b.mod_n > 0) return false;
    const max_use = hooks.maxUseTimes(def, a.quality);
    if (max_use == 0) return false;
    const rem_a: f32 = @max(0, @as(f32, @floatFromInt(max_use)) - a.use_times);
    const rem_b: f32 = @max(0, @as(f32, @floatFromInt(max_use)) - b.use_times);
    if (rem_a <= 0 or rem_b <= 0) return false;
    // MergeBest: the survivor keeps summed remaining uses.
    const kept: f32 = @max(0, @as(f32, @floatFromInt(max_use)) - (rem_a + rem_b));
    self.sim.inventory[ps].slots[to].use_times = kept;
    self.sim.inventory[ps].slots[from] = .{};
    if (self.sim.inventory[ps].holding == from) self.sim.inventory[ps].holding = components.inv_no_holding;
    return true;
}

pub fn handItemDamage(self: *Game, hand_item: []const u8) f32 {
    if (hand_item.len == 0) return 0;
    if (self.items.byName(hand_item)) |d| return d.entity_damage;
    return 0;
}

/// The resolved cop-style spit for a held item: the item's Vomit action
/// (avatar AnimType for `StartAnimAction(3000 + X)`) plus its ammo's
/// Projectile flight, looked up through items.xml at class build. Null when
/// the hand has no Vomit action or the ammo row is missing speed/damage, so
/// EAIRangedAttackTarget refuses to fire instead of shooting a zero-config
/// projectile (fail closed, AGENTS rule 15/24).
pub const SpitConfig = struct {
    anim_type: i32,
    speed: f32,
    fly_time: f32,
    radius: f32,
    damage: f32,
    block_damage: f32,
    /// The ammo's ecs id, so the block hit can fold its tagged DamageModifier
    /// rows. 0 = unknown ammo (the fold is skipped, raw damage lands).
    ammo_id: u16,
};

pub fn spitConfigFor(self: *Game, hand_item: []const u8) ?SpitConfig {
    if (hand_item.len == 0) return null;
    const hand = self.items.byName(hand_item) orelse return null;
    if (hand.vomit_anim_type < 0) return null;
    if (hand.vomit_ammo.len == 0) return null;
    const ammo = self.items.byName(hand.vomit_ammo) orelse return null;
    if (ammo.projectile_speed <= 0 or ammo.projectile_damage <= 0) return null;
    return .{
        .anim_type = hand.vomit_anim_type,
        .speed = ammo.projectile_speed,
        .fly_time = ammo.projectile_fly_time,
        .radius = ammo.projectile_radius,
        .damage = ammo.projectile_damage,
        .block_damage = ammo.projectile_block_damage,
        .ammo_id = ammo.id,
    };
}

/// Hand-item DamageBlock (items.xml) for the per-class block chew; 0 when
/// the hand item has none (the caller falls back to the Rules floor).
/// Stock: meleeHandZombie01 8, meleeHandZombieFeral 24.
pub fn handItemBlockChew(self: *Game, hand_item: []const u8) f32 {
    if (hand_item.len == 0) return 0;
    if (self.items.byName(hand_item)) |d| return d.damage_block;
    return 0;
}

/// Hand-item melee reach (items.xml Range, fallback passive MaxRange) for
/// the per-class attack-range gate; 0 when the hand item has none (the
/// caller falls back to the Rules floor). Stock: zombie hand 1.6,
/// club/axe 2.4.
pub fn handItemRange(self: *Game, hand_item: []const u8) f32 {
    if (hand_item.len == 0) return 0;
    if (self.items.byName(hand_item)) |d| return d.melee_range;
    return 0;
}

/// Apply one finished repair to the owning player's inventory (stock
/// `AddRepairItemToQueue` -> the crafting queue's repair leg). `entity_id` is
/// `RecipeQueueItem.StartingEntityId`; `item_type` is the repaired item's
/// `ItemValue.type`; `amount` is `AmountToRepair`. The player's matching slot
/// gets its `use_times` lowered (stock resets it toward zero). Returns false
/// when the item is not found, so the entry is dropped rather than faked.
fn applyQueueRepair(ctx: ?*anyopaque, entity_id: i32, blob: []const u8, amount: u16) bool {
    const self: *Game = @ptrCast(@alignCast(ctx.?));
    // `blob` is the `ItemValue.Write` frame from `RecipeQueueItem.RepairItem`
    // (crafting-recipes.md:216). The decode lives here, at the wire boundary:
    // world/workstations.zig must not import wire.
    var rr = wire_binary.Reader{ .data = blob };
    const sv = stock_inv.readItemValue(&rr) catch return false;
    if (sv.type_id <= 0 or sv.type_id > std.math.maxInt(u16)) return false;
    const iid: u16 = @intCast(sv.type_id);
    // `StartingEntityId` names the player the repair belongs to; fall back to
    // every inventory when it is unset so an offline queue still resolves.
    for (&self.sim.inventory, 0..) |*inv, i| {
        if (!self.sim.mask[i].inventory) continue;
        if (entity_id != 0 and self.sim.netId(@intCast(i)) != entity_id) continue;
        for (&inv.slots) |*sl| {
            if (sl.count == 0 or sl.item_id != iid) continue;
            // `use_times` is the remaining wear; a repair lowers it toward 0
            // (items.md:1829). The stack stays present as a repairable item.
            // ponytail: matches the first slot with the item type, not the
            // exact `ItemValue` the repair targeted (stock's
            // `AddRepairItemToQueue` carries the instance). Two stacks of the
            // same tool repair the wrong one; match on quality/use_times too
            // if that ever matters.
            sl.use_times = @max(0, sl.use_times - @as(f32, @floatFromInt(amount)));
            return true;
        }
    }
    return false;
}

/// One workstation step: burn/craft, then re-broadcast the stations it changed.
pub fn tickWorkstations(self: *Game, dt: f32) !void {
    // Material-input module is block-derived (not in ZWS1); refresh each tick
    // so a loaded forge melts without waiting for a client TE rewrite.
    for (self.workstations.items[0..], self.workstations.used[0..]) |*w, u| {
        if (!u) continue;
        if (w.block_id > 0 and w.block_id <= 65535) {
            w.has_material_input = self.blocks.hasMaterialInput(@intCast(w.block_id));
        }
    }
    self.workstations.tickAllResolved(dt, resolveWorkstationOutput, self, applyQueueRepair, self, .{
        .max_crafts_per_tick = self.workstation_crafts_per_tick,
        .max_craft_backlog = self.workstation_craft_backlog,
        .fuel_resolve = &resolveWorkstationFuel,
        .fuel_ctx = self,
        .on_craft_done = &onStationCraftDone,
        .craft_done_ctx = self,
        // Forge melt: scrap → unit_* via Weight / MeltTimePerUnit / Material →
        // materials.xml forge_category / InputMaterials / unit_* resolvers.
        // Tools PassiveEffects 95 (CraftingSmeltTime) scale melt duration.
        .weight_resolve = &resolveWorkstationWeight,
        .unit_stack_resolve = &resolveWorkstationUnitStack,
        .melt_time_resolve = &resolveWorkstationMeltTime,
        .forge_category_resolve = &resolveWorkstationForgeCategory,
        .input_materials_resolve = &resolveWorkstationInputMaterials,
        .unit_item_resolve = &resolveWorkstationUnitItem,
        .smelt_scale_resolve = &resolveWorkstationSmeltScale,
        .melt_ctx = self,
    });
    // Heat map feed (AIDirectorChunkData): a workstation with a blocks.xml
    // HeatMapStrength (forge 6, campfire 5, workbench 5, ...) that is
    // CRAFTING raises the region's activity. Stock's
    // `TileEntityWorkstation.UpdateTick` step 7 gates on `IsCrafting` (a lit
    // forge with an empty queue attracts nothing) and `emitHeatMapEvent`
    // (IL=48) reports at most once per `AIDirector.GetActivityWorldTimeDelay()`
    // window, which is `clamp(TimeOfDayIncPerSec / 6, 0.2, 5) * 1000` world
    // ticks (aidirector.md:38-40). Torches are the ticker's job (a different
    // scale: `BlockTorchHeatMap.UpdateTick` IL=35).
    const now_bits = self.sim.director.clock.worldTimeBits();
    const delay_bits = activityWorldTimeDelayBits(self);
    for (self.workstations.items[0..], self.workstations.used[0..]) |*w, u| {
        if (!u or !w.isCraftingNow()) continue;
        const strength = self.blocks.heatStrength(@intCast(w.block_id));
        if (strength <= 0) continue;
        if (w.heat_next_world != 0 and now_bits < w.heat_next_world) continue;
        w.heat_next_world = now_bits + delay_bits;
        self.sim.director.notifyActivity(@floatFromInt(w.x), @floatFromInt(w.z), strength, self.sim.rules.director.heat_event_ticks);
    }
    try replicate_te.broadcastDirtyWorkstations(self);
}

/// Server-initiated positional sound (stock GameManager.
/// PlaySoundAtPositionServer IL=60): builds NetPackageSoundAtPosition
/// (write IL=25) with entityId -1 (no owning player -> broadcast to all)
/// and fans out to every peer in interest range.
pub fn playSoundAt(self: *Game, x: f32, y: f32, z: f32, clip: []const u8, mode: u8, distance: i32, volume: f32) void {
    var s: packages.SoundAtPosition = .{
        .pos = .{ x, y, z },
        .mode = mode,
        .distance = distance,
        .entity_id = -1,
        .volume_scale = volume,
    };
    // clip_len is a u8 and the cap is 256, so the cap itself does not fit:
    // reject at >= or the @intCast below traps. The only caller today passes a
    // short literal, but the emit path must not depend on that.
    if (clip.len >= packages.max_audio_clip_len) return;
    @memcpy(s.clip[0..clip.len], clip);
    s.clip_len = @intCast(clip.len);
    if (packages.buildSoundAtPosition(self.body_buf[0..512], s) catch null) |sb| {
        self.broadcastNear("NetPackageSoundAtPosition", sb, x, z, self.interest_range) catch {};
    }
}

/// Forge smelt-completion ding (RE TileEntityForge IL_02F9-031F:
/// produced-this-tick -> PlaySoundAtPositionServer(worldPos.ToVector3(),
/// "Forge/forge_item_complete", Logarithmic, 100, 1)). Only the smelter
/// dings in stock; workbench/campfire/etc. are silent.
fn onStationCraftDone(ctx: ?*anyopaque, x: i32, y: i32, z: i32, block_id: u16) void {
    const g: *Game = @ptrCast(@alignCast(ctx orelse return));
    const name = (g.blocks.byId(block_id) orelse return).name;
    if (!std.mem.eql(u8, name, "forge")) return;
    playSoundAt(
        g,
        @as(f32, @floatFromInt(x)) + 0.5,
        @as(f32, @floatFromInt(y)) + 0.5,
        @as(f32, @floatFromInt(z)) + 0.5,
        "Forge/forge_item_complete",
        0, // AudioRolloffMode.Logarithmic
        100,
        1.0,
    );
}

/// BlockRadiusEffect (dedicated-misc-systems.md; asm.il
/// EntityPlayerLocal.BlockRadiusEffectsTick IL=83 / BlockRadiusEffectsApply
/// IL=58): a burning workstation carrying blocks.xml ActiveRadiusEffects
/// (campfire/burning-barrel warmth -> buffCampfireAOE) grants its buff to
/// every player within radius, refreshing while they stay in range;
/// ecs.buff.add already handles "already active" as a refresh, so nothing
/// here needs an explicit already-has check. The S2C relay fires only on a
/// fresh grant (.added), not on a refresh, since a duration-only refresh
/// changes nothing the client needs to hear about again.
///
/// Always-on light sources with no fuel module (torch, candle, and a
/// radiated barrel's buffRadiation01) are not covered here: they carry no
/// workstation record to iterate, and this pass does not build the
/// placed-block index a non-workstation version would need. See
/// WORK_PLAN T38.
pub fn tickBlockRadiusEffects(self: *Game) void {
    for (self.workstations.items[0..], self.workstations.used[0..]) |*w, used| {
        if (!used or !w.is_burning) continue;
        const eff = self.blocks.radiusEffect(@intCast(w.block_id)) orelse continue;
        const def_id = self.buffs.indexOfName(eff.buff) orelse continue;
        const def = self.buffs.byId(def_id) orelse continue;
        const wx: f32 = @floatFromInt(w.x);
        const wy: f32 = @floatFromInt(w.y);
        const wz: f32 = @floatFromInt(w.z);
        for (&self.clients) |*cl| {
            if (!cl.joined) continue;
            const ps = self.sim.playerByPeer(cl.slot) orelse continue;
            const t = self.sim.transform[ps];
            const dx = t.x - wx;
            const dy = t.y - wy;
            const dz = t.z - wz;
            if (dx * dx + dy * dy + dz * dz > eff.radius_sq) continue;
            // buffsMut lazily sets mask[ps].buffs and zeroes the slot on
            // first touch (world.zig), so there is nothing to pre-check here;
            // gating on the mask first would skip every player who has never
            // had a buff before, which is every fresh join.
            const set = self.sim.buffsMut(ps);
            const res = ecs.buff.add(set, .{
                .def_id = def_id,
                .duration = def.duration,
                .stack_type = def.stack_type,
                .update_rate_ticks = def.update_rate_ticks,
                .remove_on_death = def.remove_on_death,
            }, ecs.buff.duration_from_class, -1, w.x, w.y, w.z);
            if (res == .added) {
                game_social.relayBuff(self, cl.entity_id, def.name, true, -1, "", null) catch {};
            }
        }
    }
}

/// Always-on BlockRadiusEffect sources with no fuel module (WORK_PLAN T38;
/// RE dedicated-misc-systems.md BlockRadiusEffect / EntityPlayerLocal.
/// BlockRadiusEffectsTick IL=83): wallTorchLight(+Player) / candleWallLight /
/// burningBarrel(+Player) / cntBarrelRadiatedSingle00 /
/// decoPumpkinJackOLantern grant their ActiveRadiusEffects buff
/// (buffCampfireAOE warmth, buffCandleAOE, buffRadiation01) to every player
/// within radius, refreshing while in range (ecs.buff.add refresh; the S2C
/// relay fires only on a fresh grant like the workstation pass). Stock runs
/// the radius scan per player tick; zdtd scans the player's local 7x7x7
/// block neighborhood for no-fuel radius blocks instead of a placed-block
/// index (the source set is seven blocks, radius <= 3; the barrelRadiated
/// radius is 2.5, so the box must be at least 3 wide to cover its band; the
/// fuel-module workstations stay on tickBlockRadiusEffects, so no double
/// application).
pub fn tickAlwaysOnRadiusEffects(self: *Game) void {
    for (&self.clients) |*cl| {
        if (!cl.joined) continue;
        const ps = self.sim.playerByPeer(cl.slot) orelse continue;
        if (!self.sim.mask[ps].transform) continue;
        const t = self.sim.transform[ps];
        const px: i32 = @floor(t.x);
        const py: i32 = @floor(t.y);
        const pz: i32 = @floor(t.z);
        var dx: i32 = -3;
        while (dx <= 3) : (dx += 1) {
            var dy: i32 = -3;
            while (dy <= 3) : (dy += 1) {
                var dz: i32 = -3;
                while (dz <= 3) : (dz += 1) {
                    const bx = px + dx;
                    const by = py + dy;
                    const bz = pz + dz;
                    const bid = self.world.blockWorld(bx, by, bz) catch continue;
                    if (bid == 0) continue;
                    if (self.blocks.hasFuelModule(bid)) continue; // workstation path owns these
                    const eff = self.blocks.radiusEffect(bid) orelse continue;
                    const wx: f32 = @floatFromInt(bx);
                    const wy: f32 = @floatFromInt(by);
                    const wz: f32 = @floatFromInt(bz);
                    const fdx = t.x - wx;
                    const fdy = t.y - wy;
                    const fdz = t.z - wz;
                    if (fdx * fdx + fdy * fdy + fdz * fdz > eff.radius_sq) continue;
                    const def_id = self.buffs.indexOfName(eff.buff) orelse continue;
                    const def = self.buffs.byId(def_id) orelse continue;
                    const set = self.sim.buffsMut(ps);
                    const res = ecs.buff.add(set, .{
                        .def_id = def_id,
                        .duration = def.duration,
                        .stack_type = def.stack_type,
                        .update_rate_ticks = def.update_rate_ticks,
                        .remove_on_death = def.remove_on_death,
                    }, ecs.buff.duration_from_class, -1, bx, by, bz);
                    if (res == .added) {
                        game_social.relayBuff(self, cl.entity_id, def.name, true, -1, "", null) catch {};
                    }
                }
            }
        }
    }
}

test "armorMitigation honors zero and missing XML resistance without offline floors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const world_dir = try test_tmp.rootOf(&tmp);
    const g = try Game.create(std.testing.allocator, world_dir, 0);
    defer {
        g.deinit();
        std.testing.allocator.destroy(g);
    }
    _ = g.sim.spawnPlayer(0, 70, 0, 0);
    const ps = g.sim.playerByPeer(0).?;
    g.sim.inventory[ps].slots[components.inv_equip_start] = .{ .item_id = 11, .count = 1, .quality = 1 };
    try std.testing.expectApproxEqAbs(g.sim.rules.combat.armor_mitigation_per_piece, invsys.armorMitigation(&g.sim, 0), 0.001);
    g.stock_catalogs_requested = true;
    try std.testing.expectEqual(@as(f32, 0), invsys.armorMitigation(&g.sim, 0));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "items.xml", .data =
        \\<items>
        \\<item name="armorZero"><property name="EquipSlot" value="Head"/>
        \\<effect_group><passive_effect name="PhysicalDamageResist" operation="base_add" value="0"/></effect_group></item>
        \\<item name="armorMissing"><property name="EquipSlot" value="Head"/></item>
        \\<item name="armorPositive"><property name="EquipSlot" value="Head"/>
        \\<effect_group><passive_effect name="PhysicalDamageResist" operation="base_add" value="8"/></effect_group></item>
        \\</items>
    });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/items.xml", .{world_dir});
    const loaded = try assets_items.loadFromPath(std.testing.allocator, path);
    g.items.deinit();
    g.items = loaded;
    for ([_][]const u8{ "armorZero", "armorMissing", "armorPositive" }, [_]f32{ 0, 0, 0.08 }) |name, expected| {
        const def = g.items.byName(name) orelse return error.TestUnexpectedResult;
        try std.testing.expect(itemIsArmor(g, def.id));
        g.sim.inventory[ps].slots[components.inv_equip_start].item_id = def.id;
        try std.testing.expectApproxEqAbs(expected, invsys.armorMitigation(&g.sim, 0), 0.001);
    }
}

test "itemIsArmor does not use offline pins after catalogs requested" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const world_dir = try test_tmp.rootOf(&tmp);
    const g = try Game.create(std.testing.allocator, world_dir, 0);
    defer {
        g.deinit();
        std.testing.allocator.destroy(g);
    }
    try std.testing.expect(itemIsArmor(g, 11));
    g.stock_catalogs_requested = true;
    g.items.source = .xml;
    try std.testing.expect(!itemIsArmor(g, 99));
}

test "general craft path rejects workstation/tool/material recipes" {
    // GAP "Server craft execution": the inventory craft path must not accept
    // forge/campfire-area recipes (they need a station), tool-bound recipes,
    // zero-ingredient material_based recipes, or wildcard forge scrap stubs
    // that would mint scrap from nothing.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const world_dir = try test_tmp.rootOf(&tmp);
    const g = try Game.create(std.testing.allocator, world_dir, 0);
    defer g.destroy();
    const base = assets_recipes.RecipeDef{};
    try std.testing.expect(generalCraftAllowed(g, base));
    try std.testing.expect(!generalCraftAllowed(g, .{ .craft_area = "forge" }));
    try std.testing.expect(!generalCraftAllowed(g, .{ .craft_tool = "toolForgeHammer" }));
    try std.testing.expect(!generalCraftAllowed(g, .{ .material_based = true }));
    try std.testing.expect(!generalCraftAllowed(g, .{ .wildcard_forge_category = true }));
    // Sandbox `BackpackCrafting`: only Enabled (1) leaves the backpack path.
    g.backpack_crafting = 1;
    try std.testing.expect(generalCraftAllowed(g, base));
    g.backpack_crafting = 0;
    try std.testing.expect(!generalCraftAllowed(g, base));
    g.backpack_crafting = 3;
    try std.testing.expect(!generalCraftAllowed(g, base));
    // BasicsOnly (2) keeps a `Limited`-group output craftable and refuses the
    // rest (`ItemClass.IsLimited` IL_047F-0496).
    const idefs = [_]assets_items.ItemDef{
        .{ .id = 1400, .name = "limitedGizmo", .groups = "limited" },
        .{ .id = 1401, .name = "plainGizmo" },
        .{ .id = 1402, .name = "lowerGizmo", .groups = "LIMITED" },
    };
    g.items = .{ .defs = &idefs, .source = .builtin };
    const bdefs = [_]assets_blocks.BlockDef{
        .{ .id = 1500, .name = "limitedBlock", .groups = "limited" },
        .{ .id = 1501, .name = "plainBlock" },
    };
    g.blocks.deinit();
    g.blocks = .{ .defs = &bdefs, .source = .builtin };
    g.backpack_crafting = 2;
    try std.testing.expect(generalCraftAllowed(g, .{ .name = "limitedGizmo" }));
    // A block output uses Block.GroupNames (IL_005F-0070).
    try std.testing.expect(generalCraftAllowed(g, .{ .name = "limitedBlock" }));
    try std.testing.expect(!generalCraftAllowed(g, .{ .name = "plainBlock" }));
    try std.testing.expect(!generalCraftAllowed(g, .{ .name = "plainGizmo" }));
    g.backpack_crafting = 1;
    try std.testing.expect(generalCraftAllowed(g, .{ .name = "plainGizmo" }));
    // WorkbenchOnly (3) keeps an `isworkbench`-tagged recipe and refuses the rest.
    g.backpack_crafting = 3;
    try std.testing.expect(generalCraftAllowed(g, .{ .name = "plainGizmo", .tags = "isworkbench" }));
    try std.testing.expect(!generalCraftAllowed(g, .{ .name = "plainGizmo" }));
    // BasicsOnly matches the group case-insensitively (IL_0082-008C).
    g.backpack_crafting = 2;
    try std.testing.expect(generalCraftAllowed(g, .{ .name = "lowerGizmo" }));
}

test "getScrapableRecipe and tryScrap follow RE weight/category rules" {
    // Injected tables: input metal item (weight 5) scraps to unit_iron (weight 1)
    // when forge_category matches; no_scrapping and overweight output reject.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const world_dir = try test_tmp.rootOf(&tmp);
    const g = try Game.create(std.testing.allocator, world_dir, 0);
    defer {
        g.deinit();
        std.testing.allocator.destroy(g);
    }

    const scrap_in_id: u16 = 100;
    const scrap_out_id: u16 = 101;
    const heavy_out_id: u16 = 102;
    const noscrap_id: u16 = 103;
    const item_defs = [_]assets_items.ItemDef{
        .{ .id = 0, .name = "none", .stack = 0 },
        .{ .id = scrap_in_id, .name = "scrapInput", .stack = 64, .weight = 5, .material = "Mmetal" },
        .{ .id = scrap_out_id, .name = "unit_iron", .stack = 60000, .weight = 1, .material = "Mmetal" },
        .{ .id = heavy_out_id, .name = "unitHeavy", .stack = 64, .weight = 20, .material = "Mmetal" },
        .{ .id = noscrap_id, .name = "noScrapItem", .stack = 64, .weight = 5, .material = "Mmetal", .no_scrapping = true },
    };
    // Drop Game.create catalogs before injecting fixtures (else their arenas leak).
    g.items.deinit();
    g.items = .{ .defs = &item_defs, .source = .xml };
    g.recipes.deinit();

    const recipe_iron = assets_recipes.RecipeDef{
        .name = "unit_iron",
        .count = 1,
        .wildcard_forge_category = true,
    };
    const recipe_heavy = assets_recipes.RecipeDef{
        .name = "unitHeavy",
        .count = 1,
        .wildcard_forge_category = true,
    };
    // First matching recipe wins; iron before heavy so overweight is never chosen when iron fits.
    const recipe_defs = [_]assets_recipes.RecipeDef{ recipe_iron, recipe_heavy };
    const heavy_only = [_]assets_recipes.RecipeDef{recipe_heavy};
    g.recipes = .{ .defs = &recipe_defs, .source = .xml };

    g.maxdamage.deinit();
    const arena_holder = try std.testing.allocator.create(std.heap.ArenaAllocator);
    arena_holder.* = .init(std.testing.allocator);
    g.maxdamage = .{ .arena_ptr = arena_holder };
    const a = arena_holder.allocator();
    try g.maxdamage.material_forge_category.put(a, try a.dupe(u8, "Mmetal"), try a.dupe(u8, "iron"));

    // Match: weight 5 >= output 1, same forge category, different type.
    try std.testing.expect(getScrapableRecipe(g, scrap_in_id, 1) != null);
    try std.testing.expectEqualStrings("unit_iron", getScrapableRecipe(g, scrap_in_id, 1).?.name);

    // NoScrapping rejects.
    try std.testing.expect(getScrapableRecipe(g, noscrap_id, 1) == null);

    // Overweight gate: only heavy recipe present, output weight 20 > item 5.
    g.recipes = .{ .defs = &heavy_only, .source = .xml };
    try std.testing.expect(getScrapableRecipe(g, scrap_in_id, 1) == null);
    // Enough count clears the weight gate (5*4=20).
    try std.testing.expect(getScrapableRecipe(g, scrap_in_id, 4) != null);
    g.recipes = .{ .defs = &recipe_defs, .source = .xml };

    const peer: usize = 0;
    _ = g.sim.spawnPlayer(0, 70, 0, peer);
    const ps = g.sim.playerByPeer(peer).?;
    g.sim.inventory[ps].slots[0] = .{ .item_id = scrap_in_id, .count = 2 };

    try std.testing.expect(tryScrap(g, peer, 0, 1));
    try std.testing.expectEqual(@as(u16, 1), g.sim.inventory[ps].slots[0].count);
    // Yield is recipe.count (weight gate only selects the recipe).
    try std.testing.expectEqual(@as(u32, 1), g.sim.inventory[ps].countItem(scrap_out_id));

    // no_scrapping item in bag rejects.
    g.sim.inventory[ps].slots[1] = .{ .item_id = noscrap_id, .count = 1 };
    try std.testing.expect(!tryScrap(g, peer, 1, 1));
    try std.testing.expectEqual(@as(u16, 1), g.sim.inventory[ps].slots[1].count);
}

pub fn appendUnlockedRecipes(self: *const Game, slot: usize, out: [][]const u8) usize {
    const SlotCtx = struct {
        var peer: usize = 0;
        var game: ?*const Game = null;
        fn level(name: []const u8) u8 {
            const g = game orelse return 0;
            return g.skillLevelOf(peer, name);
        }
    };
    SlotCtx.peer = slot;
    SlotCtx.game = self;
    return self.recipes.appendUnlockedFor(out, &self.progression_table, SlotCtx.level);
}

/// `AIDirector.GetActivityWorldTimeDelay()` (IL=16): the world-time window
/// between activity passes, `clamp(TimeOfDayIncPerSec / 6, 0.2, 5) * 1000`
/// (aidirector.md:38-40). A working workstation reports at most once per
/// window.
pub fn activityWorldTimeDelayBits(self: *const Game) u64 {
    const inc = self.sim.director.clock.time_of_day_inc_per_sec;
    const scaled = @as(f32, @floatFromInt(inc)) / 6.0;
    const clamped = std.math.clamp(if (scaled > 0) scaled else 1.0, 0.2, 5.0);
    return @intFromFloat(clamped * 1000.0);
}

/// `TEFeatureDoor.UpdateTick` (IL=28): a server-only pass that closes a door
/// once `autoCloseAtTickTime` passes, re-stamping the block meta and telling
/// nearby clients with the same `NetPackageSetBlock` a client edit would get.
pub fn tickDoorTimers(self: *Game) void {
    for (self.doors.items[0..], self.doors.used[0..]) |*door, used| {
        if (!used or door.close_at == 0) continue;
        if (self.tick_n < door.close_at) continue;
        door.close_at = 0;
        const raw = self.world.rawWorld(door.x, door.y, door.z) catch continue;
        const id: u16 = @intCast(raw & 0xffff);
        if (id != door.block_id) continue;
        const meta = packages.blockMeta(raw);
        if ((meta & packages.block_meta_on) == 0) continue; // already shut
        const closed_raw = packages.withBlockMeta(raw, meta & ~packages.block_meta_on);
        self.world.setBlockRawWorld(door.x, door.y, door.z, closed_raw) catch continue;
        self.setBlockRaw(door.x, door.y, door.z, closed_raw);
        var buf: [96]u8 = undefined;
        if (packages.buildSetBlockBodyRaw(&buf, door.x, door.y, door.z, closed_raw, 0, -1, -1)) |body| {
            self.broadcastNear(
                "NetPackageSetBlock",
                body,
                @floatFromInt(door.x),
                @floatFromInt(door.z),
                self.interest_range,
            ) catch {};
        } else |_| {}
    }
}

/// Collector producers: `TileEntityCollector.HandleUpdate` (IL=120) folds the
/// elapsed world time into each output type's conversion budget and places the
/// `OutputItem` when the budget covers the fill time, with
/// `isDisabled = isBlocked || outOfFuel || isUnderwater || isFull` gating it
/// (tile-entities-power.md section 4.6). The dew collector needs no fuel
/// (`Fuel` empty), so the unfuelled path runs here; fuel/catalyst rows and the
/// converter counts are recorded residuals.
pub fn tickCollectors(self: *Game) void {
    const now = self.sim.director.clock.worldTimeBits();
    // Sandbox scaling: `DewCollectorInput` gates the collector off at 0,
    // `DewCollectorTime` scales the conversion budget and `DewCollectorOutput`
    // the produced count (sandbox_data ids 105-107, all defaulting to 1).
    var sandbox_buf: [512]sandbox.Group = undefined;
    const sandbox_groups = sandbox_buf[0..sandbox.decode(self.sandbox_code, &sandbox_buf)];
    const dew_on = game_tick.sandboxFloat(sandbox_groups, "DewCollectorInput") > 0;
    const apiary_on = game_tick.sandboxFloat(sandbox_groups, "ApiaryInput") > 0;
    const coop_on = game_tick.sandboxFloat(sandbox_groups, "ChickenCoopInput") > 0;
    // Each collector TYPE has its own time/output picker (sandbox ids 105-110
    // and 152-154, all defaulting to 1): `ApiaryTime`/`ApiaryOutput` for the
    // apiary and `ChickenCoopTime`/`ChickenCoopOutput` for the coop, so scaling
    // one type must not scale the others.
    const dew_time = game_tick.sandboxFloat(sandbox_groups, "DewCollectorTime");
    const dew_out = game_tick.sandboxFloat(sandbox_groups, "DewCollectorOutput");
    const apiary_time = game_tick.sandboxFloat(sandbox_groups, "ApiaryTime");
    const apiary_out = game_tick.sandboxFloat(sandbox_groups, "ApiaryOutput");
    const coop_time = game_tick.sandboxFloat(sandbox_groups, "ChickenCoopTime");
    const coop_out = game_tick.sandboxFloat(sandbox_groups, "ChickenCoopOutput");
    // Ownership of the send: this pass produces and `broadcastDirtyCollectors`
    // (same tick, after it) ships what changed, so a client watches the water
    // appear without waiting for its next chunk stream.

    for (self.collectors.items[0..], self.collectors.used[0..]) |*c, used| {
        if (!used) continue;
        const def = self.blocks.byId(c.block_id) orelse continue;
        if (!def.collector) continue;
        // Stock's `isDisabled` checks the type's sandbox input gate:
        // `DewCollectorInput`/`ApiaryInput`/`ChickenCoopInput` at 0 turn the
        // whole collector off (BlockCollector.il IL_001D-0047).
        const type_on, const time_scale, const out_scale = switch (def.collector_type) {
            1 => .{ apiary_on, apiary_time, apiary_out },
            2 => .{ coop_on, coop_time, coop_out },
            0 => .{ dew_on, dew_time, dew_out },
            // `BlockCollector`'s switch default (IL_0009-001B for the gate and
            // IL_000A-001C for the scale) leaves an out-of-range type enabled
            // and unscaled, so a modded type must not inherit the dew pickers.
            else => .{ true, 1.0, 1.0 },
        };
        if (!type_on) continue;
        // `lastWorldTimes[name]` is stamped whenever the update runs, so time
        // spent blocked or full is not banked (stock's `resetTimeValues`).
        if (c.last_world == 0) {
            c.last_world = now;
            continue;
        }
        // `modsChanged` maps each mod slot's `ModTypes` entry to the flags
        // positionally (IL_006C-007B), so only the slot the block assigns the
        // effect to counts.
        const has_mod_speed = collectorModFlag(self, def.collector_mod_types, c, .speed);
        const has_mod_count = collectorModFlag(self, def.collector_mod_types, c, .count);
        // `HasModConvert` swaps the produced item for the row's
        // `OutputItemModded` (IL_0019-0044) and `HasModCost` divides the fuel
        // draw by `DiscountedFuelDivisor` (`fuelCost` IL=26).
        const has_mod_convert = collectorModFlag(self, def.collector_mod_types, c, .convert);
        const has_mod_cost = collectorModFlag(self, def.collector_mod_types, c, .cost);
        // `productionEnabled`: any output not disabled. The edges start and stop
        // the running sound (`HandleUpdate` IL_00E3-012E).
        const enabled = !collectorBlocked(self, c.x, c.y, c.z) and !c.isFull() and (!c.out_of_fuel);
        if (enabled and !c.running) {
            if (def.collector_activate_sound.len > 0) {
                replicate_te.broadcastCollectorSound(self, c.x, c.y, c.z, def.collector_activate_sound, true);
            }
            if (def.collector_running_sound.len > 0) {
                replicate_te.broadcastCollectorSound(self, c.x, c.y, c.z, def.collector_running_sound, true);
                c.sound_started = true;
            }
        } else if (!enabled and c.running and c.sound_started) {
            if (def.collector_running_sound.len > 0) {
                replicate_te.broadcastCollectorSound(self, c.x, c.y, c.z, def.collector_running_sound, false);
            }
            c.sound_started = false;
        }
        c.running = enabled;
        const elapsed: f32 = @as(f32, @floatFromInt(now - c.last_world)) * time_scale;
        c.last_world = now;
        if (c.isFull()) continue;
        if (collectorBlocked(self, c.x, c.y, c.z)) continue;
        var rows: [assets_blocks.max_collector_outputs]assets_blocks.CollectorOutputRow = undefined;
        const rn = assets_blocks.parseCollectorOutputs(def.collector_outputs, &rows);
        if (rn == 0) continue;
        const row = rows[0];
        if (row.output_item.len == 0) continue;
        // Fuel-costed output (`BlockCollector.getFuelCount` IL=30 sums the fuel
        // slots holding an item the row's `FuelType` names): without enough fuel
        // the output is disabled, which is stock's `outOfFuel` leg, and a
        // production consumes `FuelCost` units.
        var fuel_rows: [assets_blocks.max_collector_fuel_types]assets_blocks.CollectorFuelRow = undefined;
        const fuel_n = assets_blocks.parseCollectorFuelTypes(def.collector_fuel_types, &fuel_rows);
        var fuel_cost: u16 = 0;
        var fuel_items: []const u8 = "";
        if (row.fuel.len > 0) {
            var matched: ?assets_blocks.CollectorFuelRow = null;
            for (fuel_rows[0..fuel_n]) |fr| {
                if (std.mem.eql(u8, fr.name, row.fuel)) matched = fr;
            }
            const ft = matched orelse {
                c.out_of_fuel = true;
                continue;
            };
            fuel_items = ft.items;
            // `fuelCost` IL=26: the base `FuelCost`, plus
            // `AdditionalFuelCost * (itemsToCreate - 1)`, divided by
            // `DiscountedFuelDivisor` when a Cost mod is installed. The batch is
            // one here (the count is computed below), so the additional term is
            // applied at burn time; the divisor is a plain factor.
            const divisor: i32 = if (has_mod_cost and row.discounted_fuel_divisor > 0) row.discounted_fuel_divisor else 1;
            fuel_cost = @intCast(@max(@divTrunc(@max(row.fuel_cost, 1), divisor), 1));
            if (collectorFuelCount(self, c, fuel_items) < fuel_cost) {
                c.out_of_fuel = true;
                continue;
            }
            c.out_of_fuel = false;
        }
        if (!c.fill_started) {
            c.fill_started = true;
            c.fill_left = c.drawFillTime(row.min_convert_time, row.max_convert_time);
        }
        // `HasModConvert` produces the row's modded output; a row that declares
        // none keeps the base item (fail closed, never an invented id).
        const output_name = if (has_mod_convert and row.output_item_modded.len > 0) row.output_item_modded else row.output_item;
        const item = self.items.byName(output_name) orelse continue;
        const type_id: i32 = item.id;
        if (type_id == 0) continue;
        // `getCurrentConvertCount` (IL=52): the batch starts at the catalyst
        // count, and with `UsesCatalyst` (CatalystTypes non-empty, IL=6) and a
        // positive `CatalystMultiplier[output]` it becomes count * multiplier;
        // otherwise one. A `CatalystRequirements[output]` the slots do not meet
        // leaves the raw catalyst count, so a required catalyst is a gate.
        const catalyst_count = collectorCatalystCount(self, c, def.collector_catalyst_types);
        const req: u16 = @intCast(@max(assets_blocks.collectorTableValue(def.collector_catalyst_requirements, row.name) orelse 0, 0));
        var convert_count: u16 = catalyst_count;
        if (catalyst_count >= req) {
            const mult = assets_blocks.collectorTableValue(def.collector_catalyst_multiplier, row.name) orelse 1;
            if (def.collector_catalyst_types.len > 0 and mult > 0) {
                convert_count = catalyst_count * @as(u16, @intCast(mult));
            } else {
                // `getCurrentConvertCount`'s else branch: `HasModCount ?
                // ModdedConvertCountMultiplier : 1`.
                convert_count = if (has_mod_count and row.modded_convert_count_multiplier > 0)
                    @intCast(row.modded_convert_count_multiplier)
                else
                    1;
            }
        }
        const out_count: u16 = @intFromFloat(@max(@as(f32, @floatFromInt(@max(convert_count, 1))) * out_scale, 1));
        // `getCurrentConvertSpeed` (IL=9): an installed converter mod scales the
        // budget by `ModdedConvertSpeedMultiplier`, else 1.
        const speed_mult: f32 = if (has_mod_speed and row.modded_convert_speed_multiplier > 0)
            @floatFromInt(row.modded_convert_speed_multiplier)
        else
            1;
        if (convert_count == 0) {
            // Required catalyst missing: stock's convert count is 0, so the
            // budget still runs but nothing is produced.
            c.fill_left -= elapsed * speed_mult;
            if (c.fill_left <= 0) c.fill_left = c.drawFillTime(row.min_convert_time, row.max_convert_time);
            continue;
        }
        c.fill_left -= elapsed * speed_mult;
        if (c.fill_left > 0) continue;
        var guard: u32 = 0;
        while (c.fill_left <= 0 and guard < 8) : (guard += 1) {
            const slot = c.firstFree() orelse break;
            slot.type_id = type_id;
            slot.count = out_count;
            slot.quality = 0;
            c.dirty = true;
            if (fuel_cost > 0) {
                // The additional-fuel term scales with the batch size
                // (`getAdditionalFuelCost(output) * (itemsToCreate - 1)`).
                const extra: u16 = if (row.additional_fuel_cost > 0 and out_count > 1)
                    @intCast(@min(row.additional_fuel_cost * (@as(i32, out_count) - 1), 65535))
                else
                    0;
                collectorBurnFuel(self, c, fuel_items, fuel_cost +| extra);
            }
            c.fill_left += c.drawFillTime(row.min_convert_time, row.max_convert_time);
            if (c.fill_left <= 0) c.fill_left = 1;
        }
    }
}

/// `HasModSpeed`/`HasModCount` for one effect: a non-empty mod slot whose
/// positionally mapped `ModTypes` entry names that effect. A block that declares
/// no `ModTypes` leaves the flags clear, which is what stock's own per-slot
/// lookup ends up doing for a block with no mapping.
fn collectorModFlag(
    self: *Game,
    types_csv: []const u8,
    c: *const collectors_mod.Collector,
    want: assets_blocks.CollectorModEffect,
) bool {
    _ = self;
    if (types_csv.len == 0) return false;
    for (c.mods, 0..) |sl, i| {
        if (sl.type_id == 0 or sl.count == 0) continue;
        const eff = assets_blocks.collectorModEffect(types_csv, i) orelse continue;
        if (eff == want) return true;
    }
    return false;
}

/// `TileEntityCollector.getCatalystCount` (IL=57): non-empty catalyst slots
/// whose item the block's `CatalystTypes` names. Catalysts are a requirement,
/// not fuel: nothing drains them.
fn collectorCatalystCount(self: *Game, c: *const collectors_mod.Collector, types_csv: []const u8) u16 {
    var n: u16 = 0;
    for (c.catalyst) |sl| {
        if (sl.type_id == 0 or sl.count == 0) continue;
        const item = self.items.byId(@intCast(sl.type_id)) orelse continue;
        if (assets_blocks.collectorCatalystAccepts(types_csv, item.name)) n += 1;
    }
    return n;
}

/// `BlockCollector.getFuelCount` (IL=30): how many units of a fuel class the
/// fuel slots hold (each slot's stack count when its item is in the class).
fn collectorFuelCount(self: *Game, c: *const collectors_mod.Collector, items: []const u8) u32 {
    var n: u32 = 0;
    for (c.fuel) |sl| {
        if (sl.type_id == 0 or sl.count == 0) continue;
        const item = self.items.byId(@intCast(sl.type_id)) orelse continue;
        if (assets_blocks.collectorFuelAccepts(items, item.name)) n += sl.count;
    }
    return n;
}

/// `BlockCollector.removeFuel` (IL=67): drain `cost` units from the fuel slots,
/// skipping stacks the class does not name.
fn collectorBurnFuel(self: *Game, c: *collectors_mod.Collector, items: []const u8, cost: u16) void {
    var left: u16 = cost;
    for (&c.fuel) |*sl| {
        if (left == 0) break;
        if (sl.type_id == 0 or sl.count == 0) continue;
        const item = self.items.byId(@intCast(sl.type_id)) orelse continue;
        if (!assets_blocks.collectorFuelAccepts(items, item.name)) continue;
        const take = @min(sl.count, left);
        sl.count -= take;
        left -= take;
        if (sl.count == 0) sl.* = .{};
    }
    c.dirty = true;
}

/// Stock `isBlocked`: a solid block over the collector stops it collecting (dew
/// collectors do not work indoors). Water in that cell is stock's
/// `IsUnderwater` leg.
fn collectorBlocked(self: *Game, x: i32, y: i32, z: i32) bool {
    const above = self.world.rawWorld(x, y + 1, z) catch return false;
    if (above == 0) return false;
    const id: u16 = @intCast(above & 0xffff);
    if (id == self.world.terrain_ids.water) return true;
    // Air does not block; anything else in the cell above does (stock's
    // `isBlocked` probe reads the block's solid/`IsTerrain` flags).
    return id != self.world.terrain_ids.air;
}

test "a learnable recipe needs its unlock cvar" {
    // `Recipe.IsUnlocked` IL_0009-003C through `Recipe.CanCraft` IL=128.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const world_dir = try test_tmp.rootOf(&tmp);
    const g = try Game.create(std.testing.allocator, world_dir, 0);
    defer g.destroy();
    const learnable = assets_recipes.RecipeDef{ .name = "forgeIron", .tags = "learnable" };
    const plain = assets_recipes.RecipeDef{ .name = "woodClub", .tags = "" };
    try std.testing.expect(!craftUnlocked(g, 0, learnable));
    try std.testing.expect(craftUnlocked(g, 0, plain));
    _ = g.clients[0].cvars.apply("forgeIron", .set, 1);
    try std.testing.expect(craftUnlocked(g, 0, learnable));
    // CraftingProgression off unlocks everything (IL_0000-0008).
    var buf: [4]u8 = undefined;
    buf[0] = 'A';
    buf[1] = @intCast('A' + (96 / 26));
    buf[2] = @intCast('A' + (96 % 26));
    buf[3] = @intCast('A' + 0);
    g.sandbox_code = buf[0..4];
    g.tick_n += 1;
    _ = g.clients[0].cvars.remove("forgeIron");
    try std.testing.expect(craftUnlocked(g, 0, learnable));
}

test "crafting tier is a flat 6 without crafting progression" {
    // `Recipe.GetCraftingTier` IL_0000-0008.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const world_dir = try test_tmp.rootOf(&tmp);
    const g = try Game.create(std.testing.allocator, world_dir, 0);
    defer g.destroy();
    const r = assets_recipes.RecipeDef{ .name = "tierProbe", .count = 1 };
    // A ceiling other than 6 makes the assertion decisive: stock's flat 6 is not
    // the item table's value.
    g.items.max_quality_tier = 3;
    // CraftingProgression (sandbox id 96) off: group-kind byte, then the
    // option id and the No index.
    var buf: [4]u8 = undefined;
    buf[0] = 'A';
    buf[1] = @intCast('A' + (96 / 26));
    buf[2] = @intCast('A' + (96 % 26));
    buf[3] = @intCast('A' + 0);
    g.sandbox_code = buf[0..4];
    g.tick_n += 1;
    try std.testing.expectEqual(@as(u8, 6), craftingTierFor(g, 0, r));
}

test "crafting output folds the passive and the sandbox scale" {
    // `XUiM_Recipes.GetRecipeCraftOutputCount` IL=35: output =
    // trunc(GetValue(92, base recipe.count) * CraftingOutputModifier), floored
    // at 1, with `sandboxignore` recipes ignoring the modifier.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const world_dir = try test_tmp.rootOf(&tmp);
    const g = try Game.create(std.testing.allocator, world_dir, 0);
    defer g.destroy();
    const plain = assets_recipes.RecipeDef{ .name = "plainGizmo", .count = 2 };
    try std.testing.expectEqual(@as(u16, 2), craftingOutputFor(g, 0, plain));
    g.crafting_output = 2.0;
    g.tick_n += 1; // the sandbox scales refresh on a tick boundary
    try std.testing.expectEqual(@as(u16, 4), craftingOutputFor(g, 0, plain));
    // sandboxignore keeps the authored count.
    const ignored = assets_recipes.RecipeDef{ .name = "ignoredGizmo", .count = 2, .tags = "sandboxIgnore" };
    try std.testing.expectEqual(@as(u16, 2), craftingOutputFor(g, 0, ignored));
    // 0 modifier floors at one item (the IL's max(1, …)).
    g.crafting_output = 0;
    g.tick_n += 1;
    try std.testing.expectEqual(@as(u16, 1), craftingOutputFor(g, 0, plain));
}
