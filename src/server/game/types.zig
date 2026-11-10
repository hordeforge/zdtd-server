//! Game-owned types extracted from game.zig: InitOptions, defaults, LandClaim, Client.
//! Canonical definitions live here; game.zig re-exports them so existing
//! `game.X` call sites keep working. The two exceptions are noted inline: the
//! streamed-chunk cap comes from zdtd_config and the chat length from c2s_text,
//! because the module that enforces the limit owns the value.

const std = @import("std");
const ln_peer = @import("../../litenet/peer.zig");
const ecs = @import("../../ecs/root.zig");
const cvars = @import("../../assets/cvars.zig");
const assets_progression = @import("../../assets/progression.zig");
const bot_mod = @import("bot.zig");
const guard_policy = @import("../guard_policy.zig");
const server_config = @import("../config.zig");
const zdtd_config = @import("../zdtd_config.zig");
const c2s_text = @import("../c2s_text.zig");
const movement = @import("../movement.zig");
const plugin_mod = @import("../../plugin/root.zig");
const packages = @import("../../wire/packages.zig");
const platform_user = packages.platform_user;
const ln_server = @import("../../litenet/server.zig");
const interest = @import("../../ecs/interest.zig");

pub const max_clients = ln_server.max_peers;
/// Per-entity observer set: one bit per client slot, so replication interest is
/// a single word instead of a sweep over the whole client table.
pub const ObsMask = interest.ObserverMask(max_clients);

pub fn bitOf(ci: usize) ObsMask {
    return @as(ObsMask, 1) << @intCast(ci);
}

/// Owner bit for a sim player's peer slot; 0 when the entity has no live peer
/// (`Client.slot` equals its index, so peer slot and bit index are the same).
pub fn bitOfPeerSlot(peer_slot: i32) ObsMask {
    if (peer_slot < 0 or peer_slot >= max_clients) return 0;
    return bitOf(@intCast(peer_slot));
}

pub const AuthorityMode = server_config.AuthorityMode;

/// Game embeds the claim table on the heap; 1024 covers a long-lived server
/// (GAP 12: 256 silently dropped the 257th claim on register).
pub const max_land_claims: usize = 1024;

/// Dropped bags tracked per player. Stock's PersistentPlayerData keeps three
/// and evicts the oldest on a fourth (AddDroppedBackpack IL=69, RE
/// save-region.md), which is what the client's marker list expects.
pub const max_tracked_backpacks: usize = 3;

/// Default trader AvailableMoney display value. Stock AvailableMoney is a
/// per-day dukes pool that regenerates and is spent on player sells; zdtd has
/// no trader economy, so trade() credits the player wallet directly. Bucket B:
/// overridable via zdtd.toml [sim] trader_wallet_dukes (default matches the
/// prior fixed value).
pub const default_trader_wallet_dukes: i32 = 5000;

/// Per-chunk storage/prefab TE scan caps (zdtd.toml [sim] te_scan_*). Bucket B
/// engineering budgets: a 65536-cell block walk and the prefab TE list are
/// bounded so one chunk fill cannot stall the 50 ms tick.
pub const default_te_scan_block_cap: u32 = 32;
pub const default_te_scan_te_cap: u32 = 48;

/// Workstation craft budgets (zdtd.toml [sim] workstation_*). Bucket B
/// anti-abuse caps: a client TE write must not burst a whole queue or a huge
/// CraftingTimeLeft backlog in one tick.
pub const default_workstation_crafts_per_tick: u16 = 64;
pub const default_workstation_craft_backlog: f32 = 60;

/// Periodic apm snapshot dump period in ticks (zdtd.toml [apm] dump_every_s,
/// default 60 s at 20 TPS). Bucket B: docs/APM.md documents the dump.
const protocol = @import("../../protocol.zig");

pub const default_apm_report_period_ticks: u64 = protocol.ticks_per_second * 60;

// Compile-time array bound for Client.streamed. The cap is the config clamp
// (zdtd_config sanitizes max_streamed_chunks against it), so there is one
// definition and the bound cannot drift from what config accepts.
pub const max_streamed_chunks_cap: usize = zdtd_config.max_streamed_chunks_cap;

/// Default stream/authority values (also InitOptions / Game field defaults).
pub const default_max_streamed_chunks: usize = max_streamed_chunks_cap;
pub const default_chunk_stream_radius_min: i32 = 7;
pub const default_chunk_stream_radius_max: i32 = 12;
pub const default_chunk_adds_per_stream_tick: u32 = 8;

/// Decorations this client has received, tracked per 128-block deco chunk so a
/// streamed 16-block chunk ships its deco chunk's objects once (the client's
/// loadedDecos HashSet dedupes, but tracking avoids regenerating + resending
/// the same objects for each of the 64 member chunks).
pub const max_deco_chunks_cap: usize = 256;
/// In-game minimap: the MapChunkDatabase send window is a 17x17 chunk square
/// around the client's map middle (RE protocol-packages.md §3.3: dx,dz in
/// [-8..+8]).
pub const map_window_radius: i32 = 8;
pub const map_window_n: usize = 17 * 17;
pub const default_chunk_stream_period_ticks: u64 = 5;
pub const default_motion_replicate_period_ticks: u64 = 2;
/// PosAndRot heartbeat period when an entity has no dirty motion bit (paired
/// with motion_replicate_period_ticks; the effective interval is their LCM).
pub const default_pos_heartbeat_period_ticks: u64 = 5;

/// WorldTime (and weather) broadcast cadence, and vehicle position cadence
/// (zdtd.toml [stream] world_time_send_ticks / vehicle_pos_send_ticks).
pub const default_world_time_send_ticks: u64 = 20;
pub const default_vehicle_pos_send_ticks: u64 = 5;
pub const default_sleeper_tick_ticks: u64 = 10;
pub const default_turret_sync_ticks: u64 = 10;
pub const default_save_interval_ticks: u64 = 100;
/// Dirty chunks the periodic save may encode and write in one tick. A join
/// burst leaves hundreds dirty; writing them all at once stalls every peer for
/// seconds (APM `save_io` max 3.9 s), so the tick saves in slices and comes
/// back on the next tick while any remain. Shutdown and admin saves are
/// unbounded. Measured with four loadgen clients (ReleaseFast, 2400 ticks):
/// `save_io` max 333 ms at 32 per tick and 71 ms at 16, with identical p99 and
/// tick mean inside run-to-run noise; a 376-chunk burst drains in about 12 s
/// at the 10-tick continuation cadence.
pub const save_chunks_per_tick: usize = 16;
/// Ticks between chunk-drain continuations. The drain pass scans the chunk map
/// to find the dirty set, so a continuation that ran every tick would pay that
/// scan per tick while a burst drains; every few ticks still clears a few
/// hundred chunks per second.
pub const save_continue_interval_ticks: u64 = 10;
/// Store files the periodic save writes in one tick. Each store saves as
/// temp + fsync + rename, and the interval tick used to run all ~16 back to
/// back (APM `save_io` mean ~39 ms, fsync max ~9 ms each under load). The
/// pass spreads them `save_stores_per_tick` per tick; each file stays atomic,
/// and shutdown/admin saves are still unbounded.
pub const save_stores_per_tick: usize = 3;
pub const default_spawn_area_radius_max: i32 = 8;
pub const default_max_claimed_damage: i32 = 200;
/// Cap on a claimed sound's `volumeScale` (the client multiplies the clip's
/// sounds.xml `Noise::volume` by it, stock `Audio.Server::Play` -> `SignalAI`).
/// zdtd policy like the damage claim cap: a legit client sends ~1.
pub const default_max_claimed_noise_scale: f32 = 8;
pub const default_max_edit_range: f32 = 96;
pub const default_interest_range: f32 = 160;

/// Movement anti-cheat envelope (zdtd.toml [authority] max_horizontal_speed_mps).
/// zdtd policy, not stock data: no serverconfig property covers it, and the
/// right cap depends on which vehicles/buffs a server runs.
pub const default_max_horizontal_speed_mps: f32 = movement.max_horizontal_speed_mps;
/// Vertical envelope cap (zdtd.toml [authority] max_vertical_speed_mps):
/// rejects vertical teleports the horizontal-only clamp could not see.
pub const default_max_vertical_speed_mps: f32 = movement.max_vertical_speed_mps;

/// Max UTF-8 bytes in a player Global chat message. Canonical value lives with
/// the text trust boundary that enforces it (c2s_text).
pub const max_chat_msg_len: usize = c2s_text.max_chat_msg_len;

/// Anti-abuse rate limits (zdtd.toml [sim]): chat gap and inv/block token
/// bucket shape, plus the damage-accept gap and burst cap.
pub const default_min_chat_gap_ns: u64 = 200_000_000;
pub const default_inv_bucket_cap: u8 = 40;
pub const default_inv_refill_ns: u64 = 50_000_000; // +1 token / 50 ms
pub const default_block_bucket_cap: u8 = 30;
pub const default_block_refill_ns: u64 = 33_000_000; // +1 / ~33 ms
pub const default_min_damage_gap_ns: u64 = 80_000_000;
pub const default_damage_burst_max: u8 = 4;

/// Trader restock refill policy (zdtd.toml [sim] trader_restock_*): stackable
/// entries grow toward the cap by at most the refill per restock.
pub const default_trader_restock_cap: u16 = 50;
pub const default_trader_restock_refill: u16 = 10;

/// World::StormFrequency percent (stock GamePrefs.StormFreq default 100;
/// packages.GameStatsValues.storm_freq). 0 disables storms.
pub const default_storm_frequency: i32 = 100;
/// Default RX-silence reap window. Stock reaps peers on missed pings (1 s
/// interval, LiteNet DisconnectTimeout ~ 20 s); 3000 ms measured from the last
/// datagram of any kind was three missed pings and reaped real-internet peers
/// on a 3 s hiccup. 10000 ms tolerates a full stock disconnect window while
/// still reclaiming dead slots.
pub const default_peer_stale_ms: u64 = 10000;

/// Auth-state age cap (stock `MaxDurationInAuthState` = 10 s, network.md:810):
/// a peer that never echoes the challenge is reaped this long after the
/// challenge went out, even if it keeps the socket warm with junk. Separate
/// from the RX-silence reap, which skips pre-first-packet peers.
pub const default_auth_state_ms: u64 = 10000;

/// Join rate-limit gap per IP (zdtd.toml [authority] join_rate_limit_ms).
/// Stock paces connection attempts at ~500 ms/IP (asm.il ConnectionManager
/// flood gate); loopback is exempt so bots/tests share 127.0.0.1.
pub const default_join_rate_limit_ms: u64 = 500;

/// Max craft batch a client can request in one InvTx craft (zdtd.toml
/// [sim] craft_max_times). Stock RecipeQueueItem multipliers are server
/// governed; 20 bounds a single burst.
pub const default_craft_max_times: u16 = 20;

/// Container lock auto-release after this many ns, measured from the last
/// grant or keep-open refresh (zdtd.toml [authority] lock_stale_ms). Stock's
/// LockManager.Update (IL=128) force-unlocks a keepOpenTimes stamp older than
/// 10s, and the client refreshes it every 2.5s with NetPackageInventoryKeepOpen
/// while its window is open, so 10s is the silence window, not a lock lifetime.
pub const default_lock_stale_ns: u64 = 10_000_000_000; // 10s
pub const default_deco_objects_per_join: usize = 8192;

/// Reliable-window retry pacing - see game_net.zig for the policy comment.
/// Kept here so InitOptions / Game defaults and the tuning docs cite one place.
pub const window_fast_attempts: u32 = 16;
pub const window_retry_sleep_ns: u64 = 1_000_000;
pub const window_retry_budget_ns: u64 = 16_000_000;
/// Bounded well under ADR 0012's 50ms tick budget headroom: sendGameCritical
/// runs on the single tick thread (join SM), so this is a worst-case
/// server-wide freeze, not just a slow join. Was 3s (60 ticks) - a stuck
/// peer's join could stall every other player - then 250ms, which a live
/// concurrent loadgen join against the full-stock catalogs (deflated
/// blocks.xml ~0.5-1 MB = ~274 fragments vs the 64-slot window, 42 config
/// rows sharing one deadline) exhausted: 'config file items send failed:
/// WindowFull' and the join died at LoginAnswered. 1s is the middle: 4x the
/// room for the full-stock bundle, worst-case freeze bounded to 20 ticks.
pub const critical_retry_budget_ns: u64 = 1_000_000_000;
pub const default_view_radius: i32 = 7;
pub const default_max_players: u16 = 8;

/// Scratch for serialize-once framed packets (PosAndRot ~40 B body + frame hdr).
pub const replicate_frame_cap: usize = 256;

/// Speeds body offset inside body_buf during zombie motion encode.
pub const speeds_body_off: usize = 64;

/// AliveFlags body offset (after speeds).
pub const flags_body_off: usize = 96;

/// TurretSync body offset, past the speeds and flags bodies so a sync built
/// later in the spread loop cannot clobber the flags frame the loop still
/// holds. The body carries an ItemValue when the deployed turret has an item,
/// so it needs more room than the flag bodies.
pub const turret_sync_body_off: usize = 192;
pub const turret_sync_body_cap: usize = 96;

pub const LandClaim = struct {
    x: i32,
    y: i32,
    z: i32,
    owner_entity: i32,
    owner_online: bool = true,
    /// In-game day the owner was last seen online (expiry base when offline).
    owner_seen_day: u32 = 0,
    /// Stable owner key for persistence: the login name (entity ids are
    /// reassigned across restarts). Empty when the claim predates the field.
    owner_name: [32]u8 = @splat(0),
    owner_name_len: u8 = 0,
    /// `TEFeatureLandClaim.showBounds`: the claim block's bounds-helper toggle
    /// (`Write` IL=381 emits the version only on the persistent stream, so the
    /// client body is this one byte).
    show_bounds: bool = false,
};

pub const InitOptions = struct {
    /// The effective server config (loaded file or struct defaults) the Game
    /// owns so late readers (the getoptions dump) reach it through the owning
    /// instance instead of a process global (paper: shared mutable state
    /// belongs to the context).
    effective_config: @import("../config.zig").Config = .{},

    map_dir: ?[]const u8 = null,
    game_dir: ?[]const u8 = null,
    config_dir: ?[]const u8 = null,
    /// Xpath patch dirs (filename order). Applied after base Data/Config load.
    config_overrides: []const []const u8 = &.{},
    /// Stock mods root (XML/assetbundle modlets, PRD R1). Default:
    /// `<game_dir>/Mods`. Mod patches apply before config_overrides.
    mods_dir: ?[]const u8 = null,
    quests_path: ?[]const u8 = null,
    /// Stock serveradmin.xml (admins/whitelist/blacklist) to merge into the
    /// operator lists at startup; null = no file (zdtd list files only).
    serveradmin_path: ?[]const u8 = null,
    /// `[quests]` policy (ADR 0021): objective-kind spec + kill-count / goto /
    /// stay defaults, merged from mode pack < zdtd.toml by main.zig. Loaded
    /// into the quest catalog at init; `{}` = builtin stock values.
    quest_policy: @import("../../ecs/quest.zig").QuestPolicy = .{},
    /// `[bots]` host policy (ADR 0026), merged from mode pack < zdtd.toml;
    /// `{}` = historic defaults.
    bot_config: @import("bot.zig").BotHostConfig = .{},
    view_radius: i32 = default_view_radius,
    /// `ServerMaxAllowedViewDistance` (GamePrefs 190): the ceiling on a joining
    /// client's requested chunk view, stock-clamped into 4..12.
    server_max_view_distance: i32 = 12,
    /// `ServerLoginConfirmationText` (GameInfoString 11) and `ServerVisibility`
    /// (GameInfoInt 43) for the TCP server-info string.
    server_login_confirmation_text: []const u8 = "",
    /// See `Game.hide_command_execution_log`.
    hide_command_execution_log: u8 = 0,
    /// See `Game.persistent_player_profiles`.
    persistent_player_profiles: bool = true,
    /// See `Game.server_max_world_transfer_speed_kibs`.
    server_max_world_transfer_speed_kibs: i32 = 0,
    server_visibility: u8 = 0,
    admin_port: u16 = 0,
    /// TelnetPassword. Empty keeps the console on loopback with no login prompt;
    /// non-empty enables the stock login and the INADDR_ANY bind.
    telnet_password: []const u8 = "",
    telnet_failed_login_limit: u8 = 10,
    /// TelnetFailedLoginsBlocktime (minutes). 0 = close session only, no lockout window.
    telnet_failed_logins_blocktime: u16 = 10,
    /// GameWorld, shown in the telnet greeting block.
    game_world: []const u8 = "Navezgane",
    /// Stock sandbox code echoed into GameStats(71) so clients decode the
    /// server's sandbox gates (TemperatureSurvival, StormFreq, ...) instead of
    /// their own defaults (RE sandbox-options §8). Empty = client default.
    sandbox_code: []const u8 = "",
    sandbox_preset: []const u8 = "",
    /// Operator web UI (docs/WEBUI.md). 0 = disabled. Requires webui_secret.
    webui_port: u16 = 0,
    webui_bind: []const u8 = "127.0.0.1",
    webui_secret: []const u8 = "",
    /// MCP transport (ADR 0031, docs/rfc/0002-mcp-server-design.md). 0 = disabled. Default
    /// bind is loopback; token empty = loopback only, no token.
    mcp_port: u16 = 0,
    mcp_bind: []const u8 = "127.0.0.1",
    mcp_token: []const u8 = "",
    /// Comma-separated SimCommand verb prefixes the MCP `admin_command` tool
    /// may trigger (served to the guest as `mcp.allowlist`; empty = deny all).
    mcp_allowlist: []const u8 = "",
    world_name: ?[]const u8 = null,
    /// Browser fields (GameInfoString 3/4/12/13/17); empty = client default.
    server_description: []const u8 = "",
    server_website_url: []const u8 = "",
    region: []const u8 = "",
    language: []const u8 = "",
    play_group: []const u8 = "",
    /// ServerMaxPlayerCount from serverconfig (capped at LiteNet max_peers).
    max_players: u16 = default_max_players,
    /// PlayerSlotsAuthorizer tiers (IL=174); 0 = disabled.
    reserved_slots: u8 = 0,
    reserved_slots_permission: u8 = 0,
    admin_slots: u8 = 0,
    admin_slots_permission: u8 = 0,
    /// ServerPassword from serverconfig. Used as the LiteNet Connect key: non-empty
    /// rejects Connect requests whose key does not match.
    password: []const u8 = "",
    /// Stream NetPackageChunk on join/tick. Default on: stock clients need server chunks
    /// (no client-side generation workarounds). Loadgen can still parse stock bodies.
    wire_chunks: bool = true,
    /// Send deco tree objects in the join DecoUpdate burst. Off = stock-safe empty
    /// firstPackage (bald world). Kill switch for a modded / other-version client
    /// whose AssignIds ids differ from our bundled dump: a mismatched block id
    /// throws inside the client world-load coroutine, not just missing trees.
    deco_trees: bool = true,
    /// Mirror the join deco burst into the server block store, so collision and
    /// harvest agree with what the client renders. Off = deco is render-only.
    deco_mirror: bool = true,
    /// Negotiate block ids with the client by sending a "blocks" NameIdMapping
    /// before the config files, instead of trusting the client's local
    /// blocks.xml to assign the same ids as our bundled AssignIds dump.
    /// Off = today's behaviour (client assigns locally, server hopes it matches).
    block_id_mapping: bool = true,

    // Gameplay options (stock serverconfig.xml defaults). Applied to the sim below.
    game_difficulty: u8 = 1, // GameDifficulty 0..5 (1 = Adventurer, the stock default game; live dedi GameDifficulty stat = 1, console-commands.md)
    blood_moon_frequency: u8 = 7,
    blood_moon_enemy_count: u8 = 8,
    blood_moon_range: u8 = 0,
    player_killing_mode: u8 = 3,
    day_night_length: u16 = 60,
    day_light_length: u8 = 18,
    max_spawned_zombies: u16 = 64,
    zombie_move: u8 = 0,
    zombie_move_night: u8 = 3,
    zombie_feral_move: u8 = 3,
    /// Sandbox `ZombieFeralSense` (0 off, 1 day, 2 night, 3 always).
    zombie_feral_sense: u8 = 0,
    /// Sandbox `AISmellMode` (0 disables the AI smell leg).
    ai_smell_mode: u8 = 3,
    /// Sandbox `HeatMapSensitivity` (the director's activity multiplier).
    heat_map_sensitivity: f32 = 1.0,
    /// Sandbox `AllowZombieDigging` (false = the AI never digs).
    allow_zombie_digging: bool = true,
    /// Sandbox `CropGrowthSpeed`: the plant growth-delay modifier.
    crop_growth_speed: f32 = 1.0,
    /// Sandbox `TerrainDamage` percent (the player's terrain-block damage scale).
    terrain_damage: u16 = 100,
    /// Sandbox `EnemySpawnMode` (false = nothing spawns).
    enemy_spawn_mode: bool = true,
    /// Sandbox `MaxTechType` (the item tech-era cap).
    max_tech_type: u8 = 4,
    /// Sandbox `LootMaxTier` (the loot quality tier cap; -1 = none).
    loot_max_tier: i32 = 6,
    /// Sandbox `LootBagChance` (the corpse loot-bag probability multiplier).
    loot_bag_chance: f32 = 1.0,
    /// Sandbox `TreasureMapChance` (the treasure-map entry probability scale).
    treasure_map_chance: f32 = 1.0,
    /// Sandbox `InfectionChance` (the infection immunity scale).
    infection_chance: f32 = 1.0,
    /// Sandbox `SkillGainRate`: every Nth level grants skill points.
    skill_gain_rate: u8 = 1,
    /// Sandbox `SillyLowGravity`: the sim gravity multiplier.
    silly_low_gravity: f32 = 1.0,
    /// Sandbox `HeadshotMode` (0 off, 1 headshot-only, 2 headshot-finisher).
    headshot_mode: u8 = 0,
    /// Sandbox `StaminaUsage`: the action stamina-cost scale.
    stamina_usage: f32 = 1.0,
    /// Sandbox `ItemDegradation`: the per-use wear scale.
    item_degradation: f32 = 1.0,
    /// Sandbox `QuestsEnabled` (false = no quests offered or started).
    quests_enabled: bool = true,
    /// Sandbox `TraderHours` preset (0 = per-trader traders.xml hours).
    trader_hours_preset: u8 = 0,
    /// Sandbox `TraderResetInterval` (-1 = each trader's traders.xml value).
    trader_reset_interval: i32 = -1,
    /// Sandbox `TraderMaxTier` (0 = keep the rules floor).
    trader_max_tier: u8 = 0,
    /// Sandbox `QuestsPerTier` (0 = keep the quests.xml value).
    quests_per_tier: u8 = 0,
    /// Sandbox `ScrappingOutput`: the scrap yield scale.
    scrapping_output: f32 = 1.0,
    /// Sandbox `BackpackCrafting` (1 = Enabled; 0/2/3 forbid the backpack path).
    backpack_crafting: u8 = 1,
    /// Sandbox `VendingResetInterval` (-1 = each row's traders.xml value).
    vending_reset_interval: i32 = -1,
    /// Sandbox `VendingEnabled` (false = vending machines cannot be opened).
    vending_enabled: bool = true,
    /// Sandbox `GlobalGSModifier` / `BiomeGSModifier` (gamestage multipliers).
    global_gs_modifier: f32 = 1.0,
    biome_gs_modifier: f32 = 1.0,
    /// Sandbox `TraderSellPrices` / `TraderBuyPrices`.
    trader_sell_prices: f32 = 1.0,
    trader_buy_prices: f32 = 1.0,
    /// Sandbox `HungerMultiplier` / `ThirstMultiplier`.
    hunger_multiplier: f32 = 1.0,
    thirst_multiplier: f32 = 1.0,
    /// Sandbox `TradersEnabled` (false = no trader interaction at all).
    traders_enabled: bool = true,
    /// Sandbox loot-stage and trader-stage multipliers.
    global_ls_modifier: f32 = 1.0,
    biome_ls_modifier: f32 = 1.0,
    poi_tier_ls_modifier: f32 = 1.0,
    global_ts_modifier: f32 = 1.0,
    /// Sandbox `IntroQuestEnabled` (false = the trader stops offering
    /// `introquest`-tagged quests).
    intro_quest_enabled: bool = true,
    /// Sandbox `CraftingOutput`: the craft output scale.
    crafting_output: f32 = 1.0,
    /// Sandbox `CraftingTime`: the craft duration scale.
    crafting_time: f32 = 1.0,
    /// Sandbox `WorkstationCrafting` (false = no station crafting at all).
    workstation_crafting: bool = true,
    /// Sandbox `BuriedQuestsEnabled` / `POIQuestsEnabled` (false = the trader
    /// stops offering quests tagged `buried` / `poi`).
    buried_quests_enabled: bool = true,
    poi_quests_enabled: bool = true,
    /// Sandbox `SkillPointsPerLevel`; -1 = keep progression.xml's value.
    skill_points_per_level: i32 = -1,
    zombie_bm_move: u8 = 3,
    enemy_difficulty: u8 = 0,
    loot_abundance: u16 = 100,
    xp_multiplier: u16 = 100,
    /// Sandbox stock-count multiplier for trader windows
    /// (`TraderItemAbundance`, default 1.0; stock
    /// `TraderInfo::SpawnAllItemsFromList` multiplies each rolled count by it,
    /// then `FastMax(1, ...)` floors). Follows the same float path as the
    /// parsed sandbox table, not a percent.
    trader_item_abundance: f32 = 1.0,
    /// Sandbox stock-count multiplier for vending machines
    /// (`VendingItemAbundance`, default 1.0; same formula).
    vending_item_abundance: f32 = 1.0,
    block_damage_player: u16 = 100,
    block_damage_ai: u16 = 100,
    block_damage_ai_bm: u16 = 100,
    /// SandboxCode option 17 IncomingDamage flat override (0 = unset ->
    /// the [rules.difficulty] ladder drives the AI->player scale).
    incoming_damage_modifier: f32 = 0,
    max_spawned_animals: u16 = 50,
    air_drop_frequency: u16 = 72,
    drop_on_death: u8 = 1,
    /// serverconfig `BuildCreate` (creative menu + flight, stock GameStats
    /// [18]/[20]).
    build_create: bool = false,
    /// serverconfig `CameraRestrictionMode` (GameStats[68]).
    camera_restriction_mode: u8 = 0,
    /// Sandbox `AirDropMarker` (GameStats[53]).
    air_drop_marker: bool = true,
    /// Sandbox `DropOnQuit` (GameStats[34]).
    drop_on_quit: u8 = 0,
    /// Sandbox `BiomeProgression` (GameStats[66]).
    biome_progression: bool = true,
    death_penalty: u8 = 1,
    land_claim_size: u16 = 41,
    land_claim_online_durability_modifier: u16 = 4,
    land_claim_offline_durability_modifier: u16 = 4,
    land_claim_expiry_days: u16 = 3,
    land_claim_count: u16 = 3,
    land_claim_dead_zone: u16 = 60,
    land_claim_offline_delay: u16 = 3,
    land_claim_decay_mode: u8 = 0,
    loot_respawn_days: u16 = 7,
    /// `[sim] trader_use_range` (blocks): trader/vending open-and-echo reach.
    trade_use_range: f32 = 32,
    /// `[sim] party_shared_kill_range` (blocks; stock GameStats[54] default 100).
    party_shared_kill_range: f32 = 100,
    /// `[sim] storm_bm_push_ticks`: storms pushed past a horde night.
    storm_bm_push_ticks: i64 = 5000,
    /// When set, enables procedural terrain (terrain_source=proc). Ignored if map_dir loads.
    worldgen_seed: ?u64 = null,
    /// Authority mode. Default correct (hard rejects on). See docs/AUTHORITY.md.
    authority_mode: AuthorityMode = .correct,
    /// P4 guard policy switches (zdtd.toml [authority] guard_*). Log-only default.
    guard: guard_policy.Policy = .{},

    // zdtd stream/authority tunables (Bucket B). Single source: default_* below.
    // Full file surface (zdtd.toml) still open; fields are the single source for hot path.
    max_streamed_chunks: usize = default_max_streamed_chunks,
    chunk_stream_radius_min: i32 = default_chunk_stream_radius_min,
    chunk_stream_radius_max: i32 = default_chunk_stream_radius_max,
    chunk_adds_per_stream_tick: u32 = default_chunk_adds_per_stream_tick,
    chunk_stream_period_ticks: u64 = default_chunk_stream_period_ticks,
    motion_replicate_period_ticks: u64 = default_motion_replicate_period_ticks,
    pos_heartbeat_period_ticks: u64 = default_pos_heartbeat_period_ticks,
    world_time_send_ticks: u64 = default_world_time_send_ticks,
    vehicle_pos_send_ticks: u64 = default_vehicle_pos_send_ticks,
    /// 2 Hz class of sim side-work (zdtd.toml [stream] sleeper_tick_ticks):
    /// prefab sleeper volumes, airdrops + zombie block damage, workstations.
    sleeper_tick_ticks: u64 = default_sleeper_tick_ticks,
    /// Turret state broadcast cadence (zdtd.toml [stream] turret_sync_ticks).
    turret_sync_ticks: u64 = default_turret_sync_ticks,
    /// Periodic world flush so dig/build survives a crash (zdtd.toml
    /// [stream] save_interval_ticks).
    save_interval_ticks: u64 = default_save_interval_ticks,
    spawn_area_radius_max: i32 = default_spawn_area_radius_max,
    max_claimed_damage: i32 = default_max_claimed_damage,
    max_claimed_noise_scale: f32 = default_max_claimed_noise_scale,
    max_edit_range: f32 = default_max_edit_range,
    interest_range: f32 = default_interest_range,
    /// Movement envelope cap (zdtd.toml [authority] max_horizontal_speed_mps).
    max_horizontal_speed_mps: f32 = default_max_horizontal_speed_mps,
    /// Vertical envelope cap (zdtd.toml [authority] max_vertical_speed_mps).
    max_vertical_speed_mps: f32 = default_max_vertical_speed_mps,
    peer_stale_ms: u64 = default_peer_stale_ms,
    /// Container lock auto-release (zdtd.toml [authority] lock_stale_ms).
    lock_stale_ns: u64 = default_lock_stale_ns,
    /// Join rate-limit gap per IP (zdtd.toml [authority] join_rate_limit_ms).
    join_rate_limit_ms: u64 = default_join_rate_limit_ms,
    /// Max craft batch per InvTx request (zdtd.toml [sim] craft_max_times).
    craft_max_times: u16 = default_craft_max_times,
    /// Sleeper wake/stage radius in m (zdtd.toml [sim] sleeper_party_radius).
    sleeper_party_radius: f32 = 100.0,
    /// Anti-abuse rate limits (zdtd.toml [sim]): chat gap and inv/block token
    /// bucket shape, plus the damage-accept gap and burst cap.
    min_chat_gap_ns: u64 = default_min_chat_gap_ns,
    inv_bucket_cap: u8 = default_inv_bucket_cap,
    inv_refill_ns: u64 = default_inv_refill_ns,
    block_bucket_cap: u8 = default_block_bucket_cap,
    block_refill_ns: u64 = default_block_refill_ns,
    min_damage_gap_ns: u64 = default_min_damage_gap_ns,
    damage_burst_max: u8 = default_damage_burst_max,
    /// Trader restock refill policy (zdtd.toml [sim] trader_restock_*).
    trader_restock_cap: u16 = default_trader_restock_cap,
    trader_restock_refill: u16 = default_trader_restock_refill,
    /// Storm frequency percent (zdtd.toml [sim] storm_frequency): the
    /// GameStats wire value and the weather scheduler divisor. Stock default
    /// 100 (GamePrefs.StormFreq); 0 disables storms.
    storm_frequency: i32 = default_storm_frequency,
    /// Per-chunk storage/prefab TE scan caps (zdtd.toml [sim] te_scan_*).
    te_scan_block_cap: u32 = default_te_scan_block_cap,
    te_scan_te_cap: u32 = default_te_scan_te_cap,
    /// Workstation craft budgets (zdtd.toml [sim] workstation_*).
    workstation_crafts_per_tick: u16 = default_workstation_crafts_per_tick,
    workstation_craft_backlog: f32 = default_workstation_craft_backlog,
    /// `[sim] sleeper_cap_gate_enabled`: restore the stock sleeper global
    /// spawn gate (default false = the documented zdtd divergence).
    sleeper_cap_gate_enabled: bool = false,
    /// `[sim] airdrop_*`: airdrop schedule policy. "interval" (default) =
    /// every `air_drop_frequency` game-hours; "days" = every
    /// `airdrop_day_min..airdrop_day_max` days at `airdrop_drop_hour` TOD.
    /// `airdrop_loot_list` is the loot.xml container (default stock "airDrop").
    airdrop_schedule: []const u8 = "interval",
    airdrop_day_min: u32 = 3,
    airdrop_day_max: u32 = 3,
    airdrop_drop_hour: u32 = 12,
    airdrop_loot_list: []const u8 = "airDrop",
    /// Periodic apm snapshot dump period in seconds (zdtd.toml [apm]
    /// dump_every_s; null = the 60 s default). Converted to ticks at create.
    apm_dump_every_s: ?u64 = null,
    /// Trader AvailableMoney display pool (zdtd.toml [sim] trader_wallet_dukes).
    trader_wallet_dukes: i32 = default_trader_wallet_dukes,
    /// Sim rule parameters (ADR 0021): the effective Rules after the
    /// mode pack and zdtd.toml overlays (main.zig builds it). Installed on
    /// World.rules at init; the sim reads w.rules.<group>.<field>.
    rules: ecs.rules.Rules = .{},
    /// Wire geometry profile (ADR geometry/wire-profiles): fixed stock (the
    /// column-height dialect zdtd always emits; ADR 0036).
    wire_profile: protocol.WireProfile = .{},
    /// Seed the near-spawn demo hostiles at world init (2 zombies, a sleeper
    /// and an animal). Default true: a fresh world has something to fight and
    /// the demo turret has targets. Stock spawns these lazily through the
    /// AIDirector instead; `[sim] starter_zombies = false` matches that
    /// (docs/DIVERGENCES.md).
    starter_zombies: bool = true,
    /// Operator starter kit for a fresh player (`zdtd.toml [sim]
    /// spawn_starter_kit`, rows `name` or `name:count` comma-separated). Parsed
    /// once at create, after the item catalog loads; null keeps the built-in
    /// default kit (stone axe 1, foodCanBeef 5, resourceWood 20, casinoCoin 50).
    /// A fresh-spawn kit is server policy, not stock data (stock defines it in
    /// code), so it is config per ADR 0010.
    spawn_starter_kit: ?[]const u8 = null,
    /// Seed the rest of the near-spawn demo set on a fresh world: Trader Jen,
    /// the minibike, the seed chest and the demo turret (`starter_zombies`
    /// covers the hostiles). Default true, the historical demo world; false
    /// leaves a fresh world to the lazy stock systems (docs/DIVERGENCES.md 6.2).
    demo_seed: bool = true,
    /// .wasm modules loaded by the Wasm plugin runtime (zdtd.toml [plugin]
    /// modules; ADR 0020). Empty = no Wasm plugins.
    plugin_modules: []const []const u8 = &.{},
    /// PRD 0005: resolved mod plan (discovery + tiers + overrides + claims).
    /// When set, it wins over `plugin_modules` (which are folded in as legacy
    /// explicit modules by the resolver). Owned by main until after Game init.
    plugin_plan: ?*const plugin_mod.resolver.ResolvedResult = null,
    /// Operator queued-verb interception policy (`zdtd.toml [plugin] deny` /
    /// `allow`), parsed by main.zig into fixed tables and applied over each
    /// module's own `manifest.toml deny` (paper 3.2.3 right-biased merge).
    plugin_policy_deny: [plugin_mod.manifest.max_policy_entries]plugin_mod.manifest.PolicyEntry =
        @splat(.{}),
    plugin_policy_deny_n: u8 = 0,
    plugin_policy_allow: [plugin_mod.manifest.max_policy_entries]plugin_mod.manifest.PolicyEntry =
        @splat(.{}),
    plugin_policy_allow_n: u8 = 0,
    /// Per-instance budget for Wasm plugins (fuel + max linear-memory pages;
    /// fuel is lifetime, never re-armed).
    plugin_budget: plugin_mod.wasm.Budget = .{},

    deco_objects_per_join: usize = default_deco_objects_per_join,

    // [perf] switches (zdtd.toml). All default off; each is gated on apm
    // evidence from the always-on sections/counters that ship with them.
    /// Write chunk saves from a background thread (encode stays on the tick).
    async_chunk_flush: bool = false,
    /// Per-tick read-only terrain blocked snapshot for the A* inner loop.
    terrain_snapshot: bool = false,
    /// Run the sleeper-volume player test as a parallel job batch.
    job_batches: bool = false,
};

/// One purchased progression value (attribute/perk) on a player.
/// One purchased progression value (attribute/perk) on a player. Shared with
/// the assets progression catalog (assets/progression.zig) so the passive-
/// effects VM folds the player's perk levels without a server type.
pub const SkillLevel = assets_progression.SkillLevel;

/// Cap on distinct purchased skills per player (stock: 8 attributes + 57
/// perks + 23 crafting_skills; 128 covers the tree with room for skill rows).
pub const max_skill_levels: usize = 128;

/// One deferred ModifyStats refund: the stat/op/value plus the tick it lands
/// on (stock `MinEventActionBase::Delay` coroutine; kill-event stamina at
/// +1.0 s = +20 ticks). due_tick 0 = slot free.
pub const PendingMod = struct {
    stat: [16]u8 = @splat(0),
    stat_len: u8 = 0,
    op_add: bool = true,
    value: f32 = 0,
    due_tick: u64 = 0,
};

/// One worn equipment slot's last-tick identity for the equip reconcile.
pub const EquipSeen = struct {
    id: u16 = 0,
    quality: u8 = 0,
    /// Installed mod ids (for stop-row cleanup after the slot is overwritten).
    mods: [4]u16 = @splat(0),
};

pub const Client = struct {
    /// The player's current movement tag, `EntityAlive.CurrentMovementTag`
    /// (`MovementTagIdle`/`Walking`/`Running`, set in
    /// `EntityAlive::OnUpdateLive` from the move direction plus
    /// `bMovementRunning`). zdtd reads the client's own report
    /// (`NetPackageEntitySpeeds.MovementState`, derived from the same speeds by
    /// `EntityAlive::SetMovementState`) and folds it to this three-value set;
    /// that is the whole vocabulary stock uses in `EntityHasMovementTag` rows
    /// (idle 3, running 24, walking+running 1), so no tag a row can ask for is
    /// left underivable.
    pub const MoveTag = enum(u8) {
        idle,
        walking,
        running,

        /// The tag name as stock writes it in `CurrentMovementTag`
        /// (`FastTags.Parse` of "idle"/"walking"/"running").
        pub fn name(self: MoveTag) []const u8 {
            return switch (self) {
                .idle => "idle",
                .walking => "walking",
                .running => "running",
            };
        }

        /// Fold the reported `MovementState` (0 stopped, 1 moving, 2 above walk
        /// speed, 3 above aggro speed; `EntityAlive::SetMovementState` IL=45).
        /// State 3 is the client's sprint/aggro band, which is what stock's
        /// `bMovementRunning` reports for a running body.
        pub fn fromMovementState(state: u8) MoveTag {
            return switch (state) {
                0 => .idle,
                1, 2 => .walking,
                else => .running,
            };
        }
    };

    peer: ?*ln_peer.Peer = null,
    entity_id: i32 = -1,
    /// Server-side XP ledger (XPMultiplier applied on award).
    xp: u64 = 0,
    /// Player level derived from progression curve (1-based).
    level: u16 = 1,
    /// Unspent skill points (progression.xml skill_points_per_level per new
    /// level; ADR 0023 ledger).
    skill_points: u32 = 0,
    /// Last-sent stealth-meter state (stock PlayerStealth.TickServer IL_0470:
    /// every 16 ticks, when the packed values changed, broadcast
    /// NetPackageEntityStealth so other clients render the meter).
    stealth_noise_sent: u8 = 0,
    stealth_crouch_sent: bool = false,
    stealth_alert_sent: bool = false,
    stealth_light_sent: u8 = 0,
    /// Purchased progression levels by name (attributes/perks). `name` must
    /// point to static/indefinite-lifetime data (the progression table
    /// arena). Persisted via the players.zsv ZPV11 skill tail (skill_points +
    /// levels), restored by resolving names against the catalog (fail-closed
    /// when a mod removed the perk).
    skill_levels: [max_skill_levels]SkillLevel = @splat(.{}),
    skill_level_n: u8 = 0,
    /// Per-player custom variables (`assets/cvars.zig`): written by the
    /// EffectManager's ModifyCVar/RemoveCVar rows (the check buffs' entered-game
    /// and update rows), read by `CVarCompare` gates and `value="@name"` passive
    /// rows. Names point into the buff catalog's arena. Session-scoped: stock
    /// saves CVars with the entity, which is a separate persistence gap.
    cvars: cvars.Set = .{},
    /// Name storage for custom variables restored from `players.zsv`. Normal
    /// writes point at catalog arena strings; a restored name has no such home,
    /// so `persist_players` interns it here (fail-closed: a full pool drops the
    /// variable's name and the entry is skipped).
    cvar_name_pool: [cvars.max_cvars * 32]u8 = @splat(0),
    cvar_name_pool_used: usize = 0,
    /// Deferred ModifyStats refunds (`delay=` rows: 21 kill-event stamina
    /// refunds at 1.0 s). Fixed slots drained on the survival tick; a full
    /// row drops and counts (bounded, never grows).
    pending_mods: [8]PendingMod = @splat(.{}),
    /// Combat-engagement timer (`EntityAlive.IsInCombat`): ticks remaining
    /// after the last dealt/received damage. The 0->active transition fires
    /// `onCombatEntered` progression rows (Enforcer Criminal Pursuit, Batter
    /// Up Stealing Bases stamina buffs).
    combat_remaining_ticks: i32 = 0,
    /// onSelfEnteredGame fired for this client (stock fires it when the player
    /// entity enters the game; the buff catalog's check buffs carry the rows).
    entered_game_fired: bool = false,
    /// onSelfFirstSpawn fired for this client (minevents.md:100). Once per
    /// session, on the first spawn only - a later respawn does not re-fire it.
    first_spawn_fired: bool = false,
    /// Same-tick dedup for gameevent sequences that SpawnEntity: a redelivered
    /// NetPackageGameEventRequest (or a second CallGameEvent in the same tick)
    /// must not spawn another horde. Hash is of the sequence name; tick is
    /// Game.tick_n. Bounded to one name per tick (no growing ledger).
    last_spawn_seq_tick: u64 = std.math.maxInt(u64),
    last_spawn_seq_hash: u64 = 0,
    /// Per-player blood-moon-music eligibility edge state (stock
    /// EntityPlayer.bloodMoonParty): the horde music plays while the player's
    /// own party's horde is alive, not for every player on a multi-party
    /// server.
    bloodmoon_music: bool = false,
    /// Deaths this session. Stock's EntityNetworkStats.killed is filled from
    /// EntityAlive.get_Died() (FillFromEntity IL=150), which OnEntityDeath
    /// (IL=146) bumps through AddScore(1, 0, 0, -1, 0) on the victim. Separate
    /// from the kill counters: the client's character sheet reads it as the
    /// death count.
    deaths: i32 = 0,
    /// Zombie kills this session, for the AddScoreClient character-sheet
    /// counter (stock EntityAlive.AddScore on kill).
    zombie_kills: u16 = 0,
    /// Seconds spent with the head block underwater, for the drowning damage
    /// accumulator (damage ticks once per second while submerged).
    drown_accum: f32 = 0,
    /// Seconds spent inside a radiated biome (damage ticks once per second).
    radiation_accum: f32 = 0,
    /// Respawn bed: the last bedroll this player placed (stock bedroll =
    /// respawn point). 0 = none; the death screen lists it and respawn uses it.
    bed_x: i32 = 0,
    bed_y: i32 = 0,
    bed_z: i32 = 0,
    has_bed: bool = false,
    /// Player kills this session (PvP, PlayerKillingMode != 0).
    player_kills: u16 = 0,
    /// EntityPlayer::gameStageBornAtWorldTime: world time the current survival
    /// streak started. Seeded to "now" on join and pushed forward on death
    /// (asm.il SetAlive ~503838). Client state is per-session, so days survived
    /// restarts at zero on reconnect until player persistence lands.
    game_stage_born_world_time: u64 = 0,
    authed_challenge: bool = false,
    joined: bool = false,
    /// True after sendJoinBundle (WorldInfo/PlayerId). Gate tick broadcasts until then.
    entered: bool = false,
    /// Client's ChunkCache exists (it sent WorldInitInfoRequest, which
    /// worldInfoCo only does after createWorld). Chunks sent from here on
    /// are kept, so the tick streamer can start well before the spawn.
    world_ready: bool = false,
    /// Join-burst pacing (GAP "Join-burst tick budget under concurrent load"):
    /// the synchronous spawn area is capped at the collision-mesh core (spawn
    /// chunk + 8 neighbours); the outer rings drain via `drainSpawnArea` at
    /// `chunk_adds_per_stream_tick` per tick so one join cannot stall the
    /// 50 ms tick. `pending_area_r < 0` = idle (no pending area).
    pending_area_r: i32 = -1,
    pending_area_cx: i32 = 0,
    pending_area_cz: i32 = 0,
    pending_area_ring: i32 = 0,
    pending_area_idx: u32 = 0,
    challenge: [16]u8 = @splat(0),
    /// Monotonic ns when the challenge went out (stock auth-state StartTime).
    /// The auth-age sweep reaps peers that never echo past
    /// `MaxDurationInAuthState` (10 s); 0 = no challenge outstanding.
    challenge_ns: u64 = 0,
    slot: usize = 0,
    view_radius: i32 = default_view_radius,
    name: [32]u8 = @splat(0),
    name_len: usize = 0,
    /// Chunk keys currently known streamed to this client (WorldChunkCache keys).
    streamed: [max_streamed_chunks_cap]i64 = undefined,
    streamed_n: usize = 0,
    /// Deco chunks (packed makeChunkKey of the 128-grid) already sent (join
    /// burst + streamed chunks); full = stop tracking (the client dedupes).
    deco_sent: [max_deco_chunks_cap]i64 = undefined,
    deco_sent_n: usize = 0,
    /// In-game minimap state (RE protocol-packages.md §3.3): the client's map
    /// middle (world coords, from NetPackageMapPosition C2S) and which 17x17
    /// window chunks were already sent. The sent set resets when the middle
    /// moves so the window re-fills around the new center.
    map_middle_x: i32 = 0,
    map_middle_z: i32 = 0,
    map_middle_set: bool = false,
    map_chunks_sent: [map_window_n]u8 = @splat(0),
    /// Dropped-backpack markers (RE EntityBackpack / PersistentPlayerData
    /// SetDroppedBackpackPositions): a position per bag this player has on
    /// the ground, oldest first. Stock caps the tracking at
    /// `max_tracked_backpacks` and evicts the oldest when a fourth drops
    /// (AddDroppedBackpack IL=69, save-region.md), so a player can be shown
    /// several at once and only loses the oldest marker.
    backpacks: [max_tracked_backpacks][3]i32 = @splat(.{ 0, 0, 0 }),
    backpack_n: u8 = 0,
    /// True from the moment a death produced a bag until the player respawns.
    /// One death must not produce two bags (the C2S kill path and the
    /// hp-replicate detector both see the same corpse), which is what this
    /// guards. `has_backpack` cannot: it stays set until the bag is
    /// collected, so gating on it made a second death drop nothing at all.
    /// Net id of this client's junk drone, 0 = none. Spawned once per session
    /// near the player and destroyed with the session (stock `DroneManager`
    /// shutdown on owner loss; persistence in `drones.dat` is a later slice).
    drone_net_id: i32 = 0,
    bagged_this_death: bool = false,
    /// Latched with `deaths` so the hp-replicate drain cannot count the same
    /// corpse twice. Cleared on respawn alongside `bagged_this_death`.
    death_counted: bool = false,
    /// Entity slots this client has received an ECD EntitySpawn for
    /// (spawn-on-approach; cleared when the entity dies or slot recycles).
    known_entities: std.StaticBitSet(ecs.max_entities) = std.StaticBitSet(ecs.max_entities).initEmpty(),
    /// Host-side bot slots this client has received an EntitySpawn for. Bots
    /// are not ECS entities, so they are tracked separately (bit index = bot
    /// slot) and cleaned by the non-ECS bot replication path, never by the ECS
    /// dead-entity reconcile in tick.clearDeadKnownEntities.
    known_bots: std.StaticBitSet(bot_mod.max_bots) = std.StaticBitSet(bot_mod.max_bots).initEmpty(),
    /// Game payload arrived before challenge echo (stock/loadgen can race). Replay after auth.
    preauth_buf: [512]u8 = undefined,
    preauth_len: usize = 0,
    /// Join-time reject reason (banned / server full): the connection is kept
    /// alive until PackageIds has been exchanged (the client cannot decode a
    /// game package before the name->id map), then NetPackagePlayerDenied is
    /// sent with this reason and the peer is dropped (stock
    /// AuthorizationManager timing).
    join_reject: ?packages.KickReason = null,
    /// Last movement-envelope sample (horizontal speed gate).
    move_valid: bool = false,
    move_x: f32 = 0,
    move_y: f32 = 0,
    move_z: f32 = 0,
    move_tick: u64 = 0,
    /// Server-derived vertical velocity (blocks/s) from the C2S position
    /// history (ADR 0037): fed to the sense v4 record so plugins observe the
    /// player's fall without a sim-side physics model.
    vy_blocks_per_s: f32 = 0,
    /// Running total of eatable units last seen (cross-package stack-loss).
    last_eatable_units: u32 = 0,
    /// Once: soft warn when streamed_n crosses ~80% of max_streamed_chunks.
    stream_cap_warned: bool = false,
    /// Last accepted chat broadcast (mono ns); flood throttle for Global chat.
    last_chat_ns: u64 = 0,
    /// Survival S2C throttle (tickSurvival): seconds until the next
    /// sendSurvivalStats for this client.
    survival_sync_cd: f32 = 0,
    /// Last reported sprint speed (NetPackageEntitySpeeds MovementState 3);
    /// lapses after sprint_stale_seconds without an update. Drives stamina
    /// drain (UpdatePlayerStaminaOT).
    sprint_speed: f32 = 0,
    sprint_stale_cd: f32 = 0,
    /// Movement tag the client last reported (NetPackageEntitySpeeds), gating
    /// `EntityHasMovementTag` rows (perkHardTarget's walking/running damage
    /// resist, the running-tagged StaminaChangeOT rows). Latched with the same
    /// stale timer as `sprint_speed`: a client that stops reporting stops
    /// claiming to be moving rather than keeping the gate open forever.
    move_tag: MoveTag = .idle,
    /// Cost-class token buckets (refill on accept path).
    inv_tokens: u8 = 0,
    inv_refill_ns: u64 = 0,
    block_tokens: u8 = 0,
    block_refill_ns: u64 = 0,
    /// Combat ledger: last DamageEntity mono ns + short burst count.
    last_damage_ns: u64 = 0,
    damage_burst: u8 = 0,
    /// Last-tick worn equipment (id + quality per equip slot), for the
    /// equip-marker reconcile: a slot whose id changed fires the old item's
    /// `onSelfEquipStop` rows and the new item's `onSelfEquipStart` rows; a
    /// quality change fires `onSelfEquipUpdate` (tier-curved cvars). Zeroed
    /// on slot clear.
    equip_seen: [ecs.components.inv_equip_count]EquipSeen = @splat(.{}),
    /// Last-tick held item (id + quality + mods), for the same reconcile on
    /// the held weapon: installed mods' equip rows (proc cvars) seed here.
    held_seen: EquipSeen = .{},
    /// P4 guard policy state (windowed detector counts, quarantine bits, kick
    /// arm tick). Cleared for free by `clients[slot] = .{}` on kick/disconnect.
    guard: guard_policy.PeerState = .{},
    /// Weak block-destroy-rate signal: window start tick + destroys in window.
    farm_window_tick: u64 = 0,
    farm_breaks: u16 = 0,
    /// Platform identities from NetPackagePlayerLogin. `primary` is stock's
    /// ClientInfo.InternalId (crossplatform when present, else native, asm.il
    /// 783909) and is what PersistentPlayerData and the ally store key on.
    /// Absent on both is a legitimate state, not an error: a client with no
    /// platform session, and zdtd's own loadgen bots, send null identifiers.
    /// Cleared for free by `clients[slot] = .{}` on kick/disconnect.
    puid_primary: platform_user.Stored = .{},
    puid_native: platform_user.Stored = .{},

    /// Paced localization download (`ServerMaxWorldTransferSpeedKiBs`): the
    /// deflated blob is deflated once at join and sent a part at a time, one
    /// `part_size` chunk per `loc_next_tick`, matching stock's
    /// `WaitForSeconds(chunk_bytes / (pref * 1024))` per-chunk delay. Empty when
    /// nothing is queued (the unthrottled path sends inline and never queues).
    loc_blob: []u8 = &.{},
    loc_parts_sent: u32 = 0,
    loc_parts_total: u32 = 0,
    loc_next_tick: u64 = 0,

    /// The character profile the client sent in
    /// `NetPackageRequestToSpawnPlayer` (stock keeps it on the
    /// EntityCreationData: `GameManager::RequestToSpawnPlayer`
    /// `GameManager.il.txt:4614-4617`). `profile_ok` is false until a body with
    /// a parseable profile arrives, and the builders then keep the offline
    /// default appearance rather than sending half a character.
    profile: @import("../../wire/stock_entity.zig").OwnedProfile = .{},
    profile_ok: bool = false,

    /// Track a bag this player just dropped. At the cap the oldest marker is
    /// evicted rather than the new one dropped, matching stock's
    /// timestamp-ordered eviction: the bags a player is most likely to still
    /// reach are the recent ones.
    pub fn addBackpack(self: *Client, x: i32, y: i32, z: i32) void {
        if (self.backpack_n == max_tracked_backpacks) {
            var i: usize = 1;
            while (i < max_tracked_backpacks) : (i += 1) self.backpacks[i - 1] = self.backpacks[i];
            self.backpacks[max_tracked_backpacks - 1] = .{ x, y, z };
            return;
        }
        self.backpacks[self.backpack_n] = .{ x, y, z };
        self.backpack_n += 1;
    }

    /// Drop the marker at a position, if one is tracked there. Returns true
    /// when a marker was removed, so callers only rebroadcast on a change.
    pub fn removeBackpackAt(self: *Client, x: i32, y: i32, z: i32) bool {
        var i: usize = 0;
        while (i < self.backpack_n) : (i += 1) {
            const b = self.backpacks[i];
            if (b[0] != x or b[1] != y or b[2] != z) continue;
            var j = i + 1;
            while (j < self.backpack_n) : (j += 1) self.backpacks[j - 1] = self.backpacks[j];
            self.backpack_n -= 1;
            return true;
        }
        return false;
    }
};

/// Last-sent EntityLookAt look target (world coords) for one entity slot.
/// `gen` pins the entry to the slot's current occupant (network_id[].gen):
/// a recycled slot must not inherit the previous entity's last-sent state,
/// or the stale 0.0016 sqr-delta gate can swallow the new entity's look.
pub const EntityLookSent = struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,
    sent: bool = false,
    gen: u32 = 0,
};

/// Last attack target published for a slot (RE EntityAlive::SetAttackTarget
/// IL=70 and the OnUpdateLive expiry clear, both of which fan
/// NetPackageSetAttackTarget out to tracking players). `id` is the wire value,
/// so -1 is stock's "no target"; `sent` separates "cleared" from "never sent".
/// `gen` pins the entry to the slot's current occupant like EntityLookSent.
pub const AttackTargetSent = struct {
    id: i32 = -1,
    sent: bool = false,
    gen: u32 = 0,
};

/// Last-sent TurretSync state (RE EntityTurret.lastTargetEntityId/lastIsOn).
/// `gen` pins the entry to the slot's current occupant: a stale target/on
/// pair that coincides with the new turret's initial state must not
/// suppress its first TurretSync.
pub const TurretSyncSent = struct {
    target: i32 = -1,
    on: bool = false,
    /// Magazine last sent for this turret, so a shot re-syncs the client's
    /// turret UI (stock's TurretSync carries the item value, whose Meta is the
    /// ammo count).
    ammo: u16 = 0,
    sent: bool = false,
    gen: u32 = 0,
};

/// Last-sent EntityVelocity vy for one entity slot. `gen` pins the entry to
/// the slot's current occupant (recycled slots start fresh).
pub const VelYSent = struct {
    vy: f32 = 0,
    gen: u32 = 0,
};

/// Sparse block-meta caps: `block_raw` is a write-through mirror of the chunk
/// raw plane (GAP 13). `blockRawAt` prefers a resident chunk over a mirror hit
/// so a plane-only write cannot serve stale rotation/meta; eviction of a
/// mirror entry is a cache miss, not content loss. Partial block damage lives
/// in the chunk damage plane (world/store.zig), persisted by ZCH3, so it has
/// no game-level cap.
pub const max_block_raw_entries: usize = 256;

/// Bound on the spawn-surface descent over blocks whose `CanPlayersSpawnOn` is
/// false (a tree or vehicle column): a modded world cannot spin the join path
/// in a loop.
pub const max_spawn_ground_scan: usize = 32;
