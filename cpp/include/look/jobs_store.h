#pragma once
#include "value.h"
struct sqlite3;  // forward declare — full definition in jobs_stdlib.cpp
#include <string>
#include <mutex>
#include <vector>
#include <cstdint>
#include <map>

namespace look {

// Persistent, SQLite-backed job queue.
// Survives process restart. DB path: env JOBS_DB or "jobs.db".
class JobStore {
public:
    static JobStore& instance();

    // Push a job. max_retries=3, delay_seconds=0 (run immediately).
    int64_t push(const std::string& queue, const std::string& payload_json,
                 int max_retries, int delay_seconds);

    // Claim next READY pending job (run_after <= now) → processing. Null if empty.
    Value next(const std::string& queue);

    // Mark processing job as done.
    void done(int64_t id);

    // Mark as failed. retry_count < max_retries → pending; else → failed.
    void fail(int64_t id);
    void fail_final(int64_t id);   // no retry (the handler returned neither true nor false)

    // Stats: {pending, processing, done, failed}
    Value stats(const std::string& queue);

    // List jobs by status.
    Value list(const std::string& queue, const std::string& status, int limit);

    // Force failed → pending (manual retry).
    void retry(int64_t id);

    // Delete jobs by status.
    int64_t purge(const std::string& queue, const std::string& status);

    // Crash recovery: processing → pending for jobs older than min_age_seconds.
    // Call at startup. min_age_seconds=0 resets ALL processing jobs unconditionally.
    int64_t recover(const std::string& queue, int min_age_seconds);

    // Register a LOOK function handler for a queue, under the generation that is registering now.
    // A hot reload runs setup again, so jobs::worker() is called once more for the same queue: an
    // APPENDED handler left the old program draining the queue (jobs_run walks from the start), so a
    // deployed fix never ran -- measured: after 11 reloads the route answered generation 12 while the
    // job was still handled by generation 1. Replacing it outright was not enough either: a setup that
    // throws would have replaced the working handler with one from a program whose routes never went
    // live. The generation decides instead, and drop_generation() clears a failed attempt.
    void register_worker(const std::string& queue, Value fn);
    // What a FAILED setup attempt registered: its routes never went live, so its handlers must go.
    void drop_generation(uint64_t generation);
    // A setup attempt COMMITTED: keep, per queue, only the registration that is now live and any
    // made above it. Without this the list grew by one entry per queue per reload and held every
    // old program's closure alive -- the leak that replacing the handler had closed.
    void prune_below(uint64_t live);
    // A SNAPSHOT of the handlers that are LIVE (for jobs::run()): per queue the newest registration
    // that is not above live_generation(). Never a reference into workers_ -- a reload runs setup
    // again, so the vector can reallocate under a caller that is still walking it.
    std::vector<std::pair<std::string, Value>> workers() const;

    void init(const std::string& db_path);
    ~JobStore();

private:
    sqlite3* db_ = nullptr;
    mutable std::mutex mtx_;
    bool initialized_ = false;
    std::once_flag init_once_;   // init() runs exactly once, even under a first-request burst
    struct WorkerReg { std::string queue; Value fn; uint64_t generation; };
    std::vector<WorkerReg> workers_;

    void ensure_init();
    void init_locked(const std::string& db_path);   // the real init body; call only via init_once_
    void create_schema();
    int64_t now_ts();
};

Module make_jobs_module();

} // namespace look
