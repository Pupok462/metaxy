// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original control-thread HAL helpers.
#pragma once
#include "ProbeSupport.hpp"
#include <CoreFoundation/CoreFoundation.h>
#include <algorithm>
#include <sstream>
#include <iomanip>
#include <cstdio>
#include <mach/mach_time.h>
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

// QA-only control-path evidence. No IOProc calls this function. The original
// decision and reason have already been made; this snapshot cannot permit I/O.
inline bool rejectEvidence(const std::string& reason,AudioObjectID target,bool selfAllowed,const std::vector<pid_t>& ownedPIDs,AudioObjectID rejectedObject=0,pid_t observedPID=0){
    std::ostringstream s;s<<"GUARD_REJECT {\"hostTicks\":"<<mach_absolute_time()<<",\"reason\":"<<std::quoted(reason)<<",\"selfPID\":"<<getpid()<<",\"target\":"<<target<<",\"selfAllowed\":"<<(selfAllowed?"true":"false")<<",\"rejectedObject\":"<<rejectedObject<<",\"observedPIDAtDecision\":"<<observedPID<<",\"ownedPIDs\":[";
    for(unsigned i=0;i<ownedPIDs.size();++i){if(i)s<<',';s<<ownedPIDs[i];}s<<"],\"devices\":[";
    std::vector<AudioObjectID> deviceList,processList;const bool devicesKnown=ids(kAudioObjectSystemObject,kAudioHardwarePropertyDevices,deviceList),processesKnown=ids(kAudioObjectSystemObject,kAudioHardwarePropertyProcessObjectList,processList);
    for(unsigned i=0;i<deviceList.size();++i){if(i)s<<',';UInt32 running=0;const bool known=get(deviceList[i],kAudioDevicePropertyDeviceIsRunningSomewhere,running);s<<"{\"id\":"<<deviceList[i]<<",\"runningKnown\":"<<(known?"true":"false")<<",\"running\":"<<running<<'}';}s<<"],\"devicesKnown\":"<<(devicesKnown?"true":"false")<<",\"processesKnown\":"<<(processesKnown?"true":"false")<<",\"processes\":[";
    for(unsigned i=0;i<processList.size();++i){if(i)s<<',';const auto p=processList[i];pid_t pid=0;UInt32 input=0,output=0;std::vector<AudioObjectID> ins,outs;
        const bool pk=get(p,kAudioProcessPropertyPID,pid),ik=get(p,kAudioProcessPropertyIsRunningInput,input),ok=get(p,kAudioProcessPropertyIsRunningOutput,output),idk=ids(p,kAudioProcessPropertyDevices,ins,kAudioObjectPropertyScopeInput),odk=ids(p,kAudioProcessPropertyDevices,outs,kAudioObjectPropertyScopeOutput);
        s<<"{\"id\":"<<p<<",\"pid\":"<<pid<<",\"pidKnown\":"<<(pk?"true":"false")<<",\"input\":"<<input<<",\"inputKnown\":"<<(ik?"true":"false")<<",\"output\":"<<output<<",\"outputKnown\":"<<(ok?"true":"false")<<",\"inputDevicesKnown\":"<<(idk?"true":"false")<<",\"outputDevicesKnown\":"<<(odk?"true":"false")<<",\"inputDevices\":[";
        for(unsigned j=0;j<ins.size();++j){if(j)s<<',';s<<ins[j];}s<<"],\"outputDevices\":[";for(unsigned j=0;j<outs.size();++j){if(j)s<<',';s<<outs[j];}s<<"]}";
    }s<<"]}";fprintf(stderr,"%s\n",s.str().c_str());fflush(stderr);return false;
}

struct IdleWork { unsigned logicalQueries=0, dataQueries=0; std::vector<pid_t> foreignPIDs; std::vector<unsigned> foreignDeviceCounts; unsigned selfCount=0,selfDeviceLists=0; };
inline bool idle(AudioObjectID device,std::string& reason,bool selfAllowed=false,const std::vector<pid_t>& ownedPIDs={},IdleWork* work=nullptr){
    if(work)*work=IdleWork{};
    UInt32 running=0;if(!get(device,kAudioDevicePropertyDeviceIsRunningSomewhere,running)){reason="unknown device running state";return rejectEvidence(reason,device,selfAllowed,ownedPIDs);}
    if(running&&!selfAllowed){reason="device running";return rejectEvidence(reason,device,selfAllowed,ownedPIDs);}
    std::vector<AudioObjectID> processes;if(!ids(kAudioObjectSystemObject,kAudioHardwarePropertyProcessObjectList,processes)){reason="process list unavailable";return rejectEvidence(reason,device,selfAllowed,ownedPIDs);}
    if(work){work->logicalQueries=2;work->dataQueries=2+(processes.empty()?0:1);}
    for(auto process:processes){std::vector<AudioObjectID> inputs,outputs;UInt32 input=0,output=0;pid_t pid=0;
        if(!get(process,kAudioProcessPropertyPID,pid)||!get(process,kAudioProcessPropertyIsRunningInput,input)||!get(process,kAudioProcessPropertyIsRunningOutput,output)||!ids(process,kAudioProcessPropertyDevices,inputs,kAudioObjectPropertyScopeInput)||!ids(process,kAudioProcessPropertyDevices,outputs,kAudioObjectPropertyScopeOutput)){reason="consumer visibility incomplete";return rejectEvidence(reason,device,selfAllowed,ownedPIDs,process,pid);}
        if(work){work->logicalQueries+=5;work->dataQueries+=5+!inputs.empty()+!outputs.empty();if(pid==getpid()){++work->selfCount;work->selfDeviceLists+=!inputs.empty()+!outputs.empty();}else{work->foreignPIDs.push_back(pid);work->foreignDeviceCounts.push_back(unsigned(!inputs.empty())+unsigned(!outputs.empty()));}}
        if((input&&inputs.empty())||(output&&outputs.empty())){reason="active process device list inconsistent";return rejectEvidence(reason,device,selfAllowed,ownedPIDs,process,pid);}
        const bool uses=(input&&std::find(inputs.begin(),inputs.end(),device)!=inputs.end())||(output&&std::find(outputs.begin(),outputs.end(),device)!=outputs.end());
        if(uses&&!(selfAllowed&&(pid==getpid()||std::find(ownedPIDs.begin(),ownedPIDs.end(),pid)!=ownedPIDs.end()))){reason="other active consumer";return rejectEvidence(reason,device,selfAllowed,ownedPIDs,process,pid);}
    }
    reason="idle and process visibility complete";return true;
}
}
