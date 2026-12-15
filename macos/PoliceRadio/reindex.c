// Convert the validated per-track rows to per-landmark rows. A correct
// transpose produces exactly the advertised count for every landmark.
#include <stdint.h>

int transpose_posts(const uint32_t *bounds, const uint32_t *rows,
                    const uint64_t *offsets, uint64_t *cursor, uint32_t *result,
                    uint32_t tracks, uint32_t count) {
    if (tracks > (1u << 22) || bounds[0] || bounds[tracks] != count ||
        offsets[1u << 20] != count) return 1;
    for (uint32_t track = 0; track < tracks; track++) {
        if (bounds[track] > bounds[track+1] || bounds[track+1] > count) return 2;
        for (uint32_t i = bounds[track]; i < bounds[track+1]; i++) {
            const uint32_t hash = rows[i] & ((1u << 20) - 1);
            const uint32_t frame = rows[i] >> 20;
            if (frame >= 1024 || cursor[hash] >= offsets[hash+1]) return 3;
            result[cursor[hash]++] = (track << 10) | frame;
        }
    }
    return 0;
}
