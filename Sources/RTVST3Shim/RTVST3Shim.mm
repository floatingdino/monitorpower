// RTVST3Shim implementation. See include/RTVST3Shim.h for the threading contract.
//
// Uses the Steinberg VST3 SDK (MIT) vendored in vst3sdk/: the `pluginterfaces` headers plus the SDK's hosting
// helpers (module loading, HostApplication / HostMessage / HostAttributeList, MemoryStream). Everything the
// audio thread touches (parameter-change lists, event lists, rings) is implemented here with fixed storage,
// because the SDK's ParameterChanges / EventList helpers allocate.

#import "RTVST3Shim.h"

#import <AppKit/AppKit.h>
#import <os/lock.h>

#include <atomic>
#include <cfloat>
#include <cmath>
#include <cstring>
#include <string>
#include <vector>

#include "pluginterfaces/base/funknown.h"
#include "pluginterfaces/base/ibstream.h"
#include "pluginterfaces/base/ipluginbase.h"
#include "pluginterfaces/gui/iplugview.h"
#include "pluginterfaces/vst/ivstaudioprocessor.h"
#include "pluginterfaces/vst/ivstcomponent.h"
#include "pluginterfaces/vst/ivsteditcontroller.h"
#include "pluginterfaces/vst/ivstevents.h"
#include "pluginterfaces/vst/ivstmessage.h"
#include "pluginterfaces/vst/ivstparameterchanges.h"
#include "pluginterfaces/vst/ivstprocesscontext.h"
#include "pluginterfaces/vst/vstspeaker.h"
#include "public.sdk/source/common/memorystream.h"
#include "public.sdk/source/vst/hosting/hostclasses.h"
#include "public.sdk/source/vst/hosting/module.h"
#include "public.sdk/source/vst/utility/stringconvert.h"
#include "public.sdk/source/vst/utility/uid.h"

using namespace Steinberg;

NSErrorDomain const RTVST3ErrorDomain = @"RTVST3ErrorDomain";

static BOOL RTFail (NSError** error, RTVST3ErrorCode code, NSString* message)
{
	if (error)
		*error = [NSError errorWithDomain:RTVST3ErrorDomain
		                             code:code
		                         userInfo:@{NSLocalizedDescriptionKey: message}];
	return NO;
}

static NSString* RTString (const std::string& s)
{
	NSString* r = [[NSString alloc] initWithBytes:s.data () length:s.size () encoding:NSUTF8StringEncoding];
	return r ?: [[NSString alloc] initWithBytes:s.data () length:s.size () encoding:NSISOLatin1StringEncoding] ?: @"";
}

static NSString* RTString (const Vst::TChar* s) { return RTString (Vst::StringConvert::convert (s)); }

static bool RTAccepted (tresult r) { return r == kResultOk || r == kNotImplemented; }

// MARK: - Host application

namespace {

class RTHostApplication final : public Vst::HostApplication
{
public:
	tresult PLUGIN_API getName (Vst::String128 name) override
	{
		return Vst::StringConvert::convert ("Roomtone", name) ? kResultTrue : kInternalError;
	}
};

RTHostApplication* hostApplication ()
{
	static RTHostApplication* app = new RTHostApplication (); // lives for the process
	return app;
}

// MARK: - Fixed-storage realtime helpers

struct ParamEvent
{
	Vst::ParamID id;
	Vst::ParamValue value;
};

/// Single-consumer ring; producers must be serialised by the caller.
struct ParamRing
{
	static constexpr uint32_t kCapacity = 1024; // power of two
	ParamEvent events[kCapacity];
	std::atomic<uint32_t> head {0};
	std::atomic<uint32_t> tail {0};

	bool push (const ParamEvent& e) noexcept
	{
		uint32_t h = head.load (std::memory_order_relaxed);
		if (h - tail.load (std::memory_order_acquire) >= kCapacity)
			return false;
		events[h & (kCapacity - 1)] = e;
		head.store (h + 1, std::memory_order_release);
		return true;
	}
	bool pop (ParamEvent& e) noexcept
	{
		uint32_t t = tail.load (std::memory_order_relaxed);
		if (t == head.load (std::memory_order_acquire))
			return false;
		e = events[t & (kCapacity - 1)];
		tail.store (t + 1, std::memory_order_release);
		return true;
	}
};

/// One value per parameter per block (the last one wins). Not reference counted: owned by the render state.
class FixedValueQueue final : public Vst::IParamValueQueue
{
public:
	Vst::ParamID paramID = 0;
	Vst::ParamValue value = 0;
	int32 offset = 0;
	int32 count = 0;

	Vst::ParamID PLUGIN_API getParameterId () override { return paramID; }
	int32 PLUGIN_API getPointCount () override { return count; }
	tresult PLUGIN_API getPoint (int32 index, int32& sampleOffset, Vst::ParamValue& v) override
	{
		if (index != 0 || count == 0)
			return kResultFalse;
		sampleOffset = offset;
		v = value;
		return kResultOk;
	}
	tresult PLUGIN_API addPoint (int32 sampleOffset, Vst::ParamValue v, int32& index) override
	{
		offset = sampleOffset;
		value = v;
		count = 1;
		index = 0;
		return kResultOk;
	}
	tresult PLUGIN_API queryInterface (const TUID iid, void** obj) override
	{
		if (FUnknownPrivate::iidEqual (iid, Vst::IParamValueQueue::iid) || FUnknownPrivate::iidEqual (iid, FUnknown::iid))
		{
			*obj = this;
			return kResultOk;
		}
		*obj = nullptr;
		return kNoInterface;
	}
	uint32 PLUGIN_API addRef () override { return 1; }
	uint32 PLUGIN_API release () override { return 1; }
};

class FixedParameterChanges final : public Vst::IParameterChanges
{
public:
	static constexpr int32 kMaxQueues = 128;
	FixedValueQueue queues[kMaxQueues];
	int32 used = 0;

	void clear () noexcept { used = 0; }

	int32 PLUGIN_API getParameterCount () override { return used; }
	Vst::IParamValueQueue* PLUGIN_API getParameterData (int32 index) override
	{
		return index >= 0 && index < used ? &queues[index] : nullptr;
	}
	Vst::IParamValueQueue* PLUGIN_API addParameterData (const Vst::ParamID& pid, int32& index) override
	{
		for (int32 i = 0; i < used; i++)
			if (queues[i].paramID == pid)
			{
				index = i;
				return &queues[i];
			}
		if (used >= kMaxQueues)
			return nullptr;
		index = used;
		FixedValueQueue& q = queues[used++];
		q.paramID = pid;
		q.count = 0;
		q.offset = 0;
		return &q;
	}
	tresult PLUGIN_API queryInterface (const TUID iid, void** obj) override
	{
		if (FUnknownPrivate::iidEqual (iid, Vst::IParameterChanges::iid) || FUnknownPrivate::iidEqual (iid, FUnknown::iid))
		{
			*obj = this;
			return kResultOk;
		}
		*obj = nullptr;
		return kNoInterface;
	}
	uint32 PLUGIN_API addRef () override { return 1; }
	uint32 PLUGIN_API release () override { return 1; }
};

/// Always empty: effects get no events and the ones they emit are dropped.
class EmptyEventList final : public Vst::IEventList
{
public:
	int32 PLUGIN_API getEventCount () override { return 0; }
	tresult PLUGIN_API getEvent (int32, Vst::Event&) override { return kResultFalse; }
	tresult PLUGIN_API addEvent (Vst::Event&) override { return kResultFalse; }
	tresult PLUGIN_API queryInterface (const TUID iid, void** obj) override
	{
		if (FUnknownPrivate::iidEqual (iid, Vst::IEventList::iid) || FUnknownPrivate::iidEqual (iid, FUnknown::iid))
		{
			*obj = this;
			return kResultOk;
		}
		*obj = nullptr;
		return kNoInterface;
	}
	uint32 PLUGIN_API addRef () override { return 1; }
	uint32 PLUGIN_API release () override { return 1; }
};

} // namespace

/// Everything the audio thread touches for one plug-in.
struct RTVST3Render
{
	Vst::IAudioProcessor* processor = nullptr; // owned by RTVST3Plugin
	std::atomic<bool> active {false};
	std::atomic<bool> inProcess {false};
	std::atomic<bool> resetRequested {false};
	int32 hostChannels = 0;
	int32 pluginIn = 0;
	int32 pluginOut = 0;
	int32 maxFrames = 0;
	Vst::ProcessData data;
	Vst::ProcessContext context {};
	std::vector<Vst::AudioBusBuffers> inBuses;
	std::vector<Vst::AudioBusBuffers> outBuses;
	float* inPtrs[2] = {nullptr, nullptr};
	float* outPtrs[2] = {nullptr, nullptr};
	std::vector<float> scratch;
	FixedParameterChanges inChanges;
	FixedParameterChanges outChanges;
	EmptyEventList inEvents;
	EmptyEventList outEvents;
	ParamRing toAudio;   // control threads (serialised) → audio
	ParamRing fromAudio; // audio → main
};

int32_t RTVST3Process (void* handle, const float* const* inputs, float* const* outputs, int32_t channelCount,
                       int32_t frameCount)
{
	auto* r = static_cast<RTVST3Render*> (handle);
	if (!r)
		return RTVST3ProcessNotPrepared;
	r->inProcess.store (true);
	if (!r->active.load () || channelCount != r->hostChannels || frameCount <= 0 || frameCount > r->maxFrames)
	{
		r->inProcess.store (false);
		return RTVST3ProcessNotPrepared;
	}
	int32_t status = RTVST3ProcessOK;
	try
	{
		if (r->resetRequested.exchange (false))
		{
			// setProcessing may be called from the processing thread (IAudioProcessor docs); it flushes DSP state.
			r->processor->setProcessing (false);
			r->processor->setProcessing (true);
		}
		ParamEvent e;
		while (r->toAudio.pop (e))
		{
			int32 index = 0;
			if (auto* q = r->inChanges.addParameterData (e.id, index))
				q->addPoint (0, e.value, index);
		}
		for (int32 c = 0; c < r->pluginIn; c++)
			r->inPtrs[c] = const_cast<float*> (inputs[c < channelCount ? c : channelCount - 1]);
		for (int32 c = 0; c < r->pluginOut; c++)
			r->outPtrs[c] = c < channelCount ? outputs[c] : r->scratch.data () + (size_t)c * (size_t)r->maxFrames;
		r->inBuses[0].silenceFlags = 0;
		r->outBuses[0].silenceFlags = 0;
		r->data.numSamples = frameCount;
		tresult res = r->processor->process (r->data);
		r->context.projectTimeSamples += frameCount;
		r->context.continousTimeSamples += frameCount;
		for (int32 i = 0; i < r->outChanges.used; i++)
		{
			FixedValueQueue& q = r->outChanges.queues[i];
			if (q.count > 0)
				r->fromAudio.push ({q.paramID, q.value});
		}
		r->inChanges.clear ();
		r->outChanges.clear ();
		if (res != kResultOk)
			status = RTVST3ProcessPluginError;
		else
		{
			if (r->pluginOut < channelCount) // mono plug-in on a stereo chain
				for (int32 c = r->pluginOut; c < channelCount; c++)
					memcpy (outputs[c], outputs[0], sizeof (float) * (size_t)frameCount);
			bool finite = true;
			for (int32 c = 0; c < channelCount; c++)
			{
				const float* p = outputs[c];
				float worst = 0;
				for (int32 i = 0; i < frameCount; i++)
					worst += p[i] * 0.f; // NaN/Inf survive the multiply; finite values give 0
				if (!(worst == 0.f))
					finite = false;
			}
			if (!finite)
				status = RTVST3ProcessNonFiniteOutput;
		}
	}
	catch (...)
	{
		status = RTVST3ProcessException;
	}
	r->inProcess.store (false);
	return status;
}

// MARK: - Component handler + plug frame

@interface RTVST3Plugin ()
- (void)rt_performEdit:(Vst::ParamID)pid value:(Vst::ParamValue)value;
- (void)rt_restart:(int32)flags;
- (tresult)rt_resizeView:(IPlugView*)view to:(ViewRect*)rect;
@end

namespace {

class RTComponentHandler final : public Vst::IComponentHandler, public IPlugFrame
{
public:
	__weak RTVST3Plugin* owner = nil;

	tresult PLUGIN_API beginEdit (Vst::ParamID) override { return kResultOk; }
	tresult PLUGIN_API performEdit (Vst::ParamID pid, Vst::ParamValue value) override
	{
		[owner rt_performEdit:pid value:value];
		return kResultOk;
	}
	tresult PLUGIN_API endEdit (Vst::ParamID) override { return kResultOk; }
	tresult PLUGIN_API restartComponent (int32 flags) override
	{
		[owner rt_restart:flags];
		return kResultOk;
	}
	tresult PLUGIN_API resizeView (IPlugView* view, ViewRect* newSize) override
	{
		RTVST3Plugin* o = owner;
		return o ? [o rt_resizeView:view to:newSize] : kResultFalse;
	}
	tresult PLUGIN_API queryInterface (const TUID iid, void** obj) override
	{
		if (FUnknownPrivate::iidEqual (iid, Vst::IComponentHandler::iid) || FUnknownPrivate::iidEqual (iid, FUnknown::iid))
		{
			*obj = static_cast<Vst::IComponentHandler*> (this);
			addRef ();
			return kResultOk;
		}
		if (FUnknownPrivate::iidEqual (iid, IPlugFrame::iid))
		{
			*obj = static_cast<IPlugFrame*> (this);
			addRef ();
			return kResultOk;
		}
		*obj = nullptr;
		return kNoInterface;
	}
	uint32 PLUGIN_API addRef () override { return ++refCount; }
	uint32 PLUGIN_API release () override
	{
		uint32 n = --refCount;
		if (n == 0)
			delete this;
		return n;
	}

private:
	~RTComponentHandler () = default;
	std::atomic<uint32> refCount {1};
};

} // namespace

// MARK: - Value objects

@implementation RTVST3ClassInfo
- (instancetype)initWithInfo:(const VST3::Hosting::ClassInfo&)info
{
	if ((self = [super init]))
	{
		_uid = RTString (info.ID ().toString ());
		_name = RTString (info.name ());
		_vendor = RTString (info.vendor ());
		_version = RTString (info.version ());
		_sdkVersion = RTString (info.sdkVersion ());
		_category = RTString (info.category ());
		NSMutableArray<NSString*>* subs = [NSMutableArray array];
		for (const auto& s : info.subCategories ())
			[subs addObject:RTString (s)];
		_subCategories = [subs copy];
		_isAudioEffect = [_category isEqualToString:@kVstAudioEffectClass] &&
		                 ([_subCategories containsObject:@"Fx"] || ![_subCategories containsObject:@"Instrument"]);
	}
	return self;
}
@end

@implementation RTVST3ParameterInfo
- (instancetype)initWithInfo:(const Vst::ParameterInfo&)info controller:(Vst::IEditController*)controller
{
	if ((self = [super init]))
	{
		_paramID = info.id;
		_title = RTString (info.title);
		_units = RTString (info.units);
		_stepCount = info.stepCount;
		_defaultNormalized = info.defaultNormalizedValue;
		_normalized = controller->getParamNormalized (info.id);
		_plainMin = controller->normalizedParamToPlain (info.id, 0);
		_plainMax = controller->normalizedParamToPlain (info.id, 1);
		_plain = controller->normalizedParamToPlain (info.id, _normalized);
		_isReadOnly = (info.flags & Vst::ParameterInfo::kIsReadOnly) != 0;
		_isHidden = (info.flags & Vst::ParameterInfo::kIsHidden) != 0;
		_isBypass = (info.flags & Vst::ParameterInfo::kIsBypass) != 0;
		_isList = (info.flags & Vst::ParameterInfo::kIsList) != 0;
	}
	return self;
}
@end

// MARK: - Module

@implementation RTVST3Module
{
@public
	VST3::Hosting::Module::Ptr _module;
}

+ (nullable instancetype)moduleAtPath:(NSString*)path error:(NSError**)error
{
	static NSMutableDictionary<NSString*, RTVST3Module*>* cache;
	static NSLock* lock;
	static dispatch_once_t once;
	dispatch_once (&once, ^{
	  cache = [NSMutableDictionary dictionary];
	  lock = [NSLock new];
	});
	NSString* key = path.stringByStandardizingPath;
	[lock lock];
	RTVST3Module* cached = cache[key];
	[lock unlock];
	if (cached)
		return cached;

	std::string message;
	VST3::Hosting::Module::Ptr module;
	try
	{
		module = VST3::Hosting::Module::create (std::string (key.fileSystemRepresentation), message);
	}
	catch (...)
	{
		message = "the plug-in threw an exception while loading";
	}
	if (!module)
	{
		RTFail (error, RTVST3ErrorModuleLoadFailed,
		        message.empty () ? @"could not load the VST3 module" : RTString (message));
		return nil;
	}
	RTVST3Module* m = [[RTVST3Module alloc] initPrivate];
	m->_module = module;
	m->_path = [key copy];
	m->_name = RTString (module->getName ());
	NSMutableArray<RTVST3ClassInfo*>* classes = [NSMutableArray array];
	try
	{
		const auto& factory = module->getFactory ();
		factory.setHostContext (hostApplication ());
		m->_factoryVendor = RTString (factory.info ().vendor ());
		for (const auto& info : factory.classInfos ())
			[classes addObject:[[RTVST3ClassInfo alloc] initWithInfo:info]];
	}
	catch (...)
	{
		RTFail (error, RTVST3ErrorPluginException, @"the plug-in threw an exception while listing its classes");
		return nil;
	}
	m->_factoryVendor = m->_factoryVendor ?: @"";
	m->_classes = [classes copy];
	[lock lock];
	cache[key] = m;
	[lock unlock];
	return m;
}

- (instancetype)initPrivate { return [super init]; }
@end

// MARK: - Editor container

@interface RTVST3EditorContainerView : NSView
@end
@implementation RTVST3EditorContainerView
@end

// MARK: - Plug-in

@implementation RTVST3Plugin
{
	RTVST3Module* _module;
	IPtr<Vst::IComponent> _component;
	IPtr<Vst::IAudioProcessor> _processor;
	IPtr<Vst::IEditController> _controller;
	BOOL _controllerIsSeparate;
	IPtr<Vst::IConnectionPoint> _componentCP;
	IPtr<Vst::IConnectionPoint> _controllerCP;
	RTComponentHandler* _handler;
	RTVST3Render* _render;
	IPtr<IPlugView> _view;
	NSView* _container;
	os_unfair_lock _producerLock;
	uint32_t _latency;
	uint32_t _tail;
}

- (nullable instancetype)initWithModule:(RTVST3Module*)module classUID:(NSString*)uid error:(NSError**)error
{
	if (!(self = [super init]))
		return nil;
	_module = module;
	_producerLock = OS_UNFAIR_LOCK_INIT;
	_render = new RTVST3Render ();
	_handler = new RTComponentHandler ();
	_handler->owner = self;

	RTVST3ClassInfo* info = nil;
	for (RTVST3ClassInfo* c in module.classes)
		if ([c.uid caseInsensitiveCompare:uid] == NSOrderedSame)
			info = c;
	auto classID = VST3::UID::fromString (std::string (uid.UTF8String ?: ""));
	if (!info || !classID)
	{
		RTFail (error, RTVST3ErrorClassNotFound,
		        [NSString stringWithFormat:@"%@ has no class %@", module.path.lastPathComponent, uid]);
		return nil;
	}
	_name = [info.name copy];
	_vendor = info.vendor.length ? [info.vendor copy] : [module.factoryVendor copy];

	try
	{
		const auto& factory = module->_module->getFactory ();
		_component = factory.createInstance<Vst::IComponent> (*classID);
		if (!_component)
		{
			RTFail (error, RTVST3ErrorCreateFailed, @"the factory could not create the component");
			return nil;
		}
		tresult r = _component->initialize (hostApplication ());
		if (r != kResultOk)
		{
			_component = nullptr; // never initialised: must not be terminated
			RTFail (error, RTVST3ErrorInitializeFailed,
			        [NSString stringWithFormat:@"the component failed to initialise (result %d)", (int)r]);
			return nil;
		}
		_processor = FUnknownPtr<Vst::IAudioProcessor> (_component);
		if (!_processor)
		{
			RTFail (error, RTVST3ErrorCreateFailed, @"the component is not an audio processor");
			return nil;
		}
		_render->processor = _processor.get ();

		Vst::IEditController* controller = nullptr;
		if (_component->queryInterface (Vst::IEditController::iid, (void**)&controller) == kResultOk && controller)
		{
			_controller = owned (controller);
			_controllerIsSeparate = NO;
		}
		else
		{
			TUID controllerCID;
			if (_component->getControllerClassId (controllerCID) == kResultOk)
			{
				controller = nullptr;
				if (factory.get ()->createInstance (controllerCID, Vst::IEditController::iid, (void**)&controller) ==
				        kResultOk &&
				    controller)
				{
					IPtr<Vst::IEditController> c = owned (controller);
					if (c->initialize (hostApplication ()) == kResultOk)
					{
						_controller = c;
						_controllerIsSeparate = YES;
					}
				}
			}
		}
		if (_controller)
		{
			_controller->setComponentHandler (_handler);
			if (_controllerIsSeparate)
			{
				_componentCP = FUnknownPtr<Vst::IConnectionPoint> (_component);
				_controllerCP = FUnknownPtr<Vst::IConnectionPoint> (_controller);
				if (_componentCP && _controllerCP)
				{
					_componentCP->connect (_controllerCP);
					_controllerCP->connect (_componentCP);
				}
				else
				{
					_componentCP = nullptr;
					_controllerCP = nullptr;
				}
			}
			MemoryStream stream;
			if (_component->getState (&stream) == kResultOk)
			{
				stream.seek (0, IBStream::kIBSeekSet, nullptr);
				_controller->setComponentState (&stream);
			}
		}
	}
	catch (...)
	{
		RTFail (error, RTVST3ErrorPluginException, @"the plug-in threw an exception while it was being set up");
		return nil;
	}
	return self;
}

- (void)dealloc
{
	try
	{
		[self closeEditor];
		[self unprepare];
		if (_controller)
			_controller->setComponentHandler (nullptr);
		if (_componentCP && _controllerCP)
		{
			_componentCP->disconnect (_controllerCP);
			_controllerCP->disconnect (_componentCP);
		}
		_componentCP = nullptr;
		_controllerCP = nullptr;
		if (_controller && _controllerIsSeparate)
			_controller->terminate ();
		_controller = nullptr;
		_processor = nullptr;
		if (_component)
			_component->terminate ();
		_component = nullptr;
	}
	catch (...)
	{
	}
	if (_handler)
	{
		_handler->owner = nil;
		_handler->release ();
	}
	delete _render;
}

// MARK: Processing set-up

- (BOOL)isPrepared { return _render->active.load (); }
- (void*)renderHandle { return _render; }
- (uint32_t)latencySamples { return _latency; }
- (uint32_t)tailSamples { return _tail; }
- (int32_t)pluginInputChannels { return _render->pluginIn; }
- (int32_t)pluginOutputChannels { return _render->pluginOut; }

static int32 RTMainBusChannels (Vst::IComponent* component, Vst::IAudioProcessor* processor, Vst::BusDirection dir)
{
	Vst::SpeakerArrangement arr = 0;
	if (processor->getBusArrangement (dir, 0, arr) == kResultOk && arr != 0)
		return Vst::SpeakerArr::getChannelCount (arr);
	Vst::BusInfo info {};
	if (component->getBusInfo (Vst::kAudio, dir, 0, info) == kResultOk)
		return info.channelCount;
	return 0;
}

- (void)rt_requestArrangement:(Vst::SpeakerArrangement)want inputs:(int32)nIn outputs:(int32)nOut
{
	std::vector<Vst::SpeakerArrangement> ins ((size_t)nIn), outs ((size_t)nOut);
	for (int32 i = 0; i < nIn; i++)
		if (_processor->getBusArrangement (Vst::kInput, i, ins[(size_t)i]) != kResultOk)
			ins[(size_t)i] = 0;
	for (int32 i = 0; i < nOut; i++)
		if (_processor->getBusArrangement (Vst::kOutput, i, outs[(size_t)i]) != kResultOk)
			outs[(size_t)i] = 0;
	ins[0] = want;
	outs[0] = want;
	_processor->setBusArrangements (ins.data (), nIn, outs.data (), nOut);
}

- (BOOL)prepareWithSampleRate:(double)sampleRate channelCount:(int32_t)channelCount maxFrames:(int32_t)maxFrames
                        error:(NSError**)error
{
	[self unprepare];
	if (!_component || !_processor)
		return RTFail (error, RTVST3ErrorSetupFailed, @"the plug-in is not loaded");
	if (channelCount < 1 || channelCount > 2)
		return RTFail (error, RTVST3ErrorUnsupportedFormat,
		               [NSString stringWithFormat:@"VST3 effects run in mono or stereo only (the chain has %d channels)",
		                                          (int)channelCount]);
	if (!(sampleRate > 0) || maxFrames < 1)
		return RTFail (error, RTVST3ErrorUnsupportedFormat, @"bad sample rate or block size");
	try
	{
		if (_processor->canProcessSampleSize (Vst::kSample32) != kResultOk)
			return RTFail (error, RTVST3ErrorUnsupportedFormat, @"the plug-in cannot process 32-bit float audio");
		int32 nIn = _component->getBusCount (Vst::kAudio, Vst::kInput);
		int32 nOut = _component->getBusCount (Vst::kAudio, Vst::kOutput);
		if (nIn < 1 || nOut < 1)
			return RTFail (error, RTVST3ErrorUnsupportedFormat,
			               @"the plug-in has no audio input or no audio output (not an insert effect)");

		[self rt_requestArrangement:(channelCount == 1 ? Vst::SpeakerArr::kMono : Vst::SpeakerArr::kStereo)
		                     inputs:nIn
		                    outputs:nOut];
		int32 pin = RTMainBusChannels (_component, _processor, Vst::kInput);
		int32 pout = RTMainBusChannels (_component, _processor, Vst::kOutput);
		if (pin < 1 || pin > 2 || pout < 1 || pout > 2)
		{
			[self rt_requestArrangement:Vst::SpeakerArr::kStereo inputs:nIn outputs:nOut];
			pin = RTMainBusChannels (_component, _processor, Vst::kInput);
			pout = RTMainBusChannels (_component, _processor, Vst::kOutput);
		}
		if (pin < 1 || pin > 2 || pout < 1 || pout > 2)
			return RTFail (error, RTVST3ErrorUnsupportedFormat,
			               [NSString stringWithFormat:@"the plug-in's main buses are %d in / %d out; only mono and stereo are supported",
			                                          (int)pin, (int)pout]);

		for (int32 i = 0; i < nIn; i++)
			_component->activateBus (Vst::kAudio, Vst::kInput, i, i == 0);
		for (int32 i = 0; i < nOut; i++)
			_component->activateBus (Vst::kAudio, Vst::kOutput, i, i == 0);

		Vst::ProcessSetup setup {Vst::kRealtime, Vst::kSample32, maxFrames, sampleRate};
		tresult r = _processor->setupProcessing (setup);
		if (!RTAccepted (r))
			return RTFail (error, RTVST3ErrorSetupFailed,
			               [NSString stringWithFormat:@"setupProcessing failed at %.0f Hz (result %d)", sampleRate, (int)r]);
		r = _component->setActive (true);
		if (!RTAccepted (r))
			return RTFail (error, RTVST3ErrorSetupFailed,
			               [NSString stringWithFormat:@"the plug-in refused to activate (result %d)", (int)r]);
		_processor->setProcessing (true);

		RTVST3Render* rs = _render;
		rs->hostChannels = channelCount;
		rs->pluginIn = pin;
		rs->pluginOut = pout;
		rs->maxFrames = maxFrames;
		rs->scratch.assign ((size_t)maxFrames * 2, 0.f);
		rs->inBuses.assign ((size_t)nIn, Vst::AudioBusBuffers ());
		rs->outBuses.assign ((size_t)nOut, Vst::AudioBusBuffers ());
		rs->inBuses[0].numChannels = pin;
		rs->inBuses[0].channelBuffers32 = rs->inPtrs;
		rs->outBuses[0].numChannels = pout;
		rs->outBuses[0].channelBuffers32 = rs->outPtrs;
		rs->context = Vst::ProcessContext {};
		rs->context.state = Vst::ProcessContext::kPlaying | Vst::ProcessContext::kTempoValid |
		                    Vst::ProcessContext::kTimeSigValid | Vst::ProcessContext::kContTimeValid;
		rs->context.sampleRate = sampleRate;
		rs->context.tempo = 120;
		rs->context.timeSigNumerator = 4;
		rs->context.timeSigDenominator = 4;
		rs->data = Vst::ProcessData ();
		rs->data.processMode = Vst::kRealtime;
		rs->data.symbolicSampleSize = Vst::kSample32;
		rs->data.numInputs = nIn;
		rs->data.numOutputs = nOut;
		rs->data.inputs = rs->inBuses.data ();
		rs->data.outputs = rs->outBuses.data ();
		rs->data.inputParameterChanges = &rs->inChanges;
		rs->data.outputParameterChanges = &rs->outChanges;
		rs->data.inputEvents = &rs->inEvents;
		rs->data.outputEvents = &rs->outEvents;
		rs->data.processContext = &rs->context;
		rs->inChanges.clear ();
		rs->outChanges.clear ();
		rs->resetRequested.store (false);

		_latency = _processor->getLatencySamples ();
		uint32 tail = _processor->getTailSamples ();
		_tail = tail == Vst::kInfiniteTail ? (uint32_t)(sampleRate * 10) : tail;
		rs->active.store (true);
	}
	catch (...)
	{
		return RTFail (error, RTVST3ErrorPluginException, @"the plug-in threw an exception while preparing to process");
	}
	return YES;
}

- (void)unprepare
{
	if (!_render || !_render->active.exchange (false))
		return;
	// The chain never renders a slot while it is being (un)prepared; this only covers a call already in flight.
	for (int i = 0; i < 500 && _render->inProcess.load (); i++)
		usleep (1000);
	try
	{
		_processor->setProcessing (false);
		_component->setActive (false);
	}
	catch (...)
	{
	}
}

- (void)resetProcessing
{
	if (_render->active.load ())
		_render->resetRequested.store (true);
}

// MARK: State

static void RTAppendUInt32 (NSMutableData* d, uint32_t v)
{
	uint32_t le = CFSwapInt32HostToLittle (v);
	[d appendBytes:&le length:4];
}

- (nullable NSData*)stateDataWithError:(NSError**)error
{
	if (!_component)
	{
		RTFail (error, RTVST3ErrorStateFailed, @"the plug-in is not loaded");
		return nil;
	}
	try
	{
		MemoryStream component, controller;
		bool hasComponent = _component->getState (&component) == kResultOk;
		bool hasController = _controller && _controller->getState (&controller) == kResultOk;
		NSMutableData* d = [NSMutableData data];
		[d appendBytes:"RTV3" length:4];
		RTAppendUInt32 (d, 1);
		uint32_t n = hasComponent ? (uint32_t)component.getSize () : 0;
		RTAppendUInt32 (d, n);
		if (n)
			[d appendBytes:component.getData () length:n];
		n = hasController ? (uint32_t)controller.getSize () : 0;
		RTAppendUInt32 (d, n);
		if (n)
			[d appendBytes:controller.getData () length:n];
		return d;
	}
	catch (...)
	{
		RTFail (error, RTVST3ErrorPluginException, @"the plug-in threw an exception while saving its state");
		return nil;
	}
}

- (BOOL)restoreStateData:(NSData*)data error:(NSError**)error
{
	if (!_component)
		return RTFail (error, RTVST3ErrorStateFailed, @"the plug-in is not loaded");
	const uint8_t* bytes = (const uint8_t*)data.bytes;
	NSUInteger length = data.length;
	auto readU32 = [&] (NSUInteger at, uint32_t& out) {
		if (at + 4 > length)
			return false;
		uint32_t v;
		memcpy (&v, bytes + at, 4);
		out = CFSwapInt32LittleToHost (v);
		return true;
	};
	uint32_t version = 0, componentLength = 0, controllerLength = 0;
	if (length < 16 || memcmp (bytes, "RTV3", 4) != 0 || !readU32 (4, version) || version != 1 ||
	    !readU32 (8, componentLength) || (NSUInteger)12 + componentLength + 4 > length ||
	    !readU32 (12 + componentLength, controllerLength) ||
	    (NSUInteger)16 + componentLength + controllerLength > length)
		return RTFail (error, RTVST3ErrorStateFailed, @"not a Roomtone VST3 state blob (or a newer version)");
	try
	{
		if (componentLength)
		{
			NSMutableData* copy = [NSMutableData dataWithBytes:bytes + 12 length:componentLength];
			MemoryStream stream (copy.mutableBytes, (TSize)componentLength);
			tresult r = _component->setState (&stream);
			if (!RTAccepted (r))
				return RTFail (error, RTVST3ErrorStateFailed,
				               [NSString stringWithFormat:@"the plug-in rejected its saved state (result %d)", (int)r]);
			if (_controller)
			{
				stream.seek (0, IBStream::kIBSeekSet, nullptr);
				_controller->setComponentState (&stream);
			}
		}
		if (controllerLength && _controller)
		{
			NSMutableData* copy = [NSMutableData dataWithBytes:bytes + 16 + componentLength length:controllerLength];
			MemoryStream stream (copy.mutableBytes, (TSize)controllerLength);
			_controller->setState (&stream);
		}
	}
	catch (...)
	{
		return RTFail (error, RTVST3ErrorPluginException, @"the plug-in threw an exception while restoring its state");
	}
	return YES;
}

// MARK: Parameters

- (NSArray<RTVST3ParameterInfo*>*)parameters
{
	NSMutableArray<RTVST3ParameterInfo*>* out = [NSMutableArray array];
	if (!_controller)
		return out;
	try
	{
		int32 n = _controller->getParameterCount ();
		for (int32 i = 0; i < n; i++)
		{
			Vst::ParameterInfo info {};
			if (_controller->getParameterInfo (i, info) == kResultOk)
				[out addObject:[[RTVST3ParameterInfo alloc] initWithInfo:info controller:_controller.get ()]];
		}
	}
	catch (...)
	{
	}
	return out;
}

- (double)normalizedValueForParameter:(uint32_t)paramID
{
	if (!_controller)
		return NAN;
	try
	{
		return _controller->getParamNormalized (paramID);
	}
	catch (...)
	{
		return NAN;
	}
}

- (double)plainValueForParameter:(uint32_t)paramID
{
	if (!_controller)
		return NAN;
	try
	{
		return _controller->normalizedParamToPlain (paramID, _controller->getParamNormalized (paramID));
	}
	catch (...)
	{
		return NAN;
	}
}

- (void)rt_pushToAudio:(Vst::ParamID)pid value:(Vst::ParamValue)value
{
	os_unfair_lock_lock (&_producerLock);
	_render->toAudio.push ({pid, value});
	os_unfair_lock_unlock (&_producerLock);
}

- (BOOL)setNormalizedValue:(double)value forParameter:(uint32_t)paramID
{
	if (!_controller || !std::isfinite (value))
		return NO;
	double v = value < 0 ? 0 : (value > 1 ? 1 : value);
	try
	{
		_controller->setParamNormalized (paramID, v);
	}
	catch (...)
	{
		return NO;
	}
	[self rt_pushToAudio:paramID value:v];
	return YES;
}

- (BOOL)setPlainValue:(double)value forParameter:(uint32_t)paramID
{
	if (!_controller || !std::isfinite (value))
		return NO;
	try
	{
		return [self setNormalizedValue:_controller->plainParamToNormalized (paramID, value) forParameter:paramID];
	}
	catch (...)
	{
		return NO;
	}
}

- (NSString*)displayStringForNormalizedValue:(double)value parameter:(uint32_t)paramID
{
	if (!_controller)
		return @"";
	try
	{
		Vst::String128 text {};
		if (_controller->getParamStringByValue (paramID, value, text) == kResultOk)
			return RTString (text);
	}
	catch (...)
	{
	}
	return @"";
}

- (void)rt_notifyParameter:(Vst::ParamID)pid value:(Vst::ParamValue)value
{
	void (^handler) (uint32_t, double) = self.parameterChangedHandler;
	if (!handler)
		return;
	if (NSThread.isMainThread)
		handler (pid, value);
	else
		dispatch_async (dispatch_get_main_queue (), ^{
		  handler (pid, value);
		});
}

- (void)rt_performEdit:(Vst::ParamID)pid value:(Vst::ParamValue)value
{
	[self rt_pushToAudio:pid value:value];
	[self rt_notifyParameter:pid value:value];
}

- (void)rt_restart:(int32)flags
{
	void (^handler) (BOOL) = self.restartHandler;
	if (!handler)
		return;
	BOOL latency = (flags & Vst::kLatencyChanged) != 0;
	if (NSThread.isMainThread)
		handler (latency);
	else
		dispatch_async (dispatch_get_main_queue (), ^{
		  handler (latency);
		});
}

- (void)pumpOutputParameters
{
	ParamEvent e;
	int guard = 0;
	while (guard++ < (int)ParamRing::kCapacity && _render->fromAudio.pop (e))
	{
		try
		{
			if (_controller)
				_controller->setParamNormalized (e.id, e.value);
		}
		catch (...)
		{
		}
		[self rt_notifyParameter:e.id value:e.value];
	}
}

// MARK: Editor

- (BOOL)hasEditor { return _controller != nullptr; }
- (BOOL)isEditorOpen { return _view != nullptr; }

- (nullable NSView*)openEditorWithError:(NSError**)error
{
	if (_view)
		return _container;
	if (!_controller)
	{
		RTFail (error, RTVST3ErrorNoEditor, @"the plug-in has no edit controller");
		return nil;
	}
	try
	{
		IPlugView* raw = _controller->createView (Vst::ViewType::kEditor);
		if (!raw)
		{
			RTFail (error, RTVST3ErrorNoEditor, @"the plug-in has no editor view");
			return nil;
		}
		IPtr<IPlugView> view = owned (raw);
		if (view->isPlatformTypeSupported (kPlatformTypeNSView) != kResultTrue)
		{
			RTFail (error, RTVST3ErrorNoEditor, @"the plug-in's editor does not support NSView");
			return nil;
		}
		view->setFrame (_handler);
		ViewRect rect {};
		view->getSize (&rect);
		CGFloat w = rect.getWidth () > 0 ? rect.getWidth () : 480;
		CGFloat h = rect.getHeight () > 0 ? rect.getHeight () : 320;
		NSView* container = [[RTVST3EditorContainerView alloc] initWithFrame:NSMakeRect (0, 0, w, h)];
		if (view->attached ((__bridge void*)container, kPlatformTypeNSView) != kResultTrue)
		{
			view->setFrame (nullptr);
			RTFail (error, RTVST3ErrorNoEditor, @"the plug-in's editor refused to attach");
			return nil;
		}
		ViewRect after {};
		if (view->getSize (&after) == kResultOk && after.getWidth () > 0 && after.getHeight () > 0)
			[container setFrameSize:NSMakeSize (after.getWidth (), after.getHeight ())];
		_view = view;
		_container = container;
		return container;
	}
	catch (...)
	{
		RTFail (error, RTVST3ErrorPluginException, @"the plug-in threw an exception while opening its editor");
		return nil;
	}
}

- (void)closeEditor
{
	if (!_view)
		return;
	try
	{
		_view->setFrame (nullptr);
		_view->removed ();
	}
	catch (...)
	{
	}
	_view = nullptr;
	[_container removeFromSuperview];
	_container = nil;
}

- (tresult)rt_resizeView:(IPlugView*)view to:(ViewRect*)rect
{
	if (!rect || !view || rect->getWidth () <= 0 || rect->getHeight () <= 0)
		return kInvalidArgument;
	NSSize size = NSMakeSize (rect->getWidth (), rect->getHeight ());
	// During -openEditor… the container may not be stored yet; the size is re-read after attach.
	if (_container)
		[_container setFrameSize:size];
	view->onSize (rect);
	void (^handler) (CGSize) = self.editorResizedHandler;
	if (handler && _container)
		handler (size);
	return kResultTrue;
}

@end
