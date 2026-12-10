// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original synthetic probe.
#include <CoreAudio/CoreAudio.h>
#include <mach/mach_time.h>
#include <atomic>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <sstream>
#include <string>
#include <thread>
#include <vector>
#include <chrono>
#include <unistd.h>
#include <fcntl.h>
#include "Core.hpp"
#include "ProbeHAL.hpp"

using namespace between::probe;
static uint64_t marker(uint64_t index){uint32_t a=0x3e000000U|uint32_t(index*2654435761ULL&0x7fffff),b=0xbe000000U|uint32_t(index*2246822519ULL&0x7fffff);return uint64_t(a)|(uint64_t(b)<<32);}
struct Trace {double input=0,output=0;UInt64 inputHost=0,outputHost=0;UInt32 frames=0;};
struct Context {
    std::atomic<uint64_t> callbacks{0},frames{0},mismatches{0},zeros{0},invalid{0},maxTicks{0},firstOutput{UINT64_MAX},outputEnd{0};
    std::array<std::atomic<uint64_t>,200> histogram{};
    std::array<Trace,64> traces{};uint32_t traceCount=0;
    long double nanosPerTick=1;
};
static OSStatus callback(AudioDeviceID,const AudioTimeStamp*,const AudioBufferList* input,const AudioTimeStamp* inputTime,AudioBufferList* output,const AudioTimeStamp* outputTime,void* opaque){
    auto& c=*static_cast<Context*>(opaque);const auto began=mach_absolute_time();
    uint64_t inIndex=0,outIndex=0;const bool validInput=inputTime&&(inputTime->mFlags&kAudioTimeStampSampleTimeValid)&&between::sampleIndex(inputTime->mSampleTime,inIndex);
    const bool validOutput=outputTime&&(outputTime->mFlags&kAudioTimeStampSampleTimeValid)&&between::sampleIndex(outputTime->mSampleTime,outIndex);
    UInt32 n=0;
    if(output)for(UInt32 b=0;b<output->mNumberBuffers;++b){auto& buffer=output->mBuffers[b];if(buffer.mData)std::memset(buffer.mData,0,buffer.mDataByteSize);if(buffer.mNumberChannels!=2||buffer.mDataByteSize%8||!buffer.mData){++c.invalid;continue;}n=buffer.mDataByteSize/8;if(!validOutput||n>between::maxFrames){++c.invalid;continue;}if(c.firstOutput.load()==UINT64_MAX)c.firstOutput.store(outIndex);c.outputEnd.store(outIndex+n);for(UInt32 i=0;i<n;++i){const auto sample=marker(outIndex+i);std::memcpy(static_cast<unsigned char*>(buffer.mData)+size_t(i)*8,&sample,8);}}
    c.callbacks.fetch_add(1);
    if(input)for(UInt32 b=0;b<input->mNumberBuffers;++b){const auto& buffer=input->mBuffers[b];if(buffer.mNumberChannels!=2||buffer.mDataByteSize%8||!buffer.mData||!validInput){++c.invalid;continue;}const auto count=buffer.mDataByteSize/8;
        for(UInt32 i=0;i<count;++i){uint64_t actual;std::memcpy(&actual,static_cast<const unsigned char*>(buffer.mData)+size_t(i)*8,8);const auto source=inIndex+i>=between::delay?inIndex+i-between::delay:UINT64_MAX;const auto expected=source>=c.firstOutput.load()&&source<c.outputEnd.load()?marker(source):0;if(actual!=expected){++c.mismatches;if(actual==0)++c.zeros;}}
        c.frames.fetch_add(count);
    }
    if(c.traceCount<c.traces.size()&&inputTime&&outputTime)c.traces[c.traceCount++]={inputTime->mSampleTime,outputTime->mSampleTime,inputTime->mHostTime,outputTime->mHostTime,n};
    const auto ticks=mach_absolute_time()-began;auto old=c.maxTicks.load();if(ticks>old)c.maxTicks.compare_exchange_strong(old,ticks);
    const auto micros=static_cast<uint64_t>(ticks*c.nanosPerTick/1000.L);c.histogram[std::min<uint64_t>(micros,199)].fetch_add(1);return noErr;
}
int main(int argc,char** argv){
    if(argc<2){fprintf(stderr,"usage: NativeProbe discover|inspect|loopback --uid UID --json NEW_FILE [--require-idle --authorize-synthetic --duration seconds]\n");return 2;}
    const std::string mode=argv[1];std::string uid,path;bool requireIdle=false,authorized=false;int duration=60;
    for(int i=2;i<argc;++i){std::string flag=argv[i];if((flag=="--uid"||flag=="--json"||flag=="--duration")&&i+1<argc){const std::string value=argv[++i];if(flag=="--uid")uid=value;else if(flag=="--json")path=value;else duration=atoi(value.c_str());}else if(flag=="--require-idle")requireIdle=true;else if(flag=="--authorize-synthetic")authorized=true;else return 2;}
    if(uid!="audio.between.virtual-microphone.native.v1"||path.empty()||std::ifstream(path).good()||duration<1||duration>28800||(mode!="discover"&&mode!="inspect"&&mode!="loopback")){fprintf(stderr,"explicit native UID/new report path/valid mode required; no fallback\n");return 2;}
    std::vector<AudioObjectID> devices;AudioDeviceID device=0;bool enumeration=ids(kAudioObjectSystemObject,kAudioHardwarePropertyDevices,devices);
    if(enumeration)for(auto id:devices)if(string(id,kAudioDevicePropertyDeviceUID)==uid){if(device){fprintf(stderr,"duplicate UID\n");return 1;}device=id;}
    std::ostringstream report;report<<"{\"uid\":\""<<uid<<"\",\"mode\":\""<<mode<<"\",\"deviceID\":"<<device<<",\"enumerationComplete\":"<<(enumeration?"true":"false");
    int exitCode=0;
    if(!device){report<<",\"status\":\"BLOCKED\",\"blocker\":\"exact native driver not installed or visible; no fallback\"";exitCode=3;}
    else {
        UInt32 ins=0,outs=0,transport=0,quantum=0,inLatency=0,outLatency=0,safety=0;Float64 rate=0;
        const bool caps=channels(device,kAudioObjectPropertyScopeInput,ins)&&channels(device,kAudioObjectPropertyScopeOutput,outs)&&get(device,kAudioDevicePropertyTransportType,transport)&&get(device,kAudioDevicePropertyNominalSampleRate,rate)&&get(device,kAudioDevicePropertyBufferFrameSize,quantum)&&get(device,kAudioDevicePropertyLatency,inLatency,kAudioObjectPropertyScopeInput)&&get(device,kAudioDevicePropertyLatency,outLatency,kAudioObjectPropertyScopeOutput)&&get(device,kAudioDevicePropertySafetyOffset,safety,kAudioObjectPropertyScopeInput);
        std::string reason;const bool safe=idle(device,reason);
        report<<",\"inputChannels\":"<<ins<<",\"outputChannels\":"<<outs<<",\"sampleRate\":"<<rate<<",\"quantum\":"<<quantum<<",\"inputLatencyFrames\":"<<inLatency<<",\"outputLatencyFrames\":"<<outLatency<<",\"inputSafetyFrames\":"<<safety<<",\"idle\":"<<(safe?"true":"false")<<",\"idleReason\":\""<<reason<<"\"";
        if(!caps||ins!=2||outs!=2||transport!=kAudioDeviceTransportTypeVirtual||rate!=48000||quantum==0||quantum>between::maxFrames||!formats(device,kAudioObjectPropertyScopeInput)||!formats(device,kAudioObjectPropertyScopeOutput)){report<<",\"status\":\"FAIL\",\"blocker\":\"native public HAL capabilities mismatch\"";exitCode=1;}
        else if(mode!="loopback")report<<",\"status\":\"PASS\"";
        else if(!requireIdle||!authorized||!safe){report<<",\"status\":\"BLOCKED\",\"blocker\":\"explicit synthetic authorization and known idle bus required\"";exitCode=3;}
        else {
            Context context;mach_timebase_info_data_t tb{};mach_timebase_info(&tb);context.nanosPerTick=static_cast<long double>(tb.numer)/tb.denom;
            AudioDeviceIOProcID proc=nullptr;OSStatus status=AudioDeviceCreateIOProcID(device,callback,&context,&proc);
            if(status==0&&!idle(device,reason))status=kAudioHardwareIllegalOperationError; // repeat immediately before first write
            if(status==0)status=AudioDeviceStart(device,proc);
            const auto began=std::chrono::steady_clock::now();bool intruder=false;
            if(status==0)for(int second=0;second<duration;++second){std::this_thread::sleep_for(std::chrono::seconds(1));if(!idle(device,reason,true)){intruder=true;break;}}
            if(proc){AudioDeviceStop(device,proc);AudioDeviceDestroyIOProcID(device,proc);}
            const auto elapsed=std::chrono::duration<double>(std::chrono::steady_clock::now()-began).count();
            const bool pass=status==0&&!intruder&&context.callbacks>0&&context.frames>0&&context.mismatches==0&&context.invalid==0;
            report<<",\"warmupFramesExcluded\":0,\"status\":\""<<(pass?"PASS":"FAIL")<<"\",\"osStatus\":"<<status<<",\"otherConsumerDetected\":"<<(intruder?"true":"false")<<",\"durationSeconds\":"<<elapsed<<",\"callbacks\":"<<context.callbacks<<",\"frames\":"<<context.frames<<",\"mismatches\":"<<context.mismatches<<",\"missingZeroFrames\":"<<context.zeros<<",\"invalidBuffers\":"<<context.invalid<<",\"maxCallbackMicroseconds\":"<<double(context.maxTicks*context.nanosPerTick/1000.L)<<",\"callbackHistogramMicroseconds\":[";
            for(size_t i=0;i<context.histogram.size();++i){if(i)report<<',';report<<context.histogram[i];}report<<"],\"trace\":[";
            for(uint32_t i=0;i<context.traceCount;++i){if(i)report<<',';const auto& t=context.traces[i];report<<"{\"inputSample\":"<<t.input<<",\"outputSample\":"<<t.output<<",\"inputHost\":"<<t.inputHost<<",\"outputHost\":"<<t.outputHost<<",\"frames\":"<<t.frames<<'}';}report<<']';
            if(!pass)exitCode=1;
        }
    }
    report<<"}\n";const auto data=report.str();const int fd=open(path.c_str(),O_WRONLY|O_CREAT|O_EXCL,0600);if(fd<0)return 1;const auto written=write(fd,data.data(),data.size());close(fd);if(written!=static_cast<ssize_t>(data.size()))return 1;printf("%s",data.c_str());return exitCode;
}
