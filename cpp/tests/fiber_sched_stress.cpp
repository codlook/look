// Stress test of the fiber scheduler (src/fiber_posix.cpp): thousands of fibers on several scheduler threads, woken
// from other threads, by pipes, by deadlines and by their own turn-yielding, in random order. Checked on every return:
//   * a wait on a pipe that says "readable" really has a byte to read (no spurious wake-up);
//   * a wait that says "timed out" really waited that long (no stale deadline);
//   * a timer wait lasts at least its time;
//   * every fiber finishes (no lost wake-up) and none runs after it is done (resume() asserts).
// The waiter patterns are the ones in the runtime: the channel wait (value.cpp: a record with a "queued" flag that the
// waker clears under a lock), the offload of long work (fiber_offload_run), timers, socket waits, preemption.
// `--control` adds one wake-up that no runtime path does (a fiber wakes itself and then waits on a pipe): the test
// must then FAIL, which shows it can see a spurious wake-up.
// Build: g++ -std=c++17 -O1 -g -UNDEBUG -Iinclude tests/fiber_sched_stress.cpp src/fiber_posix.cpp src/mem_budget.cpp
//        src/logger.cpp -o /tmp/fss -lpthread      Run: /tmp/fss [--control] [fibers] [ops] [seed]
#include "look/fiber.h"

#include <fcntl.h>
#include <poll.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <mutex>
#include <queue>
#include <random>
#include <thread>
#include <vector>

using look::Fiber;
using look::FiberScheduler;
using Clock = std::chrono::steady_clock;

static std::atomic<long> v_spurious{0}, v_early_timeout{0}, v_short_timer{0}, finished{0};
static std::atomic<long> n_chan{0}, n_offload{0}, n_timer{0}, n_pipe_ready{0}, n_pipe_timeout{0}, n_preempt{0};

// ── channel-like waiters woken by foreign threads ──
struct Waiter { std::shared_ptr<Fiber> f; FiberScheduler* s; bool* queued; };
static std::mutex w_mtx;
static std::deque<Waiter> waiters;
static std::atomic<bool> stop{false};

static void waker(unsigned seed) {
    std::mt19937 r(seed);
    while (!stop.load()) {
        {
            std::lock_guard<std::mutex> lk(w_mtx);
            for (int n = (int)(r() % 4); n >= 0 && !waiters.empty(); --n) {
                size_t i = r() % waiters.size();
                Waiter w = std::move(waiters[i]);
                waiters.erase(waiters.begin() + (long)i);
                *w.queued = false;
                w.s->resume_fiber(std::move(w.f));          // under the lock, as LookChannel::wake_fibers does
            }
        }
        if (r() % 3 == 0) std::this_thread::sleep_for(std::chrono::microseconds(r() % 200));
        else std::this_thread::yield();
    }
}

// ── a writer thread that writes one byte into a pipe after a delay ──
struct Write_ { Clock::time_point at; int fd; std::atomic<bool>* done; };
struct Later { bool operator()(const Write_& a, const Write_& b) const { return a.at > b.at; } };
static std::mutex q_mtx;
static std::condition_variable q_cv;
static std::priority_queue<Write_, std::vector<Write_>, Later> writes;

static void writer() {
    std::unique_lock<std::mutex> lk(q_mtx);
    while (!stop.load()) {
        if (writes.empty()) { q_cv.wait_for(lk, std::chrono::milliseconds(5)); continue; }
        auto at = writes.top().at;
        if (at > Clock::now()) { q_cv.wait_until(lk, at); continue; }
        Write_ w = writes.top();
        writes.pop();
        char c = 'x';
        if (write(w.fd, &c, 1) != 1) std::perror("write");
        w.done->store(true);
    }
}

static void fiber_body(unsigned seed, int ops, bool control) {
    std::mt19937 r(seed);
    FiberScheduler* sched = look::get_thread_scheduler();
    std::shared_ptr<Fiber> self = Fiber::current()->shared_from_this_fiber();
    int p[2];
    if (pipe(p) != 0) { std::perror("pipe"); std::abort(); }
    fcntl(p[0], F_SETFL, O_NONBLOCK);
    for (int i = 0; i < ops; ++i) {
        switch (r() % 5) {
        case 0: {                                           // the channel wait of value.cpp
            bool queued = true;
            { std::lock_guard<std::mutex> lk(w_mtx); waiters.push_back({self, sched, &queued}); }
            for (;;) {
                FiberScheduler::suspend_current();
                std::lock_guard<std::mutex> lk(w_mtx);
                if (!queued) break;
            }
            ++n_chan;
            break;
        }
        case 1: {                                           // long work on the offload pool
            int us = (int)(r() % 150);
            look::fiber_offload_run([us] { std::this_thread::sleep_for(std::chrono::microseconds(us)); });
            ++n_offload;
            break;
        }
        case 2: {                                           // a pure timer
            int ms = (int)(r() % 6);
            auto t0 = Clock::now();
            sched->wait_readable_tmo(self, -1, ms);
            if (Clock::now() - t0 < std::chrono::milliseconds(ms)) ++v_short_timer;
            ++n_timer;
            break;
        }
        case 3: {                                           // a socket wait: the byte may come before or after the limit
            int delay = (int)(r() % 8), limit = (int)(r() % 8) + 1;
            std::atomic<bool> written{false};
            { std::lock_guard<std::mutex> lk(q_mtx); writes.push({Clock::now() + std::chrono::milliseconds(delay), p[1], &written}); }
            q_cv.notify_one();
            if (control) sched->resume_fiber(self);         // the wake-up no runtime path does
            auto t0 = Clock::now();
            int rc = sched->wait_readable_tmo(self, p[0], limit);
            char c;
            if (rc == 1) {
                if (read(p[0], &c, 1) != 1) ++v_spurious;
                else ++n_pipe_ready;
            } else {
                if (Clock::now() - t0 < std::chrono::milliseconds(limit)) ++v_early_timeout;
                ++n_pipe_timeout;
            }
            while (!written.load()) sched->wait_readable_tmo(self, -1, 1);   // wait for the writer, then drain
            while (read(p[0], &c, 1) == 1) {}
            break;
        }
        default: {                                          // a long loop that gives up its turn
            auto t0 = Clock::now();
            while (Clock::now() - t0 < std::chrono::microseconds(1100)) {}
            for (int k = 0; k < 2048; ++k) look::preempt_point();
            ++n_preempt;
            break;
        }
        }
    }
    close(p[0]);
    close(p[1]);
    ++finished;
}

int main(int argc, char** argv) {
    bool control = argc > 1 && std::strcmp(argv[1], "--control") == 0;
    int a = control ? 2 : 1;
    int fibers = argc > a ? std::atoi(argv[a]) : 2000;
    int ops = argc > a + 1 ? std::atoi(argv[a + 1]) : 30;
    unsigned seed = argc > a + 2 ? (unsigned)std::atoi(argv[a + 2]) : 1u;
    const int threads = 4;

    std::thread w1(waker, seed * 7 + 1), w2(waker, seed * 7 + 2), wr(writer);
    std::atomic<bool> done{false};
    std::thread dog([&] {
        for (int i = 0; i < 1800 && !done.load(); ++i) std::this_thread::sleep_for(std::chrono::milliseconds(100));
        if (!done.load()) {
            std::printf("FAIL: a wake-up was lost: %ld of %d fibers finished after 180 s\n", finished.load(), fibers);
            std::fflush(stdout);
            std::_Exit(1);
        }
    });
    std::vector<std::thread> workers;
    for (int t = 0; t < threads; ++t) {
        workers.emplace_back([&, t] {
            FiberScheduler s;
            look::set_thread_scheduler(&s);
            for (int i = t; i < fibers; i += threads)
                s.spawn([=] { fiber_body(seed * 100000u + (unsigned)i, ops, control); }, 128 * 1024);
            // a fiber that waits for a foreign thread must be in waiting_, so the loop ends only when all are done
            s.run_until_complete();
            look::set_thread_scheduler(nullptr);
        });
    }
    for (auto& t : workers) t.join();
    done = true;
    stop = true;
    q_cv.notify_all();
    w1.join(); w2.join(); wr.join(); dog.join();

    std::printf("fibers %ld/%d, channel waits %ld, offloads %ld, timers %ld, pipe ready %ld, pipe timed out %ld, preemptions %ld\n",
                finished.load(), fibers, n_chan.load(), n_offload.load(), n_timer.load(), n_pipe_ready.load(),
                n_pipe_timeout.load(), n_preempt.load());
    std::printf("spurious readable %ld, early time-out %ld, short timer %ld\n", v_spurious.load(), v_early_timeout.load(),
                v_short_timer.load());
    bool ok = finished.load() == fibers && !v_spurious && !v_early_timeout && !v_short_timer;
    std::printf(ok ? "PASS: fiber scheduler stress\n" : "FAIL: fiber scheduler stress\n");
    return ok ? 0 : 1;
}
