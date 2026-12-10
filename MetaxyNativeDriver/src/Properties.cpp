// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original code; see PROVENANCE.md.
#include "Plugin.hpp"
#include <algorithm>
#include <dlfcn.h>
#include <string>
#ifndef BETWEEN_NATIVE_SOURCE_SHA256
#define BETWEEN_NATIVE_SOURCE_SHA256 "unmanifested"
#endif

namespace between {
enum class Kind { missing, bytes, string, icon, telemetry, numberRef };
static constexpr UInt32 telemetryEnable='bten',telemetryReport='btrp';
struct Value {
    Kind kind=Kind::missing;
    UInt32 size=0;
    alignas(8) unsigned char data[256]{};
    const char* text=nullptr;
    bool writable=false, list=false;
    template<class T> void put(const T& value) {kind=Kind::bytes;size=sizeof(T);std::memcpy(data,&value,size);}
    void number(UInt32 x) {put(x);}
    void string(const char* x) {kind=Kind::string;size=sizeof(CFStringRef);text=x;}
    void ids(const AudioObjectID* ids,UInt32 count) {kind=Kind::bytes;size=count*sizeof(AudioObjectID);list=true;if(size)std::memcpy(data,ids,size);}
};
static AudioClassID objectClass(AudioObjectID id) {
    if(id==kAudioObjectPlugInObject) return kAudioPlugInClassID;
    if(id==deviceID) return kAudioDeviceClassID;
    return kAudioStreamClassID;
}
static Value describe(AudioObjectID object,const AudioObjectPropertyAddress& a,UInt32 qualifierSize,const void* qualifier) {
    Value value;
    if(!knownObject(object)||a.mElement!=kAudioObjectPropertyElementMain) return value;
    const bool global=a.mScope==kAudioObjectPropertyScopeGlobal;
    const bool input=a.mScope==kAudioObjectPropertyScopeInput,output=a.mScope==kAudioObjectPropertyScopeOutput;
    if(!global && !(object==deviceID&&(input||output))) return value;
    const AudioObjectID ownedDevice[]{deviceID},ownedStreams[]{inputID,outputID};
    if(global) switch(a.mSelector) {
        case kAudioObjectPropertyBaseClass: value.number(kAudioObjectClassID);return value;
        case kAudioObjectPropertyClass: value.number(objectClass(object));return value;
        case kAudioObjectPropertyOwner: value.number(object==kAudioObjectPlugInObject?kAudioObjectUnknown:object==deviceID?kAudioObjectPlugInObject:deviceID);return value;
        case kAudioObjectPropertyName: value.string(object==inputID?"Metaxy Input":object==outputID?"Metaxy Output":"Metaxy");return value;
        case kAudioObjectPropertyManufacturer: value.string("Metaxy");return value;
        case kAudioObjectPropertyOwnedObjects: {
            AudioObjectID ids[2]{}; UInt32 count=0;
            const auto* candidates=object==kAudioObjectPlugInObject?ownedDevice:ownedStreams;
            const UInt32 total=object==kAudioObjectPlugInObject?1:object==deviceID?2:0;
            const auto* classes=static_cast<const unsigned char*>(qualifier);
            for(UInt32 i=0;i<total;++i) {
                bool match=qualifierSize==0;
                for(UInt32 j=0;j<qualifierSize/sizeof(AudioClassID);++j) {
                    AudioClassID klass;std::memcpy(&klass,classes+j*sizeof(klass),sizeof(klass));
                    match|=klass==kAudioObjectClassID||klass==objectClass(candidates[i]);
                }
                if(match) ids[count++]=candidates[i];
            }
            value.ids(ids,count);return value;
        }
    }
    if(object==kAudioObjectPlugInObject && global) switch(a.mSelector) {
        case kAudioPlugInPropertyBundleID: value.string(bundleID);break;
        case kAudioPlugInPropertyDeviceList: value.ids(ownedDevice,1);break;
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            AudioObjectID id=kAudioObjectUnknown;
            if(qualifierSize==sizeof(CFStringRef)&&qualifier) {
                CFStringRef requested;std::memcpy(&requested,qualifier,sizeof(requested));
                if(requested&&CFGetTypeID(requested)==CFStringGetTypeID()&&CFEqual(requested,CFSTR("audio.between.virtual-microphone.native.v1"))) id=deviceID;
            }
            value.number(id);break;
        }
        case kAudioPlugInPropertyResourceBundle: value.string("");break;
    }
    if(object==deviceID) {
        if(global) switch(a.mSelector) {
            case kAudioObjectPropertyCustomPropertyInfoList: {
                const AudioServerPlugInCustomPropertyInfo info[]{
                    {telemetryEnable,kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,kAudioServerPlugInCustomPropertyDataTypeNone},
                    {telemetryReport,kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,kAudioServerPlugInCustomPropertyDataTypeNone}};
                value.kind=Kind::bytes;value.size=sizeof(info);std::memcpy(value.data,info,sizeof(info));break;
            }
            case telemetryEnable: value.kind=Kind::numberRef;value.size=sizeof(CFNumberRef);value.writable=true;break;
            case telemetryReport: value.kind=Kind::telemetry;value.size=sizeof(CFDictionaryRef);break;
            case kAudioDevicePropertyDeviceUID: value.string(uid);break;
            case kAudioDevicePropertyModelUID: value.string("audio.between.virtual-microphone.native.model.v1");break;
            case kAudioDevicePropertyTransportType: value.number(kAudioDeviceTransportTypeVirtual);break;
            case kAudioDevicePropertyClockDomain: value.number(0);break;
            case kAudioDevicePropertyDeviceIsAlive: value.number(1);break;
            case kAudioDevicePropertyDeviceIsRunning: value.number(state().running.load());break;
            case kAudioDevicePropertyIsHidden: value.number(0);break;
            case kAudioDevicePropertyClockIsStable: value.number(1);break;
            case kAudioDevicePropertyClockAlgorithm: value.number(kAudioDeviceClockAlgorithmRaw);break;
            case kAudioDevicePropertyZeroTimeStampPeriod: value.number(period);break;
            case kAudioDevicePropertyNominalSampleRate: value.put(Float64(rate));value.writable=true;break;
            case kAudioDevicePropertyAvailableNominalSampleRates: value.put(AudioValueRange{rate,rate});break;
            case kAudioObjectPropertyControlList: value.ids(nullptr,0);break;
            case kAudioDevicePropertyRelatedDevices: value.ids(ownedDevice,1);break;
            case kAudioDevicePropertyIcon: value.kind=Kind::icon;value.size=sizeof(CFURLRef);break;
        }
        if(a.mSelector==kAudioDevicePropertyStreams) {
            if(global) value.ids(ownedStreams,2);
            else {const AudioObjectID stream=input?inputID:outputID;value.ids(&stream,1);}
        }
        if(input||output) switch(a.mSelector) {
            case kAudioDevicePropertyLatency: value.number(input?delay:0);break;
            case kAudioDevicePropertySafetyOffset: value.number(0);break;
            case kAudioDevicePropertyDeviceCanBeDefaultDevice: value.number(1);break;
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: value.number(0);break;
            case kAudioDevicePropertyPreferredChannelsForStereo: {const UInt32 channels[]{1,2};value.kind=Kind::bytes;value.size=sizeof(channels);std::memcpy(value.data,channels,sizeof(channels));break;}
        }
    }
    if((object==inputID||object==outputID)&&global) switch(a.mSelector) {
        case kAudioStreamPropertyIsActive: value.number(1);value.writable=true;break;
        case kAudioStreamPropertyDirection: value.number(object==inputID?1:0);break;
        case kAudioStreamPropertyTerminalType: value.number(kAudioStreamTerminalTypeLine);break;
        case kAudioStreamPropertyStartingChannel: value.number(1);break;
        case kAudioStreamPropertyLatency: value.number(0);break;
        case kAudioStreamPropertyVirtualFormat: case kAudioStreamPropertyPhysicalFormat: value.put(format());value.writable=true;break;
        case kAudioStreamPropertyAvailableVirtualFormats: case kAudioStreamPropertyAvailablePhysicalFormats: value.put(AudioStreamRangedDescription{format(),{rate,rate}});break;
    }
    return value;
}
static bool validQualifier(UInt32 size,const void* data,const AudioObjectPropertyAddress* a) {
    if(size&&!data) return false;
    if(!a) return false;
    if(a->mSelector==kAudioObjectPropertyOwnedObjects) return size%sizeof(AudioClassID)==0 && size<=256;
    if(a->mSelector==kAudioPlugInPropertyTranslateUIDToDevice) return size==sizeof(CFStringRef)&&data;
    return size==0;
}
Boolean hasProperty(AudioServerPlugInDriverRef driver,AudioObjectID object,pid_t,const AudioObjectPropertyAddress* a) {
    return driverOK(driver) && a && describe(object,*a,0,nullptr).kind!=Kind::missing;
}
OSStatus settableProperty(AudioServerPlugInDriverRef driver,AudioObjectID object,pid_t,const AudioObjectPropertyAddress* a,Boolean* out) {
    if(!driverOK(driver)||!knownObject(object)) return kAudioHardwareBadObjectError;
    if(!a||!out) return kAudioHardwareIllegalOperationError;
    const auto v=describe(object,*a,0,nullptr);
    if(v.kind==Kind::missing) return kAudioHardwareUnknownPropertyError;
    *out=v.writable;return noErr;
}
OSStatus propertySize(AudioServerPlugInDriverRef driver,AudioObjectID object,pid_t,const AudioObjectPropertyAddress* a,UInt32 qs,const void* q,UInt32* out) {
    if(!driverOK(driver)||!knownObject(object)) return kAudioHardwareBadObjectError;
    if(!out||!validQualifier(qs,q,a)) return kAudioHardwareIllegalOperationError;
    const auto v=describe(object,*a,qs,q);
    if(v.kind==Kind::missing) return kAudioHardwareUnknownPropertyError;
    *out=v.size;return noErr;
}
static void field(CFMutableDictionaryRef dictionary,CFStringRef key,uint64_t value) {
    const int64_t integer=static_cast<int64_t>(value);
    auto number=CFNumberCreate(kCFAllocatorDefault,kCFNumberSInt64Type,&integer);
    CFDictionarySetValue(dictionary,key,number);CFRelease(number);
}
static CFDictionaryRef telemetrySnapshot() {
    auto dictionary=CFDictionaryCreateMutable(kCFAllocatorDefault,0,&kCFTypeDictionaryKeyCallBacks,&kCFTypeDictionaryValueCallBacks);
    const auto& telemetry=state().telemetry;
    CFDictionarySetValue(dictionary,CFSTR("sourceManifestSha256"),CFSTR(BETWEEN_NATIVE_SOURCE_SHA256));
    field(dictionary,CFSTR("schemaVersion"),2);field(dictionary,CFSTR("enabled"),telemetry.enabled.load());
    field(dictionary,CFSTR("count"),telemetry.count());field(dictionary,CFSTR("maximumUpperBoundTicks"),telemetry.maximum());field(dictionary,CFSTR("lostTraceEvents"),telemetry.lost());
    mach_timebase_info_data_t tb{};mach_timebase_info(&tb);field(dictionary,CFSTR("timebaseNumer"),tb.numer);field(dictionary,CFSTR("timebaseDenom"),tb.denom);
    field(dictionary,CFSTR("histogramBinTicks"),128);
    CFDictionarySetValue(dictionary,CFSTR("timingBoundary"),CFSTR("whole functional RT callback entry/exit; optional metadata publication after exit timestamp excluded"));
    auto histogram=CFArrayCreateMutable(kCFAllocatorDefault,0,&kCFTypeArrayCallBacks);
    for(uint32_t i=0;i<Telemetry::histogramSize;++i){const int64_t count=static_cast<int64_t>(telemetry.bin(i));auto n=CFNumberCreate(kCFAllocatorDefault,kCFNumberSInt64Type,&count);CFArrayAppendValue(histogram,n);CFRelease(n);}
    CFDictionarySetValue(dictionary,CFSTR("histogram"),histogram);CFRelease(histogram);
    auto events=CFArrayCreateMutable(kCFAllocatorDefault,0,&kCFTypeArrayCallBacks);
    for(uint32_t i=0;i<Telemetry::eventCapacity;++i){Telemetry::Event event;if(!telemetry.event(i,event))continue;
        auto item=CFDictionaryCreateMutable(kCFAllocatorDefault,0,&kCFTypeDictionaryKeyCallBacks,&kCFTypeDictionaryValueCallBacks);
        field(item,CFSTR("ordinal"),event.ordinal);field(item,CFSTR("beginTicks"),event.begin);field(item,CFSTR("endTicks"),event.end);
        field(item,CFSTR("sample"),event.sample);field(item,CFSTR("epoch"),event.epoch);field(item,CFSTR("operation"),event.operation);field(item,CFSTR("frames"),event.frames);
        CFArrayAppendValue(events,item);CFRelease(item);
    }
    CFDictionarySetValue(dictionary,CFSTR("events"),events);CFRelease(events);return dictionary;
}
OSStatus getProperty(AudioServerPlugInDriverRef driver,AudioObjectID object,pid_t pid,const AudioObjectPropertyAddress* a,UInt32 qs,const void* q,UInt32 size,UInt32* used,void* out) {
    UInt32 required=0;auto error=propertySize(driver,object,pid,a,qs,q,&required);
    if(error) return error;
    if(!used || (size&&!out)) return kAudioHardwareIllegalOperationError;
    *used=0;const auto v=describe(object,*a,qs,q);
    if(!v.list&&size<required) return kAudioHardwareBadPropertySizeError;
    if(v.kind==Kind::numberRef) {
        const int32_t enabled=state().telemetry.enabled.load();auto result=CFNumberCreate(kCFAllocatorDefault,kCFNumberSInt32Type,&enabled);
        if(!result)return kAudioHardwareUnspecifiedError;std::memcpy(out,&result,sizeof(result));
    } else if(v.kind==Kind::telemetry) {
        auto result=telemetrySnapshot();if(!result)return kAudioHardwareUnspecifiedError;std::memcpy(out,&result,sizeof(result));
    } else if(v.kind==Kind::string) {
        CFStringRef result=CFStringCreateWithCString(kCFAllocatorDefault,v.text,kCFStringEncodingUTF8);
        if(!result) return kAudioHardwareUnspecifiedError;
        std::memcpy(out,&result,sizeof(result));
    } else if(v.kind==Kind::icon) {
        Dl_info location{};
        if(!dladdr(reinterpret_cast<void*>(&getProperty),&location)||!location.dli_fname) return kAudioHardwareUnspecifiedError;
        const std::string binary(location.dli_fname);
        const auto contents=binary.rfind("/MacOS/");
        if(contents==std::string::npos) return kAudioHardwareUnspecifiedError;
        const auto path=binary.substr(0,contents)+"/Resources/Metaxy.icns";
        CFURLRef result=CFURLCreateFromFileSystemRepresentation(kCFAllocatorDefault,reinterpret_cast<const UInt8*>(path.data()),path.size(),false);
        if(!result) return kAudioHardwareUnspecifiedError;
        std::memcpy(out,&result,sizeof(result));
    } else {
        required=v.list?std::min(required,UInt32(size/sizeof(AudioObjectID)*sizeof(AudioObjectID))):required;
        if(required) std::memcpy(out,v.data,required);
    }
    *used=required;return noErr;
}
OSStatus setProperty(AudioServerPlugInDriverRef driver,AudioObjectID object,pid_t,const AudioObjectPropertyAddress* a,UInt32 qs,const void* q,UInt32 size,const void* data) {
    if(!driverOK(driver)||!knownObject(object)) return kAudioHardwareBadObjectError;
    if(!a||!validQualifier(qs,q,a)||!data) return kAudioHardwareIllegalOperationError;
    const auto v=describe(object,*a,qs,q);
    if(v.kind==Kind::missing) return kAudioHardwareUnknownPropertyError;
    if(!v.writable) return kAudioHardwareUnsupportedOperationError;
    if(size!=v.size) return kAudioHardwareBadPropertySizeError;
    if(a->mSelector==telemetryEnable) {
        CFNumberRef number=nullptr;std::memcpy(&number,data,sizeof(number));int32_t enabled=-1;
        if(!number||CFGetTypeID(number)!=CFNumberGetTypeID()||!CFNumberGetValue(number,kCFNumberSInt32Type,&enabled)||enabled<0||enabled>1)return kAudioHardwareIllegalOperationError;
        std::lock_guard lock(state().control);
        if(state().started)return kAudioHardwareIllegalOperationError;
        state().telemetry.enabled.store(0);if(enabled)state().telemetry.reset();state().telemetry.enabled.store(enabled);return noErr;
    }
    if(a->mSelector==kAudioDevicePropertyNominalSampleRate) {Float64 rateValue;std::memcpy(&rateValue,data,size);return rateValue==rate?OSStatus(noErr):OSStatus(kAudioDeviceUnsupportedFormatError);}
    if(a->mSelector==kAudioStreamPropertyIsActive) {UInt32 active;std::memcpy(&active,data,size);return active==1?OSStatus(noErr):OSStatus(kAudioHardwareIllegalOperationError);}
    AudioStreamBasicDescription f;std::memcpy(&f,data,sizeof(f));return validFormat(f)?OSStatus(noErr):OSStatus(kAudioDeviceUnsupportedFormatError);
}
}
