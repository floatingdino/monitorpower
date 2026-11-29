// MonitorPower virtual audio device: libASPL device/stream/handler subclasses.

#include "LoopbackDevice.hpp"

#include "DeviceConstants.hpp"

#include <dispatch/dispatch.h>
#include <mach/mach_time.h>

#include <cmath>
#include <cstring>

namespace mpdev {

namespace {

double HostTicksPerSecond()
{
    mach_timebase_info_data_t tb{};
    mach_timebase_info(&tb);
    return 1.0e9 * double(tb.denom) / double(tb.numer);
}

// Serial queue for cross-device follow-ups that must not run under a device lock.
dispatch_queue_t ControlQueue()
{
    static dispatch_queue_t queue =
        dispatch_queue_create("com.monitorpower.driver.control", DISPATCH_QUEUE_SERIAL);
    return queue;
}

aspl::Direction DirectionFor(Role role)
{
    return role == Role::Sink ? aspl::Direction::Output : aspl::Direction::Input;
}

AudioObjectPropertyScope ScopeFor(Role role)
{
    return role == Role::Sink ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeInput;
}

} // namespace

// ---------------------------------------------------------------------------------------
// LoopbackDevice

AudioStreamBasicDescription LoopbackDevice::MakeFormat(double rate)
{
    AudioStreamBasicDescription f{};
    f.mSampleRate = rate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags =
        kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBitsPerChannel = 32;
    f.mChannelsPerFrame = kChannelCount;
    f.mBytesPerFrame = kChannelCount * sizeof(Float32);
    f.mFramesPerPacket = 1;
    f.mBytesPerPacket = f.mBytesPerFrame;
    return f;
}

LoopbackDevice::LoopbackDevice(std::shared_ptr<const aspl::Context> context,
    const aspl::DeviceParameters& params,
    LoopbackDeviceConfig config,
    std::shared_ptr<LoopbackPair> pair)
    : aspl::Device(std::move(context), params)
    , config_(std::move(config))
    , pair_(std::move(pair))
    , hostTicksPerSecond_(HostTicksPerSecond())
{
}

std::shared_ptr<LoopbackDevice> LoopbackDevice::Create(std::shared_ptr<const aspl::Context> context,
    const LoopbackDeviceConfig& config,
    std::shared_ptr<LoopbackPair> pair)
{
    aspl::DeviceParameters params;
    params.Name = config.name;
    params.Manufacturer = kManufacturer;
    params.DeviceUID = config.uid;
    params.ModelUID = kModelUID;
    params.CanBeDefault = config.canBeDefault;
    params.CanBeDefaultForSystemSounds = config.canBeDefaultForSystemSounds;
    params.SampleRate = UInt32(kDefaultRate);
    params.ChannelCount = kChannelCount;
    params.Latency = kLatencyFrames;
    params.SafetyOffset = kSafetyOffsetFrames;
    params.ZeroTimeStampPeriod = kZeroTimeStampPeriod;
    params.ClockIsStable = true;
    params.ClockDomain = kClockDomain;
    params.EnableMixing = true;
    params.EnableRealtimeTracing = false;

    auto device = std::make_shared<LoopbackDevice>(context, params, config, pair);

    // Everything below runs before the device is published, so the async setters apply
    // immediately (libASPL: no owner yet => change applied in place).
    std::vector<AudioValueRange> rates;
    for (double r : kSupportedRates) {
        rates.push_back(AudioValueRange{r, r});
    }
    device->SetAvailableSampleRatesAsync(rates);
    device->SetIsHidden(config.hidden);

    aspl::StreamParameters sp;
    sp.Direction = DirectionFor(config.role);
    sp.StartingChannel = 1;
    sp.Format = MakeFormat(kDefaultRate);
    sp.Latency = kLatencyFrames;

    auto stream = std::make_shared<LoopbackStream>(context, device, sp);

    std::vector<AudioStreamRangedDescription> formats;
    for (double r : kSupportedRates) {
        AudioStreamRangedDescription d{};
        d.mFormat = MakeFormat(r);
        d.mSampleRateRange = AudioValueRange{r, r};
        formats.push_back(d);
    }
    stream->SetAvailablePhysicalFormatsAsync(formats);
    stream->SetAvailableVirtualFormatsAsync(formats);
    device->AddStreamAsync(stream);

    auto handler = std::make_shared<LoopbackHandler>(config.role, pair);

    if (config.withControls) {
        auto volume = device->AddVolumeControlAsync(ScopeFor(config.role));
        auto mute = device->AddMuteControlAsync(ScopeFor(config.role));
        stream->AttachVolumeControl(volume);
        stream->AttachMuteControl(mute);
        if (config.applyControls && config.role == Role::Source) {
            handler->SetInputControls(volume.get(), mute.get());
        }
    }

    device->SetControlHandler(handler);
    device->SetIOHandler(handler);

    return device;
}

OSStatus LoopbackDevice::GetPropertyData(AudioObjectID objectID,
    pid_t clientPID,
    const AudioObjectPropertyAddress* address,
    UInt32 qualifierDataSize,
    const void* qualifierData,
    UInt32 inDataSize,
    UInt32* outDataSize,
    void* outData) const
{
    if (address && objectID == GetID() &&
        (address->mSelector == kAudioDevicePropertyDeviceCanBeDefaultDevice ||
            address->mSelector == kAudioDevicePropertyDeviceCanBeDefaultSystemDevice) &&
        address->mScope != kAudioObjectPropertyScopeGlobal &&
        address->mScope != ScopeFor(config_.role)) {
        if (inDataSize < sizeof(UInt32) || !outData || !outDataSize) {
            return kAudioHardwareBadPropertySizeError;
        }
        *static_cast<UInt32*>(outData) = 0;
        *outDataSize = sizeof(UInt32);
        return kAudioHardwareNoError;
    }
    return aspl::Device::GetPropertyData(objectID,
        clientPID,
        address,
        qualifierDataSize,
        qualifierData,
        inDataSize,
        outDataSize,
        outData);
}

OSStatus LoopbackDevice::GetZeroTimeStampImpl(UInt32 clientID,
    Float64* outSampleTime,
    UInt64* outHostTime,
    UInt64* outSeed)
{
    const ClockSnapshot snap = pair_->Clock().Snapshot();
    SharedClock::ZeroTimeStamp(snap,
        mach_absolute_time(),
        hostTicksPerSecond_,
        GetZeroTimeStampPeriod(),
        outSampleTime,
        outHostTime);
    // The seed changes exactly when the timeline is re-anchored.
    *outSeed = snap.epoch;
    return kAudioHardwareNoError;
}

OSStatus LoopbackDevice::SetNominalSampleRateImpl(Float64 rate)
{
    OSStatus status = aspl::Device::SetNominalSampleRateImpl(rate);
    if (status != kAudioHardwareNoError) {
        return status;
    }

    // We are inside a HAL-sanctioned configuration change (or not yet published), so the
    // streams' async setters apply in place.
    const auto fmt = MakeFormat(rate);
    const auto dir = DirectionFor(config_.role);
    for (UInt32 i = 0; i < GetStreamCount(dir); i++) {
        if (auto s = GetStreamByIndex(dir, i)) {
            s->SetPhysicalFormatAsync(fmt);
            s->SetVirtualFormatAsync(fmt);
        }
    }

    pair_->SetRate(rate, mach_absolute_time());
    SyncTwinRateAsync(rate);

    return kAudioHardwareNoError;
}

void LoopbackDevice::SyncTwinRateAsync(double rate)
{
    auto twin = twin_.lock();
    if (!twin || twin->GetNominalSampleRate() == rate) {
        return;
    }
    // Asynchronously and without holding our locks: the twin's configuration change goes
    // through the HAL (RequestDeviceConfigurationChange), and the pair's latest rate wins
    // if two changes race.
    std::weak_ptr<LoopbackDevice> weakTwin = twin;
    std::shared_ptr<LoopbackPair> pair = pair_;
    dispatch_async(ControlQueue(), ^{
        if (auto t = weakTwin.lock()) {
            const double target = pair->Rate();
            if (t->GetNominalSampleRate() != target) {
                t->SetNominalSampleRateAsync(target);
            }
        }
    });
}

// ---------------------------------------------------------------------------------------
// LoopbackStream

LoopbackStream::LoopbackStream(std::shared_ptr<const aspl::Context> context,
    std::shared_ptr<LoopbackDevice> device,
    const aspl::StreamParameters& params)
    : aspl::Stream(std::move(context), device, params)
    , owner_(device)
{
}

OSStatus LoopbackStream::SetPhysicalFormatImpl(const AudioStreamBasicDescription& format)
{
    OSStatus status = aspl::Stream::SetPhysicalFormatImpl(format);
    if (status == kAudioHardwareNoError) {
        FollowRate(format.mSampleRate);
    }
    return status;
}

OSStatus LoopbackStream::SetVirtualFormatImpl(const AudioStreamBasicDescription& format)
{
    OSStatus status = aspl::Stream::SetVirtualFormatImpl(format);
    if (status == kAudioHardwareNoError) {
        FollowRate(format.mSampleRate);
    }
    return status;
}

void LoopbackStream::FollowRate(double rate)
{
    if (auto device = owner_.lock()) {
        if (device->GetNominalSampleRate() != rate) {
            // Applied in place: we are inside the device's configuration change.
            device->SetNominalSampleRateAsync(rate);
        }
    }
}

// ---------------------------------------------------------------------------------------
// LoopbackHandler

OSStatus LoopbackHandler::OnStartIO()
{
    pair_->DeviceStarted(mach_absolute_time());
    return kAudioHardwareNoError;
}

void LoopbackHandler::OnStopIO()
{
    pair_->DeviceStopped();
}

void LoopbackHandler::OnReadClientInput(const std::shared_ptr<aspl::Client>& client,
    const std::shared_ptr<aspl::Stream>& stream,
    Float64 zeroTimestamp,
    Float64 timestamp,
    void* bytes,
    UInt32 bytesCount)
{
    LoopbackRing& ring = pair_->Ring();
    const UInt32 frameBytes = UInt32(sizeof(Float32)) * ring.Channels();
    const UInt32 frames = bytesCount / frameBytes;
    if (role_ != Role::Source) {
        std::memset(bytes, 0, bytesCount);
        return;
    }
    const ClockSnapshot snap = pair_->Clock().Snapshot();
    ring.Read(snap.epoch, SharedClock::ToFrame(timestamp), static_cast<float*>(bytes), frames);
    if (const UInt32 tail = bytesCount - frames * frameBytes) {
        std::memset(static_cast<char*>(bytes) + frames * frameBytes, 0, tail);
    }
}

void LoopbackHandler::OnProcessClientInput(const std::shared_ptr<aspl::Client>& client,
    const std::shared_ptr<aspl::Stream>& stream,
    Float64 zeroTimestamp,
    Float64 timestamp,
    Float32* frames,
    UInt32 frameCount,
    UInt32 channelCount)
{
    // Unlike libASPL's default processing this does not clip, and it is an exact no-op at
    // 0 dB / unmuted, so the loopback stays bit-exact (floats above 1.0 survive).
    const UInt32 n = frameCount * channelCount;
    if (mute_ && mute_->GetIsMuted()) {
        std::memset(frames, 0, sizeof(Float32) * n);
        return;
    }
    if (volume_) {
        const Float32 db = volume_->GetDecibelValue();
        if (db < 0.0f) {
            const Float32 gain = std::pow(10.0f, db / 20.0f);
            for (UInt32 i = 0; i < n; i++) {
                frames[i] *= gain;
            }
        }
    }
}

void LoopbackHandler::OnProcessMixedOutput(const std::shared_ptr<aspl::Stream>& stream,
    Float64 zeroTimestamp,
    Float64 timestamp,
    Float32* frames,
    UInt32 frameCount,
    UInt32 channelCount)
{
    // Deliberately nothing: output volume/mute are published for the app to mirror, the
    // loopback itself stays raw and bit-exact.
}

void LoopbackHandler::OnWriteMixedOutput(const std::shared_ptr<aspl::Stream>& stream,
    Float64 zeroTimestamp,
    Float64 timestamp,
    const void* bytes,
    UInt32 bytesCount)
{
    if (role_ != Role::Sink) {
        return;
    }
    LoopbackRing& ring = pair_->Ring();
    const UInt32 frames = bytesCount / (UInt32(sizeof(Float32)) * ring.Channels());
    const ClockSnapshot snap = pair_->Clock().Snapshot();
    ring.Write(snap.epoch, SharedClock::ToFrame(timestamp), static_cast<const float*>(bytes), frames);
}

} // namespace mpdev
