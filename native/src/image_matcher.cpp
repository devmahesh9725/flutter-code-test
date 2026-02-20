#include <vector>
#include <stdint.h>
#include <algorithm>
#include <thread>
#include <mutex>
#include <numeric>
#include <unordered_map>
#include <set>
#include <array>
#include <cstring>
#include <sys/mman.h>
#include <fcntl.h>
#include <unistd.h>
#include <cmath>

#if defined(_MSC_VER)
#include <intrin.h>
#endif

extern "C" {

// 128-bit hash structure for high-accuracy matching
struct Hash128 {
    uint64_t h; // horizontal
    uint64_t v; // vertical
};

// Multi-level hash for progressive precision
struct MultiLevelHash {
    uint32_t level1_hash; // 4x4 grid (16-bit used)
    uint64_t level2_h;    // 9x9 horizontal
    uint64_t level2_v;    // 9x9 vertical
    uint64_t level3_h;    // 16x16 horizontal (lazy computed)
    uint64_t level3_v;    // 16x16 vertical (lazy computed)
    bool level3_computed = false;
};

// LSH Table for fast candidate lookup
struct LSHTable {
    static const int NUM_TABLES = 4;
    std::unordered_map<uint32_t, std::vector<int>> tables[NUM_TABLES];

    std::array<uint32_t, NUM_TABLES> generateKeys(uint64_t hash_h, uint64_t hash_v) {
        return {
            static_cast<uint32_t>((hash_h >> 32) ^ (hash_v >> 32)),
            static_cast<uint32_t>((hash_h & 0xFFFFFFFF) ^ (hash_v & 0xFFFFFFFF)),
            static_cast<uint32_t>(((hash_h >> 16) ^ hash_v) & 0xFFFFFFFF),
            static_cast<uint32_t>((hash_h ^ (hash_v >> 16)) & 0xFFFFFFFF)
        };
    }

    void insert(uint64_t hash_h, uint64_t hash_v, int imageId) {
        auto keys = generateKeys(hash_h, hash_v);
        for (int i = 0; i < NUM_TABLES; i++) {
            tables[i][keys[i]].push_back(imageId);
        }
    }

    void getCandidates(uint64_t hash_h, uint64_t hash_v, std::set<int>& candidates) {
        auto keys = generateKeys(hash_h, hash_v);
        for (int i = 0; i < NUM_TABLES; i++) {
            auto it = tables[i].find(keys[i]);
            if (it != tables[i].end()) {
                for (int id : it->second) {
                    candidates.insert(id);
                }
            }
        }
    }
};

// Memory-Mapped Store for massive galleries
class MemoryMappedHashStore {
private:
    int fd;
    size_t file_size;
    Hash128* mapped_region;
    size_t num_hashes;
    std::string file_path;

public:
    MemoryMappedHashStore(const std::string& path, size_t max_hashes) 
        : file_path(path), num_hashes(0), fd(-1), mapped_region((Hash128*)MAP_FAILED) {
        file_size = max_hashes * sizeof(Hash128);
        fd = open(file_path.c_str(), O_RDWR | O_CREAT, 0666);
        if (fd != -1) {
            if (ftruncate(fd, file_size) != -1) {
                mapped_region = static_cast<Hash128*>(
                    mmap(nullptr, file_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
                );
            }
        }
    }

    ~MemoryMappedHashStore() {
        if (mapped_region != MAP_FAILED) {
            msync(mapped_region, file_size, MS_SYNC);
            munmap(mapped_region, file_size);
        }
        if (fd != -1) close(fd);
        if (!file_path.empty()) unlink(file_path.c_str());
    }

    bool is_valid() const { return mapped_region != MAP_FAILED; }

    void appendBatch(const Hash128* batch, size_t count) {
        if (num_hashes + count > file_size / sizeof(Hash128)) return;
        std::memcpy(mapped_region + num_hashes, batch, count * sizeof(Hash128));
        num_hashes += count;
    }

    const Hash128* get_hashes() const { return mapped_region; }
    size_t size() const { return num_hashes; }
};

// DSU (Disjoint Set Union) for efficient grouping
struct DSU {
    std::vector<int> parent;
    DSU(int n) {
        parent.resize(n);
        std::iota(parent.begin(), parent.end(), 0);
    }
    int find(int i) {
        if (parent[i] == i) return i;
        return parent[i] = find(parent[i]);
    }
    void unite(int i, int j) {
        int root_i = find(i);
        int root_j = find(j);
        if (root_i != root_j) parent[root_i] = root_j;
    }
};

inline int countSetBits(uint64_t n) {
#if defined(_MSC_VER)
    return (int)__popcnt64(n);
#elif defined(__GNUC__) || defined(__clang__)
    return __builtin_popcountll(n);
#else
    int count = 0;
    while (n > 0) {
        n &= (n - 1);
        count++;
    }
    return count;
#endif
}

// Hierarchical Filtering: Stage 1 (Quick 32-bit check)
inline bool quickReject32(uint64_t h1, uint64_t h2, int threshold) {
    // If first 32 bits differ significantly, reject early
    return countSetBits((h1 >> 32) ^ (h2 >> 32)) > (threshold / 2);
}

// Hierarchical Filtering: Stage 2 (Full 64-bit check)
inline bool quickReject64(uint64_t h1, uint64_t h2, int threshold) {
    return countSetBits(h1 ^ h2) > threshold;
}

// Hierarchical Hamming Distance with early exits
inline int hammingDistance128Filtered(const Hash128& h1, const Hash128& h2, int threshold) {
    // Stage 1: Quick 32-bit horizontal check
    if (quickReject32(h1.h, h2.h, threshold)) return threshold + 1;

    // Stage 2: Full horizontal check
    int dist_h = countSetBits(h1.h ^ h2.h);
    if (dist_h > threshold) return threshold + 1;

    // Stage 3: Full vertical check
    int dist_v = countSetBits(h1.v ^ h2.v);
    return dist_h + dist_v;
}

// Helper to resize image to a small grid (for level 1 and level 3 hashes)
void resizeToGrid(const uint8_t* rgba, int srcWidth, int srcHeight, int gridSize, uint8_t* outGray) {
    float x_ratio = (float)srcWidth / (float)gridSize;
    float y_ratio = (float)srcHeight / (float)gridSize;

    for (int y = 0; y < gridSize; y++) {
        int y_start = (int)(y * y_ratio);
        int y_end = (int)((y + 1) * y_ratio);
        if (y_end > srcHeight) y_end = srcHeight;

        for (int x = 0; x < gridSize; x++) {
            int x_start = (int)(x * x_ratio);
            int x_end = (int)((x + 1) * x_ratio);
            if (x_end > srcWidth) x_end = srcWidth;

            uint32_t totalGray = 0;
            uint32_t count = 0;
            for (int sy = y_start; sy < y_end; sy++) {
                for (int sx = x_start; sx < x_end; sx++) {
                    const uint8_t* p = rgba + (sy * srcWidth + sx) * 4;
                    totalGray += (p[0] * 77 + p[1] * 150 + p[2] * 29) >> 8;
                    count++;
                }
            }
            outGray[y * gridSize + x] = (uint8_t)(count > 0 ? totalGray / count : 0);
        }
    }
}

// Level 1: 4x4 grid (16-bit hash)
uint32_t calculateLevel1Hash(const uint8_t* rgba, int srcWidth, int srcHeight) {
    uint8_t grid[16];
    resizeToGrid(rgba, srcWidth, srcHeight, 4, grid);
    uint32_t hash = 0;
    for (int i = 0; i < 15; i++) {
        if (grid[i] > grid[i + 1]) hash |= (1 << i);
    }
    return hash;
}

// 128-bit Dual dHash (Extremely Accurate)
// Now supports high-speed resizing from a larger source (e.g. 100x100) to the 9x9 grid
void calculateImageHash128(const uint8_t* rgba, int srcWidth, int srcHeight, Hash128* outHash) {
    if (!rgba || !outHash) return;

    uint8_t gray[81];
    
    if (srcWidth == 9 && srcHeight == 9) {
        // Fast path for pre-resized images
        for (int i = 0; i < 81; i++) {
            const uint8_t* p = rgba + (i * 4);
            gray[i] = (uint8_t)((p[0] * 77 + p[1] * 150 + p[2] * 29) >> 8);
        }
    } else {
        // High-accuracy Area Averaging (Box Filter)
        // This considers EVERY source pixel, preventing aliasing and accuracy loss
        float x_ratio = (float)srcWidth / 9.0f;
        float y_ratio = (float)srcHeight / 9.0f;

        for (int y = 0; y < 9; y++) {
            int y_start = (int)(y * y_ratio);
            int y_end = (int)((y + 1) * y_ratio);
            if (y_end > srcHeight) y_end = srcHeight;

            for (int x = 0; x < 9; x++) {
                int x_start = (int)(x * x_ratio);
                int x_end = (int)((x + 1) * x_ratio);
                if (x_end > srcWidth) x_end = srcWidth;

                uint32_t totalGray = 0;
                uint32_t count = 0;

                for (int sy = y_start; sy < y_end; sy++) {
                    for (int sx = x_start; sx < x_end; sx++) {
                        const uint8_t* p = rgba + (sy * srcWidth + sx) * 4;
                        // Grayscale conversion (Rec 601)
                        totalGray += (p[0] * 77 + p[1] * 150 + p[2] * 29) >> 8;
                        count++;
                    }
                }
                gray[y * 9 + x] = (uint8_t)(count > 0 ? totalGray / count : 0);
            }
        }
    }

    uint64_t h = 0;
    uint64_t v = 0;

    for (int y = 0; y < 8; y++) {
        const uint8_t* row = gray + (y * 9);
        for (int x = 0; x < 8; x++) {
            h = (h << 1) | (row[x] > row[x + 1] ? 1 : 0);
        }
    }

    for (int y = 0; y < 8; y++) {
        const uint8_t* rowCurr = gray + (y * 9);
        const uint8_t* rowNext = gray + ((y + 1) * 9);
        for (int x = 0; x < 8; x++) {
            v = (v << 1) | (rowCurr[x] > rowNext[x] ? 1 : 0);
        }
    }

    outHash->h = h;
    outHash->v = v;
}

// Batch hashing for extreme performance
void calculateImageHashesBatch(
    const uint8_t** rgbaArray,
    int srcWidth,
    int srcHeight,
    int count,
    Hash128* outHashes
) {
    if (!rgbaArray || !outHashes || count <= 0) return;

    unsigned int numThreads = std::thread::hardware_concurrency();
    if (numThreads <= 0) numThreads = 2;
    if (numThreads > 12) numThreads = 12;

    auto worker = [&](int start, int end) {
        for (int i = start; i < end; i++) {
            calculateImageHash128(rgbaArray[i], srcWidth, srcHeight, &outHashes[i]);
        }
    };

    std::vector<std::thread> pool;
    int chunk = (count + numThreads - 1) / numThreads;
    for (unsigned int i = 0; i < numThreads; i++) {
        int s = i * chunk;
        int e = std::min(s + chunk, count);
        if (s < e) pool.emplace_back(worker, s, e);
    }
    for (auto& t : pool) t.join();
}

// Optimized Parallel Grouping with LSH and Hierarchical Filtering
void findDuplicates128(
    const Hash128* hashes,
    const char** paths,
    int count,
    int threshold,
    void (*callback)(const char* image1, const char* image2, int similarity)
) {
    if (count <= 1 || !hashes || !paths || !callback) return;

    // Build LSH Index
    LSHTable lsh;
    for (int i = 0; i < count; i++) {
        if (hashes[i].h == 0 && hashes[i].v == 0) continue;
        lsh.insert(hashes[i].h, hashes[i].v, i);
    }

    unsigned int numThreads = std::thread::hardware_concurrency();
    if (numThreads <= 0) numThreads = 2;
    if (numThreads > 12) numThreads = 12;

    DSU dsu(count);
    std::mutex dsuMtx;

    auto worker = [&](int start, int end) {
        for (int i = start; i < end; i++) {
            Hash128 h1 = hashes[i];
            if (h1.h == 0 && h1.v == 0) continue;

            std::set<int> candidates;
            lsh.getCandidates(h1.h, h1.v, candidates);

            for (int j : candidates) {
                if (j <= i) continue; // Only compare forward
                
                Hash128 h2 = hashes[j];
                
                // Optimization 3 & 6: Hierarchical Filtering + Coarse Check
                // Stage 1: Quick 32-bit horizontal check (Coarse Level)
                if (quickReject32(h1.h, h2.h, threshold)) continue;

                // Stage 2: Full horizontal check
                int dist_h = countSetBits(h1.h ^ h2.h);
                if (dist_h > threshold) continue;

                // Stage 3: Full vertical check
                int dist_v = countSetBits(h1.v ^ h2.v);
                int total_dist = dist_h + dist_v;
                
                if (total_dist <= threshold) {
                    std::lock_guard<std::mutex> lock(dsuMtx);
                    dsu.unite(i, j);
                }
            }
        }
    };

    std::vector<std::thread> pool;
    int chunk = (count + numThreads - 1) / numThreads;
    for (unsigned int i = 0; i < numThreads; i++) {
        int s = i * chunk;
        int e = std::min(s + chunk, count);
        if (s < e) pool.emplace_back(worker, s, e);
    }

    for (auto& t : pool) t.join();

    // Report groups back to Dart
    for (int i = 0; i < count; i++) {
        int root = dsu.find(i);
        if (root != i) {
            Hash128 h1 = hashes[i];
            Hash128 h2 = hashes[root];
            int dist = countSetBits(h1.h ^ h2.h) + countSetBits(h1.v ^ h2.v);
            callback(paths[root], paths[i], dist);
        }
    }
}

} // extern "C"
