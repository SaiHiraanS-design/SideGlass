// Turns the laptop's video format ([00 00 01][piece]...) into Apple's ([length][piece]...).
// Plain C with no Apple parts, so it can be tested anywhere.
#include <stddef.h>
#include <stdint.h>
#include <string.h>

typedef struct { const uint8_t *sps, *pps; size_t spsSize, ppsSize; } SGParameters;

/// `out` needs room for size + 4 * (size / 4 + 1) bytes. Returns the number of bytes written.
static size_t SGConvert(const uint8_t *in, size_t size, uint8_t *out, SGParameters *found) {
    size_t written = 0, i = 0;
    while (i + 3 <= size && !(in[i] == 0 && in[i + 1] == 0 && in[i + 2] == 1)) i++;
    while (i + 3 < size) {
        size_t start = i + 3, end = start;
        while (end < size && !(end + 3 <= size && in[end] == 0 && in[end + 1] == 0 && in[end + 2] == 1)) end++;
        i = end;
        while (end > start && in[end - 1] == 0) end--;      // padding, or the first zero of a longer start code
        size_t n = end - start;
        if (n == 0) continue;
        int type = in[start] & 31;
        if (type == 7) { found->sps = in + start; found->spsSize = n; continue; }
        if (type == 8) { found->pps = in + start; found->ppsSize = n; continue; }
        if (type == 9) continue;                            // a marker Apple's decoder doesn't need
        out[written] = (uint8_t)(n >> 24); out[written + 1] = (uint8_t)(n >> 16);
        out[written + 2] = (uint8_t)(n >> 8); out[written + 3] = (uint8_t)n;
        memcpy(out + written + 4, in + start, n);
        written += 4 + n;
    }
    return written;
}
