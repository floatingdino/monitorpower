// Bundle-level tests: load the *built* MonitorPowerDevice binary into this process, call its
// CFPlugIn factory, and drive it through the AudioServerPlugInDriverInterface function
// table with a fake host, the same calls coreaudiod makes. Nothing here talks to the real
// HAL or coreaudiod, plays audio or changes any system setting.
//
// Usage: bundle_tests <path to MonitorPowerDevice.driver/Contents/MacOS/MonitorPowerDevice>

#include "DeviceConstants.hpp"

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>

#include <dlfcn.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>

#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <map>
#include <mutex>
#include <random>
#include <string>
#include <thread>
#include <vector>

using namespace mpdev;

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

// ---------------------------------------------------------------------------------------
// Fake host

namespace {

struct PendingChange
{
    AudioObjectID device;
    UInt64 action;
    void* info;
};

std::mutex g_hostMutex;
std::vector<PendingChange> g_pending;
int g_propertiesChanged = 0;
int g_deviceListChanged = 0; // kAudioPlugInPropertyDeviceList notifications on the plug-in

OSStatus HostPropertiesChanged(AudioServerPlugInHostRef, AudioObjectID obj, UInt32 n, const AudioObjectPropertyAddress* addrs)
{
    std::lock_guard<std::mutex> l(g_hostMutex);
    g_propertiesChanged++;
    for (UInt32 i = 0; i < n; i++) {
        if (obj == kAudioObjectPlugInObject && addrs[i].mSelector == kAudioPlugInPropertyDeviceList) {
            g_deviceListChanged++;
        }
    }
    return 0;
}

int DeviceListNotifications()
{
    std::lock_guard<std::mutex> l(g_hostMutex);
    return g_deviceListChanged;
}
OSStatus HostCopyFromStorage(AudioServerPlugInHostRef, CFStringRef, CFPropertyListRef* out)
{
    if (out) {
        *out = nullptr;
    }
    return kAudioHardwareUnknownPropertyError;
}
OSStatus HostWriteToStorage(AudioServerPlugInHostRef, CFStringRef, CFPropertyListRef) { return 0; }
OSStatus HostDeleteFromStorage(AudioServerPlugInHostRef, CFStringRef) { return 0; }
OSStatus HostRequestConfigChange(AudioServerPlugInHostRef, AudioObjectID device, UInt64 action, void* info)
{
    std::lock_guard<std::mutex> l(g_hostMutex);
    g_pending.push_back({device, action, info});
    return 0;
}

AudioServerPlugInHostInterface g_host = {
    HostPropertiesChanged,
    HostCopyFromStorage,
    HostWriteToStorage,
    HostDeleteFromStorage,
    HostRequestConfigChange,
};

AudioServerPlugInDriverRef g_drv = nullptr;
AudioServerPlugInDriverInterface* g_if = nullptr;

// Perform queued configuration changes the way the HAL does (on "its" thread, later).
int PumpConfigChanges()
{
    std::vector<PendingChange> work;
    {
        std::lock_guard<std::mutex> l(g_hostMutex);
        work.swap(g_pending);
    }
    for (auto& c : work) {
        g_if->PerformDeviceConfigurationChange(g_drv, c.device, c.action, c.info);
    }
    return int(work.size());
}

// ---------------------------------------------------------------------------------------
// Property helpers

AudioObjectPropertyAddress Addr(AudioObjectPropertySelector sel,
    AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal)
{
    return {sel, scope, kAudioObjectPropertyElementMain};
}

template <typename T>
bool Get(AudioObjectID obj, AudioObjectPropertyAddress a, T& out)
{
    UInt32 size = sizeof(T);
    if (!g_if->HasProperty(g_drv, obj, 0, &a)) {
        return false;
    }
    return g_if->GetPropertyData(g_drv, obj, 0, &a, 0, nullptr, sizeof(T), &size, &out) == 0 &&
           size == sizeof(T);
}

template <typename T>
std::vector<T> GetArray(AudioObjectID obj, AudioObjectPropertyAddress a)
{
    UInt32 size = 0;
    if (g_if->GetPropertyDataSize(g_drv, obj, 0, &a, 0, nullptr, &size) != 0) {
        return {};
    }
    std::vector<T> v(size / sizeof(T));
    if (v.empty()) {
        return v;
    }
    UInt32 got = size;
    if (g_if->GetPropertyData(g_drv, obj, 0, &a, 0, nullptr, size, &got, v.data()) != 0) {
        return {};
    }
    v.resize(got / sizeof(T));
    return v;
}

std::string GetString(AudioObjectID obj, AudioObjectPropertySelector sel)
{
    CFStringRef s = nullptr;
    if (!Get(obj, Addr(sel), s) || !s) {
        return {};
    }
    char buf[512] = {};
    CFStringGetCString(s, buf, sizeof buf, kCFStringEncodingUTF8);
    CFRelease(s);
    return buf;
}

template <typename T>
OSStatus Set(AudioObjectID obj, AudioObjectPropertyAddress a, const T& v)
{
    return g_if->SetPropertyData(g_drv, obj, 0, &a, 0, nullptr, sizeof(T), &v);
}

UInt32 GetU32(AudioObjectID obj, AudioObjectPropertySelector sel,
    AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal)
{
    UInt32 v = 0xFFFFFFFF;
    Get(obj, Addr(sel, scope), v);
    return v;
}

Float64 GetRate(AudioObjectID dev)
{
    Float64 r = 0;
    Get(dev, Addr(kAudioDevicePropertyNominalSampleRate), r);
    return r;
}

struct DevInfo
{
    AudioObjectID id = 0;
    std::string uid;
    std::vector<AudioObjectID> inStreams;
    std::vector<AudioObjectID> outStreams;
};

std::map<std::string, DevInfo> g_devs;

AudioObjectID StreamOf(const DevInfo& d)
{
    return !d.inStreams.empty() ? d.inStreams[0] : (!d.outStreams.empty() ? d.outStreams[0] : 0);
}

AudioStreamBasicDescription StreamFormat(AudioObjectID stream, AudioObjectPropertySelector sel)
{
    AudioStreamBasicDescription f{};
    Get(stream, Addr(sel), f);
    return f;
}

// ---------------------------------------------------------------------------------------
// IO helpers

AudioServerPlugInIOCycleInfo Cycle(UInt64 counter, UInt32 frames, Float64 inTime, Float64 outTime)
{
    AudioServerPlugInIOCycleInfo c{};
    c.mIOCycleCounter = counter;
    c.mNominalIOBufferFrameSize = frames;
    c.mInputTime.mSampleTime = inTime;
    c.mInputTime.mFlags = kAudioTimeStampSampleTimeValid;
    c.mOutputTime.mSampleTime = outTime;
    c.mOutputTime.mFlags = kAudioTimeStampSampleTimeValid;
    return c;
}

bool WillDo(AudioObjectID dev, UInt32 client, UInt32 op)
{
    Boolean will = false, inPlace = false;
    g_if->WillDoIOOperation(g_drv, dev, client, op, &will, &inPlace);
    return will;
}

void Op(AudioObjectID dev, AudioObjectID stream, UInt32 client, UInt32 op, UInt32 frames,
    const AudioServerPlugInIOCycleInfo& c, float* buf)
{
    g_if->BeginIOOperation(g_drv, dev, client, op, frames, &c);
    g_if->DoIOOperation(g_drv, dev, stream, client, op, frames, &c, buf, nullptr);
    g_if->EndIOOperation(g_drv, dev, client, op, frames, &c);
}

// Sink side as the HAL drives it: mix (ProcessMix) then hand to the driver (WriteMix).
void SinkCycle(const DevInfo& d, UInt32 client, UInt64 n, Float64 outTime, std::vector<float> buf)
{
    const UInt32 frames = UInt32(buf.size() / kChannelCount);
    const auto c = Cycle(n, frames, 0, outTime);
    const AudioObjectID s = StreamOf(d);
    if (WillDo(d.id, client, kAudioServerPlugInIOOperationProcessMix)) {
        Op(d.id, s, client, kAudioServerPlugInIOOperationProcessMix, frames, c, buf.data());
    }
    Op(d.id, s, client, kAudioServerPlugInIOOperationWriteMix, frames, c, buf.data());
}

// Source side: ReadInput then ProcessInput.
std::vector<float> SourceCycle(const DevInfo& d, UInt32 client, UInt64 n, Float64 inTime, UInt32 frames)
{
    std::vector<float> buf(frames * kChannelCount, 77.0f);
    const auto c = Cycle(n, frames, inTime, 0);
    const AudioObjectID s = StreamOf(d);
    Op(d.id, s, client, kAudioServerPlugInIOOperationReadInput, frames, c, buf.data());
    if (WillDo(d.id, client, kAudioServerPlugInIOOperationProcessInput)) {
        Op(d.id, s, client, kAudioServerPlugInIOOperationProcessInput, frames, c, buf.data());
    }
    return buf;
}

std::vector<float> Noise(size_t n, unsigned seed)
{
    std::mt19937 rng(seed);
    std::uniform_real_distribution<float> dist(-1.2f, 1.2f);
    std::vector<float> v(n);
    for (auto& x : v) {
        x = dist(rng);
    }
    return v;
}

AudioObjectID FindControl(const DevInfo& d, AudioClassID cls)
{
    for (AudioObjectID c : GetArray<AudioObjectID>(d.id, Addr(kAudioObjectPropertyControlList))) {
        AudioClassID k = 0;
        if (Get(c, Addr(kAudioObjectPropertyClass), k) && k == cls) {
            return c;
        }
    }
    return 0;
}

} // namespace

// ---------------------------------------------------------------------------------------
// Tests

static std::vector<AudioObjectID> DeviceIDs()
{
    return GetArray<AudioObjectID>(kAudioObjectPlugInObject, Addr(kAudioPlugInPropertyDeviceList));
}

// Re-read the published devices into g_devs (object IDs change on every publish).
static void RefreshDevices()
{
    g_devs.clear();
    for (AudioObjectID id : DeviceIDs()) {
        DevInfo d;
        d.id = id;
        d.uid = GetString(id, kAudioDevicePropertyDeviceUID);
        d.inStreams = GetArray<AudioObjectID>(id, Addr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput));
        d.outStreams = GetArray<AudioObjectID>(id, Addr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput));
        g_devs[d.uid] = d;
    }
}

static AudioObjectID TranslateUID(const char* uidString)
{
    CFStringRef uid = CFStringCreateWithCString(nullptr, uidString, kCFStringEncodingUTF8);
    AudioObjectPropertyAddress a = Addr(kAudioPlugInPropertyTranslateUIDToDevice);
    AudioObjectID out = 0;
    UInt32 size = sizeof out;
    const OSStatus st = g_if->GetPropertyData(g_drv, kAudioObjectPlugInObject, 0, &a,
        sizeof(CFStringRef), &uid, sizeof out, &size, &out);
    CFRelease(uid);
    return st == 0 ? out : kAudioObjectUnknown;
}

static void TestDeviceTree()
{
    // Plug-in object.
    CHECK(GetString(kAudioObjectPlugInObject, kAudioObjectPropertyManufacturer) == kManufacturer);
    CHECK(DeviceIDs().size() == 4);
    RefreshDevices();

    struct Expect
    {
        const char* uid;
        const char* name;
        bool input;
        bool hidden;
        UInt32 canDefault;
        UInt32 canDefaultSystem;
        size_t controls;
    };
    const Expect expects[] = {
        {kMicUID, kMicName, true, false, 1, 0, 2},
        {kMicFeedUID, kMicFeedName, false, true, 0, 0, 0},
        {kOutputUID, kOutputName, false, false, 1, 1, 2},
        {kOutputReturnUID, kOutputReturnName, true, true, 0, 0, 0},
    };
    for (const auto& e : expects) {
        CHECK(g_devs.count(e.uid) == 1);
        const DevInfo& d = g_devs[e.uid];
        const AudioObjectPropertyScope own = e.input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
        const AudioObjectPropertyScope other = e.input ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeInput;

        AudioClassID cls = 0;
        CHECK(Get(d.id, Addr(kAudioObjectPropertyClass), cls) && cls == kAudioDeviceClassID);
        CHECK(GetString(d.id, kAudioObjectPropertyName) == e.name);
        CHECK(GetString(d.id, kAudioObjectPropertyManufacturer) == kManufacturer);
        CHECK(GetString(d.id, kAudioDevicePropertyModelUID) == kModelUID);
        CHECK(d.inStreams.size() == (e.input ? 1u : 0u));
        CHECK(d.outStreams.size() == (e.input ? 0u : 1u));
        CHECK(GetU32(d.id, kAudioDevicePropertyIsHidden) == (e.hidden ? 1u : 0u));
        CHECK(GetU32(d.id, kAudioDevicePropertyDeviceCanBeDefaultDevice, own) == e.canDefault);
        CHECK(GetU32(d.id, kAudioDevicePropertyDeviceCanBeDefaultDevice, other) == 0);
        CHECK(GetU32(d.id, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, own) == e.canDefaultSystem);
        CHECK(GetU32(d.id, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, other) == 0);
        CHECK(GetU32(d.id, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeVirtual);
        CHECK(GetU32(d.id, kAudioDevicePropertyLatency, own) == kLatencyFrames);
        CHECK(GetU32(d.id, kAudioDevicePropertySafetyOffset, own) == kSafetyOffsetFrames);
        CHECK(GetU32(d.id, kAudioDevicePropertyClockDomain) == kClockDomain);
        CHECK(GetU32(d.id, kAudioDevicePropertyZeroTimeStampPeriod) == kZeroTimeStampPeriod);
        CHECK(GetU32(d.id, kAudioDevicePropertyDeviceIsAlive) == 1);
        CHECK(GetU32(d.id, kAudioDevicePropertyDeviceIsRunning) == 0);
        CHECK(GetRate(d.id) == kDefaultRate);

        const auto rates = GetArray<AudioValueRange>(d.id, Addr(kAudioDevicePropertyAvailableNominalSampleRates));
        CHECK(rates.size() == 4);
        for (size_t i = 0; i < rates.size() && i < 4; i++) {
            CHECK(rates[i].mMinimum == kSupportedRates[i] && rates[i].mMaximum == kSupportedRates[i]);
        }

        const AudioObjectID s = StreamOf(d);
        const auto pf = StreamFormat(s, kAudioStreamPropertyPhysicalFormat);
        const auto vf = StreamFormat(s, kAudioStreamPropertyVirtualFormat);
        for (const auto& f : {pf, vf}) {
            CHECK(f.mSampleRate == kDefaultRate);
            CHECK(f.mFormatID == kAudioFormatLinearPCM);
            CHECK((f.mFormatFlags & kAudioFormatFlagIsFloat) != 0);
            CHECK((f.mFormatFlags & kAudioFormatFlagIsPacked) != 0);
            CHECK((f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0);
            CHECK(f.mBitsPerChannel == 32 && f.mChannelsPerFrame == 2 && f.mBytesPerFrame == 8);
        }
        CHECK(GetArray<AudioStreamRangedDescription>(s, Addr(kAudioStreamPropertyAvailablePhysicalFormats)).size() == 4);
        CHECK(GetArray<AudioStreamRangedDescription>(s, Addr(kAudioStreamPropertyAvailableVirtualFormats)).size() == 4);
        CHECK(GetU32(s, kAudioStreamPropertyDirection) == (e.input ? 1u : 0u));
        CHECK(GetU32(s, kAudioStreamPropertyStartingChannel) == 1);
        CHECK(GetU32(s, kAudioStreamPropertyLatency) == kLatencyFrames);

        CHECK(GetArray<AudioObjectID>(d.id, Addr(kAudioObjectPropertyControlList)).size() == e.controls);
    }

    // The plug-in's UID translation (what the HAL uses for TranslateUIDToDevice) finds
    // hidden devices too.
    for (const auto& e : expects) {
        CHECK(TranslateUID(e.uid) == g_devs[e.uid].id);
    }
}

static void StartPair(const DevInfo& sink, const DevInfo& source, UInt32 sinkClient, UInt32 sourceClient)
{
    AudioServerPlugInClientInfo ci{};
    ci.mClientID = sinkClient;
    ci.mProcessID = getpid();
    ci.mIsNativeEndian = true;
    CHECK(g_if->AddDeviceClient(g_drv, sink.id, &ci) == 0);
    ci.mClientID = sourceClient;
    CHECK(g_if->AddDeviceClient(g_drv, source.id, &ci) == 0);
    CHECK(g_if->StartIO(g_drv, sink.id, sinkClient) == 0);
    CHECK(g_if->StartIO(g_drv, source.id, sourceClient) == 0);
    CHECK(GetU32(sink.id, kAudioDevicePropertyDeviceIsRunning) == 1);
    CHECK(GetU32(source.id, kAudioDevicePropertyDeviceIsRunning) == 1);
}

static void StopPair(const DevInfo& sink, const DevInfo& source, UInt32 sinkClient, UInt32 sourceClient)
{
    CHECK(g_if->StopIO(g_drv, sink.id, sinkClient) == 0);
    CHECK(g_if->StopIO(g_drv, source.id, sourceClient) == 0);
    AudioServerPlugInClientInfo ci{};
    ci.mClientID = sinkClient;
    ci.mProcessID = getpid();
    g_if->RemoveDeviceClient(g_drv, sink.id, &ci);
    ci.mClientID = sourceClient;
    g_if->RemoveDeviceClient(g_drv, source.id, &ci);
}

// Zero time stamps of both devices of a pair come from one shared timeline.
static UInt64 CheckSharedClock(const DevInfo& a, const DevInfo& b, UInt32 ca, UInt32 cb)
{
    Float64 sa = -1, sb = -1;
    UInt64 ha = 0, hb = 0, seedA = 0, seedB = 0;
    CHECK(g_if->GetZeroTimeStamp(g_drv, a.id, ca, &sa, &ha, &seedA) == 0);
    CHECK(g_if->GetZeroTimeStamp(g_drv, b.id, cb, &sb, &hb, &seedB) == 0);
    CHECK(seedA == seedB && seedA != 0);
    // Same period index unless we straddled a boundary between the two calls.
    CHECK(sa == sb || std::fabs(sa - sb) == kZeroTimeStampPeriod);
    CHECK(std::fmod(sa, kZeroTimeStampPeriod) == 0);
    return seedA;
}

// Write through the sink, read through the source, in HAL-style cycles. Returns true if
// every frame at input time T equals the frame written at output time T.
static bool LoopbackBitExact(const DevInfo& sink, const DevInfo& source, UInt32 cs, UInt32 cr,
    UInt32 writeFrames, UInt32 readFrames, Float64 startTime, unsigned seed)
{
    const UInt32 total = 8 * 4096;
    auto signal = Noise(size_t(total) * kChannelCount, seed);
    UInt64 n = 1;
    for (UInt32 off = 0; off + writeFrames <= total; off += writeFrames) {
        std::vector<float> chunk(signal.begin() + off * kChannelCount,
            signal.begin() + (off + writeFrames) * kChannelCount);
        SinkCycle(sink, cs, n++, startTime + off, chunk);
    }
    bool ok = true;
    for (UInt32 off = 0; off + readFrames <= total; off += readFrames) {
        auto got = SourceCycle(source, cr, n++, startTime + off, readFrames);
        ok = ok && std::memcmp(got.data(), &signal[off * kChannelCount], got.size() * sizeof(float)) == 0;
    }
    // Times nobody wrote read back as silence (underrun = zeros, never stale audio).
    auto silent = SourceCycle(source, cr, n++, startTime + total + 4096, 512);
    for (float x : silent) {
        ok = ok && x == 0.0f;
    }
    return ok;
}

static void TestLoopbackIO()
{
    const DevInfo& mic = g_devs[kMicUID];
    const DevInfo& feed = g_devs[kMicFeedUID];
    const DevInfo& out = g_devs[kOutputUID];
    const DevInfo& ret = g_devs[kOutputReturnUID];

    // IO operations each side claims.
    CHECK(WillDo(feed.id, 11, kAudioServerPlugInIOOperationWriteMix));
    CHECK(!WillDo(feed.id, 11, kAudioServerPlugInIOOperationReadInput));
    CHECK(WillDo(mic.id, 12, kAudioServerPlugInIOOperationReadInput));
    CHECK(!WillDo(mic.id, 12, kAudioServerPlugInIOOperationWriteMix));

    // Mic pair.
    StartPair(feed, mic, 11, 12);
    CheckSharedClock(feed, mic, 11, 12);
    CHECK(LoopbackBitExact(feed, mic, 11, 12, 512, 512, 16384, 1));
    CHECK(LoopbackBitExact(feed, mic, 11, 12, 128, 480, 65536, 2));  // mismatched buffers
    CHECK(LoopbackBitExact(feed, mic, 11, 12, 4096, 32, 300000, 3));

    // Mic input level: -6 dB on the visible Mic's input volume scales what apps record;
    // mute silences it; back at 0 dB it is bit-exact again.
    const AudioObjectID vol = FindControl(mic, kAudioVolumeControlClassID);
    const AudioObjectID mute = FindControl(mic, kAudioMuteControlClassID);
    CHECK(vol != 0 && mute != 0);
    {
        std::vector<float> ones(512 * 2, 0.5f);
        SinkCycle(feed, 11, 1000, 900000, ones);
        CHECK(Set(vol, Addr(kAudioLevelControlPropertyDecibelValue), Float32(-6.0f)) == 0);
        Float32 db = 0;
        Get(vol, Addr(kAudioLevelControlPropertyDecibelValue), db);
        auto got = SourceCycle(mic, 12, 1001, 900000, 512);
        const float expected = 0.5f * std::pow(10.0f, db / 20.0f);
        CHECK(db < -5.0f && db > -7.0f);
        CHECK(std::fabs(got[0] - expected) < 1e-6f && std::fabs(got[1023] - expected) < 1e-6f);
        CHECK(Set(mute, Addr(kAudioBooleanControlPropertyValue), UInt32(1)) == 0);
        got = SourceCycle(mic, 12, 1002, 900000, 512);
        CHECK(got[0] == 0.0f && got[1023] == 0.0f);
        CHECK(Set(mute, Addr(kAudioBooleanControlPropertyValue), UInt32(0)) == 0);
        CHECK(Set(vol, Addr(kAudioLevelControlPropertyDecibelValue), Float32(0.0f)) == 0);
        CHECK(LoopbackBitExact(feed, mic, 11, 12, 512, 512, 1200000, 4));
    }

    // Pairs are isolated: the Output pair sees nothing of the Mic pair's audio.
    StartPair(out, ret, 21, 22);
    {
        std::vector<float> loud(256 * 2, 0.9f);
        SinkCycle(feed, 11, 2000, 2000000, loud);
        auto got = SourceCycle(ret, 22, 2001, 2000000, 256);
        CHECK(got[0] == 0.0f && got[511] == 0.0f);
    }

    // Output pair: volume and mute are readable/settable (for the app to mirror) but do
    // not touch the audio.
    CheckSharedClock(out, ret, 21, 22);
    const AudioObjectID ovol = FindControl(out, kAudioVolumeControlClassID);
    const AudioObjectID omute = FindControl(out, kAudioMuteControlClassID);
    CHECK(ovol != 0 && omute != 0);
    AudioObjectPropertyScope scope = 0;
    CHECK(Get(ovol, Addr(kAudioControlPropertyScope), scope) && scope == kAudioObjectPropertyScopeOutput);
    CHECK(Set(ovol, Addr(kAudioLevelControlPropertyScalarValue), Float32(0.25f)) == 0);
    CHECK(Set(omute, Addr(kAudioBooleanControlPropertyValue), UInt32(1)) == 0);
    Float32 sv = 0;
    CHECK(Get(ovol, Addr(kAudioLevelControlPropertyScalarValue), sv) && std::fabs(sv - 0.25f) < 0.02f);
    CHECK(GetU32(omute, kAudioBooleanControlPropertyValue) == 1);
    CHECK(LoopbackBitExact(out, ret, 21, 22, 512, 512, 16384, 5));
    CHECK(Set(omute, Addr(kAudioBooleanControlPropertyValue), UInt32(0)) == 0);
    CHECK(Set(ovol, Addr(kAudioLevelControlPropertyScalarValue), Float32(1.0f)) == 0);

    StopPair(out, ret, 21, 22);
    StopPair(feed, mic, 11, 12);
    CHECK(GetU32(mic.id, kAudioDevicePropertyDeviceIsRunning) == 0);

    // Restarting from idle starts a new timeline: audio written in the previous run is
    // never replayed.
    StartPair(feed, mic, 11, 12);
    auto got = SourceCycle(mic, 12, 3000, 1200000, 512); // written in the last run above
    bool silent = true;
    for (float x : got) {
        silent = silent && x == 0.0f;
    }
    CHECK(silent);
    StopPair(feed, mic, 11, 12);
}

static bool WaitForRate(AudioObjectID dev, Float64 rate)
{
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(3);
    while (std::chrono::steady_clock::now() < deadline) {
        PumpConfigChanges();
        if (GetRate(dev) == rate) {
            return true;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    return false;
}

static void TestSampleRateSwitching()
{
    const DevInfo& mic = g_devs[kMicUID];
    const DevInfo& feed = g_devs[kMicFeedUID];
    const DevInfo& out = g_devs[kOutputUID];
    const DevInfo& ret = g_devs[kOutputReturnUID];

    // Unsupported rate is refused, nothing queued.
    CHECK(Set(mic.id, Addr(kAudioDevicePropertyNominalSampleRate), Float64(22050)) != 0);
    CHECK(PumpConfigChanges() == 0);

    StartPair(feed, mic, 31, 32);
    const UInt64 seedBefore = CheckSharedClock(feed, mic, 31, 32);

    // Device rate change goes through the HAL's configuration-change handshake, the
    // stream formats follow, and the hidden twin follows asynchronously.
    CHECK(Set(mic.id, Addr(kAudioDevicePropertyNominalSampleRate), Float64(96000)) == 0);
    CHECK(GetRate(mic.id) == kDefaultRate); // not applied until the host performs it
    CHECK(WaitForRate(mic.id, 96000));
    CHECK(StreamFormat(StreamOf(mic), kAudioStreamPropertyPhysicalFormat).mSampleRate == 96000);
    CHECK(StreamFormat(StreamOf(mic), kAudioStreamPropertyVirtualFormat).mSampleRate == 96000);
    CHECK(WaitForRate(feed.id, 96000));
    CHECK(StreamFormat(StreamOf(feed), kAudioStreamPropertyPhysicalFormat).mSampleRate == 96000);
    const UInt64 seedAfter = CheckSharedClock(feed, mic, 31, 32);
    CHECK(seedAfter != seedBefore); // timeline re-anchored
    CHECK(LoopbackBitExact(feed, mic, 31, 32, 1024, 256, 16384, 6));

    // Setting a stream format (what Audio MIDI Setup does) changes the device rate too,
    // and again the twin follows.
    AudioStreamBasicDescription f = StreamFormat(StreamOf(feed), kAudioStreamPropertyPhysicalFormat);
    f.mSampleRate = 44100;
    CHECK(Set(StreamOf(feed), Addr(kAudioStreamPropertyPhysicalFormat), f) == 0);
    CHECK(WaitForRate(feed.id, 44100));
    CHECK(WaitForRate(mic.id, 44100));
    CHECK(StreamFormat(StreamOf(mic), kAudioStreamPropertyVirtualFormat).mSampleRate == 44100);
    CHECK(LoopbackBitExact(feed, mic, 31, 32, 512, 512, 32768, 7));

    // A non-Float32 format is refused.
    f.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    f.mBitsPerChannel = 16;
    f.mBytesPerFrame = f.mBytesPerPacket = 4;
    CHECK(Set(StreamOf(feed), Addr(kAudioStreamPropertyPhysicalFormat), f) != 0);

    StopPair(feed, mic, 31, 32);

    // Output pair: change from the hidden side, the visible side follows.
    CHECK(Set(ret.id, Addr(kAudioDevicePropertyNominalSampleRate), Float64(88200)) == 0);
    CHECK(WaitForRate(ret.id, 88200));
    CHECK(WaitForRate(out.id, 88200));

    // The other pair is untouched by all of this.
    CHECK(GetRate(mic.id) == 44100);

    // Leave everything at the default.
    for (const DevInfo* d : {&mic, &out}) {
        Set(d->id, Addr(kAudioDevicePropertyNominalSampleRate), Float64(kDefaultRate));
    }
    CHECK(WaitForRate(mic.id, kDefaultRate) && WaitForRate(feed.id, kDefaultRate));
    CHECK(WaitForRate(out.id, kDefaultRate) && WaitForRate(ret.id, kDefaultRate));
}


// ---------------------------------------------------------------------------------------
// On-demand devices (T64): presence protocol on the plug-in object.

namespace {

CFStringRef Str(const char* s) { return CFStringCreateWithCString(nullptr, s, kCFStringEncodingUTF8); }

// Build {action, pid, ttl} and set it on kPropertyPresence as the HAL would (clientPID as
// given; 0 = "HAL did not say", so the dictionary's pid is used).
OSStatus SetPresence(const char* action, std::int32_t pid, double ttl, pid_t clientPID = 0)
{
    CFMutableDictionaryRef d = CFDictionaryCreateMutable(nullptr, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFStringRef k = Str(kKeyAction), v = Str(action);
    CFDictionarySetValue(d, k, v);
    CFRelease(k);
    CFRelease(v);
    CFNumberRef n = CFNumberCreate(nullptr, kCFNumberSInt32Type, &pid);
    k = Str(kKeyPID);
    CFDictionarySetValue(d, k, n);
    CFRelease(k);
    CFRelease(n);
    if (ttl > 0) {
        n = CFNumberCreate(nullptr, kCFNumberFloat64Type, &ttl);
        k = Str(kKeyTTL);
        CFDictionarySetValue(d, k, n);
        CFRelease(k);
        CFRelease(n);
    }
    AudioObjectPropertyAddress a = Addr(kPropertyPresence);
    CFPropertyListRef plist = d;
    const OSStatus st = g_if->SetPropertyData(g_drv, kAudioObjectPlugInObject, clientPID, &a, 0, nullptr,
        sizeof(CFPropertyListRef), &plist);
    CFRelease(d);
    return st;
}

OSStatus Announce(std::int32_t pid, double ttl = 0, pid_t clientPID = 0) { return SetPresence(kActionAnnounce, pid, ttl, clientPID); }
OSStatus Withdraw(std::int32_t pid, pid_t clientPID = 0) { return SetPresence(kActionWithdraw, pid, 0, clientPID); }

struct Info
{
    bool ok = false;
    std::string version;
    std::int32_t protocol = -1;
    bool published = false;
    std::int32_t announcers = -1;
    double defaultTTL = 0, minTTL = 0, maxTTL = 0;
};

Info ReadInfo(AudioObjectPropertySelector sel = kPropertyDriverInfo)
{
    Info info;
    CFPropertyListRef plist = nullptr;
    if (!Get(kAudioObjectPlugInObject, Addr(sel), plist) || !plist) {
        return info;
    }
    if (CFGetTypeID(plist) == CFDictionaryGetTypeID()) {
        auto d = static_cast<CFDictionaryRef>(plist);
        auto val = [&](const char* key) {
            CFStringRef k = Str(key);
            CFTypeRef v = CFDictionaryGetValue(d, k);
            CFRelease(k);
            return v;
        };
        info.ok = true;
        if (auto v = val(kKeyVersion); v && CFGetTypeID(v) == CFStringGetTypeID()) {
            char buf[64] = {};
            CFStringGetCString(static_cast<CFStringRef>(v), buf, sizeof buf, kCFStringEncodingUTF8);
            info.version = buf;
        }
        if (auto v = val(kKeyProtocol)) {
            CFNumberGetValue(static_cast<CFNumberRef>(v), kCFNumberSInt32Type, &info.protocol);
        }
        if (auto v = val(kKeyPublished)) {
            info.published = CFBooleanGetValue(static_cast<CFBooleanRef>(v));
        }
        if (auto v = val(kKeyAnnouncers)) {
            CFNumberGetValue(static_cast<CFNumberRef>(v), kCFNumberSInt32Type, &info.announcers);
        }
        if (auto v = val(kKeyDefaultTTL)) {
            CFNumberGetValue(static_cast<CFNumberRef>(v), kCFNumberFloat64Type, &info.defaultTTL);
        }
        if (auto v = val(kKeyMinTTL)) {
            CFNumberGetValue(static_cast<CFNumberRef>(v), kCFNumberFloat64Type, &info.minTTL);
        }
        if (auto v = val(kKeyMaxTTL)) {
            CFNumberGetValue(static_cast<CFNumberRef>(v), kCFNumberFloat64Type, &info.maxTTL);
        }
    }
    CFRelease(plist);
    return info;
}

using Clock = std::chrono::steady_clock;

// Poll (like the app's waitForDevices) until the plug-in lists `n` devices. Returns the
// time it took, or a negative value on timeout.
double WaitForDeviceCount(size_t n, double timeoutSeconds = 3.0)
{
    const auto start = Clock::now();
    while (std::chrono::duration<double>(Clock::now() - start).count() < timeoutSeconds) {
        if (DeviceIDs().size() == n) {
            return std::chrono::duration<double>(Clock::now() - start).count();
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(2));
    }
    return -1;
}

bool AllUIDsResolve(bool expectPresent)
{
    for (const char* uid : {kMicUID, kMicFeedUID, kOutputUID, kOutputReturnUID}) {
        if ((TranslateUID(uid) != kAudioObjectUnknown) != expectPresent) {
            return false;
        }
    }
    return true;
}

// Wait until the driver reports the given final state and lists the matching devices.
bool WaitSettled(bool published, std::int32_t announcers, double timeoutSeconds = 5.0)
{
    const auto start = Clock::now();
    while (std::chrono::duration<double>(Clock::now() - start).count() < timeoutSeconds) {
        const Info i = ReadInfo();
        if (i.published == published && i.announcers == announcers &&
            DeviceIDs().size() == (published ? 4u : 0u)) {
            return true;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(2));
    }
    return false;
}

pid_t DeadPID()
{
    const pid_t child = fork();
    if (child == 0) {
        _exit(0);
    }
    int status = 0;
    waitpid(child, &status, 0);
    return child;
}

} // namespace

static void TestAbsentAtLoad()
{
    // Nothing published until someone announces.
    CHECK(DeviceIDs().empty());
    CHECK(AllUIDsResolve(false));
    CHECK(GetArray<AudioObjectID>(kAudioObjectPlugInObject, Addr(kAudioObjectPropertyOwnedObjects)).empty());

    // The two custom properties are advertised (the HAL forwards only advertised ones).
    const auto custom = GetArray<AudioServerPlugInCustomPropertyInfo>(kAudioObjectPlugInObject,
        Addr(kAudioObjectPropertyCustomPropertyInfoList));
    CHECK(custom.size() == 2);
    bool haveInfo = false, havePresence = false;
    for (const auto& c : custom) {
        CHECK(c.mPropertyDataType == kAudioServerPlugInCustomPropertyDataTypeCFPropertyList);
        CHECK(c.mQualifierDataType == kAudioServerPlugInCustomPropertyDataTypeNone);
        haveInfo = haveInfo || c.mSelector == kPropertyDriverInfo;
        havePresence = havePresence || c.mSelector == kPropertyPresence;
    }
    CHECK(haveInfo && havePresence);
    Boolean settable = true;
    AudioObjectPropertyAddress a = Addr(kPropertyDriverInfo);
    CHECK(g_if->IsPropertySettable(g_drv, kAudioObjectPlugInObject, 0, &a, &settable) == 0 && !settable);
    a = Addr(kPropertyPresence);
    CHECK(g_if->IsPropertySettable(g_drv, kAudioObjectPlugInObject, 0, &a, &settable) == 0 && settable);

    const Info info = ReadInfo();
    CHECK(info.ok);
    CHECK(info.version == MPDEV_VERSION_STRING && info.version == kDriverVersion);
    CHECK(info.protocol == kPresenceProtocol);
    CHECK(!info.published);
    CHECK(info.announcers == 0);
    CHECK(info.defaultTTL == kPresenceDefaultTTL && info.minTTL == kPresenceMinTTL && info.maxTTL == kPresenceMaxTTL);
    CHECK(ReadInfo(kPropertyPresence).ok); // reading the settable one gives the same info

    // Malformed values are ignored: not a dictionary, unknown action.
    CFStringRef junk = Str("hello");
    CFPropertyListRef plist = junk;
    a = Addr(kPropertyPresence);
    CHECK(g_if->SetPropertyData(g_drv, kAudioObjectPlugInObject, 0, &a, 0, nullptr, sizeof plist, &plist) == 0);
    CFRelease(junk);
    CHECK(SetPresence("bogus", getpid(), 0) == 0);
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
    CHECK(DeviceIDs().empty());
    CHECK(!ReadInfo().published);
}

static void TestAnnouncePublishes()
{
    const int notesBefore = DeviceListNotifications();
    CHECK(Announce(getpid(), 30) == 0);
    const double took = WaitForDeviceCount(4);
    CHECK(took >= 0 && took < 1.0);
    CHECK(AllUIDsResolve(true));
    CHECK(DeviceListNotifications() >= notesBefore + 1); // the HAL is told
    const Info info = ReadInfo();
    CHECK(info.published && info.announcers == 1);
    std::printf("  announce -> 4 devices in %.1f ms\n", took * 1000);
}

static void TestRepeatedAnnounceIdempotent()
{
    const auto before = DeviceIDs();
    const int notes = DeviceListNotifications();
    for (int i = 0; i < 20; i++) {
        CHECK(Announce(getpid(), 30) == 0);
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
    CHECK(DeviceIDs() == before);              // same objects, nothing republished
    CHECK(DeviceListNotifications() == notes); // and the HAL is not bothered
    CHECK(ReadInfo().announcers == 1);
}

// Heartbeats hammering the control path while IO runs: loopback stays bit-exact (the IO path
// does not touch presence state at all).
static void TestIOUnaffectedByHeartbeats()
{
    RefreshDevices();
    const DevInfo& mic = g_devs[kMicUID];
    const DevInfo& feed = g_devs[kMicFeedUID];
    std::atomic<bool> stop{false};
    std::atomic<int> beats{0};
    std::thread hammer([&] {
        while (!stop.load()) {
            Announce(getpid(), 30);
            beats++;
        }
    });
    StartPair(feed, mic, 41, 42);
    CHECK(LoopbackBitExact(feed, mic, 41, 42, 512, 512, 16384, 11));
    CHECK(LoopbackBitExact(feed, mic, 41, 42, 128, 480, 65536, 12));
    StopPair(feed, mic, 41, 42);
    stop = true;
    hammer.join();
    CHECK(beats.load() > 0);
    CHECK(DeviceIDs().size() == 4);
}

static void TestWithdrawRemoves()
{
    RefreshDevices();
    // Withdraw while a client is running IO on the Mic pair (a call in progress): the
    // devices go away anyway, and late HAL calls on the old objects do not crash.
    const DevInfo mic = g_devs[kMicUID];
    const DevInfo feed = g_devs[kMicFeedUID];
    StartPair(feed, mic, 51, 52);
    const int notes = DeviceListNotifications();
    CHECK(Withdraw(getpid()) == 0);
    CHECK(WaitForDeviceCount(0) >= 0);
    CHECK(AllUIDsResolve(false));
    CHECK(DeviceListNotifications() >= notes + 1);
    CHECK(GetArray<AudioObjectID>(kAudioObjectPlugInObject, Addr(kAudioObjectPropertyOwnedObjects)).empty());
    const Info info = ReadInfo();
    CHECK(!info.published && info.announcers == 0);
    // The HAL tearing down IO on the withdrawn devices afterwards.
    g_if->StopIO(g_drv, feed.id, 51);
    g_if->StopIO(g_drv, mic.id, 52);
    // Withdrawing again is harmless.
    CHECK(Withdraw(getpid()) == 0);
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
    CHECK(DeviceIDs().empty());
}

static void TestRepublishIsFresh()
{
    CHECK(Announce(getpid(), 30) == 0);
    CHECK(WaitForDeviceCount(4) >= 0);
    const auto first = DeviceIDs();
    CHECK(Withdraw(getpid()) == 0);
    CHECK(WaitForDeviceCount(0) >= 0);
    CHECK(Announce(getpid(), 30) == 0);
    CHECK(WaitForDeviceCount(4) >= 0);
    const auto second = DeviceIDs();
    // New objects (no IO/client state carried over) with the same UIDs and properties.
    for (AudioObjectID id : second) {
        CHECK(std::find(first.begin(), first.end(), id) == first.end());
    }
    TestDeviceTree();
    // Fresh devices start idle at the default rate with a fresh, empty ring.
    for (const auto& [uid, d] : g_devs) {
        CHECK(GetU32(d.id, kAudioDevicePropertyDeviceIsRunning) == 0);
        CHECK(GetRate(d.id) == kDefaultRate);
    }
    CHECK(Withdraw(getpid()) == 0);
    CHECK(WaitForDeviceCount(0) >= 0);
}

static void TestHeartbeatTimeout()
{
    // Crash: the app stops heartbeating. With the minimum TTL (1 s) the devices go within
    // TTL + one check interval; the app's default is kPresenceDefaultTTL.
    const auto start = Clock::now();
    CHECK(Announce(getpid(), kPresenceMinTTL) == 0);
    CHECK(WaitForDeviceCount(4) >= 0);
    CHECK(WaitForDeviceCount(0, kPresenceMinTTL + 2.0) >= 0);
    const double gone = std::chrono::duration<double>(Clock::now() - start).count();
    CHECK(gone >= kPresenceMinTTL - 0.05);
    CHECK(gone <= kPresenceMinTTL + kPresenceCheckSeconds + 0.5);
    CHECK(!ReadInfo().published);
    std::printf("  heartbeat stopped -> devices gone after %.2f s (ttl %.1f s)\n", gone, kPresenceMinTTL);

    // While heartbeats continue (every 0.3 s) the same TTL keeps them up for 2.5 s.
    CHECK(Announce(getpid(), kPresenceMinTTL) == 0);
    CHECK(WaitForDeviceCount(4) >= 0);
    bool stayed = true;
    const auto hbStart = Clock::now();
    while (std::chrono::duration<double>(Clock::now() - hbStart).count() < 2.5) {
        std::this_thread::sleep_for(std::chrono::milliseconds(300));
        stayed = stayed && DeviceIDs().size() == 4;
        Announce(getpid(), kPresenceMinTTL);
    }
    CHECK(stayed);
    CHECK(WaitForDeviceCount(0, kPresenceMinTTL + 2.0) >= 0);
}

static void TestAnnouncerProcessGone()
{
    // Announced by a process that has exited (killed app): gone at the next check, long
    // before its 30 s TTL (when the driver host may probe processes; else after the TTL).
    const pid_t dead = DeadPID();
    const auto start = Clock::now();
    CHECK(Announce(dead, 30) == 0);
    CHECK(WaitForDeviceCount(4) >= 0 || DeviceIDs().empty()); // may already be gone
    CHECK(WaitForDeviceCount(0, 2.0) >= 0);
    const double gone = std::chrono::duration<double>(Clock::now() - start).count();
    CHECK(gone < 1.0);
    std::printf("  announcer process gone -> devices gone after %.2f s\n", gone);

    // The HAL's client PID wins over the dictionary: alive client, dead pid in payload.
    CHECK(Announce(dead, 30, getpid()) == 0);
    CHECK(WaitForDeviceCount(4) >= 0);
    std::this_thread::sleep_for(std::chrono::milliseconds(600));
    CHECK(DeviceIDs().size() == 4);
    CHECK(Withdraw(dead, getpid()) == 0);
    CHECK(WaitForDeviceCount(0) >= 0);
}

static void TestTwoAnnouncers()
{
    CHECK(Announce(1001 + getpid(), 30) == 0); // a pid that is (very likely) not alive is fine
    CHECK(Announce(getpid(), 30) == 0);
    // pid probing may drop the first; the second keeps the devices either way.
    CHECK(WaitForDeviceCount(4) >= 0);
    CHECK(Withdraw(1001 + getpid()) == 0);
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
    CHECK(DeviceIDs().size() == 4);
    CHECK(ReadInfo().announcers == 1);
    CHECK(Withdraw(getpid()) == 0);
    CHECK(WaitForDeviceCount(0) >= 0);
}

static void TestQuickCycles()
{
    // Two quick announce/withdraw cycles without waiting: ends absent, nothing stale.
    for (int i = 0; i < 2; i++) {
        CHECK(Announce(getpid(), 30) == 0);
        CHECK(Withdraw(getpid()) == 0);
    }
    CHECK(WaitSettled(false, 0));
    CHECK(AllUIDsResolve(false));

    // ... and ending on an announce: present, exactly four, all properties right.
    CHECK(Announce(getpid(), 30) == 0);
    CHECK(Withdraw(getpid()) == 0);
    CHECK(Announce(getpid(), 30) == 0);
    CHECK(WaitSettled(true, 1));
    TestDeviceTree();

    // Many fast cycles from two threads: still consistent afterwards.
    std::thread t1([] {
        for (int i = 0; i < 50; i++) {
            Announce(getpid(), 30);
            Withdraw(getpid());
        }
    });
    std::thread t2([] {
        for (int i = 0; i < 50; i++) {
            Announce(getpid(), 30);
        }
    });
    t1.join();
    t2.join();
    CHECK(Withdraw(getpid()) == 0);
    CHECK(WaitForDeviceCount(0) >= 0);
    // The presence queue may still be working through the backlog: wait for the final state.
    CHECK(WaitSettled(false, 0));
}

int main(int argc, char** argv)
{
    if (argc < 2) {
        std::fprintf(stderr, "usage: bundle_tests <driver binary>\n");
        return 2;
    }
    void* lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!lib) {
        std::fprintf(stderr, "dlopen failed: %s\n", dlerror());
        return 1;
    }
    using Factory = void* (*)(CFAllocatorRef, CFUUIDRef);
    auto factory = reinterpret_cast<Factory>(dlsym(lib, "MonitorPowerDeviceEntryPoint"));
    CHECK(factory != nullptr);
    if (!factory) {
        return 1;
    }

    // Wrong plug-in type -> nullptr; the AudioServerPlugIn type -> a driver.
    CHECK(factory(kCFAllocatorDefault, kAudioServerPlugInDriverInterfaceUUID) == nullptr);
    void* ref = factory(kCFAllocatorDefault, kAudioServerPlugInTypeUUID);
    CHECK(ref != nullptr);
    if (!ref) {
        return 1;
    }
    g_drv = static_cast<AudioServerPlugInDriverRef>(ref);
    g_if = *g_drv;

    // COM-style interface query, as the CFPlugIn machinery does.
    void* iface = nullptr;
    const HRESULT hr = g_if->QueryInterface(g_drv,
        CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &iface);
    CHECK(hr == S_OK && iface == ref);
    if (iface) {
        g_if->Release(g_drv);
    }

    CHECK(g_if->Initialize(g_drv, &g_host) == 0);

    TestAbsentAtLoad();
    TestAnnouncePublishes();
    TestDeviceTree();
    TestLoopbackIO();
    TestSampleRateSwitching();
    TestRepeatedAnnounceIdempotent();
    TestIOUnaffectedByHeartbeats();
    TestWithdrawRemoves();
    TestRepublishIsFresh();
    TestHeartbeatTimeout();
    TestAnnouncerProcessGone();
    TestTwoAnnouncers();
    TestQuickCycles();

    int changed = 0;
    {
        std::lock_guard<std::mutex> l(g_hostMutex);
        changed = g_propertiesChanged;
    }
    std::printf("bundle_tests: %d checks, %d failures (host saw %d PropertiesChanged)\n",
        g_checks, g_failures, changed);
    return g_failures == 0 ? 0 : 1;
}
