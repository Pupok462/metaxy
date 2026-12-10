// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original native synthetic QA.
#include "Core.hpp"
#include "ProbeHAL.hpp"
#include <csignal>
#include <mach/mach_time.h>
#include <array>
#include <atomic>
#include <bit>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <sstream>
#include <thread>
#include <fcntl.h>
using namespace between::probe;
namespace {
constexpr uint64_t unset=UINT64_MAX;
struct Interval {
    std::atomic<uint64_t> first{unset},end{0};unsigned generation=0,epoch=0;
    // Exact frame tags distinguish real writes from host-skipped callbacks.
    // Each segment owns its tags, including across epoch resets.
    std::array<std::atomic<uint64_t>,between::capacity> written{};
};
struct Writer {std::array<Interval,4> intervals;unsigned next=0;};
struct Oracle {
    std::array<Writer,2> writers;
    unsigned epoch=0; // changed only while every IOProc is stopped
    static std::array<float,2> signal(unsigned writer,unsigned generation,uint64_t index) {
        // Integer multiples of 2^-20: two writers sum exactly in Float32.
        const auto left=1+((index*2654435761ULL+(writer+1)*17+generation*101)&32767);
        const auto right=1+((index*2246822519ULL+(writer+1)*31+generation*103)&32767);
        return {float(left)/1048576.f,-float(right)/1048576.f};
    }
    std::array<float,2> expected(uint64_t index) const {
        std::array<float,2> result{};
        for(unsigned w=0;w<writers.size();++w)for(const auto& segment:writers[w].intervals) {
            const auto first=segment.first.load(),end=segment.end.load();
            if(index>=first&&index<end&&segment.epoch==epoch&&segment.written[index%between::capacity].load()==index+1) {const auto value=signal(w,segment.generation,index);result[0]+=value[0];result[1]+=value[1];}
        }
        return result;
    }
};
struct Failure {uint64_t sample=0,expected=0,actual=0;};
struct Trace {double sample=0;uint64_t host=0;UInt32 frames=0;};
struct Gap {uint64_t priorSample=0,nextSample=0,priorHost=0,nextHost=0;UInt32 priorFrames=0;};
struct Client {
    Oracle* oracle=nullptr;int writer=-1;unsigned label=0;Interval* segment=nullptr;
    AudioObjectID device=0;AudioDeviceIOProcID proc=nullptr;bool active=false,usageVerified=false;
    std::atomic<uint64_t> callbacks{0},frames{0},mismatches{0},invalid{0},gaps{0},zeroFrames{0},maxTicks{0},slopeErrorNS{0},disabledNonNullCallbacks{0};
    std::array<std::atomic<uint64_t>,256> histogram{};
    std::array<Failure,16> failures{};unsigned failureCount=0;
    std::array<Trace,64> trace{};unsigned traceCount=0;
    std::array<Gap,16> gapTrace{};unsigned gapTraceCount=0;
    uint64_t priorSample=unset,priorHost=0;UInt32 priorFrames=0;long double nanosPerTick=1;
    UInt32 disabledBuffers=0,disabledBytes=0;bool disabledData=false;
    static void maximum(std::atomic<uint64_t>& value,uint64_t next) {auto old=value.load();while(next>old&&!value.compare_exchange_weak(old,next)) {}}
    static OSStatus io(AudioDeviceID,const AudioTimeStamp*,const AudioBufferList* input,const AudioTimeStamp* inputTime,AudioBufferList* output,const AudioTimeStamp* outputTime,void* opaque) {
        auto& c=*static_cast<Client*>(opaque);const auto began=mach_absolute_time();
        const auto* time=c.writer<0?inputTime:outputTime;uint64_t index=0;
        const bool valid=time&&(time->mFlags&kAudioTimeStampSampleTimeValid)&&(time->mFlags&kAudioTimeStampHostTimeValid)&&between::sampleIndex(time->mSampleTime,index);
        const auto* buffers=c.writer<0?input:output;
        if(!valid||!buffers||buffers->mNumberBuffers!=1) {++c.invalid;return noErr;}
        const auto& buffer=buffers->mBuffers[0];
        if(!buffer.mData||buffer.mNumberChannels!=2||buffer.mDataByteSize%8||buffer.mDataByteSize/8>between::maxFrames) {++c.invalid;return noErr;}
        const auto n=buffer.mDataByteSize/8;
        if(!n) {++c.invalid;return noErr;}
        // Never touch the disabled direction. HAL stream usage is set and read
        // back before/after start. macOS 26.6.1 supplies nonnull buffers despite
        // the SDK's NULL promise; retain that observation separately. The PCM
        // oracle still checks every frame, including whether readers overwrite.
        const auto* disabled=c.writer<0?output:input;
        if(disabled)for(UInt32 b=0;b<disabled->mNumberBuffers;++b){if(c.callbacks==0){c.disabledBuffers=disabled->mNumberBuffers;c.disabledBytes=disabled->mBuffers[b].mDataByteSize;c.disabledData=disabled->mBuffers[b].mData!=nullptr;}if(disabled->mBuffers[b].mData)++c.disabledNonNullCallbacks;}
        if(c.priorSample!=unset) {
            if(index!=c.priorSample+c.priorFrames){++c.gaps;if(c.gapTraceCount<c.gapTrace.size())c.gapTrace[c.gapTraceCount++]={c.priorSample,index,c.priorHost,time->mHostTime,c.priorFrames};}
            if(index>=c.priorSample&&time->mHostTime>=c.priorHost) {
                const long double expectedNS=static_cast<long double>(index-c.priorSample)*1000000000.L/48000;
                const auto error=static_cast<uint64_t>(std::fabs((time->mHostTime-c.priorHost)*c.nanosPerTick-expectedNS));maximum(c.slopeErrorNS,error);
            } else ++c.invalid;
        }
        c.priorSample=index;c.priorFrames=n;c.priorHost=time->mHostTime;
        if(c.traceCount<c.trace.size())c.trace[c.traceCount++]={time->mSampleTime,time->mHostTime,n};
        if(c.writer>=0) {
            if(c.segment->first.load()==unset)c.segment->first.store(index);
            for(UInt32 i=0;i<n;++i) {const auto value=Oracle::signal(unsigned(c.writer),c.segment->generation,index+i);std::memcpy(static_cast<unsigned char*>(buffer.mData)+i*8,value.data(),8);c.segment->written[(index+i)%between::capacity].store(index+i+1);}
            c.segment->end.store(index+n);
        } else {
            uint64_t bad=0,zero=0;
            for(UInt32 i=0;i<n;++i) {
                std::array<float,2> value{};if(index+i>=between::delay)value=c.oracle->expected(index+i-between::delay);
                uint64_t actual=0,expected=0;std::memcpy(&actual,static_cast<const unsigned char*>(buffer.mData)+i*8,8);std::memcpy(&expected,value.data(),8);
                if(actual==0)++zero;
                if(actual!=expected) {++bad;if(c.failureCount<c.failures.size())c.failures[c.failureCount++]={index+i,expected,actual};}
            }
            c.zeroFrames.fetch_add(zero);c.mismatches.fetch_add(bad);
        }
        ++c.callbacks;c.frames.fetch_add(n);
        const auto ticks=mach_absolute_time()-began;maximum(c.maxTicks,ticks);
        const auto micros=static_cast<uint64_t>(ticks*c.nanosPerTick/1000.L);++c.histogram[std::min<uint64_t>(micros,255)];return noErr;
    }
    OSStatus configure() {
        if(proc)return kAudioHardwareIllegalOperationError;
        auto status=AudioDeviceCreateIOProcID(device,io,this,&proc);if(status)return status;
        for(auto scope:{kAudioObjectPropertyScopeInput,kAudioObjectPropertyScopeOutput}) {
            const UInt32 enabled=(scope==kAudioObjectPropertyScopeInput)==(writer<0);
            AudioHardwareIOProcStreamUsage usage{reinterpret_cast<void*>(proc),1,{enabled}};
            auto a=address(kAudioDevicePropertyIOProcStreamUsage,scope);
            status=AudioObjectSetPropertyData(device,&a,0,nullptr,sizeof(usage),&usage);if(status)return status;
            usage.mStreamIsOn[0]=999;UInt32 bytes=sizeof(usage);
            status=AudioObjectGetPropertyData(device,&a,0,nullptr,&bytes,&usage);
            if(status||bytes!=sizeof(usage)||usage.mNumberStreams!=1||usage.mStreamIsOn[0]!=enabled)return status?status:kAudioHardwareIllegalOperationError;
        }
        usageVerified=true;return noErr;
    }
    bool verifyUsage() const {
        for(auto scope:{kAudioObjectPropertyScopeInput,kAudioObjectPropertyScopeOutput}) {
            const UInt32 enabled=(scope==kAudioObjectPropertyScopeInput)==(writer<0);
            AudioHardwareIOProcStreamUsage usage{reinterpret_cast<void*>(proc),1,{999}};
            auto a=address(kAudioDevicePropertyIOProcStreamUsage,scope);UInt32 bytes=sizeof(usage);
            if(AudioObjectGetPropertyData(device,&a,0,nullptr,&bytes,&usage)||bytes!=sizeof(usage)||usage.mNumberStreams!=1||usage.mStreamIsOn[0]!=enabled)return false;
        }
        return true;
    }
    OSStatus start() {priorSample=unset;const auto status=AudioDeviceStart(device,proc);active=status==0;return status;}
    OSStatus stop() {if(!active)return noErr;const auto status=AudioDeviceStop(device,proc);active=false;return status;}
    OSStatus close() {auto status=stop();if(proc){const auto next=AudioDeviceDestroyIOProcID(device,proc);if(!status)status=next;proc=nullptr;}return status;}
    ~Client(){close();}
};
static void overloaded(AudioObjectID,UInt32,const AudioObjectPropertyAddress*,void* value) {++*static_cast<std::atomic<uint64_t>*>(value);}
static OSStatus overloadListener(AudioObjectID id,UInt32 n,const AudioObjectPropertyAddress* a,void* value) {overloaded(id,n,a,value);return noErr;}
}
static volatile std::sig_atomic_t interrupted=0;
static void interruptBench(int){interrupted=1;}
int main(int argc,char** argv) {
    std::signal(SIGINT,interruptBench);std::signal(SIGTERM,interruptBench);
    std::string mode="multi",path,uid;int duration=20,readers=4,writers=1,quantum=0,cycles=1000;bool authorized=false,requireIdle=false;
    for(int i=1;i<argc;++i) {
        const std::string f=argv[i];
        if(f=="--authorize-synthetic")authorized=true;else if(f=="--require-idle")requireIdle=true;
        else if(i+1<argc) {const std::string v=argv[++i];if(f=="--uid")uid=v;else if(f=="--json")path=v;else if(f=="--mode")mode=v;else if(f=="--duration")duration=atoi(v.c_str());else if(f=="--readers")readers=atoi(v.c_str());else if(f=="--writers")writers=atoi(v.c_str());else if(f=="--quantum")quantum=atoi(v.c_str());else if(f=="--cycles")cycles=atoi(v.c_str());else return 2;}else return 2;
    }
    if(uid!="audio.between.virtual-microphone.native.v1"||path.empty()||std::ifstream(path).good()||!authorized||!requireIdle||readers<1||readers>4||writers<0||writers>2||(mode=="silence"&&writers)||(mode!="silence"&&!writers)||duration<1||duration>28800||cycles<1||cycles>1000||(quantum!=0&&quantum!=128&&quantum!=256&&quantum!=512&&quantum!=1024)||(mode!="multi"&&mode!="cycles"&&mode!="soak"&&mode!="silence-cycle"&&mode!="silence"))return 2;
    const int fd=open(path.c_str(),O_WRONLY|O_CREAT|O_EXCL,0600);if(fd<0)return 2;
    std::vector<AudioObjectID> devices;AudioObjectID device=0;bool valid=ids(1,kAudioHardwarePropertyDevices,devices);
    for(auto id:devices)if(string(id,kAudioDevicePropertyDeviceUID)==uid){if(device)valid=false;device=id;}
    UInt32 ins=0,outs=0,transport=0,originalQuantum=0;Float64 rate=0;std::string reason;
    valid=valid&&device&&channels(device,kAudioObjectPropertyScopeInput,ins)&&channels(device,kAudioObjectPropertyScopeOutput,outs)&&get(device,kAudioDevicePropertyTransportType,transport)&&get(device,kAudioDevicePropertyNominalSampleRate,rate)&&get(device,kAudioDevicePropertyBufferFrameSize,originalQuantum)&&ins==2&&outs==2&&transport==kAudioDeviceTransportTypeVirtual&&rate==48000&&formats(device,kAudioObjectPropertyScopeInput)&&formats(device,kAudioObjectPropertyScopeOutput);
    bool safe=false;
    if(valid)for(unsigned retry=0;retry<10;++retry){safe=idle(device,reason);if(safe)break;std::this_thread::sleep_for(std::chrono::milliseconds(200));}
    if(!valid||!safe) {std::ostringstream report;report<<"{\"status\":\"BLOCKED\",\"mode\":\""<<mode<<"\",\"reason\":\""<<(valid?reason:"exact UID/capability validation failed")<<"\"}\n";const auto data=report.str();write(fd,data.data(),data.size());close(fd);return 3;}
    OSStatus status=0;auto bufferAddress=address(kAudioDevicePropertyBufferFrameSize);UInt32 actualQuantum=originalQuantum;
    if(quantum&&UInt32(quantum)!=originalQuantum) {const UInt32 requested=quantum;status=AudioObjectSetPropertyData(device,&bufferAddress,0,nullptr,4,&requested);if(!status&&(!get(device,kAudioDevicePropertyBufferFrameSize,actualQuantum)||actualQuantum!=requested))status=kAudioHardwareIllegalOperationError;}
    Oracle oracle;std::array<Client,6> clients;mach_timebase_info_data_t tb{};mach_timebase_info(&tb);
    const unsigned count=unsigned(readers+writers);
    auto initialize=[&](unsigned i,int writer){auto& c=clients[i];c.device=device;c.oracle=&oracle;c.writer=writer;c.label=i;c.nanosPerTick=static_cast<long double>(tb.numer)/tb.denom;if(writer>=0){auto& w=oracle.writers[writer];c.segment=&w.intervals[w.next++];c.segment->generation=w.next;c.segment->epoch=oracle.epoch;}return c.configure();};
    for(int i=0;i<readers&&status==0;++i)status=initialize(i,-1);
    for(int i=0;i<writers&&status==0;++i)status=initialize(readers+i,i);
    std::atomic<uint64_t> overloads{0};auto overloadAddress=address(kAudioDeviceProcessorOverload);
    bool listener=AudioObjectAddPropertyListener(device,&overloadAddress,overloadListener,&overloads)==0;
    bool intruder=false;unsigned reopened=0;const auto began=std::chrono::steady_clock::now();
    if(!status&&!idle(device,reason))status=kAudioHardwareIllegalOperationError;
    for(int i=0;i<readers&&!status;++i)status=clients[i].start();
    auto wait=[&](int seconds){
        if(interrupted&&!status)status=kAudioHardwareIllegalOperationError;
        const auto waitBegan=std::chrono::steady_clock::now(),end=waitBegan+std::chrono::seconds(seconds);
        auto nextGuard=waitBegan+std::chrono::seconds(1),nextChurn=waitBegan+std::chrono::seconds(60),nextLog=waitBegan;
        while(std::chrono::steady_clock::now()<end&&!status&&!intruder&&!interrupted){
            std::this_thread::sleep_until(std::min(end,nextGuard));nextGuard+=std::chrono::seconds(1);
            if(!idle(device,reason,true))intruder=true;
            if(interrupted){status=kAudioHardwareIllegalOperationError;break;}
            const auto now=std::chrono::steady_clock::now();
            if(mode=="soak"&&now>=nextChurn&&now<end){auto& c=clients[readers-1];status=c.close();if(!status)status=c.configure();if(!status)status=c.start();++reopened;nextChurn+=std::chrono::seconds(60);}
            if(now>=nextLog){printf("elapsed=%.1f readers=%d writers=%d callbacks=%llu mismatches=%llu\n",std::chrono::duration<double>(now-began).count(),readers,writers,(unsigned long long)clients[0].callbacks.load(),(unsigned long long)clients[0].mismatches.load());fflush(stdout);nextLog+=std::chrono::seconds(60);}
        }
    };
    if(mode=="silence-cycle")wait(duration);
    if(mode!="silence")for(int i=0;i<writers&&!status&&!intruder;++i)status=clients[readers+i].start();
    for(unsigned i=0;i<count;++i)if(!clients[i].verifyUsage())status=kAudioHardwareIllegalOperationError;
    if(mode=="cycles") {
        wait(2);
        for(int cycle=0;cycle<cycles&&!status&&!intruder&&!interrupted;++cycle){auto& c=clients[readers-1];status=c.close();if(!status)status=c.configure();if(!status)status=c.start();++reopened;std::this_thread::sleep_for(std::chrono::milliseconds(20));if(cycle%25==0&&!idle(device,reason,true))intruder=true;}
        wait(2);
    } else if(mode=="silence-cycle") {
        wait(10);for(int i=0;i<writers;++i){const auto s=clients[readers+i].stop();if(!status)status=s;}wait(duration);
        for(int i=0;i<writers&&!status;++i){auto& c=clients[readers+i];auto& w=oracle.writers[i];c.segment=&w.intervals[w.next++];c.segment->generation=w.next;c.segment->epoch=oracle.epoch;status=c.start();}wait(10);
    } else wait(duration);
    for(int i=0;i<writers;++i){const auto s=clients[readers+i].stop();if(!status)status=s;}
    wait(mode=="silence-cycle"?duration:2);
    if(mode=="silence-cycle"&&!status&&!intruder) {
        for(int i=0;i<readers;++i){const auto s=clients[i].stop();if(!status)status=s;}
        ++oracle.epoch;
        for(int i=0;i<readers&&!status;++i)status=clients[i].start();
        wait(duration); // sample time has reset; old marker intervals must not replay
        for(int i=0;i<writers&&!status;++i){auto& c=clients[readers+i];auto& w=oracle.writers[i];c.segment=&w.intervals[w.next++];c.segment->generation=w.next;c.segment->epoch=oracle.epoch;status=c.start();}
        wait(10);
        for(int i=0;i<writers;++i){const auto s=clients[readers+i].stop();if(!status)status=s;}
        wait(duration);
    }
    for(auto& c:clients){const auto s=c.close();if(!status)status=s;}
    if(listener)AudioObjectRemovePropertyListener(device,&overloadAddress,overloadListener,&overloads);
    OSStatus restore=0;if(quantum&&UInt32(quantum)!=originalQuantum)restore=AudioObjectSetPropertyData(device,&bufferAddress,0,nullptr,4,&originalQuantum);
    UInt32 restoredQuantum=0;const bool restored=!restore&&get(device,kAudioDevicePropertyBufferFrameSize,restoredQuantum)&&restoredQuantum==originalQuantum;
    bool pass=!interrupted&&status==0&&!intruder&&restored;
    for(unsigned i=0;i<count;++i){auto& c=clients[i];pass=pass&&c.callbacks>0&&c.frames>0&&c.mismatches==0&&c.invalid==0&&c.gaps==0&&c.usageVerified;}
    std::ostringstream report;report<<"{\"status\":\""<<(pass?"PASS":"FAIL")<<"\",\"mode\":\""<<mode<<"\",\"uid\":\""<<uid<<"\",\"deviceID\":"<<device<<",\"osStatus\":"<<status<<",\"interrupted\":"<<(interrupted?"true":"false")<<",\"otherConsumerDetected\":"<<(intruder?"true":"false")<<",\"durationSeconds\":"<<std::chrono::duration<double>(std::chrono::steady_clock::now()-began).count()<<",\"quantum\":"<<actualQuantum<<",\"quantumRestored\":"<<(restored?"true":"false")<<",\"warmupFramesExcluded\":0,\"overloadNotifications\":"<<overloads<<",\"readerReopens\":"<<reopened<<",\"callbackMetricsScope\":\"test client, not driver execution time\",\"writers\":[";
    for(int w=0;w<writers;++w){if(w)report<<',';report<<'[';for(unsigned s=0;s<oracle.writers[w].next;++s){if(s)report<<',';const auto& v=oracle.writers[w].intervals[s];report<<"{\"generation\":"<<v.generation<<",\"epoch\":"<<v.epoch<<",\"first\":"<<v.first<<",\"end\":"<<v.end<<'}';}report<<']';}report<<"],\"clients\":[";
    for(unsigned i=0;i<count;++i){if(i)report<<',';const auto& c=clients[i];report<<"{\"role\":\""<<(c.writer<0?"reader":"writer")<<"\",\"label\":"<<i<<",\"streamUsageVerified\":"<<(c.usageVerified?"true":"false")<<",\"disabledBuffers\":"<<c.disabledBuffers<<",\"disabledBytes\":"<<c.disabledBytes<<",\"disabledNonNullCallbacks\":"<<c.disabledNonNullCallbacks<<",\"disabledData\":"<<(c.disabledData?"true":"false")<<",\"callbacks\":"<<c.callbacks<<",\"frames\":"<<c.frames<<",\"mismatches\":"<<c.mismatches<<",\"invalidBuffers\":"<<c.invalid<<",\"timelineGaps\":"<<c.gaps<<",\"zeroFrames\":"<<c.zeroFrames<<",\"maxClientCallbackMicroseconds\":"<<double(c.maxTicks*c.nanosPerTick/1000.L)<<",\"maxHostSlopeErrorNanoseconds\":"<<c.slopeErrorNS<<",\"clientCallbackHistogramMicroseconds\":[";for(unsigned h=0;h<c.histogram.size();++h){if(h)report<<',';report<<c.histogram[h];}report<<"],\"failures\":[";for(unsigned f=0;f<c.failureCount;++f){if(f)report<<',';const auto& v=c.failures[f];report<<"{\"sample\":"<<v.sample<<",\"expectedBits\":"<<v.expected<<",\"actualBits\":"<<v.actual<<'}';}report<<"],\"gaps\":[";for(unsigned g=0;g<c.gapTraceCount;++g){if(g)report<<',';const auto& v=c.gapTrace[g];report<<"{\"priorSample\":"<<v.priorSample<<",\"nextSample\":"<<v.nextSample<<",\"priorHost\":"<<v.priorHost<<",\"nextHost\":"<<v.nextHost<<",\"priorFrames\":"<<v.priorFrames<<'}';}report<<"],\"trace\":[";for(unsigned t=0;t<c.traceCount;++t){if(t)report<<',';const auto& v=c.trace[t];report<<"{\"sample\":"<<v.sample<<",\"host\":"<<v.host<<",\"frames\":"<<v.frames<<'}';}report<<"]}";}
    report<<"]}\n";const auto data=report.str();const auto written=write(fd,data.data(),data.size());close(fd);if(written!=static_cast<ssize_t>(data.size()))return 1;printf("status=%s report=%s\n",pass?"PASS":"FAIL",path.c_str());return pass?0:1;
}
