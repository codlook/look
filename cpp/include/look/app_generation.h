#pragma once
#include <atomic>
#include <cstdint>

namespace look {

// The generation of the program the server currently runs. A hot reload runs setup again and
// publishes the next number here. The web server owns it (http_main.cpp); on the command line it
// stays 0, because there is no reload there.
//
// It exists so that a registration made by a setup pass can be told from one made by a later
// generation: the modules (timer::, jobs::) are process-wide singletons, and without the number an
// old generation's registration is indistinguishable from the new one's.
inline std::atomic<uint64_t>& app_generation_slot() {
    static std::atomic<uint64_t> g{0};
    return g;
}

inline uint64_t app_generation() {
    return app_generation_slot().load(std::memory_order_acquire);
}

inline void publish_app_generation(uint64_t g) {
    app_generation_slot().store(g, std::memory_order_release);
}

} // namespace look
