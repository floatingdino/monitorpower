// Unit tests for PresenceTracker (T64): the announce / heartbeat / withdraw / timeout logic
// that decides whether the virtual devices exist. Fake clock, no libASPL, no HAL.

#include "DeviceConstants.hpp"
#include "PresenceTracker.hpp"

#include <cstdio>
#include <limits>
#include <set>

using namespace mpdev;
using Change = PresenceTracker::Change;

static int g_failures = 0;
static int g_checks = 0;

#define CHECK(cond)                                                                    \
    do {                                                                               \
        g_checks++;                                                                    \
        if (!(cond)) {                                                                 \
            g_failures++;                                                              \
            std::fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);       \
        }                                                                              \
    } while (0)

static constexpr std::uint64_t kSec = 1000000000ull;

static PresenceTracker Make() { return PresenceTracker(kPresenceMinTTL, kPresenceMaxTTL, kPresenceDefaultTTL); }

static void TestInitiallyAbsent()
{
    auto t = Make();
    CHECK(!t.Present());
    CHECK(t.Count() == 0);
    CHECK(!t.NextDeadline());
    CHECK(t.Expire(100 * kSec, nullptr) == Change::None);
    CHECK(t.Withdraw(42) == Change::None);
}

static void TestTTLClamp()
{
    auto t = Make();
    CHECK(t.ClampTTL(0) == kPresenceDefaultTTL);
    CHECK(t.ClampTTL(-3) == kPresenceDefaultTTL);
    CHECK(t.ClampTTL(std::numeric_limits<double>::quiet_NaN()) == kPresenceDefaultTTL);
    CHECK(t.ClampTTL(std::numeric_limits<double>::infinity()) == kPresenceDefaultTTL);
    CHECK(t.ClampTTL(0.01) == kPresenceMinTTL);
    CHECK(t.ClampTTL(1e9) == kPresenceMaxTTL);
    CHECK(t.ClampTTL(7.5) == 7.5);
    // The app's heartbeat must fit several times into the default TTL.
    CHECK(kPresenceDefaultTTL >= 3 * kPresenceHeartbeatSeconds);
    CHECK(kPresenceCheckSeconds < kPresenceMinTTL);
}

static void TestAnnounceWithdraw()
{
    auto t = Make();
    CHECK(t.Announce(100, 0, 10 * kSec) == Change::BecamePresent);
    CHECK(t.Present() && t.Count() == 1);
    CHECK(*t.NextDeadline() == 10 * kSec + std::uint64_t(kPresenceDefaultTTL * kSec));
    // Repeated announce (heartbeat) is idempotent apart from the deadline.
    CHECK(t.Announce(100, 0, 11 * kSec) == Change::None);
    CHECK(t.Announce(100, 0, 12 * kSec) == Change::None);
    CHECK(t.Count() == 1);
    CHECK(*t.NextDeadline() == 12 * kSec + std::uint64_t(kPresenceDefaultTTL * kSec));
    // Withdraw of someone else does nothing.
    CHECK(t.Withdraw(999) == Change::None);
    CHECK(t.Present());
    CHECK(t.Withdraw(100) == Change::BecameAbsent);
    CHECK(!t.Present());
    CHECK(t.Withdraw(100) == Change::None); // twice is fine
}

static void TestHeartbeatTimeout()
{
    auto t = Make();
    const std::uint64_t ttl = std::uint64_t(kPresenceDefaultTTL * kSec);
    CHECK(t.Announce(7, 0, 0) == Change::BecamePresent);
    // Heartbeats every second keep it alive across many TTLs.
    for (std::uint64_t s = 1; s <= 60; s++) {
        CHECK(t.Expire(s * kSec - 1, nullptr) == Change::None);
        CHECK(t.Announce(7, 0, s * kSec) == Change::None);
    }
    CHECK(t.Present());
    // Heartbeat stops (crash): present until just before the deadline, gone at it.
    CHECK(t.Expire(60 * kSec + ttl - 1, nullptr) == Change::None);
    CHECK(t.Present());
    CHECK(t.Expire(60 * kSec + ttl, nullptr) == Change::BecameAbsent);
    CHECK(!t.Present());
    // Comes back on the next announce.
    CHECK(t.Announce(7, 0, 100 * kSec) == Change::BecamePresent);
}

static void TestCustomTTL()
{
    auto t = Make();
    CHECK(t.Announce(1, 2.0, 0) == Change::BecamePresent);
    CHECK(t.Expire(2 * kSec - 1, nullptr) == Change::None);
    CHECK(t.Expire(2 * kSec, nullptr) == Change::BecameAbsent);
    // Below the minimum is raised to it.
    CHECK(t.Announce(1, 0.001, 0) == Change::BecamePresent);
    CHECK(t.Expire(std::uint64_t(kPresenceMinTTL * kSec) - 1, nullptr) == Change::None);
    CHECK(t.Expire(std::uint64_t(kPresenceMinTTL * kSec), nullptr) == Change::BecameAbsent);
}

static void TestProcessGone()
{
    auto t = Make();
    std::set<std::int32_t> alive = {10, 20};
    auto isAlive = [&](std::int32_t pid) { return alive.count(pid) == 1; };
    CHECK(t.Announce(10, 0, 0) == Change::BecamePresent);
    CHECK(t.Announce(20, 0, 0) == Change::None);
    CHECK(t.Expire(kSec, isAlive) == Change::None);
    alive.erase(10); // killed: dropped long before its deadline
    CHECK(t.Expire(kSec, isAlive) == Change::None);
    CHECK(t.Count() == 1);
    alive.erase(20);
    CHECK(t.Expire(kSec, isAlive) == Change::BecameAbsent);
}

static void TestTwoAnnouncers()
{
    auto t = Make();
    CHECK(t.Announce(1, 0, 0) == Change::BecamePresent);
    CHECK(t.Announce(2, 30, 0) == Change::None);
    // The first quits normally; the second still holds the devices.
    CHECK(t.Withdraw(1) == Change::None);
    CHECK(t.Present());
    // Its long TTL keeps them until its own deadline.
    CHECK(t.Expire(10 * kSec, nullptr) == Change::None);
    CHECK(t.Expire(30 * kSec, nullptr) == Change::BecameAbsent);
}

static void TestQuickCycles()
{
    auto t = Make();
    int present = 0, absent = 0;
    for (int i = 0; i < 100; i++) {
        const auto a = t.Announce(5, 0, std::uint64_t(i) * 1000);
        const auto w = t.Withdraw(5);
        present += a == Change::BecamePresent;
        absent += w == Change::BecameAbsent;
    }
    CHECK(present == 100 && absent == 100);
    CHECK(!t.Present());
    CHECK(t.Clear() == Change::None);
    t.Announce(5, 0, 0);
    CHECK(t.Clear() == Change::BecameAbsent);
}

static void TestConstants()
{
    CHECK(kPropertyDriverInfo == 0x4D506469u); // 'MPdi'
    CHECK(kPropertyPresence == 0x4D507072u);   // 'MPpr'
    CHECK(kPresenceProtocol == 1);
}

int main()
{
    TestInitiallyAbsent();
    TestTTLClamp();
    TestAnnounceWithdraw();
    TestHeartbeatTimeout();
    TestCustomTTL();
    TestProcessGone();
    TestTwoAnnouncers();
    TestQuickCycles();
    TestConstants();
    std::printf("presence_tests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
