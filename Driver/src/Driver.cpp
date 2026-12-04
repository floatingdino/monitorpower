// MonitorPower virtual audio device: plug-in entry point and object tree.
//
// Four devices in two loopback pairs (see docs/driver.md), published only while
// MonitorPower.app is announced (Presence.hpp, T64):
//
//   Mic pair     "MonitorPower Mic Feed" (hidden sink)  ->  "MonitorPower Mic" (visible source)
//   Output pair  "MonitorPower Output" (visible sink)   ->  "MonitorPower Output Return" (hidden source)

#include "DeviceConstants.hpp"
#include "LoopbackDevice.hpp"
#include "Presence.hpp"

#include <aspl/Driver.hpp>
#include <aspl/Plugin.hpp>
#include <aspl/Tracer.hpp>

#include <CoreAudio/AudioServerPlugIn.h>
#include <dispatch/dispatch.h>

#include <memory>
#include <vector>

#ifndef MPDEV_TRACE
#define MPDEV_TRACE 0
#endif

namespace mpdev {
namespace {

// Builds a fresh set of the four devices (and their two pairs). Fresh objects every time
// the app announces: a device the HAL tore down while it was running (withdrawn mid-call)
// must not carry clients, IO state or a ring from the previous run into the next one.
std::vector<std::shared_ptr<LoopbackDevice>> BuildDevices(const std::shared_ptr<aspl::Context>& context)
{
    auto micPair = std::make_shared<LoopbackPair>("mic", kDefaultRate, kRingFrames, kChannelCount);
    auto outPair = std::make_shared<LoopbackPair>("output", kDefaultRate, kRingFrames, kChannelCount);

    LoopbackDeviceConfig mic;
    mic.name = kMicName;
    mic.uid = kMicUID;
    mic.role = Role::Source;
    mic.hidden = false;
    mic.canBeDefault = true;                 // default input
    mic.canBeDefaultForSystemSounds = false; // system sounds are an output concept
    mic.withControls = true;                 // input level slider + mute, applied
    mic.applyControls = true;

    LoopbackDeviceConfig micFeed;
    micFeed.name = kMicFeedName;
    micFeed.uid = kMicFeedUID;
    micFeed.role = Role::Sink;
    micFeed.hidden = true;
    micFeed.canBeDefault = false;
    micFeed.canBeDefaultForSystemSounds = false;

    LoopbackDeviceConfig output;
    output.name = kOutputName;
    output.uid = kOutputUID;
    output.role = Role::Sink;
    output.hidden = false;
    output.canBeDefault = true;                // default output
    output.canBeDefaultForSystemSounds = true; // alerts can be corrected too
    output.withControls = true;                // volume keys work; app mirrors the value
    output.applyControls = false;

    LoopbackDeviceConfig outputReturn;
    outputReturn.name = kOutputReturnName;
    outputReturn.uid = kOutputReturnUID;
    outputReturn.role = Role::Source;
    outputReturn.hidden = true;
    outputReturn.canBeDefault = false;
    outputReturn.canBeDefaultForSystemSounds = false;

    auto micDev = LoopbackDevice::Create(context, mic, micPair);
    auto micFeedDev = LoopbackDevice::Create(context, micFeed, micPair);
    auto outDev = LoopbackDevice::Create(context, output, outPair);
    auto outReturnDev = LoopbackDevice::Create(context, outputReturn, outPair);

    micDev->SetTwin(micFeedDev);
    micFeedDev->SetTwin(micDev);
    outDev->SetTwin(outReturnDev);
    outReturnDev->SetTwin(outDev);

    // Visible devices first so they get the lower object IDs.
    return {micDev, outDev, micFeedDev, outReturnDev};
}

// Owns the published device set. Only touched on the presence queue (PresenceController
// hooks), so no locking.
class DeviceSet
{
public:
    DeviceSet(std::shared_ptr<aspl::Context> context, std::weak_ptr<aspl::Plugin> plugin)
        : context_(std::move(context))
        , plugin_(std::move(plugin))
    {
    }

    void Publish()
    {
        auto plugin = plugin_.lock();
        if (!plugin || !live_.empty()) {
            return;
        }
        live_ = BuildDevices(context_);
        // Each AddDevice sends kAudioPlugInPropertyDeviceList (+ OwnedObjects) to the HAL.
        for (auto& d : live_) {
            plugin->AddDevice(d);
        }
    }

    void Withdraw(dispatch_queue_t queue)
    {
        auto plugin = plugin_.lock();
        if (!plugin || live_.empty()) {
            return;
        }
        // Visible devices first, so apps and the default-device logic move off them before
        // their hidden twins go.
        for (auto& d : live_) {
            plugin->RemoveDevice(d);
        }
        // Keep the objects alive for a grace period and free them here, on our queue.
        auto retired = std::make_shared<std::vector<std::shared_ptr<LoopbackDevice>>>(std::move(live_));
        live_.clear();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, std::int64_t(kRetiredDeviceGraceSeconds * NSEC_PER_SEC)),
            queue,
            ^{
                retired->clear();
            });
    }

private:
    const std::shared_ptr<aspl::Context> context_;
    const std::weak_ptr<aspl::Plugin> plugin_;
    std::vector<std::shared_ptr<LoopbackDevice>> live_;
};

std::shared_ptr<aspl::Driver> CreateDriver()
{
    // libASPL traces every property access to syslog by default; that is far too chatty
    // for a system daemon. Build with -DMPDEV_TRACE=ON to get it back for debugging
    // (log stream --predicate 'sender == "MonitorPowerDevice"').
    auto tracer = std::make_shared<aspl::Tracer>(
        MPDEV_TRACE ? aspl::Tracer::Mode::Syslog : aspl::Tracer::Mode::Noop);
    auto context = std::make_shared<aspl::Context>(tracer);

    aspl::PluginParameters pluginParams;
    pluginParams.Manufacturer = kManufacturer;
    auto plugin = std::make_shared<MonitorPowerPlugin>(context, pluginParams);

    // No devices at load: they appear only while MonitorPower.app is announced (T64).
    auto devices = std::make_shared<DeviceSet>(context, plugin);
    static dispatch_queue_t retireQueue =
        dispatch_queue_create("com.monitorpower.driver.retire", DISPATCH_QUEUE_SERIAL);
    PresenceController::Hooks hooks;
    hooks.publish = [devices]() { devices->Publish(); };
    hooks.withdraw = [devices]() { devices->Withdraw(retireQueue); };
    auto presence = std::make_shared<PresenceController>(std::move(hooks));
    RegisterPresenceProperties(*plugin, presence);

    return std::make_shared<aspl::Driver>(context, plugin);
}

} // namespace
} // namespace mpdev

// Factory function named in Info.plist (CFPlugInFactories). The only exported symbol.
extern "C" __attribute__((visibility("default"))) void* MonitorPowerDeviceEntryPoint(
    CFAllocatorRef allocator,
    CFUUIDRef typeUUID)
{
    if (!CFEqual(typeUUID, kAudioServerPlugInTypeUUID)) {
        return nullptr;
    }
    static std::shared_ptr<aspl::Driver> driver = mpdev::CreateDriver();
    return driver->GetReference();
}
