// SPF may not make more than 10 DNS lookups for one message, whatever the records say (RFC 7208 §4.6.4,
// look/spf.h). OLD: only the nesting depth was limited, so records with several "include:" of themselves multiplied
// at every level - one message kept a mail worker busy for good.
// Build: g++ -std=c++17 -Iinclude tests/spf_lookup_budget_test.cpp -o /tmp/spf && /tmp/spf
#include "look/spf.h"
#include <cstdio>
#include <map>

using namespace look;

static int fails = 0;
static int asked = 0;

static void check(const char* name, const std::map<std::string, std::string>& zone, const std::string& start,
                  const std::string& ip, SpfResult want, int max_lookups) {
    asked = 0;
    SpfLookup lookup = [&](const std::string& d) -> std::vector<std::string> {
        ++asked;
        if (asked > 100000) { std::printf("  FAIL %s: more than 100000 lookups\n", name); std::exit(1); }
        auto it = zone.find(d);
        return it == zone.end() ? std::vector<std::string>{} : std::vector<std::string>{it->second};
    };
    SpfBudget budget;
    SpfResult got = spf_evaluate(zone.at(start), ip, lookup, budget);
    bool ok = got == want && asked <= max_lookups;
    std::printf("  %s %s: %d lookups, result %d\n", ok ? "OK  " : "FAIL", name, asked, (int)got);
    if (!ok) ++fails;
}

int main() {
    std::string fan = "v=spf1";
    for (int i = 0; i < 6; ++i) fan += " include:fan.test";
    check("six includes of itself", {{"fan.test", fan + " ?all"}}, "fan.test", "192.0.2.1", SpfResult::NEUTRAL, 10);
    check("six includes of itself, -all", {{"fan.test", fan + " -all"}}, "fan.test", "192.0.2.1", SpfResult::NEUTRAL, 10);
    check("two domains including each other",
          {{"a.test", "v=spf1 include:b.test include:b.test ?all"}, {"b.test", "v=spf1 include:a.test include:a.test ?all"}},
          "a.test", "192.0.2.1", SpfResult::NEUTRAL, 10);
    check("redirect to itself", {{"r.test", "v=spf1 redirect=r.test"}}, "r.test", "192.0.2.1", SpfResult::NEUTRAL, 10);

    // ordinary records keep their answers
    std::map<std::string, std::string> ok = {
        {"m.test", "v=spf1 ip4:192.0.2.0/24 include:p.test -all"},
        {"p.test", "v=spf1 ip4:198.51.100.7 ?all"}};
    check("own address range", ok, "m.test", "192.0.2.9", SpfResult::PASS, 0);
    check("address found through include", ok, "m.test", "198.51.100.7", SpfResult::PASS, 1);
    check("address nowhere", ok, "m.test", "203.0.113.5", SpfResult::FAIL, 1);
    std::map<std::string, std::string> ten = {{"t.test", "v=spf1"}};
    for (int i = 0; i < 10; ++i) {
        ten["t.test"] += " include:i" + std::to_string(i) + ".test";
        ten["i" + std::to_string(i) + ".test"] = "v=spf1 ?all";
    }
    ten["t.test"] += " ip4:192.0.2.1 -all";
    check("exactly ten includes are all read", ten, "t.test", "192.0.2.1", SpfResult::PASS, 10);

    std::printf(fails ? "FAIL: SPF lookup budget\n" : "PASS: SPF makes at most 10 lookups\n");
    return fails ? 1 : 0;
}
