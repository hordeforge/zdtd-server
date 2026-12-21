/*
 * Smoke test for the libzdtd C ABI. Linking this program proves the static
 * archive is produced and exports the whole surface; running it proves the
 * version, lifecycle and tick contracts.
 */

#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "zdtd.h"

static int report_failure(const char *call) {
    char message[256];
    size_t n = zdtd_last_error(message, sizeof message);
    if (n == 0) {
        fprintf(stderr, "abi-smoke: %s failed without error text\n", call);
    } else {
        fprintf(stderr, "abi-smoke: %s failed: %s\n", call, message);
    }
    return 1;
}

int main(void) {
    uint32_t version = zdtd_abi_version();
    if (version != ZDTD_ABI_VERSION) {
        fprintf(stderr, "abi-smoke: ABI mismatch: library %u, header %u\n",
                (unsigned)version, (unsigned)ZDTD_ABI_VERSION);
        return 1;
    }

    zdtd_world *world = zdtd_create();
    if (world == NULL) {
        return report_failure("zdtd_create");
    }

    for (int i = 0; i < 3; i++) {
        int32_t status = zdtd_tick(world, 0.05f);
        if (status != ZDTD_OK) {
            zdtd_destroy(world);
            return report_failure("zdtd_tick");
        }
    }

    char message[256];
    if (zdtd_last_error(message, sizeof message) != 0) {
        fprintf(stderr, "abi-smoke: successful calls left error text: %s\n", message);
        zdtd_destroy(world);
        return 1;
    }

    uint8_t address[16] = {0};
    address[10] = 0xff;
    address[11] = 0xff;
    address[12] = 127;
    address[15] = 1;
    uint8_t packet[64];
    size_t request_length = zdtd_connect_request_build(123456789, 1, 7, address, sizeof address,
                                                       (const uint8_t *)"hunter2", 7, packet,
                                                       sizeof packet);
    if (request_length == 0) {
        zdtd_destroy(world);
        return report_failure("zdtd_connect_request_build");
    }
    zdtd_connect_request request;
    if (zdtd_connect_request_parse(packet, request_length, &request) != 1) {
        zdtd_destroy(world);
        return report_failure("zdtd_connect_request_parse");
    }
    size_t accept_length = zdtd_connect_accept_build(request.connection_number,
                                                     request.connection_time, 42, 11, packet,
                                                     sizeof packet);
    if (accept_length == 0) {
        zdtd_destroy(world);
        return report_failure("zdtd_connect_accept_build");
    }
    zdtd_connect_accept accept;
    if (zdtd_connect_accept_parse(packet, accept_length, &accept) != 1) {
        zdtd_destroy(world);
        return report_failure("zdtd_connect_accept_parse");
    }
    if (accept.connect_num != 42 || accept.local_peer_id != 11) {
        fprintf(stderr, "abi-smoke: an accept reads back another pair\n");
        zdtd_destroy(world);
        return 1;
    }

    /* The large-body decode: frame a package, read it through the allocating call and free
     * the body, so the symbol pair is linked and its ownership contract is exercised. */
    uint8_t body_in[5] = {1, 2, 3, 4, 5};
    uint8_t framed[64];
    size_t framed_len = zdtd_frame_encode("NetPackageChunk", strlen("NetPackageChunk"), body_in,
                                          sizeof body_in, framed, sizeof framed);
    if (framed_len == 0) {
        zdtd_destroy(world);
        return report_failure("zdtd_frame_encode");
    }
    char name[64];
    size_t name_len = 0;
    uint8_t *body_out = NULL;
    size_t body_len = 0;
    if (zdtd_frame_decode_alloc(framed, framed_len, name, sizeof name, &name_len, &body_out,
                                &body_len) != 1) {
        zdtd_destroy(world);
        return report_failure("zdtd_frame_decode_alloc");
    }
    if (body_len != sizeof body_in || memcmp(body_out, body_in, body_len) != 0) {
        fprintf(stderr, "abi-smoke: the alloc decode read another body\n");
        zdtd_frame_bytes_free(body_out, body_len);

    /* The motion parser: entityId | pos.x,y,z | q flag | euler x3 | onGround. */
    uint8_t motion_body[30] = {0};
    motion_body[0] = 0x6B; /* entity 107 */
    zdtd_motion motion;
    if (zdtd_entity_pos_and_rot_parse(motion_body, sizeof motion_body, &motion) != 1) {
        zdtd_destroy(world);
        return report_failure("zdtd_entity_pos_and_rot_parse");
    }
    if (motion.entity_id != 107) {
        fprintf(stderr, "abi-smoke: the motion read entity %d\n", (int)motion.entity_id);
        zdtd_destroy(world);
        return 1;
    }

    /* The spawn head: entityId i32 | fileVersion u8 | class i32 | id i32 | lifetime f32 | xyz. */
    uint8_t spawn_head[29] = {0};
    spawn_head[0] = 0x7A; /* entity 122 */
    spawn_head[4] = 36;   /* file version */
    zdtd_spawn_head head;
    if (zdtd_entity_spawn_parse(spawn_head, sizeof spawn_head, &head) != 1) {
        zdtd_destroy(world);
        return report_failure("zdtd_entity_spawn_parse");
    }
    if (head.entity_id != 122 || head.file_version != 36) {
        fprintf(stderr, "abi-smoke: the spawn head reads entity %d version %u\n",
                (int)head.entity_id, (unsigned)head.file_version);
        zdtd_destroy(world);
        return 1;
    }

    /* The pos-and-rot builder: the body a client sends for its own movement. */
    uint8_t move_body[30];
    size_t move_len = zdtd_entity_pos_and_rot_build(107, 12.5f, 70.25f, -3.75f, 1, move_body,
                                                    sizeof move_body);
    if (move_len == 0) {
        zdtd_destroy(world);
        return report_failure("zdtd_entity_pos_and_rot_build");
    }
    zdtd_motion moved;
    if (zdtd_entity_pos_and_rot_parse(move_body, move_len, &moved) != 1 || moved.entity_id != 107) {
        fprintf(stderr, "abi-smoke: the built move does not parse back\n");
        zdtd_destroy(world);
        return 1;
    }

    /* The player id head: entityId i32 | team i16, then the player-data blob. */
    uint8_t player_id[6] = {0};
    player_id[0] = 0x78; /* entity 120 */
    player_id[4] = 1;    /* team 1 */
    zdtd_player_id player;
    if (zdtd_player_id_parse(player_id, sizeof player_id, &player) != 1) {
        zdtd_destroy(world);
        return report_failure("zdtd_player_id_parse");
    }
    if (player.entity_id != 120 || player.team != 1) {
        fprintf(stderr, "abi-smoke: the player id reads entity %d team %d\n",
                (int)player.entity_id, (int)player.team);
        zdtd_destroy(world);
        return 1;
    }

    /* The attack-target body: entityId i32 | targetId i32. */
    uint8_t attack_body[8] = {0};
    attack_body[0] = 0x7A; /* entity 122 */
    attack_body[4] = 0x6B; /* target 107 */
    zdtd_attack_target attack;
    if (zdtd_entity_attack_target_parse(attack_body, sizeof attack_body, &attack) != 1 ||
        attack.entity_id != 122 || attack.target_id != 107) {
        fprintf(stderr, "abi-smoke: the attack-target body does not parse\n");
        zdtd_destroy(world);
        return 1;
    }

    /* The stat body: entityId | instigator | kind | value | max | maxModifier. */
    uint8_t stat_body[21] = {0};
    stat_body[0] = 0x7A;  /* entity 122 */
    stat_body[8] = 0;     /* health */
    zdtd_stat_changed stat;
    if (zdtd_entity_stat_parse(stat_body, sizeof stat_body, &stat) != 1 ||
        stat.entity_id != 122 || stat.kind != 0) {
        fprintf(stderr, "abi-smoke: the stat body does not parse\n");
        zdtd_destroy(world);
        return 1;
    }

    /* The remove body: entityId i32 | reason u8. */
    uint8_t remove_body[5] = {0};
    remove_body[0] = 0x7A; /* entity 122 */
    remove_body[4] = 2;    /* killed */
    zdtd_removed removed;
    if (zdtd_entity_remove_parse(remove_body, sizeof remove_body, &removed) != 1 ||
        removed.entity_id != 122 || removed.reason != 2) {
        fprintf(stderr, "abi-smoke: the remove body does not parse\n");
        zdtd_destroy(world);
        return 1;
    }

    /* The spawned body: reason i32 | x,y,z i32 | entityId i32. */
    uint8_t spawned_body[20] = {0};
    spawned_body[16] = 107; /* entity id at offset 16 */
    zdtd_spawned spawned;
    if (zdtd_spawned_parse(spawned_body, sizeof spawned_body, &spawned) != 1 ||
        spawned.entity_id != 107) {
        fprintf(stderr, "abi-smoke: the spawned body does not parse\n");
        zdtd_destroy(world);
        return 1;
    }
        zdtd_destroy(world);
        return 1;
    }
    zdtd_frame_bytes_free(body_out, body_len);

    /* The motion parser: entityId | pos.x,y,z | q flag | euler x3 | onGround. */
    uint8_t motion_body[30] = {0};
    motion_body[0] = 0x6B; /* entity 107 */
    zdtd_motion motion;
    if (zdtd_entity_pos_and_rot_parse(motion_body, sizeof motion_body, &motion) != 1) {
        zdtd_destroy(world);
        return report_failure("zdtd_entity_pos_and_rot_parse");
    }
    if (motion.entity_id != 107) {
        fprintf(stderr, "abi-smoke: the motion read entity %d\n", (int)motion.entity_id);
        zdtd_destroy(world);
        return 1;
    }

    /* The spawn head: entityId i32 | fileVersion u8 | class i32 | id i32 | lifetime f32 | xyz. */
    uint8_t spawn_head[29] = {0};
    spawn_head[0] = 0x7A; /* entity 122 */
    spawn_head[4] = 36;   /* file version */
    zdtd_spawn_head head;
    if (zdtd_entity_spawn_parse(spawn_head, sizeof spawn_head, &head) != 1) {
        zdtd_destroy(world);
        return report_failure("zdtd_entity_spawn_parse");
    }
    if (head.entity_id != 122 || head.file_version != 36) {
        fprintf(stderr, "abi-smoke: the spawn head reads entity %d version %u\n",
                (int)head.entity_id, (unsigned)head.file_version);
        zdtd_destroy(world);
        return 1;
    }

    /* The pos-and-rot builder: the body a client sends for its own movement. */
    uint8_t move_body[30];
    size_t move_len = zdtd_entity_pos_and_rot_build(107, 12.5f, 70.25f, -3.75f, 1, move_body,
                                                    sizeof move_body);
    if (move_len == 0) {
        zdtd_destroy(world);
        return report_failure("zdtd_entity_pos_and_rot_build");
    }
    zdtd_motion moved;
    if (zdtd_entity_pos_and_rot_parse(move_body, move_len, &moved) != 1 || moved.entity_id != 107) {
        fprintf(stderr, "abi-smoke: the built move does not parse back\n");
        zdtd_destroy(world);
        return 1;
    }

    /* The player id head: entityId i32 | team i16, then the player-data blob. */
    uint8_t player_id[6] = {0};
    player_id[0] = 0x78; /* entity 120 */
    player_id[4] = 1;    /* team 1 */
    zdtd_player_id player;
    if (zdtd_player_id_parse(player_id, sizeof player_id, &player) != 1) {
        zdtd_destroy(world);
        return report_failure("zdtd_player_id_parse");
    }
    if (player.entity_id != 120 || player.team != 1) {
        fprintf(stderr, "abi-smoke: the player id reads entity %d team %d\n",
                (int)player.entity_id, (int)player.team);
        zdtd_destroy(world);
        return 1;
    }

    /* The attack-target body: entityId i32 | targetId i32. */
    uint8_t attack_body[8] = {0};
    attack_body[0] = 0x7A; /* entity 122 */
    attack_body[4] = 0x6B; /* target 107 */
    zdtd_attack_target attack;
    if (zdtd_entity_attack_target_parse(attack_body, sizeof attack_body, &attack) != 1 ||
        attack.entity_id != 122 || attack.target_id != 107) {
        fprintf(stderr, "abi-smoke: the attack-target body does not parse\n");
        zdtd_destroy(world);
        return 1;
    }

    /* The stat body: entityId | instigator | kind | value | max | maxModifier. */
    uint8_t stat_body[21] = {0};
    stat_body[0] = 0x7A;  /* entity 122 */
    stat_body[8] = 0;     /* health */
    zdtd_stat_changed stat;
    if (zdtd_entity_stat_parse(stat_body, sizeof stat_body, &stat) != 1 ||
        stat.entity_id != 122 || stat.kind != 0) {
        fprintf(stderr, "abi-smoke: the stat body does not parse\n");
        zdtd_destroy(world);
        return 1;
    }

    /* The remove body: entityId i32 | reason u8. */
    uint8_t remove_body[5] = {0};
    remove_body[0] = 0x7A; /* entity 122 */
    remove_body[4] = 2;    /* killed */
    zdtd_removed removed;
    if (zdtd_entity_remove_parse(remove_body, sizeof remove_body, &removed) != 1 ||
        removed.entity_id != 122 || removed.reason != 2) {
        fprintf(stderr, "abi-smoke: the remove body does not parse\n");
        zdtd_destroy(world);
        return 1;
    }

    /* The spawned body: reason i32 | x,y,z i32 | entityId i32. */
    uint8_t spawned_body[20] = {0};
    spawned_body[16] = 107; /* entity id at offset 16 */
    zdtd_spawned spawned;
    if (zdtd_spawned_parse(spawned_body, sizeof spawned_body, &spawned) != 1 ||
        spawned.entity_id != 107) {
        fprintf(stderr, "abi-smoke: the spawned body does not parse\n");
        zdtd_destroy(world);
        return 1;
    }

    zdtd_destroy(world);
    printf("abi-smoke: ok abi=%u ticks=3\n", (unsigned)version);
    return 0;
}
