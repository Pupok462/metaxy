// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original control-thread HAL helpers.
#pragma once
#include "ProbeSupport.hpp"
#include <CoreFoundation/CoreFoundation.h>
#include <algorithm>
#include <string>
#include <unistd.h>
namespace between::probe {
inline AudioObjectPropertyAddress address(AudioObjectPropertySelector s,AudioObjectPropertyScope scope=kAudioObjectPropertyScopeGlobal){return {s,scope,0};}
template<class T> inline bool get(AudioObjectID id,AudioObjectPropertySelector selector,T& value,AudioObjectPropertyScope scope=kAudioObjectPropertyScopeGlobal){auto a=address(selector,scope);UInt32 size=sizeof(value);return AudioObjectGetPropertyData(id,&a,0,nullptr,&size,&value)==0&&size==sizeof(value);}
inline bool ids(AudioObjectID id,AudioObjectPropertySelector selector,std::vector<AudioObjectID>& result,AudioObjectPropertyScope scope=kAudioObjectPropertyScopeGlobal){return between::probe::ids(id,selector,scope,result);}
inline std::string string(AudioObjectID id,AudioObjectPropertySelector selector){CFStringRef value=nullptr;if(!get(id,selector,value)||!value)return {};char bytes[1024];const bool ok=CFStringGetCString(value,bytes,sizeof(bytes),kCFStringEncodingUTF8);CFRelease(value);return ok?bytes:"";}
inline bool channels(AudioObjectID id,AudioObjectPropertyScope scope,UInt32& count){auto a=address(kAudioDevicePropertyStreamConfiguration,scope);UInt32 size=0;if(AudioObjectGetPropertyDataSize(id,&a,0,nullptr,&size)!=0||size<offsetof(AudioBufferList,mBuffers)||size>65536)return false;std::vector<unsigned char> memory(size);if(AudioObjectGetPropertyData(id,&a,0,nullptr,&size,memory.data())!=0)return false;auto* list=reinterpret_cast<AudioBufferList*>(memory.data());if(list->mNumberBuffers>(size - offsetof(AudioBufferList,mBuffers))/sizeof(AudioBuffer))return false;count=0;for(UInt32 i=0;i<list->mNumberBuffers;++i)count+=list->mBuffers[i].mNumberChannels;return true;}
inline bool formats(AudioObjectID device, AudioObjectPropertyScope scope) {
    std::vector<AudioObjectID> streams;
    if(!ids(device,kAudioDevicePropertyStreams,streams,scope)||streams.size()!=1)return false;
    for(auto selector:{kAudioStreamPropertyVirtualFormat,kAudioStreamPropertyPhysicalFormat}) {
        AudioStreamBasicDescription f{};
        if(!get(streams[0],selector,f)||f.mSampleRate!=48000||f.mFormatID!=kAudioFormatLinearPCM||
           f.mFormatFlags!=kAudioFormatFlagsNativeFloatPacked||f.mBytesPerPacket!=8||f.mFramesPerPacket!=1||
           f.mBytesPerFrame!=8||f.mChannelsPerFrame!=2||f.mBitsPerChannel!=32)return false;
    }
    return true;
}
inline bool idle(AudioObjectID device,std::string& reason,bool selfAllowed=false,const std::vector<pid_t>& ownedPIDs={}){
    UInt32 running=0;if(!get(device,kAudioDevicePropertyDeviceIsRunningSomewhere,running)){reason="unknown device running state";return false;}
    if(running&&!selfAllowed){reason="device running";return false;}
    std::vector<AudioObjectID> processes;if(!ids(kAudioObjectSystemObject,kAudioHardwarePropertyProcessObjectList,processes)){reason="process list unavailable";return false;}
    for(auto process:processes){std::vector<AudioObjectID> inputs,outputs;UInt32 input=0,output=0;pid_t pid=0;
        if(!get(process,kAudioProcessPropertyPID,pid)||!get(process,kAudioProcessPropertyIsRunningInput,input)||!get(process,kAudioProcessPropertyIsRunningOutput,output)||!ids(process,kAudioProcessPropertyDevices,inputs,kAudioObjectPropertyScopeInput)||!ids(process,kAudioProcessPropertyDevices,outputs,kAudioObjectPropertyScopeOutput)){reason="consumer visibility incomplete";return false;}
        if((input&&inputs.empty())||(output&&outputs.empty())){reason="active process device list inconsistent";return false;}
        const bool uses=(input&&std::find(inputs.begin(),inputs.end(),device)!=inputs.end())||(output&&std::find(outputs.begin(),outputs.end(),device)!=outputs.end());
        if(uses&&!(selfAllowed&&(pid==getpid()||std::find(ownedPIDs.begin(),ownedPIDs.end(),pid)!=ownedPIDs.end()))){reason="other active consumer";return false;}
    }
    reason="idle and process visibility complete";return true;
}
}
