import AudioToolbox
import Darwin
import Foundation

// Calling AUAudioUnit render blocks from the audio thread without Swift bridging.
//
// `AUAudioUnit.renderBlock` imported into Swift is a *Swift* closure that wraps the Objective-C block. Calling
// it with a Swift pull-input closure makes Swift convert that closure into a heap block on every call
// (allocation + ARC on the audio thread). Instead we:
//
// * fetch the raw Objective-C block object once (KVC, control thread) and keep a +1 reference to it, and call
//   its `invoke` function pointer directly through the documented Clang block ABI
//   (https://clang.llvm.org/docs/Block-ABI-Apple.html: `{isa, flags, reserved, invoke, descriptor, …}`);
// * pass a hand-built *global* block as the pull-input block. Its `invoke` is a `@convention(c)` function and
//   its context pointer is stored right after the descriptor. Global blocks are never copied or freed by
//   `_Block_copy`/`objc_retain`, so the plugin may retain it freely.
//
// The result: one indirect C call per slot per cycle, no allocation, no locks, no ObjC message send, no ARC.

/// `AURenderBlock` invoke function: (block, actionFlags, timestamp, frameCount, outputBus, outputData, pullBlock).
typealias RenderInvoke = @convention(c) (UnsafeRawPointer, UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                                         UnsafePointer<AudioTimeStamp>, UInt32, Int,
                                         UnsafeMutablePointer<AudioBufferList>, UnsafeRawPointer?) -> Int32

/// `AURenderPullInputBlock` invoke function: (block, actionFlags, timestamp, frameCount, inputBus, inputData).
typealias PullInvoke = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                                       UnsafePointer<AudioTimeStamp>, UInt32, Int,
                                       UnsafeMutablePointer<AudioBufferList>) -> Int32

struct BlockDescriptor {
    var reserved: UInt = 0
    var size: UInt
}

/// Memory layout of a block literal with one pointer of captured context.
struct HandBuiltBlock {
    var isa: UnsafeRawPointer?
    var flags: Int32
    var reserved: Int32
    var invoke: PullInvoke
    var descriptor: UnsafePointer<BlockDescriptor>
    var context: UnsafeMutableRawPointer
}

enum BlockABI {
    /// `BLOCK_IS_GLOBAL`: `_Block_copy` returns the block itself; retain/release are no-ops.
    static let isGlobalFlag: Int32 = 1 << 28

    static let globalBlockISA: UnsafeRawPointer? = {
        UnsafeRawPointer(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_NSConcreteGlobalBlock"))
    }()

    static let descriptor: UnsafeMutablePointer<BlockDescriptor> = {
        let p = UnsafeMutablePointer<BlockDescriptor>.allocate(capacity: 1)
        p.initialize(to: BlockDescriptor(size: UInt(MemoryLayout<HandBuiltBlock>.size)))
        return p
    }()

    /// Allocate a global-style block whose invoke receives the block pointer; read the context with ``context(of:)``.
    static func makeBlock(invoke: PullInvoke, context: UnsafeMutableRawPointer) -> UnsafeMutablePointer<HandBuiltBlock> {
        let p = UnsafeMutablePointer<HandBuiltBlock>.allocate(capacity: 1)
        p.initialize(to: HandBuiltBlock(isa: globalBlockISA, flags: isGlobalFlag, reserved: 0, invoke: invoke,
                                        descriptor: UnsafePointer(descriptor), context: context))
        return p
    }

    @inline(__always)
    static func context(of block: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
        block.assumingMemoryBound(to: HandBuiltBlock.self).pointee.context
    }

    /// The `invoke` pointer of an Objective-C block object (offset 16 on 64-bit).
    static func renderInvoke(of block: UnsafeRawPointer) -> RenderInvoke {
        let raw = block.load(fromByteOffset: 16, as: UnsafeRawPointer.self)
        return unsafeBitCast(raw, to: RenderInvoke.self)
    }

    /// Fetch `renderBlock` as a raw retained Objective-C block object (control thread).
    static func retainedRenderBlock(of au: AUAudioUnit) -> Unmanaged<AnyObject>? {
        guard let obj = au.value(forKey: "renderBlock") else { return nil }
        return Unmanaged.passRetained(obj as AnyObject)
    }
}
