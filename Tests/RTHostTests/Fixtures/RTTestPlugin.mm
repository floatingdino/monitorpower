// A tiny VST3 plug-in bundle used only by RTHostTests (S04). Not part of any SwiftPM target: the tests compile it
// with clang++ against the vendored `pluginterfaces` headers and wrap it in a .vst3 bundle (see VST3TestSupport.swift),
// so the suite exercises real bundle loading without any third-party plug-in being installed.
//
// Classes in the factory (all in category "Audio Module Class" unless noted):
//   RT Test Gain        single-component effect, one "Gain" parameter (plain 0…2, default 1), mono + stereo, has an editor
//   RT Test Split       the same DSP with a separate edit-controller class (tests the connected two-object path)
//   RT Test Split Controller   (category "Component Controller Class")
//   RT Test StereoOnly  refuses mono; reports 32 samples of latency
//   RT Test NaN         writes NaN to its outputs
//   RT Test Throw       throws a C++ exception from process()
//   RT Test FailProcess process() returns kResultFalse
//   RT Test FailInit    initialize() returns kResultFalse
//   RT Test Crash       initialize() calls abort()
//   RT Test Synth       sub-category "Instrument" (must be filtered out of the effect list)
//
// Bundle-level misbehaviour, switched on by marker files in Contents/Resources:
//   crash-on-load   bundleEntry aborts          hang-on-load   bundleEntry never returns

#import <AppKit/AppKit.h>
#include <CoreFoundation/CoreFoundation.h>

#include <atomic>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <stdexcept>
#include <unistd.h>

#include "pluginterfaces/base/funknown.h"
#include "pluginterfaces/base/ibstream.h"
#include "pluginterfaces/base/ipluginbase.h"
#include "pluginterfaces/gui/iplugview.h"
#include "pluginterfaces/vst/ivstaudioprocessor.h"
#include "pluginterfaces/vst/ivstcomponent.h"
#include "pluginterfaces/vst/ivsteditcontroller.h"
#include "pluginterfaces/vst/ivstmessage.h"
#include "pluginterfaces/vst/ivstparameterchanges.h"
#include "pluginterfaces/vst/vstspeaker.h"

using namespace Steinberg;
using namespace Steinberg::Vst;

namespace {

enum Kind { kGain, kSplit, kStereoOnly, kNaN, kThrow, kFailProcess, kFailInit, kCrash, kSynth, kKindCount };

const char* const kNames[kKindCount] = {"RT Test Gain",        "RT Test Split",    "RT Test StereoOnly", "RT Test NaN",
                                        "RT Test Throw",       "RT Test FailProcess", "RT Test FailInit", "RT Test Crash",
                                        "RT Test Synth"};

void makeUID (TUID out, uint32 kind, bool controller)
{
	const TUID base = INLINE_UID (0x52544F4E, 0x54455354, controller ? 0x43544C00 : 0x50524F00, kind + 1);
	memcpy (out, base, sizeof (TUID));
}

void copyString (char16* dst, const char* src, size_t max)
{
	size_t i = 0;
	for (; src[i] && i + 1 < max; i++)
		dst[i] = (char16)src[i];
	dst[i] = 0;
}

const ParamID kGainParam = 1;

template <typename T>
class RefCounted : public T
{
public:
	virtual ~RefCounted () = default;
	uint32 PLUGIN_API addRef () override { return ++refs; }
	uint32 PLUGIN_API release () override
	{
		uint32 n = --refs;
		if (n == 0)
			delete this;
		return n;
	}

protected:
	std::atomic<uint32> refs {1};
};

// MARK: Editor

class TestView final : public RefCounted<IPlugView>
{
public:
	tresult PLUGIN_API queryInterface (const TUID iid, void** obj) override
	{
		if (FUnknownPrivate::iidEqual (iid, IPlugView::iid) || FUnknownPrivate::iidEqual (iid, FUnknown::iid))
		{
			*obj = this;
			addRef ();
			return kResultOk;
		}
		*obj = nullptr;
		return kNoInterface;
	}
	tresult PLUGIN_API isPlatformTypeSupported (FIDString type) override
	{
		return type && strcmp (type, kPlatformTypeNSView) == 0 ? kResultTrue : kResultFalse;
	}
	tresult PLUGIN_API attached (void* parent, FIDString type) override
	{
		if (isPlatformTypeSupported (type) != kResultTrue || !parent)
			return kResultFalse;
		NSView* p = (__bridge NSView*)parent;
		view = [[NSView alloc] initWithFrame:NSMakeRect (0, 0, width, height)];
		[p addSubview:view];
		if (frame) // ask the host for a bigger window, as real editors do
		{
			ViewRect r (0, 0, 400, 240);
			frame->resizeView (this, &r);
		}
		return kResultTrue;
	}
	tresult PLUGIN_API removed () override
	{
		[view removeFromSuperview];
		view = nil;
		return kResultTrue;
	}
	tresult PLUGIN_API onWheel (float) override { return kResultFalse; }
	tresult PLUGIN_API onKeyDown (char16, int16, int16) override { return kResultFalse; }
	tresult PLUGIN_API onKeyUp (char16, int16, int16) override { return kResultFalse; }
	tresult PLUGIN_API getSize (ViewRect* size) override
	{
		*size = ViewRect (0, 0, width, height);
		return kResultOk;
	}
	tresult PLUGIN_API onSize (ViewRect* newSize) override
	{
		width = newSize->getWidth ();
		height = newSize->getHeight ();
		[view setFrameSize:NSMakeSize (width, height)];
		return kResultOk;
	}
	tresult PLUGIN_API onFocus (TBool) override { return kResultOk; }
	tresult PLUGIN_API setFrame (IPlugFrame* f) override
	{
		frame = f;
		return kResultOk;
	}
	tresult PLUGIN_API canResize () override { return kResultFalse; }
	tresult PLUGIN_API checkSizeConstraint (ViewRect*) override { return kResultOk; }

private:
	IPlugFrame* frame = nullptr;
	NSView* view = nil;
	int32 width = 320, height = 200;
};

// MARK: Shared parameter/controller behaviour

struct GainModel
{
	std::atomic<double> normalized {0.5};
	tresult info (int32 index, ParameterInfo& info) const
	{
		if (index != 0)
			return kInvalidArgument;
		info = ParameterInfo {};
		info.id = kGainParam;
		copyString (info.title, "Gain", 128);
		copyString (info.shortTitle, "Gain", 128);
		copyString (info.units, "x", 128);
		info.stepCount = 0;
		info.defaultNormalizedValue = 0.5;
		info.unitId = 0;
		info.flags = ParameterInfo::kCanAutomate;
		return kResultOk;
	}
	tresult read (IBStream* s)
	{
		double v = 0;
		int32 got = 0;
		if (!s || s->read (&v, sizeof (v), &got) != kResultOk || got != sizeof (v) || !(v >= 0 && v <= 1))
			return kResultFalse;
		normalized = v;
		return kResultOk;
	}
	tresult write (IBStream* s) const
	{
		double v = normalized;
		int32 put = 0;
		return s && s->write (&v, sizeof (v), &put) == kResultOk && put == sizeof (v) ? kResultOk : kResultFalse;
	}
};

/// IEditController methods over a GainModel (mixed into both the single component and the separate controller).
#define RT_CONTROLLER_METHODS(model, withView)                                                                        \
	tresult PLUGIN_API setComponentState (IBStream* s) override { return model.read (s); }                           \
	int32 PLUGIN_API getParameterCount () override { return 1; }                                                      \
	tresult PLUGIN_API getParameterInfo (int32 i, ParameterInfo& info) override { return model.info (i, info); }     \
	tresult PLUGIN_API getParamStringByValue (ParamID, ParamValue v, String128 string) override                      \
	{                                                                                                                 \
		char text[32];                                                                                                \
		snprintf (text, sizeof (text), "%.2f", v * 2);                                                                \
		copyString (string, text, 128);                                                                               \
		return kResultOk;                                                                                             \
	}                                                                                                                 \
	tresult PLUGIN_API getParamValueByString (ParamID, TChar*, ParamValue&) override { return kNotImplemented; }     \
	ParamValue PLUGIN_API normalizedParamToPlain (ParamID, ParamValue v) override { return v * 2; }                  \
	ParamValue PLUGIN_API plainParamToNormalized (ParamID, ParamValue v) override { return v / 2; }                  \
	ParamValue PLUGIN_API getParamNormalized (ParamID pid) override { return pid == kGainParam ? model.normalized.load () : 0; } \
	tresult PLUGIN_API setParamNormalized (ParamID pid, ParamValue v) override                                       \
	{                                                                                                                 \
		if (pid != kGainParam)                                                                                        \
			return kInvalidArgument;                                                                                  \
		model.normalized = v;                                                                                         \
		return kResultOk;                                                                                             \
	}                                                                                                                 \
	tresult PLUGIN_API setComponentHandler (IComponentHandler* h) override                                           \
	{                                                                                                                 \
		handler = h;                                                                                                  \
		return kResultOk;                                                                                             \
	}                                                                                                                 \
	IPlugView* PLUGIN_API createView (FIDString name) override                                                       \
	{                                                                                                                 \
		return (withView) && name && strcmp (name, ViewType::kEditor) == 0 ? new TestView () : nullptr;               \
	}

// MARK: Separate controller

class Controller final : public RefCounted<IEditController>, public IConnectionPoint
{
public:
	tresult PLUGIN_API queryInterface (const TUID iid, void** obj) override
	{
		if (FUnknownPrivate::iidEqual (iid, IEditController::iid) || FUnknownPrivate::iidEqual (iid, IPluginBase::iid) ||
		    FUnknownPrivate::iidEqual (iid, FUnknown::iid))
			*obj = static_cast<IEditController*> (this);
		else if (FUnknownPrivate::iidEqual (iid, IConnectionPoint::iid))
			*obj = static_cast<IConnectionPoint*> (this);
		else
		{
			*obj = nullptr;
			return kNoInterface;
		}
		addRef ();
		return kResultOk;
	}
	uint32 PLUGIN_API addRef () override { return RefCounted<IEditController>::addRef (); }
	uint32 PLUGIN_API release () override { return RefCounted<IEditController>::release (); }
	tresult PLUGIN_API initialize (FUnknown*) override { return kResultOk; }
	tresult PLUGIN_API terminate () override { return kResultOk; }
	tresult PLUGIN_API setState (IBStream*) override { return kResultOk; }
	tresult PLUGIN_API getState (IBStream*) override { return kResultOk; }
	tresult PLUGIN_API connect (IConnectionPoint* other) override
	{
		peer = other;
		return kResultOk;
	}
	tresult PLUGIN_API disconnect (IConnectionPoint*) override
	{
		peer = nullptr;
		return kResultOk;
	}
	tresult PLUGIN_API notify (IMessage*) override { return kResultOk; }
	RT_CONTROLLER_METHODS (model, true)

private:
	GainModel model;
	IComponentHandler* handler = nullptr;
	IConnectionPoint* peer = nullptr;
};

// MARK: Component (+ controller when single-component)

class Effect final : public RefCounted<IComponent>, public IAudioProcessor, public IEditController, public IConnectionPoint
{
public:
	explicit Effect (Kind k) : kind (k) {}

	bool single () const { return kind != kSplit; }

	tresult PLUGIN_API queryInterface (const TUID iid, void** obj) override
	{
		if (FUnknownPrivate::iidEqual (iid, IComponent::iid) || FUnknownPrivate::iidEqual (iid, IPluginBase::iid) ||
		    FUnknownPrivate::iidEqual (iid, FUnknown::iid))
			*obj = static_cast<IComponent*> (this);
		else if (FUnknownPrivate::iidEqual (iid, IAudioProcessor::iid))
			*obj = static_cast<IAudioProcessor*> (this);
		else if (single () && FUnknownPrivate::iidEqual (iid, IEditController::iid))
			*obj = static_cast<IEditController*> (this);
		else if (!single () && FUnknownPrivate::iidEqual (iid, IConnectionPoint::iid))
			*obj = static_cast<IConnectionPoint*> (this);
		else
		{
			*obj = nullptr;
			return kNoInterface;
		}
		addRef ();
		return kResultOk;
	}
	uint32 PLUGIN_API addRef () override { return RefCounted<IComponent>::addRef (); }
	uint32 PLUGIN_API release () override { return RefCounted<IComponent>::release (); }

	// IPluginBase
	tresult PLUGIN_API initialize (FUnknown*) override
	{
		if (kind == kCrash)
			abort ();
		return kind == kFailInit ? kResultFalse : kResultOk;
	}
	tresult PLUGIN_API terminate () override { return kResultOk; }

	// IComponent
	tresult PLUGIN_API getControllerClassId (TUID cid) override
	{
		if (single ())
			return kResultFalse;
		makeUID (cid, kSplit, true);
		return kResultOk;
	}
	tresult PLUGIN_API setIoMode (IoMode) override { return kNotImplemented; }
	int32 PLUGIN_API getBusCount (MediaType type, BusDirection dir) override
	{
		if (type != kAudio)
			return 0;
		return kind == kSynth && dir == kInput ? 0 : 1;
	}
	tresult PLUGIN_API getBusInfo (MediaType type, BusDirection dir, int32 index, BusInfo& bus) override
	{
		if (type != kAudio || index != 0)
			return kInvalidArgument;
		bus = BusInfo {};
		bus.mediaType = kAudio;
		bus.direction = dir;
		bus.channelCount = channels;
		copyString (bus.name, dir == kInput ? "In" : "Out", 128);
		bus.busType = kMain;
		bus.flags = BusInfo::kDefaultActive;
		return kResultOk;
	}
	tresult PLUGIN_API getRoutingInfo (RoutingInfo&, RoutingInfo&) override { return kNotImplemented; }
	tresult PLUGIN_API activateBus (MediaType, BusDirection, int32, TBool) override { return kResultOk; }
	tresult PLUGIN_API setActive (TBool state) override
	{
		active = state;
		return kResultOk;
	}
	tresult PLUGIN_API setState (IBStream* s) override { return model.read (s); }
	tresult PLUGIN_API getState (IBStream* s) override { return model.write (s); }

	// IAudioProcessor
	tresult PLUGIN_API setBusArrangements (SpeakerArrangement* ins, int32 nIn, SpeakerArrangement* outs, int32 nOut) override
	{
		if (nIn != 1 || nOut != 1 || ins[0] != outs[0])
			return kResultFalse;
		if (ins[0] == SpeakerArr::kStereo || (ins[0] == SpeakerArr::kMono && kind != kStereoOnly))
		{
			channels = SpeakerArr::getChannelCount (ins[0]);
			return kResultOk;
		}
		return kResultFalse;
	}
	tresult PLUGIN_API getBusArrangement (BusDirection, int32 index, SpeakerArrangement& arr) override
	{
		if (index != 0)
			return kInvalidArgument;
		arr = channels == 1 ? SpeakerArr::kMono : SpeakerArr::kStereo;
		return kResultOk;
	}
	tresult PLUGIN_API canProcessSampleSize (int32 size) override { return size == kSample32 ? kResultOk : kResultFalse; }
	uint32 PLUGIN_API getLatencySamples () override { return kind == kStereoOnly ? 32 : 0; }
	tresult PLUGIN_API setupProcessing (ProcessSetup& setup) override
	{
		return setup.sampleRate > 0 && setup.maxSamplesPerBlock > 0 ? kResultOk : kResultFalse;
	}
	tresult PLUGIN_API setProcessing (TBool) override { return kResultOk; }
	tresult PLUGIN_API process (ProcessData& data) override
	{
		if (kind == kThrow)
			throw std::runtime_error ("RT Test Throw");
		if (kind == kFailProcess)
			return kResultFalse;
		if (auto* changes = data.inputParameterChanges)
			for (int32 i = 0; i < changes->getParameterCount (); i++)
				if (auto* q = changes->getParameterData (i))
				{
					int32 offset = 0;
					ParamValue v = 0;
					if (q->getParameterId () == kGainParam && q->getPointCount () > 0 &&
					    q->getPoint (q->getPointCount () - 1, offset, v) == kResultOk)
						model.normalized = v;
				}
		if (data.numInputs < 1 || data.numOutputs < 1)
			return kResultOk;
		float gain = (float)(model.normalized.load () * 2);
		int32 n = data.outputs[0].numChannels;
		for (int32 c = 0; c < n; c++)
		{
			const float* in = data.inputs[0].channelBuffers32[c < data.inputs[0].numChannels ? c : 0];
			float* out = data.outputs[0].channelBuffers32[c];
			for (int32 i = 0; i < data.numSamples; i++)
				out[i] = kind == kNaN ? NAN : in[i] * gain;
		}
		return kResultOk;
	}
	uint32 PLUGIN_API getTailSamples () override { return kNoTail; }

	// IConnectionPoint (split only)
	tresult PLUGIN_API connect (IConnectionPoint* other) override
	{
		peer = other;
		return kResultOk;
	}
	tresult PLUGIN_API disconnect (IConnectionPoint*) override
	{
		peer = nullptr;
		return kResultOk;
	}
	tresult PLUGIN_API notify (IMessage*) override { return kResultOk; }

	RT_CONTROLLER_METHODS (model, kind == kGain)

private:
	const Kind kind;
	GainModel model;
	int32 channels = 2;
	bool active = false;
	IComponentHandler* handler = nullptr;
	IConnectionPoint* peer = nullptr;
};

// MARK: Factory

class Factory final : public IPluginFactory2
{
public:
	static constexpr int32 kClassCount = kKindCount + 1; // + the split controller

	tresult PLUGIN_API queryInterface (const TUID iid, void** obj) override
	{
		if (FUnknownPrivate::iidEqual (iid, IPluginFactory2::iid) || FUnknownPrivate::iidEqual (iid, IPluginFactory::iid) ||
		    FUnknownPrivate::iidEqual (iid, FUnknown::iid))
		{
			*obj = this;
			return kResultOk;
		}
		*obj = nullptr;
		return kNoInterface;
	}
	uint32 PLUGIN_API addRef () override { return 1; }
	uint32 PLUGIN_API release () override { return 1; }

	tresult PLUGIN_API getFactoryInfo (PFactoryInfo* info) override
	{
		*info = PFactoryInfo ("Roomtone Tests", "https://example.invalid", "mailto:nobody@example.invalid",
		                      PFactoryInfo::kUnicode);
		return kResultOk;
	}
	int32 PLUGIN_API countClasses () override { return kClassCount; }
	tresult PLUGIN_API getClassInfo (int32 index, PClassInfo* info) override
	{
		PClassInfo2 full;
		if (getClassInfo2 (index, &full) != kResultOk)
			return kInvalidArgument;
		*info = PClassInfo {};
		memcpy (info->cid, full.cid, sizeof (TUID));
		info->cardinality = full.cardinality;
		strlcpy (info->category, full.category, sizeof (info->category));
		strlcpy (info->name, full.name, sizeof (info->name));
		return kResultOk;
	}
	tresult PLUGIN_API getClassInfo2 (int32 index, PClassInfo2* info) override
	{
		if (index < 0 || index >= kClassCount)
			return kInvalidArgument;
		*info = PClassInfo2 {};
		bool controller = index == kKindCount;
		makeUID (info->cid, controller ? kSplit : (uint32)index, controller);
		info->cardinality = PClassInfo::kManyInstances;
		strlcpy (info->category, controller ? kVstComponentControllerClass : kVstAudioEffectClass, sizeof (info->category));
		strlcpy (info->name, controller ? "RT Test Split Controller" : kNames[index], sizeof (info->name));
		info->classFlags = 0;
		strlcpy (info->subCategories, !controller && index == kSynth ? "Instrument|Synth" : "Fx|Tools",
		         sizeof (info->subCategories));
		strlcpy (info->vendor, "Roomtone Tests", sizeof (info->vendor));
		strlcpy (info->version, "1.2.3", sizeof (info->version));
		strlcpy (info->sdkVersion, "VST 3.8.1", sizeof (info->sdkVersion));
		return kResultOk;
	}
	tresult PLUGIN_API createInstance (FIDString cid, FIDString iid, void** obj) override
	{
		*obj = nullptr;
		TUID want;
		makeUID (want, kSplit, true);
		FUnknown* instance = nullptr;
		if (memcmp (cid, want, sizeof (TUID)) == 0)
			instance = static_cast<IEditController*> (new Controller ());
		else
			for (uint32 k = 0; k < kKindCount; k++)
			{
				makeUID (want, k, false);
				if (memcmp (cid, want, sizeof (TUID)) == 0)
					instance = static_cast<IComponent*> (new Effect ((Kind)k));
			}
		if (!instance)
			return kNoInterface;
		tresult r = instance->queryInterface (iid, obj);
		instance->release ();
		return r;
	}
};

bool markerExists (CFBundleRef bundle, const char* name)
{
	if (!bundle)
		return false;
	bool found = false;
	if (CFURLRef resources = CFBundleCopyResourcesDirectoryURL (bundle))
	{
		if (CFURLRef absolute = CFURLCopyAbsoluteURL (resources))
		{
			char path[2048];
			if (CFURLGetFileSystemRepresentation (absolute, true, (UInt8*)path, sizeof (path)))
			{
				strlcat (path, "/", sizeof (path));
				strlcat (path, name, sizeof (path));
				found = access (path, F_OK) == 0;
			}
			CFRelease (absolute);
		}
		CFRelease (resources);
	}
	return found;
}

} // namespace

extern "C" {

__attribute__ ((visibility ("default"))) bool bundleEntry (CFBundleRef bundle)
{
	if (markerExists (bundle, "crash-on-load"))
		abort ();
	if (markerExists (bundle, "hang-on-load"))
		for (;;)
			sleep (1);
	return true;
}

__attribute__ ((visibility ("default"))) bool bundleExit () { return true; }

__attribute__ ((visibility ("default"))) IPluginFactory* PLUGIN_API GetPluginFactory ()
{
	static Factory factory;
	return &factory;
}

} // extern "C"
