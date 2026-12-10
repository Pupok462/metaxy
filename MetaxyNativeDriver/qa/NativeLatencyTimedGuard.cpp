// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original synthetic QA.
#include "ProbeHALQA.hpp"
#include <mach/mach_time.h>
#include <array>
#include "QACoverage.hpp"
#include "MatchedGuard.hpp"
#include <csignal>
#include <atomic>
#include <bit>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <sstream>
#include <thread>
using namespace between::probe;
namespace {
static volatile std::sig_atomic_t interrupted=0;
static void stopLatency(int){interrupted=1;}
constexpr uint64_t modulus=1048576,history=65536;
struct Published {std::atomic<uint64_t> tag{0},host{0};};
struct State {
    metaxyqa::SampleBounds producerBounds,readerBounds;
    metaxyqa::ZeroRanges<> zeroRanges;
    std::array<Published,history> published{};
    std::array<std::atomic<uint64_t>,8193> lag{};
    std::array<std::atomic<uint64_t>,10001> wall{}; // 10 us bins, overflow at 100 ms
    std::atomic<uint64_t> matched{0},silence{0},bad{0},invalid{0},gaps{0},maxWallNS{0};
    long double nanosPerTick=1;
    static std::array<float,2> signal(uint64_t index){return {float((index%modulus)+1)/16777216.f,-float(((index*8191+173)%modulus)+1)/16777216.f};}
};
struct Client {
    State* state=nullptr;bool writer=false,started=false;AudioObjectID device=0;AudioDeviceIOProcID proc=nullptr;
    std::atomic<uint64_t> callbacks{0},frames{0};uint64_t previous=UINT64_MAX;UInt32 previousN=0;
    static OSStatus io(AudioDeviceID,const AudioTimeStamp*,const AudioBufferList* input,const AudioTimeStamp* inTime,AudioBufferList* output,const AudioTimeStamp* outTime,void* opaque){auto& c=*static_cast<Client*>(opaque);auto& s=*c.state;const auto now=mach_absolute_time();const auto* list=c.writer?output:input;const auto* time=c.writer?outTime:inTime;
        if(!time||!(time->mFlags&kAudioTimeStampSampleTimeValid)||!(time->mFlags&kAudioTimeStampHostTimeValid)||!std::isfinite(time->mSampleTime)||time->mSampleTime<0||time->mSampleTime!=std::floor(time->mSampleTime)||!list||list->mNumberBuffers!=1){++s.invalid;return noErr;}
        const auto& b=list->mBuffers[0];if(!b.mData||b.mNumberChannels!=2||!b.mDataByteSize||b.mDataByteSize%8||b.mDataByteSize>4096*8){++s.invalid;return noErr;}const auto n=b.mDataByteSize/8;const auto start=uint64_t(time->mSampleTime);
        if(c.previous!=UINT64_MAX&&start!=c.previous+c.previousN)++s.gaps;c.previous=start;c.previousN=n;
        (c.writer?s.producerBounds:s.readerBounds).observe(start,n);
        for(UInt32 i=0;i<n;++i){const auto sample=start+i;if(c.writer){const auto value=State::signal(sample);std::memcpy(static_cast<unsigned char*>(b.mData)+i*8,value.data(),8);auto& p=s.published[sample%history];p.tag=0;p.host=now;p.tag=sample+1;}else{
            std::array<float,2> value{};std::memcpy(value.data(),static_cast<const unsigned char*>(b.mData)+i*8,8);if(std::bit_cast<uint64_t>(value)==0){++s.silence;s.zeroRanges.observe(sample);continue;}
            if(!std::isfinite(value[0])||!std::isfinite(value[1])||value[0]<=0||value[0]>0.0625f){++s.bad;continue;}
            const auto encoded=uint64_t(std::llround(double(value[0])*16777216))-1;uint64_t source=(sample/modulus)*modulus+encoded;if(source>sample){if(source<modulus){++s.bad;continue;}source-=modulus;}
            if(sample-source>8192||std::bit_cast<uint64_t>(value)!=std::bit_cast<uint64_t>(State::signal(source))){++s.bad;continue;}
            const auto& p=s.published[source%history];const auto tag=p.tag.load(),host=p.host.load();if(tag!=source+1||p.tag.load()!=tag||host>now){++s.bad;continue;}
            const auto ns=uint64_t((now-host)*s.nanosPerTick);++s.lag[sample-source];++s.wall[std::min<uint64_t>(ns/10000,10000)];++s.matched;auto old=s.maxWallNS.load();while(ns>old&&!s.maxWallNS.compare_exchange_weak(old,ns)){}
        }}++c.callbacks;c.frames.fetch_add(n);return noErr;
    }
    OSStatus configure(){auto status=AudioDeviceCreateIOProcID(device,io,this,&proc);for(auto scope:{kAudioObjectPropertyScopeInput,kAudioObjectPropertyScopeOutput}){if(status)break;const UInt32 enabled=(scope==kAudioObjectPropertyScopeOutput)==writer;AudioHardwareIOProcStreamUsage usage{reinterpret_cast<void*>(proc),1,{enabled}};auto a=address(kAudioDevicePropertyIOProcStreamUsage,scope);status=AudioObjectSetPropertyData(device,&a,0,nullptr,sizeof(usage),&usage);UInt32 bytes=sizeof(usage);if(!status)status=AudioObjectGetPropertyData(device,&a,0,nullptr,&bytes,&usage);if(!status&&(bytes!=sizeof(usage)||usage.mNumberStreams!=1||usage.mStreamIsOn[0]!=enabled))status=kAudioHardwareIllegalOperationError;}return status;}
    OSStatus start(){const auto status=AudioDeviceStart(device,proc);started=status==0;return status;}
    OSStatus stop(){if(!started)return noErr;const auto status=AudioDeviceStop(device,proc);started=false;return status;}
    OSStatus close(){auto status=stop();if(proc){const auto next=AudioDeviceDestroyIOProcID(device,proc);if(!status)status=next;proc=nullptr;}return status;}
    ~Client(){close();}
};
struct LegacyControls {
    AudioObjectID device=0;std::array<Float32,2> volume{};std::array<UInt32,2> mute{};bool saved=false,changed=false;
    OSStatus prepare(AudioObjectID id){device=id;const std::array<UInt32,2> scopes{kAudioObjectPropertyScopeInput,kAudioObjectPropertyScopeOutput};
        for(unsigned i=0;i<2;++i)if(!get(device,kAudioDevicePropertyVolumeScalar,volume[i],scopes[i])||!get(device,kAudioDevicePropertyMute,mute[i],scopes[i]))return kAudioHardwareIllegalOperationError;
        saved=true;const Float32 unity=1;const UInt32 unmuted=0;
        for(unsigned i=0;i<2;++i){changed=true;auto a=address(kAudioDevicePropertyVolumeScalar,scopes[i]);auto status=AudioObjectSetPropertyData(device,&a,0,nullptr,4,&unity);if(status)return status;a=address(kAudioDevicePropertyMute,scopes[i]);status=AudioObjectSetPropertyData(device,&a,0,nullptr,4,&unmuted);if(status)return status;Float32 actual=0;UInt32 m=1;if(!get(device,kAudioDevicePropertyVolumeScalar,actual,scopes[i])||actual!=1||!get(device,kAudioDevicePropertyMute,m,scopes[i])||m!=0)return kAudioHardwareIllegalOperationError;}return noErr;
    }
    bool restore(){if(!saved||!changed)return true;bool pass=true;const std::array<UInt32,2> scopes{kAudioObjectPropertyScopeInput,kAudioObjectPropertyScopeOutput};
        for(unsigned i=0;i<2;++i){auto a=address(kAudioDevicePropertyVolumeScalar,scopes[i]);if(AudioObjectSetPropertyData(device,&a,0,nullptr,4,&volume[i]))pass=false;a=address(kAudioDevicePropertyMute,scopes[i]);if(AudioObjectSetPropertyData(device,&a,0,nullptr,4,&mute[i]))pass=false;Float32 actual=0;UInt32 m=0;if(!get(device,kAudioDevicePropertyVolumeScalar,actual,scopes[i])||actual!=volume[i]||!get(device,kAudioDevicePropertyMute,m,scopes[i])||m!=mute[i])pass=false;}
        if(pass)changed=false;return pass;
    }
    ~LegacyControls(){restore();}
};
template<size_t N> uint64_t percentile(const std::array<std::atomic<uint64_t>,N>& h,uint64_t count,unsigned percent){uint64_t total=0;const auto target=(count*percent+99)/100;for(size_t i=0;i<N;++i){total+=h[i];if(total>=target)return i;}return N-1;}
}
int main(int argc,char** argv){std::signal(SIGTERM,stopLatency);std::signal(SIGINT,stopLatency);std::string uid,path,guardPath;bool guardOnly=false;bool authorized=false,requireIdle=false,legacy=false,normalize=false;int duration=20,quantum=256;for(int i=1;i<argc;++i){const std::string arg=argv[i];if(arg=="--guard-only")guardOnly=true;else if(arg=="--authorize-synthetic")authorized=true;else if(arg=="--require-idle")requireIdle=true;else if(arg=="--legacy-baseline")legacy=true;else if(arg=="--normalize-legacy-controls")normalize=true;else if(i+1<argc){const std::string v=argv[++i];if(arg=="--guard-log")guardPath=v;else if(arg=="--uid")uid=v;else if(arg=="--json")path=v;else if(arg=="--duration")duration=atoi(v.c_str());else if(arg=="--quantum")quantum=atoi(v.c_str());else return 2;}else return 2;}
    if((guardOnly&&(guardPath.empty()||normalize))||(normalize&&!legacy)||!authorized||!requireIdle||path.empty()||duration<1||duration>3600||(quantum!=128&&quantum!=256&&quantum!=512&&quantum!=1024)||!(legacy?uid=="BlackHole2ch_UID":uid=="audio.between.virtual-microphone.native.v1"))return 2;const int fd=open(path.c_str(),O_WRONLY|O_CREAT|O_EXCL,0600);if(fd<0)return 2;
    std::vector<AudioObjectID> devices;AudioObjectID device=0;bool valid=ids(1,kAudioHardwarePropertyDevices,devices);for(auto id:devices)if(string(id,kAudioDevicePropertyDeviceUID)==uid){if(device)valid=false;device=id;}UInt32 in=0,out=0,transport=0,original=0,actual=0;Float64 rate=0;std::string reason;
    valid=valid&&device&&channels(device,kAudioObjectPropertyScopeInput,in)&&channels(device,kAudioObjectPropertyScopeOutput,out)&&in==2&&out==2&&get(device,kAudioDevicePropertyTransportType,transport)&&transport==kAudioDeviceTransportTypeVirtual&&get(device,kAudioDevicePropertyNominalSampleRate,rate)&&rate==48000&&formats(device,kAudioObjectPropertyScopeInput)&&formats(device,kAudioObjectPropertyScopeOutput)&&get(device,kAudioDevicePropertyBufferFrameSize,original);
    if(!valid||!idle(device,reason)){const std::string s="{\"status\":\"BLOCKED\",\"reason\":\"exact UID/capability/idle validation failed\"}\n";write(fd,s.data(),s.size());close(fd);return 3;}
    metaxyqa::GuardLog guard(guardPath,uid,guardOnly);
    if(!guard.ok())return 3;
    if(guardOnly){const bool ok=metaxyqa::guardOnly(device,reason,guard,duration,interrupted);const std::string result=std::string("{\"status\":\"")+(ok?"PASS":"FAIL")+"\",\"guardOnly\":true}\n";const auto n=write(fd,result.data(),result.size());close(fd);return ok&&n==ssize_t(result.size())?0:1;}
    LegacyControls controls;OSStatus status=normalize?controls.prepare(device):0;const UInt32 requested=quantum;auto a=address(kAudioDevicePropertyBufferFrameSize);if(!status&&original!=requested)status=AudioObjectSetPropertyData(device,&a,0,nullptr,4,&requested);if(!status&&(!get(device,kAudioDevicePropertyBufferFrameSize,actual)||actual!=requested))status=kAudioHardwareIllegalOperationError;
    State state;mach_timebase_info_data_t tb{};mach_timebase_info(&tb);state.nanosPerTick=static_cast<long double>(tb.numer)/tb.denom;Client writer,reader;writer.state=reader.state=&state;writer.device=reader.device=device;writer.writer=true;const auto began=std::chrono::steady_clock::now();bool intruder=false;
    if(!status)status=writer.configure();if(!status)status=reader.configure();if(!status)status=reader.start();if(!status)status=writer.start();
    const auto activeBegan=std::chrono::steady_clock::now(),activeEnd=activeBegan+std::chrono::seconds(duration);
    auto nextGuard=activeBegan+std::chrono::seconds(1);
    while(std::chrono::steady_clock::now()<activeEnd&&!status&&!intruder&&!interrupted){std::this_thread::sleep_until(std::min(activeEnd,nextGuard));nextGuard+=std::chrono::seconds(1);if(!guard.tick(device,reason,true,nextGuard-std::chrono::seconds(1)))intruder=true;}
    const bool guardComplete=guard.finish(!status&&!intruder&&!interrupted);
    const auto activeSignalSeconds=std::chrono::duration<double>(std::chrono::steady_clock::now()-activeBegan).count();
    if(interrupted&&!status)status=kAudioHardwareIllegalOperationError;
    auto next=writer.stop();if(!status)status=next;std::this_thread::sleep_for(std::chrono::seconds(1));next=reader.close();if(!status)status=next;next=writer.close();if(!status)status=next;
    OSStatus restore=0;if(original!=requested)restore=AudioObjectSetPropertyData(device,&a,0,nullptr,4,&original);UInt32 restored=0;const bool restoredOK=!restore&&get(device,kAudioDevicePropertyBufferFrameSize,restored)&&restored==original;
    const bool controlsRestored=controls.restore();
    const bool zeroCoverageComplete=state.zeroRanges.completeAndClean(state.producerBounds)&&state.readerBounds.contiguous()&&state.zeroRanges.total==state.silence&&state.readerBounds.frames==state.matched+state.silence+state.bad&&state.lag[0]==state.matched;
    const bool pass=guardComplete&&zeroCoverageComplete&&activeSignalSeconds>=duration&&controlsRestored&&!status&&!intruder&&restoredOK&&writer.callbacks>0&&reader.callbacks>0&&state.matched>0&&state.bad==0&&state.invalid==0&&state.gaps==0;UInt32 inputLatency=0,outputLatency=0,inputSafety=0,outputSafety=0;const bool latencyProperties=get(device,kAudioDevicePropertyLatency,inputLatency,kAudioObjectPropertyScopeInput)&&get(device,kAudioDevicePropertyLatency,outputLatency,kAudioObjectPropertyScopeOutput)&&get(device,kAudioDevicePropertySafetyOffset,inputSafety,kAudioObjectPropertyScopeInput)&&get(device,kAudioDevicePropertySafetyOffset,outputSafety,kAudioObjectPropertyScopeOutput);
    std::ostringstream s;s.precision(17);s<<"{\"status\":\""<<(pass?"PASS":"FAIL")<<"\",\"uid\":\""<<uid<<"\",\"legacyBaseline\":"<<(legacy?"true":"false")<<",\"legacyControlsNormalized\":"<<(normalize?"true":"false")<<",\"legacyControlsRestored\":"<<(controlsRestored?"true":"false")<<",\"savedLegacyInputVolume\":"<<controls.volume[0]<<",\"savedLegacyOutputVolume\":"<<controls.volume[1]<<",\"quantum\":"<<actual<<",\"quantumRestored\":"<<(restoredOK?"true":"false")<<",\"durationSeconds\":"<<std::chrono::duration<double>(std::chrono::steady_clock::now()-began).count()<<",\"activeSignalSeconds\":"<<activeSignalSeconds<<",\"osStatus\":"<<status<<",\"otherConsumerDetected\":"<<(intruder?"true":"false")<<",\"matchedFrames\":"<<state.matched<<",\"zeroCoverageComplete\":"<<(zeroCoverageComplete?"true":"false")<<",\"zeroCoverage\":"<<state.zeroRanges.json(state.producerBounds,state.readerBounds)<<",\"silentFrames\":"<<state.silence<<",\"mismatches\":"<<state.bad<<",\"invalid\":"<<state.invalid<<",\"timelineGaps\":"<<state.gaps<<",\"sampleTransportLatencyFrames\":{\"p50\":"<<percentile(state.lag,state.matched,50)<<",\"p95\":"<<percentile(state.lag,state.matched,95)<<",\"p99\":"<<percentile(state.lag,state.matched,99)<<"},\"clientDeliveryLatencyMilliseconds\":{\"definition\":\"reader callback entry minus producing callback entry for the exact decoded absolute source frame; 10 us bins; includes HAL/client scheduling, not callback execution time\",\"p50\":"<<percentile(state.wall,state.matched,50)/100.0<<",\"p95\":"<<percentile(state.wall,state.matched,95)/100.0<<",\"p99\":"<<percentile(state.wall,state.matched,99)/100.0<<",\"max\":"<<state.maxWallNS/1000000.0<<"},\"latencyPropertiesComplete\":"<<(latencyProperties?"true":"false")<<",\"inputLatencyFrames\":"<<inputLatency<<",\"outputLatencyFrames\":"<<outputLatency<<",\"inputSafetyFrames\":"<<inputSafety<<",\"outputSafetyFrames\":"<<outputSafety<<",\"lagHistogram\":[";for(unsigned i=0;i<state.lag.size();++i)if(state.lag[i])s<<"{\"frames\":"<<i<<",\"count\":"<<state.lag[i]<<"},";auto data=s.str();if(data.back()==',')data.pop_back();data+="]}\n";const auto written=write(fd,data.data(),data.size());close(fd);printf("status=%s matched=%llu p95_ms=%.2f\n",pass?"PASS":"FAIL",(unsigned long long)state.matched.load(),percentile(state.wall,state.matched,95)/100.0);return pass&&written==ssize_t(data.size())?0:1;
}
