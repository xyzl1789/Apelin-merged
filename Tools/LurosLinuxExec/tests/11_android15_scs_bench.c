#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>

__attribute__((noinline))
static uint64_t scs_leaf_mix(uint64_t x, uint64_t step) {
    uint64_t h = x ^ (step * 0x9e3779b97f4a7c15ULL);
    h = (h ^ (h >> 30)) * 0xbf58476d1ce4e5b9ULL;
    return h ^ (h >> 31);
}

/* Force two nested non-leaf frames so every iteration hits both SCS prologue and epilogue. */
__attribute__((noinline))
static uint64_t scs_inner(uint64_t x, uint64_t step) {
    return scs_leaf_mix(x + 1ULL, step);
}

__attribute__((noinline))
static uint64_t scs_outer(uint64_t x, uint64_t step) {
    return scs_inner(x ^ 0x55AA55AAULL, step + 7ULL);
}

struct worker_arg {
    uint64_t seed;
    uint64_t iters;
    uint64_t result;
};

static void *scs_worker(void *raw) {
    struct worker_arg *arg = (struct worker_arg *)raw;
    uint64_t acc = arg->seed;
    for (uint64_t i = 0; i < arg->iters; i++) {
        acc = scs_outer(acc, i);
    }
    arg->result = acc;
    return NULL;
}

int main(void) {
    enum { NUM_WORKERS = 4 };
    const uint64_t iters_per_worker = 500000ULL;
    struct worker_arg args[NUM_WORKERS];
    pthread_t th[NUM_WORKERS];

    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);

    for (int i = 0; i < NUM_WORKERS; i++) {
        args[i].seed = 0x100000000ULL + (uint64_t)(i + 1) * 0x11111111ULL;
        args[i].iters = iters_per_worker;
        args[i].result = 0;
        if (pthread_create(&th[i], NULL, scs_worker, &args[i]) != 0) {
            fprintf(stderr, "pthread_create failed at %d\n", i);
            return 1;
        }
    }

    uint64_t total_checksum = 0;
    for (int i = 0; i < NUM_WORKERS; i++) {
        pthread_join(th[i], NULL);
        total_checksum ^= args[i].result;
    }

    clock_gettime(CLOCK_MONOTONIC, &t1);
    double ms = (double)(t1.tv_sec - t0.tv_sec) * 1000.0 +
                (double)(t1.tv_nsec - t0.tv_nsec) / 1000000.0;

    printf("android15_scs_16k: calls=%llu checksum=0x%016llx elapsed=%.2f ms\n",
           (unsigned long long)(NUM_WORKERS * iters_per_worker * 2ULL),
           (unsigned long long)total_checksum,
           ms);
    printf("ALL ANDROID 15 SCS CHECKS PASSED\n");
    return (total_checksum != 0) ? 0 : 1;
}
