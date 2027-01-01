#pragma once
// Runs a VM closure like a NEW REQUEST (its own VM, the declared values of the globals):
// timer callbacks and jobs::run handlers use it. The web server and the command line
// (cli_runtime) install it. If ok=false the error has been logged. Empty if not installed.
#include "look/value.h"
#include <functional>
#include <memory>
#include <mutex>
#include <vector>

namespace look {

using VmClosureRunner = std::function<Value(const Value& fn, std::vector<Value> args, const char* what, bool& ok)>;

// Setup installs a runner, and a hot reload installs the next one while the timer thread may be
// calling the one before it: as a plain global std::function it was assigned under the reload lock
// and invoked without it (TSan: data race -- and a half-assigned function object is worse than a
// stale one, it is a jump into nothing). The handle is therefore handed out under a mutex.
//
// Not std::atomic<std::shared_ptr<>>: libstdc++ 12 implements it with a lock bit in the control
// block and then reads the pointer member plainly, which TSan reports as a race on every install
// (measured under gcc-toolset-12 -- the library's own lock, not this code, but a report that hides
// real ones is worth nothing). A plain mutex is understood by every toolchain and by TSan, and it
// also drops the C++20 / libstdc++ 12 requirement this header carried. The cost is one uncontended
// lock per timer or job callback -- never per request.
inline std::mutex& vm_closure_runner_mutex() {
    static std::mutex m;
    return m;
}
inline std::shared_ptr<const VmClosureRunner>& vm_closure_runner_slot() {
    static std::shared_ptr<const VmClosureRunner> slot;
    return slot;
}
// The caller gets its own handle: the call it is in the middle of keeps the runner it started
// with alive to the end, whatever a reload installs meanwhile. Null if none is installed.
inline std::shared_ptr<const VmClosureRunner> vm_closure_runner() {
    std::lock_guard<std::mutex> lk(vm_closure_runner_mutex());
    return vm_closure_runner_slot();
}
inline void install_vm_closure_runner(VmClosureRunner r) {
    // Built outside the lock: allocating and moving the function object is the expensive part.
    auto next = std::make_shared<const VmClosureRunner>(std::move(r));
    std::lock_guard<std::mutex> lk(vm_closure_runner_mutex());
    vm_closure_runner_slot() = std::move(next);
}

} // namespace look
