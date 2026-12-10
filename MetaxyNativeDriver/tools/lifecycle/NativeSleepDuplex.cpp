// Copyright (c) 2026 Vladimir Novikov. All rights reserved.
// Original N07 QA. HAL capability/usage validation follows the project's
// original, non-GPL NativeSuite.cpp; no legacy driver code is used.
#include "Core.hpp"
#include "ProbeHAL.hpp"
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <mach/mach_time.h>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <thread>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
using namespace between::probe;
namespace {
constexpr uint64_t unset=UINT64_MAX;
constexpr const char* nativeUID="audio.between.virtual-microphone.native.v1";
static_assert(std::atomic<uint64_t>::is_always_lock_free);
static_assert(std::atomic<unsigned>::is_always_lock_free);
volatile std::sig_atomic_t stopped=0;
void interrupt(int){stopped=1;}
struct State {
    // phase 1 alone is a real suspend/recovery window. Power callbacks may set
    // it atomically; generation changes only after every IOProc has stopped.
    std::atomic<unsigned> phase{0},willSleep{0},willPowerOn{0},hasPoweredOn{0};
    uint64_t generation=1;
    struct Slot { std::atomic<uint64_t> sequence{0},sample{unset},generation{0},bits{0}; };
    std::array<Slot,between::capacity> slots;
    static uint64_t signal(uint64_t sample,uint64_t generation){
        std::array<float,2> value{float(1+((sample*2654435761ULL+generation*101)&32767))/1048576.f,
                               -float(1+((sample*2246822519ULL+generation*103)&32767))/1048576.f};
        uint64_t bits;std::memcpy(&bits,value.data(),8);return bits;
    }
    void publish(uint64_t sample,uint64_t bits){
        auto& slot=slots[sample%between::capacity];
        // Exactly one writer. Atomic payload + bounded validation avoid a
        // non-atomic seqlock data race while independent readers overlap.
        slot.sequence.fetch_add(1);slot.sample=sample;slot.generation=generation;slot.bits=bits;slot.sequence.fetch_add(1);
    }
    uint64_t expected(uint64_t sample) const {
        const auto& slot=slots[sample%between::capacity];const auto before=slot.sequence.load();
        const auto tag=slot.sample.load(),gen=slot.generation.load(),bits=slot.bits.load();
        return !(before&1)&&slot.sequence.load()==before&&tag==sample&&gen==generation?bits:0;
    }
};
struct Counter {
    std::atomic<uint64_t> callbacks{0},frames{0},mismatches{0},invalid{0},gaps{0},zeroFrames{0},slopeErrorNS{0};
};
struct Client {
    State* state=nullptr;bool writer=false,active=false,usageVerified=false;
    AudioObjectID device=0;AudioDeviceIOProcID proc=nullptr;
    std::array<Counter,5> counts;
    uint64_t priorSample=unset,priorHost=0;UInt32 priorFrames=0;unsigned priorPhase=0;
    long double nsPerTick=1;
    static void maximum(std::atomic<uint64_t>& value,uint64_t next){if(next>value.load())value.store(next);}
    // One HAL callback thread owns each client counter; the controller reads
    // counters only after every IOProc stopped. No callback retry loop is needed.
    static OSStatus io(AudioDeviceID,const AudioTimeStamp*,const AudioBufferList* input,const AudioTimeStamp* inputTime,
                       AudioBufferList* output,const AudioTimeStamp* outputTime,void* opaque){
        auto& c=*static_cast<Client*>(opaque);const auto phase=c.state->phase.load();
        auto invalid=[&](){const auto after=c.state->phase.load();++c.counts[phase==1||after==1?1:phase].invalid;};
        const auto* time=c.writer?outputTime:inputTime;const auto* buffers=c.writer?output:input;uint64_t sample=0;
        if(!time||!(time->mFlags&kAudioTimeStampSampleTimeValid)||!(time->mFlags&kAudioTimeStampHostTimeValid)||
           !between::sampleIndex(time->mSampleTime,sample)||!buffers||buffers->mNumberBuffers!=1){invalid();return noErr;}
        const auto& buffer=buffers->mBuffers[0];
        if(!buffer.mData||buffer.mNumberChannels!=2||!buffer.mDataByteSize||buffer.mDataByteSize%8||buffer.mDataByteSize/8>between::maxFrames){invalid();return noErr;}
        const auto frames=buffer.mDataByteSize/8;
        uint64_t gaps=0,invalidClock=0,slopeError=0;
        // Awake-to-awake phase changes do not reset the clock oracle. Only a
        // true power-transition boundary or a balanced restart may do so.
        if(c.priorSample!=unset&&(phase==c.priorPhase||(phase!=1&&c.priorPhase!=1))){
            if(sample!=c.priorSample+c.priorFrames)gaps=1;
            if(sample<c.priorSample||time->mHostTime<c.priorHost)invalidClock=1;
            else {const long double expected=static_cast<long double>(sample-c.priorSample)*1e9L/48000;
                  slopeError=static_cast<uint64_t>(std::fabs((time->mHostTime-c.priorHost)*c.nsPerTick-expected));}
        }
        c.priorSample=sample;c.priorFrames=frames;c.priorHost=time->mHostTime;c.priorPhase=phase;
        uint64_t bad=0,zeros=0;
        for(UInt32 i=0;i<frames;++i){
            if(c.writer){const auto bits=State::signal(sample+i,c.state->generation);std::memcpy(static_cast<unsigned char*>(buffer.mData)+i*8,&bits,8);c.state->publish(sample+i,bits);}
            else {uint64_t actual=0;std::memcpy(&actual,static_cast<const unsigned char*>(buffer.mData)+i*8,8);
                const auto expected=sample+i>=between::delay?c.state->expected(sample+i-between::delay):0;
                bad+=actual!=expected;zeros+=actual==0;}
        }
        // A callback straddling willSleep belongs to the observed transition,
        // rather than silently counting as a scored awake callback. Awake-to-awake
        // phase transitions remain scored in their starting phase; no warmup drop.
        const auto afterPhase=c.state->phase.load();
        auto& finalStats=c.counts[phase==1||afterPhase==1?1:phase];
        finalStats.gaps.fetch_add(gaps);finalStats.invalid.fetch_add(invalidClock);maximum(finalStats.slopeErrorNS,slopeError);
        finalStats.mismatches.fetch_add(bad);finalStats.zeroFrames.fetch_add(zeros);++finalStats.callbacks;finalStats.frames.fetch_add(frames);
        return noErr;
    }
    OSStatus configure(){
        auto status=AudioDeviceCreateIOProcID(device,io,this,&proc);if(status)return status;
        for(auto scope:{kAudioObjectPropertyScopeInput,kAudioObjectPropertyScopeOutput}){
            const UInt32 enabled=(scope==kAudioObjectPropertyScopeOutput)==writer;
            AudioHardwareIOProcStreamUsage usage{reinterpret_cast<void*>(proc),1,{enabled}};
            auto a=address(kAudioDevicePropertyIOProcStreamUsage,scope);
            status=AudioObjectSetPropertyData(device,&a,0,nullptr,sizeof(usage),&usage);if(status)return status;
            usage.mStreamIsOn[0]=99;UInt32 bytes=sizeof(usage);
            status=AudioObjectGetPropertyData(device,&a,0,nullptr,&bytes,&usage);
            if(status||bytes!=sizeof(usage)||usage.mNumberStreams!=1||usage.mStreamIsOn[0]!=enabled)return status?status:kAudioHardwareIllegalOperationError;
        }
        usageVerified=true;return noErr;
    }
    OSStatus start(){priorSample=unset;const auto status=AudioDeviceStart(device,proc);active=!status;return status;}
    OSStatus stop(){if(!active)return noErr;const auto status=AudioDeviceStop(device,proc);if(!status)active=false;return status;}
    OSStatus close(){auto result=stop();if(proc&&!active){const auto next=AudioDeviceDestroyIOProcID(device,proc);if(!result)result=next;if(!next)proc=nullptr;}return result;}
    ~Client(){close();}
};
bool wholeHAL(AudioObjectID native,bool selfAllowed,std::string& reason){
    std::vector<AudioObjectID> devices,processes;
    if(!ids(1,kAudioHardwarePropertyDevices,devices)||!ids(1,kAudioHardwarePropertyProcessObjectList,processes)){reason="whole HAL inventory unavailable";return false;}
    for(auto device:devices){UInt32 running=0;if(!get(device,kAudioDevicePropertyDeviceIsRunningSomewhere,running)||string(device,kAudioDevicePropertyDeviceUID).empty()) {reason="unknown whole HAL device";return false;}
        if(running&&(!selfAllowed||device!=native)){reason="foreign running device";return false;}}
    for(auto process:processes){pid_t pid=0;UInt32 in=0,out=0;std::vector<AudioObjectID> inputs,outputs;
        if(!get(process,kAudioProcessPropertyPID,pid)||pid<=0||!get(process,kAudioProcessPropertyIsRunningInput,in)||!get(process,kAudioProcessPropertyIsRunningOutput,out)||
           !ids(process,kAudioProcessPropertyDevices,inputs,kAudioObjectPropertyScopeInput)||!ids(process,kAudioProcessPropertyDevices,outputs,kAudioObjectPropertyScopeOutput)||
           (in&&inputs.empty())||(out&&outputs.empty())){reason="whole HAL process visibility incomplete";return false;}
        if(in||out){if(!selfAllowed||pid!=getpid()||(in&&inputs!=std::vector<AudioObjectID>{native})||(out&&outputs!=std::vector<AudioObjectID>{native})){reason="foreign active process/direction";return false;}}
    }
    reason="whole HAL complete and isolated";return true;
}
void writeNew(const std::filesystem::path& path,const std::string& data){const int fd=open(path.c_str(),O_WRONLY|O_CREAT|O_EXCL,0600);if(fd<0)throw std::runtime_error("new evidence path required");const auto bytes=write(fd,data.data(),data.size());close(fd);if(bytes!=static_cast<ssize_t>(data.size()))throw std::runtime_error("short evidence write");}
uint64_t integer(CFDictionaryRef d,CFStringRef key){auto value=CFDictionaryGetValue(d,key);int64_t number=0;if(!value||CFGetTypeID(value)!=CFNumberGetTypeID()||!CFNumberGetValue(static_cast<CFNumberRef>(value),kCFNumberSInt64Type,&number)||number<0)throw std::runtime_error("invalid telemetry integer");return static_cast<uint64_t>(number);}
struct Stamp {uint64_t ordinal=0,seed=0,sample=0,host=0,ioEpoch=0;};
Stamp snapshot(AudioObjectID device,const std::filesystem::path& path,const std::string& expectedSource){
    CFPropertyListRef report=nullptr;UInt32 bytes=sizeof(report);auto a=address('btrp');
    if(AudioObjectGetPropertyData(device,&a,0,nullptr,&bytes,&report)||bytes!=sizeof(report)||!report)throw std::runtime_error("telemetry unavailable");
    if(CFGetTypeID(report)!=CFDictionaryGetTypeID()){CFRelease(report);throw std::runtime_error("telemetry type mismatch");}
    auto dictionary=static_cast<CFDictionaryRef>(report);const auto source=CFDictionaryGetValue(dictionary,CFSTR("sourceManifestSha256"));char text[128]{};
    if(!source||CFGetTypeID(source)!=CFStringGetTypeID()||!CFStringGetCString(static_cast<CFStringRef>(source),text,sizeof(text),kCFStringEncodingUTF8)||expectedSource!=text){CFRelease(report);throw std::runtime_error("loaded source manifest changed");}
    Stamp result;const auto entries=static_cast<CFArrayRef>(CFDictionaryGetValue(dictionary,CFSTR("events")));
    if(!entries||CFGetTypeID(entries)!=CFArrayGetTypeID()){CFRelease(report);throw std::runtime_error("telemetry events missing");}
    uint64_t ioOrdinal=0;
    for(CFIndex i=0;i<CFArrayGetCount(entries);++i){const auto event=static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(entries,i));
        if(CFGetTypeID(event)!=CFDictionaryGetTypeID())continue;
        const auto ordinal=integer(event,CFSTR("ordinal"));
        const auto operation=integer(event,CFSTR("operation"));
        if(operation==3&&ordinal>result.ordinal){result.ordinal=ordinal;result.seed=integer(event,CFSTR("epoch"));result.sample=integer(event,CFSTR("sample"));result.host=integer(event,CFSTR("beginTicks"));}
        if((operation==1||operation==2)&&ordinal>ioOrdinal){ioOrdinal=ordinal;result.ioEpoch=integer(event,CFSTR("epoch"));}
    }
    CFErrorRef error=nullptr;auto data=CFPropertyListCreateData(kCFAllocatorDefault,report,kCFPropertyListXMLFormat_v1_0,0,&error);CFRelease(report);
    if(error)CFRelease(error);if(!data)throw std::runtime_error("telemetry serialization failed");
    const std::string payload(reinterpret_cast<const char*>(CFDataGetBytePtr(data)),CFDataGetLength(data));CFRelease(data);writeNew(path,payload);
    if(!result.seed||result.ioEpoch!=result.seed)throw std::runtime_error("nonzero timestamp seed and matching PCM epoch metadata required");return result;
}
bool telemetry(AudioObjectID device,bool enabled){auto a=address('bten');const int32_t state=enabled;auto number=CFNumberCreate(kCFAllocatorDefault,kCFNumberSInt32Type,&state);const auto status=AudioObjectSetPropertyData(device,&a,0,nullptr,sizeof(number),&number);CFRelease(number);CFNumberRef value=nullptr;int32_t actual=-1;const bool received=get(device,'bten',value);const bool decoded=received&&value&&CFGetTypeID(value)==CFNumberGetTypeID()&&CFNumberGetValue(value,kCFNumberSInt32Type,&actual);if(value)CFRelease(value);return !status&&decoded&&actual==state;}
struct Power {
    State* state;io_connect_t connection=0;IONotificationPortRef port=nullptr;io_object_t notifier=0;
    static void callback(void* opaque,io_service_t,natural_t message,void* argument){auto& p=*static_cast<Power*>(opaque);
        if(message==kIOMessageSystemWillSleep){p.state->phase=1;++p.state->willSleep;}
        else if(message==kIOMessageSystemWillPowerOn)++p.state->willPowerOn;
        else if(message==kIOMessageSystemHasPoweredOn)++p.state->hasPoweredOn;
        if(message==kIOMessageCanSystemSleep||message==kIOMessageSystemWillSleep)IOAllowPowerChange(p.connection,reinterpret_cast<intptr_t>(argument));
    }
    bool start(){connection=IORegisterForSystemPower(this,&port,callback,&notifier);if(!connection||!port||!notifier)return false;CFRunLoopAddSource(CFRunLoopGetCurrent(),IONotificationPortGetRunLoopSource(port),kCFRunLoopCommonModes);return true;}
    ~Power(){if(notifier)IODeregisterForSystemPower(&notifier);if(port)IONotificationPortDestroy(port);if(connection)IOServiceClose(connection);}
};
}
int main(int argc,char** argv){
    if(argc==2&&std::string(argv[1])=="--offline-self-test"){
        State s;if(s.expected(12)!=0)return 1;const auto bits=State::signal(12,1);s.publish(12,bits);
        if(s.expected(12)!=bits||s.expected(12+between::capacity)!=0)return 1;
        s.generation=2;if(s.expected(12)!=0)return 1;s.publish(12,State::signal(12,2));
        if(s.expected(12)==bits||s.expected(12)!=State::signal(12,2))return 1;
        s.slots[12%between::capacity].sequence.fetch_add(1);if(s.expected(12)!=0)return 1;
        std::puts("{\"status\":\"PASS\",\"audioOrPowerAPICalled\":false,\"checks\":6}");return 0;
    }
    std::string uid,source;std::filesystem::path output;bool authorized=false,requireIdle=false,postWakeOnly=false;int maximum=1200;
    for(int i=1;i<argc;++i){const std::string flag=argv[i];if(flag=="--authorize-synthetic")authorized=true;else if(flag=="--require-idle")requireIdle=true;else if(flag=="--post-wake-only")postWakeOnly=true;
        else if(i+1<argc){const std::string value=argv[++i];if(flag=="--uid")uid=value;else if(flag=="--out")output=value;else if(flag=="--source-manifest-sha256")source=value;else if(flag=="--max-seconds")maximum=atoi(value.c_str());else return 2;}else return 2;}
    if(uid!=nativeUID||!authorized||!requireIdle||output.empty()||(source.size()!=64||source.find_first_not_of("0123456789abcdef")!=std::string::npos)||maximum<60||maximum>7200||std::filesystem::exists(output))return 2;
    if(!std::filesystem::create_directory(output))return 2;chmod(output.c_str(),0700);
    std::signal(SIGINT,interrupt);std::signal(SIGTERM,interrupt);
    State state;std::array<Client,3> clients;AudioObjectID device=0;bool enabled=false,intruder=false;std::string error,reason;Stamp before,held,fresh,final;OSStatus status=0;Power power{&state};
    mach_timebase_info_data_t tb{};mach_timebase_info(&tb);const auto began=mach_continuous_time();
    auto elapsed=[&](){return (mach_continuous_time()-began)*(long double)tb.numer/tb.denom/1e9L;};
    auto wait=[&](double seconds){const auto until=mach_absolute_time()+static_cast<uint64_t>(seconds*1e9L*tb.denom/tb.numer);while(mach_absolute_time()<until&&!stopped){CFRunLoopRunInMode(kCFRunLoopDefaultMode,.05,true);if(state.phase!=1||state.hasPoweredOn){if(!wholeHAL(device,true,reason)){intruder=true;throw std::runtime_error(reason);}}}if(stopped)throw std::runtime_error("owned QA interrupted");};
    auto stopAll=[&](){for(auto& c:clients){const auto result=c.stop();if(result&&!status)status=result;}if(status)throw std::runtime_error("IOProc stop failed; generation cannot change");};
    try {
        std::vector<AudioObjectID> devices;if(!ids(1,kAudioHardwarePropertyDevices,devices))throw std::runtime_error("device enumeration incomplete");
        for(auto id:devices)if(string(id,kAudioDevicePropertyDeviceUID)==uid){if(device)throw std::runtime_error("duplicate exact UID");device=id;}
        UInt32 ins=0,outs=0,transport=0;Float64 rate=0;
        if(!device||!channels(device,kAudioObjectPropertyScopeInput,ins)||!channels(device,kAudioObjectPropertyScopeOutput,outs)||!get(device,kAudioDevicePropertyTransportType,transport)||!get(device,kAudioDevicePropertyNominalSampleRate,rate)||ins!=2||outs!=2||transport!=kAudioDeviceTransportTypeVirtual||rate!=48000||!formats(device,kAudioObjectPropertyScopeInput)||!formats(device,kAudioObjectPropertyScopeOutput)||!wholeHAL(device,false,reason))throw std::runtime_error("exact device validation/whole HAL idle failed: "+reason);
        CFNumberRef previous=nullptr;int32_t value=-1;const bool got=get(device,'bten',previous);const bool decoded=got&&previous&&CFGetTypeID(previous)==CFNumberGetTypeID()&&CFNumberGetValue(previous,kCFNumberSInt32Type,&value);if(previous)CFRelease(previous);
        if(!decoded||value!=0)throw std::runtime_error("telemetry not originally disabled; preserve other bench");
        enabled=true;if(!telemetry(device,true))throw std::runtime_error("telemetry enable failed");
        if(!power.start())throw std::runtime_error("power notification registration failed");
        for(unsigned i=0;i<clients.size();++i){auto& c=clients[i];c.state=&state;c.device=device;c.writer=i==2;c.nsPerTick=static_cast<long double>(tb.numer)/tb.denom;if((status=c.configure()))throw std::runtime_error("stream usage configuration failed");}
        if(!wholeHAL(device,false,reason))throw std::runtime_error(reason);
        if(!postWakeOnly){
        for(unsigned i=0;i<2;++i)if((status=clients[i].start()))throw std::runtime_error("reader start failed");wait(2);
        if((status=clients[2].start()))throw std::runtime_error("writer start failed");wait(3);
        before=snapshot(device,output/"before-sleep.plist",source);
        writeNew(output/"READY.json","{\"status\":\"READY\",\"pid\":"+std::to_string(getpid())+",\"realUID\":"+std::to_string(getuid())+",\"effectiveUID\":"+std::to_string(geteuid())+",\"readers\":2,\"writers\":1,\"seed\":"+std::to_string(before.seed)+"}\n");
        while(!std::filesystem::exists(output/"AFTER_WAKE.json")){if(elapsed()>maximum)throw std::runtime_error("bounded sleep coordination deadline");wait(.1);}
        if(state.willSleep!=1||state.willPowerOn!=1||state.hasPoweredOn!=1)throw std::runtime_error("one real full-wake pair required before recovery");
        held=snapshot(device,output/"held-after-wake.plist",source);
        stopAll();
        }
        state.generation=2;state.phase=2; // Only after balanced stop of every IOProc.
        if(!wholeHAL(device,false,reason))throw std::runtime_error(reason);
        for(unsigned i=0;i<2;++i)if((status=clients[i].start()))throw std::runtime_error("fresh reader start failed");wait(3);
        fresh=snapshot(device,output/"fresh-silence.plist",source);
        if(!postWakeOnly&&(fresh.seed==held.seed||fresh.seed==before.seed))throw std::runtime_error("new balanced IO lease did not change seed");
        state.phase=3;if((status=clients[2].start()))throw std::runtime_error("fresh writer start failed");wait(3);
        final=snapshot(device,output/"fresh-duplex.plist",source);
        if(final.seed!=fresh.seed)throw std::runtime_error("adding writer changed running epoch/seed");
        if((status=clients[2].stop()))throw std::runtime_error("writer stop failed");wait(1);
        state.phase=4;wait(2);stopAll();
    }catch(const std::exception& e){error=e.what();}
    bool cleanup=true;for(auto& c:clients)if(c.close())cleanup=false;
    bool telemetryRestored=!enabled;if(enabled&&wholeHAL(device,false,reason))telemetryRestored=telemetry(device,false);
    bool pass=error.empty()&&!status&&!intruder&&cleanup&&telemetryRestored&&!stopped;
    std::ostringstream report;report<<"{\"controlStatus\":\""<<(pass?"PASS":"FAIL")<<"\",\"uid\":\""<<uid<<"\",\"sourceManifestSHA256\":\""<<source<<"\",\"realUID\":"<<getuid()<<",\"effectiveUID\":"<<geteuid()<<",\"deviceID\":"<<device<<",\"error\":\"";for(char c:error){if(c=='\\'||c=='\"')report<<'\\';if(c>=32)report<<c;}report<<"\",\"osStatus\":"<<status<<",\"otherConsumerDetected\":"<<(intruder?"true":"false")<<",\"cleanupSucceeded\":"<<(cleanup?"true":"false")<<",\"telemetryRestoredDisabled\":"<<(telemetryRestored?"true":"false")<<",\"preSleepSeed\":"<<before.seed<<",\"heldAfterWakeSeed\":"<<held.seed<<",\"preSleepIOEpoch\":"<<before.ioEpoch<<",\"heldAfterWakeIOEpoch\":"<<held.ioEpoch<<",\"freshLeaseIOEpoch\":"<<fresh.ioEpoch<<",\"addingWriterIOEpoch\":"<<final.ioEpoch<<",\"freshLeaseSeed\":"<<fresh.seed<<",\"addingWriterSeed\":"<<final.seed<<",\"willSleep\":"<<state.willSleep<<",\"willPowerOn\":"<<state.willPowerOn<<",\"hasPoweredOn\":"<<state.hasPoweredOn<<",\"postWakeOnly\":"<<(postWakeOnly?"true":"false")<<",\"continuityAcrossSleepRequired\":false,\"powerTransitionPCM\":\"OBSERVED_NOT_ASSERTED: oracle generation cannot change with live IOProcs\",\"warmupFramesExcludedFromAwakePhases\":0,\"clients\":[";
    bool scored=true;
    for(unsigned i=0;i<clients.size();++i){if(i)report<<',';const auto& c=clients[i];report<<"{\"role\":\""<<(c.writer?"writer":"reader")<<"\",\"streamUsageVerified\":"<<(c.usageVerified?"true":"false")<<",\"phases\":[";
        for(unsigned phase=0;phase<5;++phase){if(phase)report<<',';const auto& s=c.counts[phase];report<<"{\"phase\":"<<phase<<",\"callbacks\":"<<s.callbacks<<",\"frames\":"<<s.frames<<",\"mismatches\":"<<s.mismatches<<",\"invalidBuffers\":"<<s.invalid<<",\"timelineGaps\":"<<s.gaps<<",\"zeroFrames\":"<<s.zeroFrames<<",\"maxHostSlopeErrorNS\":"<<s.slopeErrorNS<<'}';
            if(phase!=1&&!(postWakeOnly&&phase==0)){scored=scored&&s.mismatches==0&&s.invalid==0&&s.gaps==0&&s.slopeErrorNS<=1000;
                if(!c.writer){scored=scored&&s.frames>0&&s.callbacks>0;if(phase==2||phase==4)scored=scored&&s.zeroFrames==s.frames;}
                else if(phase==0||phase==3)scored=scored&&s.frames>0&&s.callbacks>0;}}
        scored=scored&&c.usageVerified;report<<"]}";}
    pass=pass&&scored;report<<"],\"awakePhasesPassed\":"<<(scored?"true":"false")<<",\"status\":\""<<(pass?"PASS":"FAIL")<<"\",\"componentStatus\":\""<<(pass?"PASS":"FAIL")<<"\",\"N07\":\"NOT_RUN: coordinator 10+10 cycles, GUI and app components separate\"}\n";
    // Final status includes control, cleanup and every scored awake PCM/clock phase.
    try{writeNew(output/"RESULT.json",report.str());}catch(...){return 1;}
    // A failed balanced stop leaves live HAL callbacks. Do not unwind their
    // stack-owned state; _Exit lets the process boundary tear down that failed
    // test after its FAIL evidence was written.
    if(!cleanup)std::_Exit(1);
    return pass?0:1;
}
