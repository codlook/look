#pragma once
// Runs a VM closure like a NEW REQUEST (its own VM, the declared values of the globals):
// timer callbacks and jobs::run handlers use it. The web server and the command line
// (cli_runtime) install it. If ok=false the error has been logged. Empty if not installed.
#include "look/value.h"
#include <atomic>
#include <functional>
#include <memory>
#include <vector>

namespace look {

using VmClosureRunner = std::function<Value(const Value& fn, std::vector<Value> args, const char* what, bool& ok)>;

// Setup installs a runner, and a hot reload installs the next one while the timer thread may be
// calling the one before it: as a plain global std::function it was assigned under the reload lock
// and invoked without it (TSan: data race -- and a half-assigned function object is worse than a
// stale one, it is a jump into nothing). The runner sits behind an atomic handle instead.
inline std::atomic<std::shared_ptr<const VmClosureRunner>>& vm_closure_runner_slot() {
    static std::atomic<std::shared_ptr<const VmClosureRunner>> slot;
    return slot;
}
// The caller gets its own handle: the call it is in the middle of keeps the runner it started
// with alive to the end, whatever a reload installs meanwhile. Null if none is installed.
inline std::shared_ptr<const VmClosureRunner> vm_closure_runner() {
    return vm_closure_runner_slot().load(std::memory_order_acquire);
}
inline void install_vm_closure_runner(VmClosureRunner r) {
    vm_closure_runner_slot().store(std::make_shared<const VmClosureRunner>(std::move(r)),
                                   std::memory_order_release);
}

} // namespace look
