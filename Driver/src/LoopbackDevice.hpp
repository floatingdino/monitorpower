// MonitorPower virtual audio device: libASPL device/stream/handler subclasses.

#pragma once

#include "LoopbackPair.hpp"

#include <aspl/Device.hpp>
#include <aspl/Stream.hpp>

#include <memory>
#include <string>

namespace mpdev {

enum class Role
{
    Sink,   // output-only: clients play into it, frames go into the pair's ring
    Source, // input-only: clients record from it, frames come out of the pair's ring
};

struct LoopbackDeviceConfig
{
    std::string name;
    std::string uid;
    Role role = Role::Sink;
    bool hidden = false;
    bool canBeDefault = false;
    bool canBeDefaultForSystemSounds = false;
    // Add a volume + mute control on the device's single stream.
    bool withControls = false;
    // Apply those controls to the audio (Source only; Sink controls are informational and
    // the app mirrors them, so the loopback stays bit-exact).
    bool applyControls = false;
};

class LoopbackDevice : public aspl::Device
{
public:
    // Builds the device with its stream (and controls). Call before publishing to the HAL.
    static std::shared_ptr<LoopbackDevice> Create(std::shared_ptr<const aspl::Context> context,
        const LoopbackDeviceConfig& config,
        std::shared_ptr<LoopbackPair> pair);

    LoopbackDevice(std::shared_ptr<const aspl::Context> context,
        const aspl::DeviceParameters& params,
        LoopbackDeviceConfig config,
        std::shared_ptr<LoopbackPair> pair);

    // The other device of the pair; its nominal rate is kept equal to ours.
    void SetTwin(const std::shared_ptr<LoopbackDevice>& twin) { twin_ = twin; }

    const LoopbackDeviceConfig& Config() const { return config_; }
    LoopbackPair& Pair() const { return *pair_; }

    // Builds the Float32 interleaved stereo format at `rate`.
    static AudioStreamBasicDescription MakeFormat(double rate);

    // libASPL answers CanBeDefault(System)Device the same in every scope. We answer 0 in
    // the scope this device has no streams in, so e.g. the Mic never claims it could be
    // the default *output*.
    OSStatus GetPropertyData(AudioObjectID objectID,
        pid_t clientPID,
        const AudioObjectPropertyAddress* address,
        UInt32 qualifierDataSize,
        const void* qualifierData,
        UInt32 inDataSize,
        UInt32* outDataSize,
        void* outData) const override;

protected:
    OSStatus GetZeroTimeStampImpl(UInt32 clientID,
        Float64* outSampleTime,
        UInt64* outHostTime,
        UInt64* outSeed) override;

    OSStatus SetNominalSampleRateImpl(Float64 rate) override;

private:
    void SyncTwinRateAsync(double rate);

    const LoopbackDeviceConfig config_;
    const std::shared_ptr<LoopbackPair> pair_;
    std::weak_ptr<LoopbackDevice> twin_;
    double hostTicksPerSecond_ = 0;
};

// Stream whose format changes are forwarded to the owning device's nominal rate, so
// "set the stream format to 96 kHz" (Audio MIDI Setup does this) and "set the device
// rate to 96 kHz" end in the same state.
class LoopbackStream : public aspl::Stream
{
public:
    LoopbackStream(std::shared_ptr<const aspl::Context> context,
        std::shared_ptr<LoopbackDevice> device,
        const aspl::StreamParameters& params);

protected:
    OSStatus SetPhysicalFormatImpl(const AudioStreamBasicDescription& format) override;
    OSStatus SetVirtualFormatImpl(const AudioStreamBasicDescription& format) override;

private:
    void FollowRate(double rate);

    std::weak_ptr<LoopbackDevice> owner_;
};

// Control + IO handler. Everything reachable from the IO callbacks is preallocated and
// lock-free (LoopbackRing, SharedClock snapshot, atomic control values).
class LoopbackHandler : public aspl::ControlRequestHandler, public aspl::IORequestHandler
{
public:
    LoopbackHandler(Role role, std::shared_ptr<LoopbackPair> pair)
        : role_(role)
        , pair_(std::move(pair))
    {
    }

    // Controls applied on the input path (Source with applyControls). Raw pointers: the
    // device owns the controls and outlives the handler's use of them.
    void SetInputControls(aspl::VolumeControl* volume, aspl::MuteControl* mute)
    {
        volume_ = volume;
        mute_ = mute;
    }

    // Control thread.
    OSStatus OnStartIO() override;
    void OnStopIO() override;

    // IO thread (realtime).
    void OnReadClientInput(const std::shared_ptr<aspl::Client>& client,
        const std::shared_ptr<aspl::Stream>& stream,
        Float64 zeroTimestamp,
        Float64 timestamp,
        void* bytes,
        UInt32 bytesCount) override;

    void OnProcessClientInput(const std::shared_ptr<aspl::Client>& client,
        const std::shared_ptr<aspl::Stream>& stream,
        Float64 zeroTimestamp,
        Float64 timestamp,
        Float32* frames,
        UInt32 frameCount,
        UInt32 channelCount) override;

    void OnProcessMixedOutput(const std::shared_ptr<aspl::Stream>& stream,
        Float64 zeroTimestamp,
        Float64 timestamp,
        Float32* frames,
        UInt32 frameCount,
        UInt32 channelCount) override;

    void OnWriteMixedOutput(const std::shared_ptr<aspl::Stream>& stream,
        Float64 zeroTimestamp,
        Float64 timestamp,
        const void* bytes,
        UInt32 bytesCount) override;

private:
    const Role role_;
    const std::shared_ptr<LoopbackPair> pair_;
    aspl::VolumeControl* volume_ = nullptr;
    aspl::MuteControl* mute_ = nullptr;
};

} // namespace mpdev
