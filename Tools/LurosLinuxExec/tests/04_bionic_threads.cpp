#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <mutex>
#include <set>
#include <sys/syscall.h>
#include <thread>
#include <unistd.h>
#include <vector>

static thread_local uint64_t g_tls_marker = 0;

int main() {
    const pid_t main_pid = getpid();
    const pid_t main_tid = static_cast<pid_t>(syscall(SYS_gettid));

    constexpr int kNumThreads = 8;
    constexpr int kItersPerThread = 50;

    std::mutex mu;
    std::condition_variable cv;
    int queue_count = 0;
    uint64_t total_consumed = 0;
    bool producers_done = false;
    std::set<pid_t> observed_tids;
    std::atomic<int> tls_errors{0};

    std::thread consumer([&]() {
        g_tls_marker = 0xCAFEBABE00000099ULL;
        while (true) {
            std::unique_lock<std::mutex> lk(mu);
            cv.wait(lk, [&]() { return queue_count > 0 || producers_done; });
            if (queue_count == 0 && producers_done) break;
            queue_count--;
            total_consumed++;
            lk.unlock();
            cv.notify_all();
        }
        if (g_tls_marker != 0xCAFEBABE00000099ULL) {
            tls_errors.fetch_add(1);
        }
    });

    std::vector<std::thread> workers;
    workers.reserve(kNumThreads);
    for (int t = 0; t < kNumThreads; t++) {
        workers.emplace_back([&, t]() {
            const uint64_t expected_tls = 0x1111000000000000ULL + static_cast<uint64_t>(t + 1);
            g_tls_marker = expected_tls;
            pid_t tid = static_cast<pid_t>(syscall(SYS_gettid));
            {
                std::lock_guard<std::mutex> lk(mu);
                observed_tids.insert(tid);
            }

            for (int i = 0; i < kItersPerThread; i++) {
                std::this_thread::yield();
                if (g_tls_marker != expected_tls) {
                    tls_errors.fetch_add(1);
                }
                {
                    std::unique_lock<std::mutex> lk(mu);
                    cv.wait(lk, [&]() { return queue_count < 16; });
                    queue_count++;
                }
                cv.notify_all();
            }
        });
    }

    for (auto &w : workers) {
        w.join();
    }
    {
        std::lock_guard<std::mutex> lk(mu);
        producers_done = true;
    }
    cv.notify_all();
    consumer.join();

    std::printf("main_pid=%d main_tid=%d unique_worker_tids=%zu consumed=%llu tls_errors=%d\n",
                static_cast<int>(main_pid),
                static_cast<int>(main_tid),
                observed_tids.size(),
                static_cast<unsigned long long>(total_consumed),
                tls_errors.load());

    if (observed_tids.size() != kNumThreads) return 1;
    if (observed_tids.count(main_tid) != 0) return 1;
    if (total_consumed != kNumThreads * kItersPerThread) return 1;
    if (tls_errors.load() != 0) return 1;

    std::printf("ALL THREAD CHECKS PASSED\n");
    return 0;
}
