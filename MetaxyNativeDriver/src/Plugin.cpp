// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original code; see PROVENANCE.md.
#include "Plugin.hpp"
#include <algorithm>

namespace between {
static State storage;
State& state() noexcept { return storage; }
// Brackets the entire functional RT callback, including all early returns.
// Optional metadata publication follows the exit timestamp and is reported as
// an explicit measurement boundary, never exclusive process CPU attribution.
struct CallbackTrace {
    bool enabled; uint64_t begin,sample=0,epoch=0; uint32_t operation,frames;
    CallbackTrace(uint32_t op,uint32_t n) noexcept:
        enabled(storage.telemetry.enabled.load(std::memory_order_relaxed)!=0),
        begin(enabled?mach_absolute_time():0),operation(op),frames(n) {}
    ~CallbackTrace() {if(enabled)storage.telemetry.record(begin,mach_absolute_time(),sample,epoch,operation,frames);}
};
bool knownObject(AudioObjectID id) noexcept { return id==kAudioObjectPlugInObject || id==deviceID || id==inputID || id==outputID; }
static AudioServerPlugInDriverInterface interface;
static AudioServerPlugInDriverInterface* interfacePointer=&interface;
bool driverOK(const void* p) noexcept { return p==&interfacePointer; }
static HRESULT query(void* driver, REFIID requested, LPVOID* result) {
    if (!result) return E_POINTER; *result=nullptr;
    if (!driverOK(driver)) return E_NOINTERFACE;
    CFUUIDRef uuid=CFUUIDCreateFromUUIDBytes(kCFAllocatorDefault,requested);
    const bool valid=CFEqual(uuid,IUnknownUUID) || CFEqual(uuid,kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(uuid);
    if (!valid) return E_NOINTERFACE;
    *result=&interfacePointer; storage.references.fetch_add(1); return S_OK;
}
static ULONG retain(void* driver) { return driverOK(driver)?storage.references.fetch_add(1)+1:0; }
static ULONG release(void* driver) {
    if (!driverOK(driver)) return 0;
    auto old=storage.references.load();
    while(old>1 && !storage.references.compare_exchange_weak(old,old-1)) {}
    return old>1?old-1:1; // process-lifetime singleton, never freed
}
static OSStatus initialize(AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef host) {
    if (!driverOK(driver) || !host) return kAudioHardwareIllegalOperationError;
    std::lock_guard lock(storage.control);
    if (storage.initialized) return storage.host==host?OSStatus(noErr):OSStatus(kAudioHardwareIllegalOperationError);
    mach_timebase_info_data_t tb{}; mach_timebase_info(&tb); storage.clock.configure(tb.numer,tb.denom);
    storage.host=host; storage.initialized=true; return noErr;
}
static OSStatus create(AudioServerPlugInDriverRef,CFDictionaryRef,const AudioServerPlugInClientInfo*,AudioObjectID* out) {
    if(out) *out=kAudioObjectUnknown; return kAudioHardwareUnsupportedOperationError;
}
static OSStatus destroy(AudioServerPlugInDriverRef,AudioObjectID) { return kAudioHardwareUnsupportedOperationError; }
static void notifyRunning() {
    const AudioObjectPropertyAddress address{kAudioDevicePropertyDeviceIsRunning,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    if(storage.host) storage.host->PropertiesChanged(storage.host,deviceID,1,&address);
}
static OSStatus clients(AudioServerPlugInDriverRef driver,AudioObjectID device,const AudioServerPlugInClientInfo* info,bool add) {
    if(!driverOK(driver)||device!=deviceID) return kAudioHardwareBadObjectError;
    if(!info) return kAudioHardwareIllegalOperationError;
    {
        std::lock_guard lock(storage.control);
        auto found=std::find_if(storage.clients.begin(),storage.clients.end(),[&](auto& c){return c.used&&c.id==info->mClientID;});
        if(add) {
            if(found!=storage.clients.end()) return noErr;
            auto empty=std::find_if(storage.clients.begin(),storage.clients.end(),[](auto& c){return !c.used;});
            if(empty==storage.clients.end()) return kAudioHardwareIllegalOperationError;
            *empty={info->mClientID,true}; return noErr;
        }
        if(found==storage.clients.end()) return kAudioHardwareIllegalOperationError;
        // Registration lifetime is not an IO lease. The HAL can remove the
        // client that initiated device IO while other clients keep it running.
        *found={};
    }
    return noErr;
}
static OSStatus addClient(AudioServerPlugInDriverRef d,AudioObjectID o,const AudioServerPlugInClientInfo* c) { return clients(d,o,c,true); }
static OSStatus removeClient(AudioServerPlugInDriverRef d,AudioObjectID o,const AudioServerPlugInClientInfo* c) { return clients(d,o,c,false); }
static OSStatus configure(AudioServerPlugInDriverRef,AudioObjectID device,UInt64,void*) {
    return device==deviceID?kAudioHardwareIllegalOperationError:kAudioHardwareBadObjectError;
}
static OSStatus run(AudioServerPlugInDriverRef driver,AudioObjectID device,UInt32 client,bool start) {
    if(!driverOK(driver)||device!=deviceID) return kAudioHardwareBadObjectError;
    bool changed=false;
    {
        std::lock_guard lock(storage.control);
        if(!storage.initialized) return kAudioHardwareIllegalOperationError;
        auto found=std::find_if(storage.clients.begin(),storage.clients.end(),[&](auto& c){return c.used&&c.id==client;});
        if(found==storage.clients.end()) return kAudioHardwareIllegalOperationError;
        // Start/Stop are balanced device-level leases. The host may coalesce
        // many public clients into one lease and stop it with another client ID.
        // Never infer a device stop from RemoveDeviceClient.
        if(start && storage.started==UINT32_MAX) return kAudioHardwareIllegalOperationError;
        if(!start && storage.started==0) return noErr;
        if(start && storage.started++==0) {
            storage.clock.transition(true,mach_absolute_time()); storage.running.store(1); changed=true;
        } else if(!start && --storage.started==0) {
            storage.clock.transition(false,mach_absolute_time()); storage.running.store(0); changed=true;
        }
    }
    if(changed) notifyRunning(); return noErr;
}
static OSStatus start(AudioServerPlugInDriverRef d,AudioObjectID o,UInt32 c) {return run(d,o,c,true);}
static OSStatus stop(AudioServerPlugInDriverRef d,AudioObjectID o,UInt32 c) {return run(d,o,c,false);}
static OSStatus timestamp(AudioServerPlugInDriverRef driver,AudioObjectID device,UInt32,Float64* sample,UInt64* host,UInt64* seed) {
    CallbackTrace trace(3,0);
    if(!driverOK(driver)||device!=deviceID) return kAudioHardwareBadObjectError;
    if(!sample||!host||!seed) return kAudioHardwareIllegalOperationError;
    Stamp stamp;
    if(!storage.clock.timestamp(mach_absolute_time(),stamp)) return kAudioHardwareIllegalOperationError;
    *sample=stamp.sample; *host=stamp.host; *seed=stamp.seed; trace.sample=static_cast<uint64_t>(stamp.sample);trace.epoch=stamp.seed;return noErr;
}
static OSStatus willIO(AudioServerPlugInDriverRef driver,AudioObjectID device,UInt32,UInt32 operation,Boolean* will,Boolean* inplace) {
    if(!driverOK(driver)||device!=deviceID) return kAudioHardwareBadObjectError;
    if(!will||!inplace) return kAudioHardwareIllegalOperationError;
    *will=operation==kAudioServerPlugInIOOperationReadInput || operation==kAudioServerPlugInIOOperationWriteMix;
    *inplace=true; return noErr;
}
static OSStatus edgeIO(AudioServerPlugInDriverRef driver,AudioObjectID device,UInt32,UInt32 operation,UInt32 frames,const AudioServerPlugInIOCycleInfo* info) {
    CallbackTrace trace(4,frames);
    if(!driverOK(driver)||device!=deviceID) return kAudioHardwareBadObjectError;
    if(!info||frames>maxFrames) return kAudioHardwareIllegalOperationError;
    return operation==kAudioServerPlugInIOOperationReadInput || operation==kAudioServerPlugInIOOperationWriteMix ||
        operation==kAudioServerPlugInIOOperationThread || operation==kAudioServerPlugInIOOperationCycle ? OSStatus(noErr):OSStatus(kAudioHardwareUnsupportedOperationError);
}
static OSStatus doIO(AudioServerPlugInDriverRef driver,AudioObjectID device,AudioObjectID stream,UInt32,UInt32 operation,UInt32 frames,const AudioServerPlugInIOCycleInfo* info,void* main,void*) {
    CallbackTrace trace(operation==kAudioServerPlugInIOOperationReadInput?1:2,frames);
    if(!driverOK(driver)||device!=deviceID) return kAudioHardwareBadObjectError;
    const bool read=operation==kAudioServerPlugInIOOperationReadInput;
    if(!read && operation!=kAudioServerPlugInIOOperationWriteMix) return kAudioHardwareUnsupportedOperationError;
    if(stream!=(read?inputID:outputID)) return kAudioHardwareBadObjectError;
    if(frames>maxFrames || (frames && !main)) return kAudioHardwareIllegalOperationError;
    if(!frames) return noErr;
    if(read) std::memset(main,0,size_t(frames)*bytesPerFrame);
    if(!info) return kAudioHardwareIllegalOperationError;
    const auto& time=read?info->mInputTime:info->mOutputTime;
    uint64_t index;
    if(!(time.mFlags&kAudioTimeStampSampleTimeValid) || !sampleIndex(time.mSampleTime,index)) {
        Diagnostics::increment(storage.transport.diagnostics.invalid); return kAudioHardwareIllegalOperationError;
    }
    const auto snapshot=storage.clock.snapshot();
    if(!snapshot.valid) {
        if(!read) std::memset(main,0,size_t(frames)*bytesPerFrame);
        return noErr;
    }
    trace.sample=index;trace.epoch=snapshot.epoch;
    if(read) {
        // Partial prefix before sample zero is explicitly silent.
        const auto prefix=index<delay?std::min<uint64_t>(frames,delay-index):0;
        if(prefix<frames) storage.transport.read(snapshot.epoch,index+prefix-delay,frames-static_cast<uint32_t>(prefix),static_cast<unsigned char*>(main)+prefix*bytesPerFrame);
        if(!storage.clock.unchanged(snapshot)) std::memset(main,0,size_t(frames)*bytesPerFrame);
    } else {
        storage.transport.write(snapshot.epoch,index,frames,main);
        // HAL owns this mutable in-place mixed buffer. Our synchronous copy is
        // complete; clear the consumed extent before HAL can reuse its storage.
        // Reader storage is separate and must never be cleared by a reader.
        std::memset(main,0,size_t(frames)*bytesPerFrame);
    }
    return noErr;
}
static AudioServerPlugInDriverInterface makeInterface() {
    return {nullptr,query,retain,release,initialize,create,destroy,addClient,removeClient,configure,configure,
        hasProperty,settableProperty,propertySize,getProperty,setProperty,start,stop,timestamp,willIO,edgeIO,doIO,edgeIO};
}
struct Setup { Setup(){interface=makeInterface();} };
static Setup setup;
}
extern "C" __attribute__((visibility("default"))) void* BetweenNativeFactory(CFAllocatorRef,CFUUIDRef type) {
    if(!type||!CFEqual(type,kAudioServerPlugInTypeUUID)) return nullptr;
    between::state().references.fetch_add(1); return &between::interfacePointer;
}
