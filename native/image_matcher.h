#ifndef IMAGE_MATCHER_H
#define IMAGE_MATCHER_H

#include <stdint.h>

extern "C" {
    uint64_t calculateImageHash(const uint8_t* pixels);
    int compareHashes(uint64_t hash1, uint64_t hash2);
    void findDuplicates(
        const uint64_t* hashes,
        const char** paths,
        int count,
        int threshold,
        void (*callback)(const char* image1, const char* image2, int similarity)
    );
    
    // Extended version for column-wise dHash to catch vertical shifts
    uint64_t calculateImageHashExtended(const uint8_t* pixels);
}

#endif