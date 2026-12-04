// MonitorPower virtual audio device: on-demand publishing of the devices (T64).
//
// The app announces itself by setting the custom property kPropertyPresence on the plug-in
// object and repeats that as a heartbeat; the driver publishes the four devices on the first
// announce and withdraws them on an explicit withdraw, when the heartbeat stops (crash,
// force quit, hang) or when the announcing process is known to be gone. All bookkeeping and
// all Plugin::AddDevice/RemoveDevice calls run on one serial dispatch queue; the IO path is
// not involved at all.

#pragma once

#include "PresenceTracker.hpp"

#include <aspl/Plugin.hpp>

#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>

#include <atomic>
#include <functional>
#include <memory>

namespace mpdev {

class PresenceController
{
public:
    struct Hooks
    {
        // Both run on the presence queue. Publish adds the devices to the plug-in, Withdraw
        // removes them. Called only on transitions (never twice in a row).
        std::function<void()> publish;
        std::function<void()> withdraw;
    };

    explicit PresenceController(Hooks hooks);
    ~PresenceController();

    PresenceController(const PresenceController&) = delete;
    PresenceController& operator=(const PresenceController&) = delete;

    // HAL thread (SetPropertyData on kPropertyPresence). Parses the dictionary and queues the
    // work; returns immediately. Malformed values are ignored.
    void HandleSet(CFPropertyListRef value, pid_t clientPID);

    // HAL thread. The kPropertyDriverInfo dictionary (caller releases).
    CFPropertyListRef CopyInfo() const;

    bool Published() const { return published_.load(std::memory_order_acquire); }

    // Wait until everything queued so far has run (tests and teardown).
    void Drain() const;

private:
    void AnnounceOnQueue(std::int32_t pid, double ttl);
    void WithdrawOnQueue(std::int32_t pid);
    void CheckOnQueue();
    void Apply(PresenceTracker::Change change);
    void UpdateTimer();

    static std::uint64_t NowNs();
    static bool ProcessIsAlive(std::int32_t pid);

    Hooks hooks_;
    dispatch_queue_t queue_ = nullptr;
    dispatch_source_t timer_ = nullptr; // exists only while someone is announced
    PresenceTracker tracker_;           // queue only
    std::atomic<bool> published_{false};
    std::atomic<int> announcers_{0};
};

// Plug-in subclass that hands the HAL's client PID to custom-property setters (libASPL's
// custom-property setter signature has no PID).
class MonitorPowerPlugin : public aspl::Plugin
{
public:
    using aspl::Plugin::Plugin;

    // PID of the client whose SetPropertyData is running on this thread, else 0.
    static pid_t CurrentClientPID();

    OSStatus SetPropertyData(AudioObjectID objectID,
        pid_t clientPID,
        const AudioObjectPropertyAddress* address,
        UInt32 qualifierDataSize,
        const void* qualifierData,
        UInt32 inDataSize,
        const void* inData) override;
};

// Registers kPropertyDriverInfo and kPropertyPresence on `plugin`, backed by `controller`
// (which must outlive the plug-in's use of it).
void RegisterPresenceProperties(aspl::Plugin& plugin, std::shared_ptr<PresenceController> controller);

} // namespace mpdev
