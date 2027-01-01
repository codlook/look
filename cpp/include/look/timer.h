#pragma once
#include <functional>
#include <atomic>
#include <mutex>
#include <condition_variable>
#include <thread>
#include <map>
#include <chrono>
#include <cstdint>

namespace look {

class TimerManager {
public:
    static TimerManager& instance();
    // Has the manager (and thread) been set up in this process? The warning at script end must not start a
    // thread just to ask, in a script that uses no timers.
    static bool exists();

    // Schedule one-shot callback after ms milliseconds. Returns timer id.
    int after(int ms, std::function<void()> cb);

    // Schedule repeating callback every ms milliseconds. Returns timer id.
    int every(int ms, std::function<void()> cb);

    // Cancel a scheduled timer.
    void cancel(int id);

    // Shutdown timer thread.
    void shutdown();

    // A hot reload ran setup again: cancel the REPEATING timers that belong to an older generation.
    // Setup re-registers its own timer::every calls, so without this every generation's timer kept
    // firing -- measured: after 7 reloads 8 generations' timers fired together, 80 ticks in 2 seconds
    // where one timer gives ~10, growing linearly with every deploy (repeated side effects: the same
    // mail sent once per generation). One-shots are LEFT ALONE: they fire once and disappear, they do
    // not accumulate, and dropping them would silently lose work a request had already scheduled.
    // Returns how many were cancelled.
    int cancel_repeating_before(uint64_t generation);

    // A setup attempt FAILED: cancel the repeating timers it registered before it threw. Its
    // routes never went live, so its timers must not run either -- and waiting for the next
    // successful reload to clear them would let a broken deploy keep ticking until then.
    int cancel_repeating_of(uint64_t generation);

    // (command line): timers still installed when the script ends -- one-shots (not yet
    // fired) and repeating ones. The warning at exit counts these.
    struct Pending { int once = 0; int repeating = 0; };
    Pending pending();
    // Is there an installed or currently running timer (channel deadlock: a callback may send).
    bool active();

    // timer::wait([ms]) -- waits until all one-shot timers have fired and finished their callbacks
    // (or until ms elapses); true = all finished. Does not wait for repeating ones (they never finish).
    bool wait_one_shots(int timeout_ms);

private:
    struct Entry {
        int id;
        std::chrono::steady_clock::time_point next_fire;
        int interval_ms = 0;   // 0 = one-shot, >0 = repeating
        std::function<void()> callback;
        bool cancelled = false;
        uint64_t generation = 0;   // the program generation that registered it (app_generation.h)
    };

    TimerManager();
    ~TimerManager();
    void run();

    std::atomic<int>     next_id_{1};
    std::mutex           mtx_;
    std::condition_variable cv_;
    std::map<int, Entry> entries_;
    std::thread          thread_;
    std::atomic<bool>    running_{true};
    bool                 dirty_ = false;   // under mtx_: the list changed -> the wait time is recomputed
    int                  running_cbs_ = 0; // under mtx_: number of one-shot callbacks currently running
    std::condition_variable idle_cv_;      // one-shot work decreased (fired/finished/cancelled) -> wait_one_shots
};

} // namespace look
