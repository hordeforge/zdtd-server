/*
 * zdtd.h - C ABI for the embeddable zdtd simulation library (libzdtd).
 *
 * ABI version: 21 (ZDTD_ABI_VERSION). The value returned by
 * zdtd_abi_version() must equal this macro; a mismatch means the header and
 * the archive were built from different sources and the caller must stop.
 *
 * Scope:
 *   A world is the zdtd ECS simulation. Sockets, block storage, persistence
 *   and plugins belong to the server executable and are not part of this ABI.
 *   This slice exposes lifecycle, one simulation tick, the last error text and
 *   the stock wire's framing: a package name's advertised id, and the channel
 *   envelope's encode and decode. State accessors arrive in a later version.
 *
 * Ownership:
 *   - zdtd_create() returns a handle owned by the caller. The caller must
 *     destroy it exactly once with zdtd_destroy(). A NULL handle may be
 *     passed to zdtd_destroy(); it is ignored.
 *   - No pointer other than the opaque handle refers to library memory.
 *     Strings are copied into caller buffers.
 *   - Worlds are independent: separate handles share no simulation state.
 *   - A handle must not be used by two threads at once, and must not be used
 *     after zdtd_destroy().
 *   - Error text is per thread: zdtd_last_error() reports the most recent
 *     failure from a libzdtd call on the calling thread. A successful call
 *     clears it.
 *
 * Status codes (zdtd_tick):
 *   ZDTD_OK                   0  the tick ran
 *   ZDTD_ERR_INVALID_ARGUMENT 1  null world, or a delta that is not finite,
 *                                not positive, or greater than one second;
 *                                the world was not advanced and error text
 *                                was set
 *
 * The frame calls return a length (bytes written, or the decoded body's size)
 * and 0 on failure, with the error text set: an unknown package name, a buffer
 * too small, or an envelope this build does not read. Every failure names its
 * cause through zdtd_last_error().
 *
 * zdtd_last_error() returns the full message length excluding the NUL
 * terminator, and writes at most length-1 characters plus a NUL. A return
 * value of 0 means there is no error text. With a NULL buffer or length == 0
 * nothing is written and the required length is returned. A buffer of 256
 * bytes fits every message this version produces.
 */

#ifndef ZDTD_H
#define ZDTD_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ZDTD_ABI_VERSION 21u

#define ZDTD_OK 0
#define ZDTD_ERR_INVALID_ARGUMENT 1
#define ZDTD_ERR_UNKNOWN_PACKAGE 2
#define ZDTD_ERR_BUFFER_TOO_SMALL 3

typedef struct zdtd_world zdtd_world;

uint32_t zdtd_abi_version(void);

zdtd_world *zdtd_create(void);
void zdtd_destroy(zdtd_world *world);

int32_t zdtd_tick(zdtd_world *world, float delta_seconds);

size_t zdtd_last_error(char *buffer, size_t length);

/*
 * The id the server advertises for a package name, as `NetPackagePackageIds`
 * lists it. Ids are the indices of that table, so id 0 is a real package.
 * Returns 1 and writes the id when the name is known, 0 with the error text set
 * otherwise. A client must use these ids, never one it hardcodes.
 */
int32_t zdtd_package_id(const char *name, size_t name_length, uint16_t *id_out);

/*
 * Frame one package into stock's channel envelope: channel, payload size,
 * compressed flag, encrypted flag, package count, then the package's length and
 * body. The channel is the package's own `get_Channel`: a chunk carrier rides
 * channel 1, control traffic channel 0. Returns the bytes written, or 0 with the
 * error text set (unknown name, or `out` too small). `body` may be NULL when
 * `body_length` is 0.
 */
size_t zdtd_frame_encode(const char *name, size_t name_length, const uint8_t *body,
                         size_t body_length, uint8_t *out, size_t out_capacity);

/*
 * Decode the first package of one channel envelope. Writes the package's name
 * into `name_out` (NUL terminated when it fits) and its length into
 * `name_length_out` (may be NULL), and copies the body into `body_out`. Returns
 * the body length, or 0 with the error text set when the envelope carries no
 * package this build reads, is encrypted, does not parse, or the buffers are too
 * small.
 */
size_t zdtd_frame_decode(const uint8_t *data, size_t length, char *name_out,
                         size_t name_capacity, size_t *name_length_out,
                         uint8_t *body_out, size_t body_capacity);

/*
 * Decode one envelope whose body may be larger than the plain decoder's scratch. A deflated
 * body inflates to more than it arrived as: the block id mapping that opens a join is about
 * 953 KB from a 260 KB envelope, and the plain call's 512 KiB scratch refuses it. The body is
 * copied into an allocation the caller owns; release it with zdtd_frame_bytes_free. Returns 1
 * on success, or 0 with the error text set. `name_out` is the same fixed size the plain call
 * takes.
 */
int32_t zdtd_frame_decode_alloc(const uint8_t *data, size_t length, char *name_out,
                                size_t name_capacity, size_t *name_length_out,
                                uint8_t **body_out, size_t *body_length_out);

/*
 * Release a body returned by zdtd_frame_decode_alloc. A NULL pointer or a zero length is
 * ignored.
 */
void zdtd_frame_bytes_free(uint8_t *bytes, size_t length);

/*
 * `NetPackagePlayerLogin`'s body read into fixed buffers. This struct is part of the ABI:
 * the fields are in this order, the char arrays are NUL-terminated when the value fits, and
 * each length field is authoritative over its array. `name` is the raw name stock sends; the
 * caller owns sanitizing it.
 */
#define ZDTD_LOGIN_NAME_MAX 64
#define ZDTD_LOGIN_VERSION_MAX 24

typedef struct zdtd_login {
    char name[ZDTD_LOGIN_NAME_MAX];
    size_t name_length;
    char version[ZDTD_LOGIN_VERSION_MAX];
    size_t version_length;
    char comp_version[ZDTD_LOGIN_VERSION_MAX];
    size_t comp_version_length;
    uint64_t discord_user_id;
} zdtd_login;

/*
 * Parse one login body. Returns ZDTD_OK and fills `out`, or ZDTD_ERR_INVALID_ARGUMENT with
 * the error text set when the body is short or malformed.
 */
int32_t zdtd_login_parse(const uint8_t *body, size_t length, zdtd_login *out);

/*
 * Build a `NetPackagePlayerLoginAnswer` body: the allowed flag, the data string, and the null
 * lobby and identity pairs a headless EAC-off server sends. Returns the bytes written, or 0
 * with the error text set when `out` is too small. `data` may be NULL when `data_length` is 0.
 */
size_t zdtd_login_answer_build(uint8_t allowed, const uint8_t *data, size_t data_length,
                               uint8_t *out, size_t out_capacity);

/*
 * Build a `NetPackagePackageIds` body from the table this build advertises: the version
 * numbers, the count, every package name in id order, then the two flags (EAC off, no host
 * token). This is the first package after the challenge; a client must take its ids from it.
 * Returns the bytes written, or 0 with the error text set when `out` is too small.
 */
size_t zdtd_package_ids_build(uint8_t release_type, int32_t major, int32_t minor, int32_t build,
                              uint8_t *out, size_t out_capacity);

/*
 * One world spawn point, as `SpawnPointList` carries it. `active_in_game_mode` of -1 means
 * every game mode, which is stock's default for world spawns.
 */
typedef struct zdtd_spawn_point {
    float x;
    float y;
    float z;
    float heading;
    int32_t team;
    int32_t active_in_game_mode;
} zdtd_spawn_point;

/*
 * Build a `NetPackageWorldSpawnPoints` body: the list version, the count, then each point.
 * Returns the bytes written, or 0 with the error text set when `out` is too small or `count`
 * exceeds the 256 points one call takes.
 */
size_t zdtd_spawn_points_build(const zdtd_spawn_point *points, size_t count, uint8_t *out,
                               size_t out_capacity);

/*
 * Build a `NetPackageChunkClusterInfo` body: the cluster's name, its chunk bounds, the
 * infinite flag and its position. A true `b_infinite` is an infinite world, whose bounds are
 * the cache defaults; false is a fixed-size world, whose bounds are the provider's. Returns
 * the bytes written, or 0 with the error text set when `out` is too small or `name` is NULL.
 */
size_t zdtd_chunk_cluster_build(const uint8_t *name, size_t name_length, int32_t min_x,
                                int32_t min_y, int32_t max_x, int32_t max_y, uint8_t b_infinite,
                                float pos_x, float pos_y, float pos_z, uint8_t *out,
                                size_t out_capacity);

/*
 * Build a `NetPackageWorldInfo` body: the game mode, the level and game names `name`, the
 * all-zero-guid form this build sends, no player list, zero ticks, `fixedSizeCC` false (a
 * stock map loads its own splat files; true makes the client's terrain go grey), no first-time
 * join, an empty hash table and a zero world-data size. Returns the bytes written, or 0 with
 * the error text set when `out` is too small or `name` is NULL.
 */
size_t zdtd_world_info_build(const uint8_t *name, size_t name_length, uint8_t *out,
                             size_t out_capacity);

/*
 * A LiteNet connect request's fixed part. `data_length` counts the bytes after the target
 * address, which is where the connect key and the peer's payload live.
 */
typedef struct zdtd_connect_request {
    int64_t connection_time;
    uint8_t connection_number;
    int32_t peer_id;
    size_t data_length;
} zdtd_connect_request;

/*
 * Parse the first packet a client sends. Returns 1 and fills `out`, or 0 with the error text
 * set: not a connect request, another protocol id, or a truncated packet.
 */
int32_t zdtd_connect_request_parse(const uint8_t *raw, size_t length, zdtd_connect_request *out);

/*
 * Build the accept a server answers a connect request with. Returns the bytes written, or 0
 * with the error text set when `out` is too small.
 */
size_t zdtd_connect_accept_build(uint8_t connection_number, int64_t connection_time,
                                 uint8_t connect_num, int32_t local_peer_id, uint8_t *out,
                                 size_t out_capacity);

/*
 * Build the request a client dials with. `address` is the 16 or 28 byte target the packet
 * carries; `connect_key` is the server password (NULL with length 0 when the server has none).
 * Returns the bytes written, or 0 with the error text set when the address size is not 16 or
 * 28, a pointer is NULL, or `out` is too small.
 */
size_t zdtd_connect_request_build(int64_t connection_time, uint8_t connection_number,
                                  int32_t peer_id, const uint8_t *address, size_t address_length,
                                  const uint8_t *connect_key, size_t connect_key_length,
                                  uint8_t *out, size_t out_capacity);

/*
 * The accept as the client reads it: the connection time the server echoed, the connection
 * number on its first byte, the id the server gave itself in that connection and the peer id
 * of the other side. `reused` is LiteNetLib's reused-connection flag.
 */
typedef struct zdtd_connect_accept {
    int64_t connection_time;
    uint8_t connection_number;
    uint8_t connect_num;
    uint8_t reused;
    int32_t local_peer_id;
} zdtd_connect_accept;

/*
 * Read the accept a server answers a connect request with. Returns 1 and fills `out`, or 0 with
 * the error text set when the bytes are short or carry another property.
 */
int32_t zdtd_connect_accept_parse(const uint8_t *raw, size_t length, zdtd_connect_accept *out);

/*
 * One datagram's shape, which is what a receive loop reads before it looks at a payload: the
 * property in the first byte (`PacketProperty`'s ordinal), the peer's connection number in its
 * high bits, and for a channeled packet its sequence, channel, fragment identity and where the
 * user bytes start.
 */
typedef struct zdtd_packet_header {
    uint8_t property;
    uint8_t connection_number;
    uint16_t sequence;
    uint8_t channel;
    uint8_t fragmented;
    uint16_t fragment_id;
    uint16_t fragment_part;
    uint16_t fragment_total;
    size_t user_offset;
    size_t user_length;
} zdtd_packet_header;

/*
 * Read one datagram's header. Returns 1 and fills `out`, or 0 with the error text set when the
 * bytes are shorter than a header or carry a framing this build refuses.
 */
int32_t zdtd_packet_parse(const uint8_t *raw, size_t length, zdtd_packet_header *out);

/*
 * `NetPackageEntityPosAndRot`'s body, read out of the wire. `wire_length` is where the stock
 * body ends: a quaternion rotation branch makes the length variable and a peer may append
 * trailing bytes, so a relay forwards `body[0..wire_length]`, never the raw slice.
 */
typedef struct zdtd_motion {
    int32_t entity_id;
    float x;
    float y;
    float z;
    float yaw;
    uint8_t on_ground;
    size_t wire_length;
} zdtd_motion;

/*
 * Read a NetPackageEntityPosAndRot body (NetPackageEntityTeleport rides the same wire).
 * Returns 1 and fills `out`, or 0 with the error text set when the body is short or a
 * coordinate is outside the world bound.
 */
int32_t zdtd_entity_pos_and_rot_parse(const uint8_t *body, size_t length, zdtd_motion *out);

/*
 * Build a NetPackageEntityPosAndRot body for a client's own movement: the entity id, its
 * position, a zero euler rotation (the bUseQRotation false branch) and the ground flag.
 * Returns the bytes written, or 0 with the error text set when `out` is too small.
 */
size_t zdtd_entity_pos_and_rot_build(int32_t entity_id, float x, float y, float z,
                                     uint8_t on_ground, uint8_t *out, size_t out_capacity);

/*
 * The head of a NetPackageEntitySpawn body: the targeted entity's id, its class, its creation
 * id, its file version and where it stands. The class-specific tail behind it is not read;
 * `wire_head_len` is the head's length, not the body's.
 */
typedef struct zdtd_spawn_head {
    int32_t entity_id;
    int32_t entity_class;
    int32_t creation_id;
    uint8_t file_version;
    float x;
    float y;
    float z;
    size_t wire_head_len;
} zdtd_spawn_head;

/*
 * Read a NetPackageEntitySpawn body's head. Returns 1 and fills `out`, or 0 with the error text
 * set when the body is short.
 */
int32_t zdtd_entity_spawn_parse(const uint8_t *body, size_t length, zdtd_spawn_head *out);

/*
 * The head of a NetPackagePlayerId body: the player's entity id and team, the first two fields
 * of the package's write order. The player-data blob behind them is not read.
 */
typedef struct zdtd_player_id {
    int32_t entity_id;
    int16_t team;
} zdtd_player_id;

/*
 * Read a NetPackagePlayerId body's head. Returns 1 and fills `out`, or 0 with the error text
 * set when the body is short.
 */
int32_t zdtd_player_id_parse(const uint8_t *body, size_t length, zdtd_player_id *out);

/*
 * NetPackagePlayerSpawnedInWorld's body: the respawn reason, the spawn point and the entity that
 * now exists there (write order: reason i32 | x,y,z i32 | entityId i32).
 */
typedef struct zdtd_spawned {
    int32_t reason;
    int32_t x;
    int32_t y;
    int32_t z;
    int32_t entity_id;
} zdtd_spawned;

/*
 * Read a NetPackagePlayerSpawnedInWorld body. Returns 1 and fills `out`, or 0 with the error
 * text set when the body is short.
 */
int32_t zdtd_spawned_parse(const uint8_t *body, size_t length, zdtd_spawned *out);

/*
 * NetPackageEntityRemove's body: the entity that left and why (stock's
 * EnumRemoveEntityReason: 0 undef, 1 unloaded, 2 killed, 3 despawned, 4 captured).
 */
typedef struct zdtd_removed {
    int32_t entity_id;
    uint8_t reason;
} zdtd_removed;

/*
 * Read a NetPackageEntityRemove body. Returns 1 and fills `out`, or 0 with the error text set
 * when the body is short.
 */
int32_t zdtd_entity_remove_parse(const uint8_t *body, size_t length, zdtd_removed *out);

/*
 * NetPackageEntityStatChanged's body: the entity, the instigator, the stat kind (0 health,
 * 1 stamina, ...) and its value, maximum and maximum modifier.
 */
typedef struct zdtd_stat_changed {
    int32_t entity_id;
    int32_t instigator_id;
    uint8_t kind;
    float value;
    float max;
    float max_modifier;
} zdtd_stat_changed;

/*
 * Read a NetPackageEntityStatChanged body. Returns 1 and fills `out`, or 0 with the error text
 * set when the body is short.
 */
int32_t zdtd_entity_stat_parse(const uint8_t *body, size_t length, zdtd_stat_changed *out);

/*
 * NetPackageSetAttackTarget's body: which entity attacks, and its target (-1 is none).
 */
typedef struct zdtd_attack_target {
    int32_t entity_id;
    int32_t target_id;
} zdtd_attack_target;

/*
 * Read a NetPackageSetAttackTarget body. Returns 1 and fills `out`, or 0 with the error text set
 * when the body is short.
 */
int32_t zdtd_entity_attack_target_parse(const uint8_t *body, size_t length,
                                        zdtd_attack_target *out);

/*
 * The reliability engine, for a host that owns the socket (decision 0053): sequences, acks,
 * retransmits, fragmentation, reassembly and merged mailboxes, with a queue on each side. The
 * caller feeds datagrams in, drains the ones the peer wants sent, and ticks its timers; the
 * join's own policy stays in the host.
 *
 * Ownership: a handle is one thread's and must not be used after release.
 */
typedef struct zdtd_peer zdtd_peer;

/*
 * Create a peer for one connection. `connection_number` is the value the packet header's high
 * bits carry, and the two ids are what the engine reports on the wire. Returns 1 and writes the
 * handle, or 0 with the error text set.
 */
int32_t zdtd_peer_create(uint8_t connection_number, int32_t remote_id, int32_t local_id,
                         zdtd_peer **out_peer);

/* Release a peer. A NULL handle is ignored. */
void zdtd_peer_release(zdtd_peer *peer);

/*
 * Hand one received datagram to the peer. Returns 1 when a user payload was delivered (read it
 * with zdtd_peer_deliver before the next receive), 0 when the datagram was an ack, a probe or a
 * fragment of a larger message, or -1 with the error text set when the peer refused it.
 */
int32_t zdtd_peer_receive(zdtd_peer *peer, const uint8_t *datagram, size_t length);

/*
 * Copy the payload the last receive delivered into `out` and clear it. Returns its length, or 0
 * when there is none or `out` is too small.
 */
size_t zdtd_peer_deliver(zdtd_peer *peer, uint8_t *out, size_t capacity);

/* Run the engine's timers: retransmits that are due and ack flushes. Call once a frame. */
int32_t zdtd_peer_tick(zdtd_peer *peer);

/*
 * Copy one queued datagram into `out` and drop it from the queue. Returns its length, or 0 when
 * the queue is empty or `out` is too small.
 */
size_t zdtd_peer_poll(zdtd_peer *peer, uint8_t *out, size_t capacity);

/* Queue one reliable message, fragmented to the peer's packet size. Returns 1 when taken. */
int32_t zdtd_peer_send_reliable(zdtd_peer *peer, const uint8_t *data, size_t length);

/* Queue one unreliable datagram. Returns 1 when queued. */
int32_t zdtd_peer_send_unreliable(zdtd_peer *peer, const uint8_t *data, size_t length);

#ifdef __cplusplus
}
#endif

#endif /* ZDTD_H */
