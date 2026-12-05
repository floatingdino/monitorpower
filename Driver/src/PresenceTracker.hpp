// MonitorPower virtual audio device: who has announced that MonitorPower.app is running.
//
// The devices exist only while at least one announcer is alive (T64, docs/driver.md
// "On-demand devices"). An announcer is keyed by process ID; each announce (the app
// repeats it as a heartbeat) pushes that announcer's deadline to now + ttl. An announcer
// goes away when it withdraws, when its deadline passes, or when its process is known to
// be gone. Pure C++ with an injected clock, unit tested in presence_tests; the driver
// calls it only from its serial presence queue (never from the IO path).

#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <functional>
#include <map>
#include <optional>

namespace mpdev {

class PresenceTracker
{
public:
    // What a call did to "anyone present?".
    enum class Change
    {
        None,
        BecamePresent,
        BecameAbsent,
    };

    PresenceTracker(double minTTL, double maxTTL, double defaultTTL)
        : minTTL_(minTTL)
        , maxTTL_(maxTTL)
        , defaultTTL_(defaultTTL)
    {
    }

    // Seconds an announce stays valid: `ttl` clamped to [min, max]; non-finite or <= 0
    // means the default.
    double ClampTTL(double ttl) const
    {
        if (!std::isfinite(ttl) || ttl <= 0) {
            return defaultTTL_;
        }
        return std::min(std::max(ttl, minTTL_), maxTTL_);
    }

    // Announce or refresh (heartbeat) `pid`. Idempotent apart from moving the deadline.
    Change Announce(std::int32_t pid, double ttlSeconds, std::uint64_t nowNs)
    {
        const bool was = Present();
        const auto ttlNs = std::uint64_t(ClampTTL(ttlSeconds) * 1e9);
        announcers_[pid] = nowNs + ttlNs;
        return was ? Change::None : Change::BecamePresent;
    }

    // Explicit withdrawal (normal quit). Unknown pids are ignored.
    Change Withdraw(std::int32_t pid)
    {
        const bool was = Present();
        announcers_.erase(pid);
        return was && !Present() ? Change::BecameAbsent : Change::None;
    }

    // Drop announcers whose deadline is at or before `nowNs`, or whose process `isAlive`
    // reports gone (pass nullptr to skip that check).
    Change Expire(std::uint64_t nowNs, const std::function<bool(std::int32_t)>& isAlive)
    {
        const bool was = Present();
        for (auto it = announcers_.begin(); it != announcers_.end();) {
            const bool expired = it->second <= nowNs || (isAlive && !isAlive(it->first));
            it = expired ? announcers_.erase(it) : std::next(it);
        }
        return was && !Present() ? Change::BecameAbsent : Change::None;
    }

    // Forget everyone (used when the driver is torn down).
    Change Clear()
    {
        const bool was = Present();
        announcers_.clear();
        return was ? Change::BecameAbsent : Change::None;
    }

    bool Present() const { return !announcers_.empty(); }
    std::size_t Count() const { return announcers_.size(); }

    std::optional<std::uint64_t> NextDeadline() const
    {
        std::optional<std::uint64_t> next;
        for (const auto& [pid, deadline] : announcers_) {
            if (!next || deadline < *next) {
                next = deadline;
            }
        }
        return next;
    }

private:
    const double minTTL_;
    const double maxTTL_;
    const double defaultTTL_;
    std::map<std::int32_t, std::uint64_t> announcers_; // pid -> deadline (ns)
};

} // namespace mpdev
