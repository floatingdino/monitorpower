// RTVST3Shim: a small Objective-C face over the Steinberg VST3 SDK (MIT, vendored in ../vst3sdk) for Swift.
//
// Nothing C++ leaks through this header. Threading contract:
//   * every method of RTVST3Module / RTVST3Plugin is a *control* call: call it on the main thread (VST3's
//     "UI thread"); the Swift side (RTHost/VST3Instance) does the hopping;
//   * RTVST3Process is the only realtime call: no allocation, no locks, no Objective-C, and it must not run
//     concurrently with -prepare…/-unprepare of the same plug-in (RTHost's chain guarantees that).

#import <Foundation/Foundation.h>

@class NSView;

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const RTVST3ErrorDomain;

typedef NS_ERROR_ENUM(RTVST3ErrorDomain, RTVST3ErrorCode) {
    RTVST3ErrorModuleLoadFailed = 1,
    RTVST3ErrorClassNotFound = 2,
    RTVST3ErrorCreateFailed = 3,
    RTVST3ErrorInitializeFailed = 4,
    RTVST3ErrorUnsupportedFormat = 5,
    RTVST3ErrorSetupFailed = 6,
    RTVST3ErrorStateFailed = 7,
    RTVST3ErrorNoEditor = 8,
    RTVST3ErrorPluginException = 9,
};

/// Status codes of RTVST3Process (0 = ok). On any non-zero status the output buffers must be ignored.
typedef NS_ENUM(int32_t, RTVST3ProcessStatus) {
    RTVST3ProcessOK = 0,
    RTVST3ProcessNotPrepared = -1,
    RTVST3ProcessPluginError = -2,
    RTVST3ProcessNonFiniteOutput = -3,
    RTVST3ProcessException = -4,
};

/// One class exported by a module's factory.
@interface RTVST3ClassInfo : NSObject
/// 32 upper-case hex digits (the class TUID).
@property (nonatomic, readonly, copy) NSString *uid;
@property (nonatomic, readonly, copy) NSString *name;
@property (nonatomic, readonly, copy) NSString *vendor;
@property (nonatomic, readonly, copy) NSString *version;
@property (nonatomic, readonly, copy) NSString *sdkVersion;
/// "Audio Module Class" for processors.
@property (nonatomic, readonly, copy) NSString *category;
/// e.g. ["Fx", "EQ"].
@property (nonatomic, readonly, copy) NSArray<NSString *> *subCategories;
/// An audio processor that is an effect (not an instrument-only class).
@property (nonatomic, readonly) BOOL isAudioEffect;
@end

/// A snapshot of one parameter of the edit controller.
@interface RTVST3ParameterInfo : NSObject
@property (nonatomic, readonly) uint32_t paramID;
@property (nonatomic, readonly, copy) NSString *title;
@property (nonatomic, readonly, copy) NSString *units;
/// 0 = continuous, 1 = toggle, n = n+1 discrete steps.
@property (nonatomic, readonly) int32_t stepCount;
@property (nonatomic, readonly) double defaultNormalized;
@property (nonatomic, readonly) double normalized;
@property (nonatomic, readonly) double plainMin;
@property (nonatomic, readonly) double plainMax;
@property (nonatomic, readonly) double plain;
@property (nonatomic, readonly) BOOL isReadOnly;
@property (nonatomic, readonly) BOOL isHidden;
@property (nonatomic, readonly) BOOL isBypass;
@property (nonatomic, readonly) BOOL isList;
@end

/// A loaded `.vst3` bundle. Modules are cached per path and never unloaded (unloading plug-in code is a
/// well-known crash source).
@interface RTVST3Module : NSObject
+ (nullable instancetype)moduleAtPath:(NSString *)path error:(NSError **)error;
- (instancetype)init NS_UNAVAILABLE;
@property (nonatomic, readonly, copy) NSString *path;
@property (nonatomic, readonly, copy) NSString *name;
@property (nonatomic, readonly, copy) NSString *factoryVendor;
@property (nonatomic, readonly, copy) NSArray<RTVST3ClassInfo *> *classes;
@end

/// One instantiated effect: IComponent + IAudioProcessor + IEditController, connected and initialised.
@interface RTVST3Plugin : NSObject
- (nullable instancetype)initWithModule:(RTVST3Module *)module classUID:(NSString *)uid error:(NSError **)error;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, readonly, copy) NSString *name;
@property (nonatomic, readonly, copy) NSString *vendor;

// MARK: Processing set-up

/// Configure the main audio buses for `channelCount` (1 or 2) channels, set up 32-bit realtime processing and
/// activate. A plug-in that only does the other of mono/stereo is adapted (see docs/host.md).
- (BOOL)prepareWithSampleRate:(double)sampleRate channelCount:(int32_t)channelCount
                    maxFrames:(int32_t)maxFrames error:(NSError **)error;
/// Stop processing and deactivate (safe to call when not prepared).
- (void)unprepare;
@property (nonatomic, readonly) BOOL isPrepared;
/// Opaque handle for RTVST3Process; valid for the life of the object.
@property (nonatomic, readonly) void *renderHandle;
@property (nonatomic, readonly) uint32_t latencySamples;
@property (nonatomic, readonly) uint32_t tailSamples;
/// Channels the plug-in itself runs with after -prepare… (may differ from the host's when adapted).
@property (nonatomic, readonly) int32_t pluginInputChannels;
@property (nonatomic, readonly) int32_t pluginOutputChannels;
/// Flush DSP state (toggles processing/activation while prepared).
- (void)resetProcessing;

// MARK: State

/// Component + controller state in one blob (see docs/host.md for the layout).
- (nullable NSData *)stateDataWithError:(NSError **)error;
- (BOOL)restoreStateData:(NSData *)data error:(NSError **)error;

// MARK: Parameters

@property (nonatomic, readonly) NSArray<RTVST3ParameterInfo *> *parameters;
/// NaN when the parameter is unknown.
- (double)normalizedValueForParameter:(uint32_t)paramID;
- (double)plainValueForParameter:(uint32_t)paramID;
- (BOOL)setNormalizedValue:(double)value forParameter:(uint32_t)paramID;
- (BOOL)setPlainValue:(double)value forParameter:(uint32_t)paramID;
- (NSString *)displayStringForNormalizedValue:(double)value parameter:(uint32_t)paramID;
/// Called on the main thread with (paramID, normalized value) when the editor edits a parameter or the processor
/// reports an output parameter (after -pumpOutputParameters).
@property (nonatomic, copy, nullable) void (^parameterChangedHandler)(uint32_t paramID, double normalized);
/// Called on the main thread when the plug-in asks for a restart; `latencyChanged` = kLatencyChanged was set.
@property (nonatomic, copy, nullable) void (^restartHandler)(BOOL latencyChanged);
/// Deliver parameter values the processor wrote during process() to the controller (main thread; cheap).
- (void)pumpOutputParameters;

// MARK: Editor

@property (nonatomic, readonly) BOOL hasEditor;
/// Create the plug-in's NSView editor inside a container view sized to it. One editor at a time.
- (nullable NSView *)openEditorWithError:(NSError **)error;
- (void)closeEditor;
@property (nonatomic, readonly) BOOL isEditorOpen;
/// Called on the main thread after the plug-in resized its editor (the container already has the new size).
@property (nonatomic, copy, nullable) void (^editorResizedHandler)(CGSize size);
@end

/// Render `frameCount` frames (≤ the prepared maxFrames) of planar Float32 from `inputs` to `outputs`
/// (`channelCount` = the prepared channel count; the buffers must not alias). Realtime-safe.
FOUNDATION_EXPORT int32_t RTVST3Process(void *handle, const float *_Nonnull const *_Nonnull inputs,
                                        float *_Nonnull const *_Nonnull outputs, int32_t channelCount,
                                        int32_t frameCount);

NS_ASSUME_NONNULL_END
