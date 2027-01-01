#pragma once
#include <atomic>
#include <cstdint>

namespace look {

// Two numbers, because a setup pass can FAIL and a failed pass must not leave anything behind:
//
//   registering  the number the setup pass that is running now registers under. Unique per ATTEMPT,
//                including attempts that throw -- an attempt that reuses the previous number would
//                hide its own leftovers from the cleanup below (measured: three broken deploys
//                followed by a good one left four repeating timers firing, 40 ticks in 2 s).
//   live         the number of the setup pass that SUCCEEDED. Registrations above it belong to a
//                pass whose routes never went live, so they must not be used yet.
//
// On the command line both stay 0: there is no reload there.
inline std::atomic<uint64_t>& registering_generation_slot() {
    static std::atomic<uint64_t> g{0};
    return g;
}
inline std::atomic<uint64_t>& live_generation_slot() {
    static std::atomic<uint64_t> g{0};
    return g;
}

inline uint64_t registering_generation() {
    return registering_generation_slot().load(std::memory_order_acquire);
}
inline uint64_t live_generation() {
    return live_generation_slot().load(std::memory_order_acquire);
}

// Start of a setup attempt: take the next number. Returns it.
inline uint64_t begin_registering_generation() {
    return registering_generation_slot().fetch_add(1, std::memory_order_acq_rel) + 1;
}
// The attempt succeeded: what it registered is now the program that is running.
inline void publish_live_generation(uint64_t g) {
    live_generation_slot().store(g, std::memory_order_release);
}

} // namespace look
