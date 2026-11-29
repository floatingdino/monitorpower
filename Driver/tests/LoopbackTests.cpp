// Unit tests for the realtime core of the MonitorPower virtual device:
// LoopbackRing, SharedClock and LoopbackPair. Plain executable for CTest; exit 0 = pass.

#include "DeviceConstants.hpp"
#include "LoopbackPair.hpp"
#include "LoopbackRing.hpp"
#include "SharedClock.hpp"

#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <limits>
#include <random>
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

static bool BitEqual(const float* a, const float* b, size_t n)
{
    return std::memcmp(a, b, n * sizeof(float)) == 0;
}

static bool AllZero(const float* a, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        if (a[i] != 0.0f || std::signbit(a[i])) {
            return false;
        }
    }
    return true;
}

static std::vector<float> Noise(size_t n, unsigned seed)
{
    std::mt19937 rng(seed);
    std::uniform_real_distribution<float> d(-1.5f, 1.5f); // includes > 0 dBFS on purpose
    std::vector<float> v(n);
    for (auto& x : v) {
        x = d(rng);
    }
    return v;
}

static void TestRingBasics()
{
    LoopbackRing ring(1024, 2);
    CHECK(ring.Capacity() == 1024);
    CHECK(LoopbackRing::IsPowerOfTwo(1024));
    CHECK(!LoopbackRing::IsPowerOfTwo(1000));

    auto in = Noise(2 * 256, 1);
    std::vector<float> out(2 * 256, 123.0f);

    // Never written -> silence.
    CHECK(ring.Read(1, 0, out.data(), 256) == 0);
    CHECK(AllZero(out.data(), out.size()));

    // Exact round trip.
    ring.Write(1, 100, in.data(), 256);
    CHECK(ring.Read(1, 100, out.data(), 256) == 256);
    CHECK(BitEqual(in.data(), out.data(), in.size()));

    // Re-reading is allowed (several clients may read the same cycle).
    CHECK(ring.Read(1, 100, out.data(), 256) == 256);
    CHECK(BitEqual(in.data(), out.data(), in.size()));

    // Wrong epoch -> silence.
    CHECK(ring.Read(2, 100, out.data(), 256) == 0);
    CHECK(AllZero(out.data(), out.size()));

    // Epoch 0 is invalid for both directions.
    ring.Write(0, 500, in.data(), 10);
    CHECK(ring.Read(0, 500, out.data(), 10) == 0);

    // Partial underrun: written [100,356); read [300,556) -> 56 valid, then zeros.
    std::fill(out.begin(), out.end(), 9.0f);
    CHECK(ring.Read(1, 300, out.data(), 256) == 56);
    CHECK(BitEqual(in.data() + 2 * 200, out.data(), 2 * 56));
    CHECK(AllZero(out.data() + 2 * 56, 2 * 200));

    // Misaligned read inside the written span.
    CHECK(ring.Read(1, 101, out.data(), 10) == 10);
    CHECK(BitEqual(in.data() + 2, out.data(), 20));
}

static void TestRingWrapAndOverwrite()
{
    LoopbackRing ring(256, 2);
    auto a = Noise(2 * 100, 2);
    auto b = Noise(2 * 100, 3);
    std::vector<float> out(2 * 100);

    // Straddles the physical end of the buffer.
    ring.Write(7, 200, a.data(), 100);
    CHECK(ring.Read(7, 200, out.data(), 100) == 100);
    CHECK(BitEqual(a.data(), out.data(), a.size()));

    // Writing one capacity later reuses the same slots: the old time is gone, the new
    // time is there. Old audio can never come back as "current".
    ring.Write(7, 200 + 256, b.data(), 100);
    CHECK(ring.Read(7, 200, out.data(), 100) == 0);
    CHECK(AllZero(out.data(), out.size()));
    CHECK(ring.Read(7, 200 + 256, out.data(), 100) == 100);
    CHECK(BitEqual(b.data(), out.data(), b.size()));
}

static void TestRingNegativeAndSpecialValues()
{
    LoopbackRing ring(64, 2);
    std::vector<float> in(2 * 8);
    std::vector<float> out(2 * 8);
    const float specials[] = {0.0f,
        -0.0f,
        1.0f,
        -1.0f,
        8.0f,
        std::numeric_limits<float>::denorm_min(),
        std::numeric_limits<float>::max(),
        std::numeric_limits<float>::lowest()};
    for (size_t i = 0; i < in.size(); i++) {
        in[i] = specials[i % 8];
    }
    // Frames at negative sample times are dropped on write and silent on read.
    ring.Write(3, -4, in.data(), 8);
    CHECK(ring.Read(3, -4, out.data(), 8) == 4);
    CHECK(AllZero(out.data(), 2 * 4));
    CHECK(BitEqual(in.data() + 8, out.data() + 8, 8));

    ring.Write(3, 10, in.data(), 8);
    CHECK(ring.Read(3, 10, out.data(), 8) == 8);
    CHECK(BitEqual(in.data(), out.data(), in.size())); // -0.0 and denormals survive
}

static void TestStamp()
{
    CHECK(LoopbackRing::MakeStamp(1, 0) != LoopbackRing::kEmpty);
    CHECK(LoopbackRing::MakeStamp(1, 0) != LoopbackRing::MakeStamp(2, 0));
    CHECK(LoopbackRing::MakeStamp(1, 5) != LoopbackRing::MakeStamp(1, 6));
    CHECK(!LoopbackRing::IsValidEpoch(0));
    CHECK(!LoopbackRing::IsValidEpoch(1u << 20));
    CHECK(LoopbackRing::IsValidEpoch((1u << 20) + 1));
}

static void TestClock()
{
    SharedClock clock(48000);
    CHECK(clock.Snapshot().epoch == 0);
    CHECK(clock.Snapshot().sampleRate == 48000);

    const double ticksPerSecond = 24'000'000.0; // Apple Silicon timebase
    clock.Restart(1'000'000);
    const auto s = clock.Snapshot();
    CHECK(s.epoch == 1);
    CHECK(s.anchorHostTime == 1'000'000);

    double st = -1;
    uint64_t ht = 0;
    // Before / at the anchor -> the anchor.
    SharedClock::ZeroTimeStamp(s, 10, ticksPerSecond, 16384, &st, &ht);
    CHECK(st == 0 && ht == 1'000'000);

    // 16384 frames at 48 kHz = 8192000 ticks per period.
    const double tpp = ticksPerSecond / 48000.0 * 16384;
    SharedClock::ZeroTimeStamp(s, 1'000'000 + uint64_t(tpp) - 1, ticksPerSecond, 16384, &st, &ht);
    CHECK(st == 0);
    SharedClock::ZeroTimeStamp(s, 1'000'000 + uint64_t(tpp) + 1, ticksPerSecond, 16384, &st, &ht);
    CHECK(st == 16384);
    CHECK(ht == 1'000'000 + uint64_t(tpp));

    // Monotonic, steps of exactly one period, host times consistent with the rate.
    double lastS = -1;
    uint64_t lastH = 0;
    for (uint64_t now = 1'000'000; now < 1'000'000 + uint64_t(ticksPerSecond * 30); now += 99991) {
        SharedClock::ZeroTimeStamp(s, now, ticksPerSecond, 16384, &st, &ht);
        CHECK(st >= lastS);
        if (st > lastS && lastS >= 0) {
            CHECK(st - lastS == 16384);
            const double dt = double(ht - lastH);
            CHECK(std::fabs(dt - tpp) <= 1.0);
        }
        CHECK(ht <= now || now <= 1'000'000);
        lastS = st;
        lastH = ht;
    }

    // Rate change re-anchors and bumps the epoch.
    clock.SetRate(96000, 5'000'000);
    CHECK(clock.Snapshot().epoch == 2);
    CHECK(clock.Snapshot().sampleRate == 96000);
    CHECK(clock.Snapshot().anchorHostTime == 5'000'000);

    // Epoch never lands on a value the ring treats as invalid.
    SharedClock c2(44100);
    bool sawInvalid = false;
    for (int i = 0; i < (1 << 20) + 5; i++) {
        c2.Restart(uint64_t(i));
        if (!LoopbackRing::IsValidEpoch(c2.Snapshot().epoch)) {
            sawInvalid = true;
        }
    }
    CHECK(!sawInvalid);

    CHECK(SharedClock::ToFrame(1024.0) == 1024);
    CHECK(SharedClock::ToFrame(1023.9999) == 1024);
}

static void TestPair()
{
    LoopbackPair pair("t", 48000, 1024, 2);
    CHECK(pair.RunningDevices() == 0);
    pair.DeviceStarted(100);
    const auto e1 = pair.Clock().Snapshot().epoch;
    CHECK(e1 != 0);
    pair.DeviceStarted(200); // the twin joins the running timeline
    CHECK(pair.Clock().Snapshot().epoch == e1);
    CHECK(pair.Clock().Snapshot().anchorHostTime == 100);
    CHECK(pair.RunningDevices() == 2);
    pair.DeviceStopped();
    pair.DeviceStopped();
    pair.DeviceStopped(); // extra stop is harmless
    CHECK(pair.RunningDevices() == 0);
    pair.DeviceStarted(300); // idle -> restart = new timeline
    CHECK(pair.Clock().Snapshot().epoch != e1);
    CHECK(!pair.SetRate(48000, 400));
    CHECK(pair.SetRate(88200, 400));
    CHECK(pair.Rate() == 88200);
}

// Simulates the HAL's view: one shared timeline, a writer device whose cycles write the
// output time span [now + safety + Nw ...) and a reader device whose cycles read
// [now - Nr ...). Checks that what the reader gets at sample time T is exactly what the
// writer produced for T, for many buffer-size combinations (incl. mismatched sizes).
static void TestSimulatedHalLoopback()
{
    const uint32_t sizes[] = {14, 32, 64, 128, 256, 512, 1024, 4096};
    for (uint32_t nw : sizes) {
        for (uint32_t nr : sizes) {
            LoopbackPair pair("sim", 48000, kRingFrames, 2);
            pair.DeviceStarted(0);
            const uint32_t epoch = pair.Clock().Snapshot().epoch;
            const size_t total = 48000; // 1 s of signal
            auto signal = Noise(2 * (total + 8192), nw * 7919 + nr);

            int64_t nextWrite = 0; // writer covers its output span contiguously
            int64_t nextRead = -int64_t(nr); // reader starts one buffer in the past
            std::vector<float> got(2 * 4096);
            size_t checked = 0;
            bool ok = true;
            bool sawData = false;
            int64_t firstData = -1;
            // Advance "now" in 1-frame steps, run whichever device's cycle is due.
            for (int64_t now = 0; now < int64_t(total); now++) {
                // Writer cycle fires every nw frames, writing [now + nw, now + 2nw).
                if (now % nw == 0) {
                    const int64_t t = now + nw;
                    if (t + nw <= int64_t(total)) {
                        pair.Ring().Write(epoch, t, &signal[size_t(2 * t)], nw);
                        nextWrite = t + nw;
                    }
                }
                // Reader cycle fires every nr frames, reading [now - nr, now).
                if (now % nr == 0 && now >= int64_t(nr)) {
                    const int64_t t = now - nr;
                    const uint32_t valid = pair.Ring().Read(epoch, t, got.data(), nr);
                    for (uint32_t f = 0; f < nr; f++) {
                        const int64_t ts = t + f;
                        const bool written = ts >= int64_t(nw) && ts < nextWrite;
                        if (written) {
                            if (!sawData) {
                                sawData = true;
                                firstData = ts;
                            }
                            ok = ok && BitEqual(&got[2 * f], &signal[size_t(2 * ts)], 2);
                            checked++;
                        } else {
                            ok = ok && AllZero(&got[2 * f], 2);
                        }
                    }
                    (void)valid;
                    nextRead = now;
                }
            }
            (void)nextRead;
            CHECK(ok);
            CHECK(sawData && firstData == int64_t(nw)); // first written frame, no offset
            CHECK(checked > total / 2);
            if (!ok) {
                std::fprintf(stderr, "  sim mismatch nw=%u nr=%u\n", nw, nr);
            }
        }
    }
}

// Writer and reader on different threads; the reader also deliberately reads the region
// the writer is writing. Every frame that is reported valid must be untorn and correct.
static void TestConcurrentNoTornFrames()
{
    LoopbackRing ring(4096, 2);
    const uint32_t epoch = 5;
    std::atomic<int64_t> written{0};
    std::atomic<bool> stop{false};
    auto value = [](int64_t t, int c) { return float(t % 1000003) + (c ? 0.5f : 0.25f); };

    std::thread writer([&] {
        std::vector<float> buf(2 * 64);
        int64_t t = 0;
        while (!stop.load(std::memory_order_relaxed)) {
            for (int f = 0; f < 64; f++) {
                buf[2 * f] = value(t + f, 0);
                buf[2 * f + 1] = value(t + f, 1);
            }
            ring.Write(epoch, t, buf.data(), 64);
            t += 64;
            written.store(t, std::memory_order_release);
        }
    });

    size_t validFrames = 0;
    size_t bad = 0;
    std::vector<float> out(2 * 64);
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(400);
    std::mt19937 rng(42);
    while (std::chrono::steady_clock::now() < deadline) {
        const int64_t w = written.load(std::memory_order_acquire);
        // Somewhere between "well behind" and "right on top of the writer".
        const int64_t t = std::max<int64_t>(0, w - int64_t(rng() % 3000));
        const uint32_t n = ring.Read(epoch, t, out.data(), 64);
        (void)n;
        for (int f = 0; f < 64; f++) {
            const float l = out[2 * f];
            const float r = out[2 * f + 1];
            if (l == 0.0f && r == 0.0f) {
                continue; // silent = not (yet/any longer) valid, acceptable
            }
            validFrames++;
            if (l != value(t + f, 0) || r != value(t + f, 1)) {
                bad++;
            }
        }
    }
    stop = true;
    writer.join();
    CHECK(bad == 0);
    CHECK(validFrames > 1000);
    std::printf("  concurrent: %zu valid frames checked, %zu bad\n", validFrames, bad);
}

int main()
{
    TestStamp();
    TestRingBasics();
    TestRingWrapAndOverwrite();
    TestRingNegativeAndSpecialValues();
    TestClock();
    TestPair();
    TestSimulatedHalLoopback();
    TestConcurrentNoTornFrames();
    std::printf("loopback_tests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
