// MonitorPower virtual audio device: on-demand publishing of the devices (T64).

#include "Presence.hpp"

#include "DeviceConstants.hpp"

#include <cerrno>
#include <chrono>
#include <csignal>
#include <string>

namespace mpdev {

namespace {

CFStringRef MakeString(const char* s)
{
    return CFStringCreateWithCString(kCFAllocatorDefault, s, kCFStringEncodingUTF8);
}

void SetValue(CFMutableDictionaryRef dict, const char* key, CFTypeRef value)
{
    if (!value) {
        return;
    }
    CFStringRef k = MakeString(key);
    CFDictionarySetValue(dict, k, value);
    CFRelease(k);
}

void SetInt(CFMutableDictionaryRef dict, const char* key, std::int32_t v)
{
    CFNumberRef n = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &v);
    SetValue(dict, key, n);
    CFRelease(n);
}

void SetDouble(CFMutableDictionaryRef dict, const char* key, double v)
{
    CFNumberRef n = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat64Type, &v);
    SetValue(dict, key, n);
    CFRelease(n);
}

CFTypeRef GetValue(CFDictionaryRef dict, const char* key)
{
    CFStringRef k = MakeString(key);
    CFTypeRef v = CFDictionaryGetValue(dict, k);
    CFRelease(k);
    return v;
}

bool GetNumber(CFDictionaryRef dict, const char* key, CFNumberType type, void* out)
{
    CFTypeRef v = GetValue(dict, key);
    return v && CFGetTypeID(v) == CFNumberGetTypeID() &&
           CFNumberGetValue(static_cast<CFNumberRef>(v), type, out);
}

std::string GetString(CFDictionaryRef dict, const char* key)
{
    CFTypeRef v = GetValue(dict, key);
    if (!v || CFGetTypeID(v) != CFStringGetTypeID()) {
        return {};
    }
    char buf[64] = {};
    if (!CFStringGetCString(static_cast<CFStringRef>(v), buf, sizeof buf, kCFStringEncodingUTF8)) {
        return {};
    }
    return buf;
}

// The driver host is sandboxed; if it may not even probe other processes (EPERM), stop
// trying so we do not log a sandbox denial every tick, and rely on the heartbeat alone.
std::atomic<bool> g_canProbeProcesses{true};

thread_local pid_t t_clientPID = 0;

} // namespace

// ---------------------------------------------------------------------------------------
// PresenceController

PresenceController::PresenceController(Hooks hooks)
    : hooks_(std::move(hooks))
    , queue_(dispatch_queue_create("com.monitorpower.driver.presence", DISPATCH_QUEUE_SERIAL))
    , tracker_(kPresenceMinTTL, kPresenceMaxTTL, kPresenceDefaultTTL)
{
}

PresenceController::~PresenceController()
{
    dispatch_sync(queue_, ^{
        if (timer_) {
            dispatch_source_cancel(timer_);
            dispatch_release(timer_);
            timer_ = nullptr;
        }
    });
    dispatch_release(queue_);
}

std::uint64_t PresenceController::NowNs()
{
    // steady_clock is mach uptime: it does not advance while the Mac sleeps, so neither the
    // app's heartbeat nor the deadline moves during sleep (no spurious withdrawal on wake).
    return std::uint64_t(std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch())
                             .count());
}

bool PresenceController::ProcessIsAlive(std::int32_t pid)
{
    if (pid <= 0 || !g_canProbeProcesses.load(std::memory_order_relaxed)) {
        return true;
    }
    if (kill(pid, 0) == 0) {
        return true;
    }
    if (errno == ESRCH) {
        return false;
    }
    g_canProbeProcesses.store(false, std::memory_order_relaxed);
    return true;
}

void PresenceController::HandleSet(CFPropertyListRef value, pid_t clientPID)
{
    if (!value || CFGetTypeID(value) != CFDictionaryGetTypeID()) {
        return;
    }
    auto dict = static_cast<CFDictionaryRef>(value);

    std::int32_t pid = 0;
    GetNumber(dict, kKeyPID, kCFNumberSInt32Type, &pid);
    if (clientPID > 0) {
        pid = clientPID;
    }
    double ttl = 0;
    GetNumber(dict, kKeyTTL, kCFNumberFloat64Type, &ttl);
    const std::string action = GetString(dict, kKeyAction);

    if (action == kActionWithdraw) {
        dispatch_async(queue_, ^{
            WithdrawOnQueue(pid);
        });
    } else if (action.empty() || action == kActionAnnounce) {
        dispatch_async(queue_, ^{
            AnnounceOnQueue(pid, ttl);
        });
    }
}

CFPropertyListRef PresenceController::CopyInfo() const
{
    CFMutableDictionaryRef dict = CFDictionaryCreateMutable(kCFAllocatorDefault,
        0,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    CFStringRef version = MakeString(kDriverVersion);
    SetValue(dict, kKeyVersion, version);
    CFRelease(version);
    SetInt(dict, kKeyProtocol, kPresenceProtocol);
    SetValue(dict, kKeyPublished, Published() ? kCFBooleanTrue : kCFBooleanFalse);
    SetInt(dict, kKeyAnnouncers, announcers_.load(std::memory_order_acquire));
    SetDouble(dict, kKeyDefaultTTL, kPresenceDefaultTTL);
    SetDouble(dict, kKeyMinTTL, kPresenceMinTTL);
    SetDouble(dict, kKeyMaxTTL, kPresenceMaxTTL);
    return dict;
}

void PresenceController::Drain() const
{
    dispatch_sync(queue_, ^{
                  });
}

void PresenceController::AnnounceOnQueue(std::int32_t pid, double ttl)
{
    Apply(tracker_.Announce(pid, ttl, NowNs()));
}

void PresenceController::WithdrawOnQueue(std::int32_t pid)
{
    Apply(tracker_.Withdraw(pid));
}

void PresenceController::CheckOnQueue()
{
    Apply(tracker_.Expire(NowNs(), &PresenceController::ProcessIsAlive));
}

void PresenceController::Apply(PresenceTracker::Change change)
{
    announcers_.store(int(tracker_.Count()), std::memory_order_release);
    if (change == PresenceTracker::Change::BecamePresent && !Published()) {
        if (hooks_.publish) {
            hooks_.publish();
        }
        published_.store(true, std::memory_order_release);
    } else if (change == PresenceTracker::Change::BecameAbsent && Published()) {
        published_.store(false, std::memory_order_release);
        if (hooks_.withdraw) {
            hooks_.withdraw();
        }
    }
    UpdateTimer();
}

void PresenceController::UpdateTimer()
{
    if (tracker_.Present() && !timer_) {
        timer_ = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue_);
        const auto interval = std::uint64_t(kPresenceCheckSeconds * NSEC_PER_SEC);
        dispatch_source_set_timer(timer_, dispatch_time(DISPATCH_TIME_NOW, std::int64_t(interval)),
            interval, interval / 10);
        dispatch_source_set_event_handler(timer_, ^{
            CheckOnQueue();
        });
        dispatch_resume(timer_);
    } else if (!tracker_.Present() && timer_) {
        // No timer at all while nobody is announced: zero wakeups when the app is closed.
        dispatch_source_cancel(timer_);
        dispatch_release(timer_);
        timer_ = nullptr;
    }
}

// ---------------------------------------------------------------------------------------
// MonitorPowerPlugin

pid_t MonitorPowerPlugin::CurrentClientPID()
{
    return t_clientPID;
}

OSStatus MonitorPowerPlugin::SetPropertyData(AudioObjectID objectID,
    pid_t clientPID,
    const AudioObjectPropertyAddress* address,
    UInt32 qualifierDataSize,
    const void* qualifierData,
    UInt32 inDataSize,
    const void* inData)
{
    t_clientPID = clientPID;
    const OSStatus status = aspl::Plugin::SetPropertyData(
        objectID, clientPID, address, qualifierDataSize, qualifierData, inDataSize, inData);
    t_clientPID = 0;
    return status;
}

void RegisterPresenceProperties(aspl::Plugin& plugin, std::shared_ptr<PresenceController> controller)
{
    std::function<CFPropertyListRef()> info = [controller]() { return controller->CopyInfo(); };
    plugin.RegisterCustomProperty(kPropertyDriverInfo, info, std::function<void(CFPropertyListRef)>{});
    plugin.RegisterCustomProperty(kPropertyPresence,
        info,
        std::function<void(CFPropertyListRef)>([controller](CFPropertyListRef value) {
            controller->HandleSet(value, MonitorPowerPlugin::CurrentClientPID());
        }));
}

} // namespace mpdev
