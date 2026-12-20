import CoreAudio
import Foundation

/// One output (or input) stream of a device and the device channels it carries (T49).
///
/// Device channels are numbered 0-based across all streams of a scope, in stream order (the order of
/// `kAudioDevicePropertyStreams`, which is also the stream index `CATapDescription(… deviceUID:stream:)` takes).
public struct AudioDeviceStreamChannels: Sendable, Equatable, Hashable {
    /// Index of the stream in the device's stream list for the scope (0 = first).
    public let index: Int
    /// 0-based device channel of the stream's first channel.
    public let firstChannel: Int
    /// Channels in the stream.
    public let channelCount: Int

    public init(index: Int, firstChannel: Int, channelCount: Int) {
        self.index = index; self.firstChannel = firstChannel; self.channelCount = channelCount
    }

    /// Device channels `[firstChannel, firstChannel + channelCount)`.
    public var channels: Range<Int> { firstChannel..<(firstChannel + channelCount) }

    /// Whether device channel `channel` is in this stream.
    public func contains(_ channel: Int) -> Bool { channels.contains(channel) }
}

extension AudioDevice {
    /// Stream layout from per-stream channel counts (in stream order): first channels are cumulative.
    public static func streamLayout(channelCounts: [Int]) -> [AudioDeviceStreamChannels] {
        var first = 0
        return channelCounts.enumerated().map { i, n in
            defer { first += max(0, n) }
            return AudioDeviceStreamChannels(index: i, firstChannel: first, channelCount: max(0, n))
        }
    }

    /// The stream of `layout` that contains device channel `channel`, or nil.
    public static func stream(containing channel: Int, in layout: [AudioDeviceStreamChannels]) -> AudioDeviceStreamChannels? {
        layout.first { $0.contains(channel) }
    }

    /// The single stream of `layout` that contains every channel of `channels` (nil when `channels` is empty, a
    /// channel is on no stream, or they span several streams).
    public static func stream(containingAll channels: [Int], in layout: [AudioDeviceStreamChannels]) -> AudioDeviceStreamChannels? {
        guard let first = channels.first, let s = stream(containing: first, in: layout) else { return nil }
        return channels.allSatisfy(s.contains) ? s : nil
    }

    /// The device's output streams and their channels (live HAL read; `kAudioDevicePropertyStreams` +
    /// `kAudioStreamPropertyVirtualFormat.mChannelsPerFrame`, falling back to the IO buffer layout when the stream
    /// list can't be read). Empty for a device without outputs.
    public func outputStreams() -> [AudioDeviceStreamChannels] { streams(scope: kAudioObjectPropertyScopeOutput) }

    /// The device's input streams (see ``outputStreams()``).
    public func inputStreams() -> [AudioDeviceStreamChannels] { streams(scope: kAudioObjectPropertyScopeInput) }

    /// The output stream carrying device channel `channel` (0-based), or nil.
    public func outputStream(containing channel: Int) -> AudioDeviceStreamChannels? {
        Self.stream(containing: channel, in: outputStreams())
    }

    private func streams(scope: AudioObjectPropertyScope) -> [AudioDeviceStreamChannels] {
        let ids = (try? HAL.getArray(id, HAL.address(kAudioDevicePropertyStreams, scope), of: AudioObjectID.self)) ?? []
        var counts: [Int] = []
        for s in ids {
            guard let f = try? HAL.get(s, HAL.address(kAudioStreamPropertyVirtualFormat), initial: AudioStreamBasicDescription()),
                  f.mChannelsPerFrame > 0 else { counts = []; break }
            counts.append(Int(f.mChannelsPerFrame))
        }
        if counts.isEmpty {
            // One buffer per interleaved stream; a non-interleaved stream would show one buffer per channel here, which
            // only changes stream indices, so this is a fallback for devices whose stream list can't be read.
            counts = HAL.bufferChannelCounts(id, scope: scope)
        }
        return Self.streamLayout(channelCounts: counts)
    }
}
