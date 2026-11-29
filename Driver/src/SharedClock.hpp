// MonitorPower virtual audio device: clock shared by the two devices of a loopback pair.
//
// Both devices of a pair (e.g. "MonitorPower Mic" and its hidden "Mic Feed") must agree on
// what sample time T means, otherwise the ring cannot line up writes and reads. libASPL's
// stock clock anchors each device separately at its own StartIO, so we replace it with
// one anchor per pair: zero time stamps are a pure function of (anchor host time, rate,
// period, now), identical for both devices whichever started first.
//
// The epoch changes whenever the timeline is re-anchored (pair restarts from idle, or the
// sample rate changes). It is reported to the HAL as the zero-time-stamp seed and stamped
// into every ring frame, so data from an older timeline is never replayed.
//
// Writers (Restart/SetRate) run on control threads and are serialised by the caller.
// Readers (Snapshot) are realtime-safe: lock-free seqlock, retries only while a writer is
// mid-update (a handful of instructions).

#pragma once

#include <atomic>
#include <cmath>
#include <cstdint>

namespace mpdev {

struct ClockSnapshot
{
    std::uint64_t anchorHostTime = 0;
    double sampleRate = 0;
    std::uint32_t epoch = 0;
};

class SharedClock
{
public:
    explicit SharedClock(double initialRate) { rate_.store(initialRate, std::memory_order_relaxed); }

    // Control thread, caller-serialised. Re-anchors the timeline at `nowHostTime`.
    void Restart(std::uint64_t nowHostTime) { Update(nowHostTime, Snapshot().sampleRate); }

    // Control thread, caller-serialised. Changes the rate and re-anchors.
    void SetRate(double rate, std::uint64_t nowHostTime) { Update(nowHostTime, rate); }

    // Realtime-safe.
    ClockSnapshot Snapshot() const
    {
        ClockSnapshot s;
        for (;;) {
            const std::uint32_t q1 = seq_.load(std::memory_order_acquire);
            if (q1 & 1u) {
                continue; // writer in progress
            }
            s.anchorHostTime = anchor_.load(std::memory_order_relaxed);
            s.sampleRate = rate_.load(std::memory_order_relaxed);
            s.epoch = epoch_.load(std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_acquire);
            if (seq_.load(std::memory_order_relaxed) == q1) {
                return s;
            }
        }
    }

    // Pure function used by GetZeroTimeStamp. hostTicksPerSecond comes from
    // mach_timebase_info. Returns the most recent zero time stamp at or before `now`:
    // sample time advances by exactly `period` frames per step, host time is the matching
    // anchor-relative tick count. Before the anchor it returns the anchor itself.
    static void ZeroTimeStamp(const ClockSnapshot& s,
        std::uint64_t nowHostTime,
        double hostTicksPerSecond,
        std::uint32_t period,
        double* outSampleTime,
        std::uint64_t* outHostTime)
    {
        const double rate = s.sampleRate > 0 ? s.sampleRate : 48000.0;
        const double ticksPerPeriod = hostTicksPerSecond / rate * double(period);
        std::uint64_t counter = 0;
        if (nowHostTime > s.anchorHostTime && ticksPerPeriod > 0) {
            counter = std::uint64_t(double(nowHostTime - s.anchorHostTime) / ticksPerPeriod);
        }
        *outSampleTime = double(counter) * double(period);
        *outHostTime = s.anchorHostTime + std::uint64_t(double(counter) * ticksPerPeriod);
    }

    // Round a HAL sample time (Float64, integral for this device) to a ring index.
    static std::int64_t ToFrame(double sampleTime) { return std::int64_t(std::llround(sampleTime)); }

private:
    void Update(std::uint64_t nowHostTime, double rate)
    {
        std::uint32_t next = epoch_.load(std::memory_order_relaxed) + 1;
        if ((next & 0xFFFFFu) == 0) { // keep inside LoopbackRing's 20-bit epoch, never 0
            next++;
        }
        const std::uint32_t q = seq_.load(std::memory_order_relaxed);
        seq_.store(q + 1, std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_release);
        anchor_.store(nowHostTime, std::memory_order_relaxed);
        rate_.store(rate, std::memory_order_relaxed);
        epoch_.store(next, std::memory_order_relaxed);
        seq_.store(q + 2, std::memory_order_release);
    }

    std::atomic<std::uint32_t> seq_{0};
    std::atomic<std::uint64_t> anchor_{0};
    std::atomic<double> rate_{0};
    std::atomic<std::uint32_t> epoch_{0}; // 0 = never started; ring treats it as invalid
};

} // namespace mpdev
