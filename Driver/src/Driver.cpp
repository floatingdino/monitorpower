// MonitorPower virtual audio device: plug-in entry point and object tree.
//
// Four devices in two loopback pairs (see docs/driver.md):
//
//   Mic pair     "MonitorPower Mic Feed" (hidden sink)  ->  "MonitorPower Mic" (visible source)
//   Output pair  "MonitorPower Output" (visible sink)   ->  "MonitorPower Output Return" (hidden source)

#include "DeviceConstants.hpp"
#include "LoopbackDevice.hpp"

#include <aspl/Driver.hpp>
#include <aspl/Plugin.hpp>
#include <aspl/Tracer.hpp>

#include <CoreAudio/AudioServerPlugIn.h>

#ifndef MPDEV_TRACE
#define MPDEV_TRACE 0
#endif

namespace mpdev {
namespace {

std::shared_ptr<aspl::Driver> CreateDriver()
{
    // libASPL traces every property access to syslog by default; that is far too chatty
    // for a system daemon. Build with -DMPDEV_TRACE=ON to get it back for debugging
    // (log stream --predicate 'sender == "MonitorPowerDevice"').
    auto tracer = std::make_shared<aspl::Tracer>(
        MPDEV_TRACE ? aspl::Tracer::Mode::Syslog : aspl::Tracer::Mode::Noop);
    auto context = std::make_shared<aspl::Context>(tracer);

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

    aspl::PluginParameters pluginParams;
    pluginParams.Manufacturer = kManufacturer;
    auto plugin = std::make_shared<aspl::Plugin>(context, pluginParams);

    // Visible devices first so they get the lower object IDs.
    plugin->AddDevice(micDev);
    plugin->AddDevice(outDev);
    plugin->AddDevice(micFeedDev);
    plugin->AddDevice(outReturnDev);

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
