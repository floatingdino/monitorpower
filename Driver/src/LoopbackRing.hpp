// MonitorPower virtual audio device: lock-free loopback ring.
//
// Frames are addressed by absolute device sample time. A frame written for sample time T
// is returned by a read of sample time T (and only T, within the same clock epoch).
// Anything else reads back as silence, which gives "zero-fill on underrun" for free and
// makes stale audio from an earlier run or another sample rate impossible to replay.
//
// Concurrency: one writer thread and any number of reader threads, all realtime-safe
// (no locks, no allocation, no syscalls). Each slot carries a 64-bit stamp used as a
// per-frame seqlock, so a reader racing a writer on the same slot gets silence rather
// than a torn frame. Samples are std::atomic<float> with relaxed ordering (plain loads
// and stores on arm64/x86_64), which keeps the racing case well-defined C++.
//
// Pure C++17, no Core Audio dependency, so it is unit tested as an ordinary executable.

#pragma once

#include <atomic>
#include <cstdint>
#include <cstring>
#include <memory>

namespace mpdev {

class LoopbackRing
{
public:
    // Epochs are 20-bit values in the stamp; 0 is reserved for "never written".
    static constexpr std::uint32_t kEpochBits = 20;
    static constexpr std::uint32_t kTimeBits = 44; // 2^44 frames = 5.8 years at 96 kHz
    static constexpr std::uint64_t kTimeMask = (std::uint64_t(1) << kTimeBits) - 1;
    static constexpr std::uint64_t kEpochMask = (std::uint64_t(1) << kEpochBits) - 1;
    static constexpr std::uint64_t kEmpty = 0;
    static constexpr std::uint64_t kBusy = ~std::uint64_t(0);

    static_assert(std::atomic<float>::is_always_lock_free, "need lock-free float atomics");
    static_assert(std::atomic<std::uint64_t>::is_always_lock_free, "need lock-free u64 atomics");

    // Allocates. Call from a non-realtime thread. capacityFrames must be a power of two.
    LoopbackRing(std::uint32_t capacityFrames, std::uint32_t channels)
        : capacity_(capacityFrames)
        , mask_(capacityFrames - 1)
        , channels_(channels)
        , samples_(new std::atomic<float>[std::size_t(capacityFrames) * channels])
        , stamps_(new std::atomic<std::uint64_t>[capacityFrames])
    {
        for (std::size_t i = 0; i < std::size_t(capacityFrames) * channels; i++) {
            samples_[i].store(0.0f, std::memory_order_relaxed);
        }
        for (std::uint32_t i = 0; i < capacityFrames; i++) {
            stamps_[i].store(kEmpty, std::memory_order_relaxed);
        }
        std::atomic_thread_fence(std::memory_order_seq_cst);
    }

    LoopbackRing(const LoopbackRing&) = delete;
    LoopbackRing& operator=(const LoopbackRing&) = delete;

    std::uint32_t Capacity() const { return capacity_; }
    std::uint32_t Channels() const { return channels_; }

    static bool IsPowerOfTwo(std::uint32_t v) { return v != 0 && (v & (v - 1)) == 0; }

    // Stamp for (epoch, sampleTime). Never equals kEmpty or kBusy for a valid epoch.
    static std::uint64_t MakeStamp(std::uint32_t epoch, std::int64_t sampleTime)
    {
        return ((std::uint64_t(epoch) & kEpochMask) << kTimeBits) |
               (std::uint64_t(sampleTime) & kTimeMask);
    }

    static bool IsValidEpoch(std::uint32_t epoch) { return (epoch & kEpochMask) != 0; }

    // Realtime-safe. Writes `frames` interleaved frames for sample times
    // [sampleTime, sampleTime + frames). Frames with negative sample times are dropped.
    void Write(std::uint32_t epoch,
        std::int64_t sampleTime,
        const float* interleaved,
        std::uint32_t frames)
    {
        if (!IsValidEpoch(epoch) || interleaved == nullptr) {
            return;
        }
        for (std::uint32_t f = 0; f < frames; f++) {
            const std::int64_t t = sampleTime + f;
            if (t < 0) {
                continue;
            }
            const std::size_t slot = std::size_t(std::uint64_t(t) & mask_);
            std::atomic<std::uint64_t>& stamp = stamps_[slot];
            stamp.store(kBusy, std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_release);
            std::atomic<float>* dst = &samples_[slot * channels_];
            const float* src = interleaved + std::size_t(f) * channels_;
            for (std::uint32_t c = 0; c < channels_; c++) {
                dst[c].store(src[c], std::memory_order_relaxed);
            }
            stamp.store(MakeStamp(epoch, t), std::memory_order_release);
        }
    }

    // Realtime-safe. Fills `frames` interleaved frames for sample times
    // [sampleTime, sampleTime + frames). Frames that were not written for exactly that
    // (epoch, time) are zero. Returns the number of frames that carried real data.
    std::uint32_t Read(std::uint32_t epoch,
        std::int64_t sampleTime,
        float* interleaved,
        std::uint32_t frames) const
    {
        if (interleaved == nullptr) {
            return 0;
        }
        std::uint32_t valid = 0;
        for (std::uint32_t f = 0; f < frames; f++) {
            float* dst = interleaved + std::size_t(f) * channels_;
            const std::int64_t t = sampleTime + f;
            bool ok = false;
            if (t >= 0 && IsValidEpoch(epoch)) {
                const std::size_t slot = std::size_t(std::uint64_t(t) & mask_);
                const std::atomic<std::uint64_t>& stamp = stamps_[slot];
                const std::uint64_t expected = MakeStamp(epoch, t);
                const std::uint64_t s1 = stamp.load(std::memory_order_acquire);
                if (s1 == expected) {
                    const std::atomic<float>* src = &samples_[slot * channels_];
                    for (std::uint32_t c = 0; c < channels_; c++) {
                        dst[c] = src[c].load(std::memory_order_relaxed);
                    }
                    std::atomic_thread_fence(std::memory_order_acquire);
                    ok = (stamp.load(std::memory_order_relaxed) == s1);
                }
            }
            if (ok) {
                valid++;
            } else {
                for (std::uint32_t c = 0; c < channels_; c++) {
                    dst[c] = 0.0f;
                }
            }
        }
        return valid;
    }

private:
    const std::uint32_t capacity_;
    const std::uint64_t mask_;
    const std::uint32_t channels_;
    std::unique_ptr<std::atomic<float>[]> samples_;
    std::unique_ptr<std::atomic<std::uint64_t>[]> stamps_;
};

} // namespace mpdev
