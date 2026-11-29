// MonitorPower virtual audio device: a loopback pair = one ring + one shared clock.
//
// The "sink" device of the pair (output-only) writes into the ring; the "source" device
// (input-only) reads from it. Pure C++ (no libASPL), unit tested directly.

#pragma once

#include "LoopbackRing.hpp"
#include "SharedClock.hpp"

#include <atomic>
#include <cstdint>
#include <mutex>
#include <string>

namespace mpdev {

class LoopbackPair
{
public:
    LoopbackPair(std::string name, double initialRate, std::uint32_t ringFrames, std::uint32_t channels)
        : name_(std::move(name))
        , ring_(ringFrames, channels)
        , clock_(initialRate)
    {
    }

    const std::string& Name() const { return name_; }
    LoopbackRing& Ring() { return ring_; }
    const LoopbackRing& Ring() const { return ring_; }
    const SharedClock& Clock() const { return clock_; }

    // Control thread: a device of this pair starts IO (first client). The first device to
    // start re-anchors the shared timeline; the second joins it.
    void DeviceStarted(std::uint64_t nowHostTime)
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (running_++ == 0) {
            clock_.Restart(nowHostTime);
        }
    }

    // Control thread: a device of this pair stopped IO (last client went away).
    void DeviceStopped()
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (running_ > 0) {
            running_--;
        }
    }

    // Control thread. Returns true if the rate actually changed (timeline re-anchored).
    bool SetRate(double rate, std::uint64_t nowHostTime)
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (clock_.Snapshot().sampleRate == rate) {
            return false;
        }
        clock_.SetRate(rate, nowHostTime);
        return true;
    }

    double Rate() const { return clock_.Snapshot().sampleRate; }

    int RunningDevices() const
    {
        std::lock_guard<std::mutex> lock(mutex_);
        return running_;
    }

private:
    const std::string name_;
    LoopbackRing ring_;
    SharedClock clock_;
    mutable std::mutex mutex_; // control threads only, never taken on the IO path
    int running_ = 0;
};

} // namespace mpdev
