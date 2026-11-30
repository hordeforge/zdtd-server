/*
 * zdtd.h - C ABI for the embeddable zdtd simulation library (libzdtd).
 *
 * ABI version: 2 (ZDTD_ABI_VERSION). The value returned by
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

#define ZDTD_ABI_VERSION 2u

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

#ifdef __cplusplus
}
#endif

#endif /* ZDTD_H */
