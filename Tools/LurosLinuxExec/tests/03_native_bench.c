#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static volatile uint64_t g_sink = 0;

static uint64_t run_sieve(uint32_t limit) {
    uint8_t *is_comp = (uint8_t *)calloc(limit + 1, 1);
    if (!is_comp) return 0;
    for (uint32_t p = 2; (uint64_t)p * p <= limit; p++) {
        if (!is_comp[p]) {
            for (uint32_t m = p * p; m <= limit; m += p) {
                is_comp[m] = 1;
            }
        }
    }
    uint64_t count = 0;
    uint64_t hash = 0x9E3779B97F4A7C15ULL;
    for (uint32_t i = 2; i <= limit; i++) {
        if (!is_comp[i]) {
            count++;
            hash ^= (uint64_t)i * 0xBF58476D1CE4E5B9ULL;
            hash = (hash << 13) | (hash >> 51);
        }
    }
    free(is_comp);
    return hash ^ count;
}

static uint64_t run_mix_loop(uint64_t iters) {
    uint64_t h = 0x123456789ABCDEF0ULL;
    for (uint64_t i = 0; i < iters; i++) {
        h ^= i + 0x9E3779B97F4A7C15ULL + (h << 6) + (h >> 2);
        h *= 0x2545F4914F6CDD1DULL;
    }
    return h;
}

int main(void) {
    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);

    uint64_t c1 = run_sieve(2000000);
    uint64_t c2 = run_mix_loop(20000000ULL);
    uint64_t checksum = c1 ^ c2;
    g_sink = checksum;

    clock_gettime(CLOCK_MONOTONIC, &t1);
    double ms = (double)(t1.tv_sec - t0.tv_sec) * 1000.0 + (double)(t1.tv_nsec - t0.tv_nsec) / 1e6;

    printf("checksum=0x%016llx elapsed=%.2f ms\n", (unsigned long long)g_sink, ms);
    return 0;
}
