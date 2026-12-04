#ifndef ROG_FIRMWARE_IDENTITY_H
#define ROG_FIRMWARE_IDENTITY_H
#include <stdint.h>
#include <stddef.h>

// Reviewed runtime GA503QR DSDT exported from AppleACPIPlatformExpert on
// 2026-09-16. SHA-256 provenance is in Bridge/README.md.
// FNV-1a is a version/misidentification guard, not a security signature.
static inline bool ROGMatchesReviewedDSDT(const uint8_t *bytes, size_t size) {
    if (!bytes || size != 53228 || bytes[0] != 'D' || bytes[1] != 'S' ||
        bytes[2] != 'D' || bytes[3] != 'T') return false;
    uint32_t length = 0;
    for (unsigned i = 0; i < 4; ++i) length |= (uint32_t)bytes[4 + i] << (i * 8);
    if (length != size) return false;
    uint64_t hash = 14695981039346656037ULL;
    uint8_t checksum = 0;
    for (size_t i = 0; i < size; ++i) {
        checksum = (uint8_t)(checksum + bytes[i]);
        hash = (hash ^ bytes[i]) * 1099511628211ULL;
    }
    return checksum == 0 && hash == 0xca55294488927e4bULL;
}
#endif
