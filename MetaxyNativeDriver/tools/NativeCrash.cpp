// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original synthetic QA.
// Separate spawned HAL clients; only the parent kills its own child PIDs.
#include "ProbeHAL.hpp"
#include <array>
#include <atomic>
#include <bit>
#include <chrono>
#include <cmath>
#include <csignal>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <poll.h>
#include <spawn.h>
#include <sstream>
#include <sys/stat.h>
#include <sys/wait.h>
#include <thread>
extern char** environ;
using namespace between::probe;
namespace {
constexpr const char* nativeUID="audio.between.virtual-microphone.native.v1";
std::string selectedUID=nativeUID;
constexpr std::array<std::array<float,2>,4> markers{{{0,0},{0,0},{0.015625f,-0.0234375f},{0.03125f,-0.046875f}}};
AudioObjectID exactDevice(){std::vector<AudioObjectID> all;AudioObjectID result=0;if(!ids(1,kAudioHardwarePropertyDevices,all))return 0;for(auto id:all)if(string(id,kAudioDevicePropertyDeviceUID)==selectedUID){if(result)return 0;result=id;}UInt32 in=0,out=0,t=0;Float64 r=0;return result&&channels(result,kAudioObjectPropertyScopeInput,in)&&channels(result,kAudioObjectPropertyScopeOutput,out)&&in==2&&out==2&&get(result,kAudioDevicePropertyTransportType,t)&&t==kAudioDeviceTransportTypeVirtual&&get(result,kAudioDevicePropertyNominalSampleRate,r)&&r==48000&&formats(result,kAudioObjectPropertyScopeInput)&&formats(result,kAudioObjectPropertyScopeOutput)?result:0;}
struct Worker {
    bool writer=false;unsigned marker=2;std::atomic<unsigned> mode{1};
    std::atomic<uint64_t> callbacks{0},frames{0},invalid{0},gaps{0};
    std::array<std::atomic<uint64_t>,4> checked{},bad{};uint64_t previous=UINT64_MAX;UInt32 previousN=0;
    static OSStatus io(AudioDeviceID,const AudioTimeStamp*,const AudioBufferList* input,const AudioTimeStamp* inTime,AudioBufferList* output,const AudioTimeStamp* outTime,void* opaque){auto& w=*static_cast<Worker*>(opaque);const auto* list=w.writer?output:input;const auto* time=w.writer?outTime:inTime;
        if(!time||!(time->mFlags&kAudioTimeStampSampleTimeValid)||!(time->mFlags&kAudioTimeStampHostTimeValid)||!std::isfinite(time->mSampleTime)||time->mSampleTime<0||time->mSampleTime!=std::floor(time->mSampleTime)||!list||list->mNumberBuffers!=1){++w.invalid;return noErr;}
        const auto& b=list->mBuffers[0];if(!b.mData||b.mNumberChannels!=2||!b.mDataByteSize||b.mDataByteSize%8||b.mDataByteSize>4096*8){++w.invalid;return noErr;}
        const auto n=b.mDataByteSize/8;const auto sample=uint64_t(time->mSampleTime);if(w.previous!=UINT64_MAX&&sample!=w.previous+w.previousN)++w.gaps;w.previous=sample;w.previousN=n;
        const auto m=w.mode.load();uint64_t bad=0;
        for(UInt32 i=0;i<n;++i){if(w.writer)std::memcpy(static_cast<unsigned char*>(b.mData)+i*8,markers[w.marker].data(),8);else{std::array<float,2> v{};std::memcpy(v.data(),static_cast<const unsigned char*>(b.mData)+i*8,8);if(!std::isfinite(v[0])||!std::isfinite(v[1]))++w.invalid;if(m&&std::bit_cast<uint64_t>(v)!=std::bit_cast<uint64_t>(markers[m]))++bad;}}
        if(!w.writer){w.checked[m].fetch_add(n);w.bad[m].fetch_add(bad);}++w.callbacks;w.frames.fetch_add(n);return noErr;
    }
    std::string report() const{bool pass=callbacks>0&&invalid==0&&gaps==0;for(unsigned i=1;i<4;++i)pass=pass&&bad[i]==0;std::ostringstream s;s<<"{\"pass\":"<<(pass?"true":"false")<<",\"role\":\""<<(writer?"writer":"reader")<<"\",\"callbacks\":"<<callbacks<<",\"frames\":"<<frames<<",\"invalid\":"<<invalid<<",\"gaps\":"<<gaps<<",\"transitionFrames\":"<<checked[0]<<",\"checked\":[";for(unsigned i=0;i<4;++i){if(i)s<<',';s<<checked[i];}s<<"],\"mismatches\":[";for(unsigned i=0;i<4;++i){if(i)s<<',';s<<bad[i];}s<<"]}";return s.str();}
};
int worker(const std::string& role,unsigned marker){
    struct stat c{},r{};if(fstat(100,&c)||fstat(101,&r)||!S_ISFIFO(c.st_mode)||!S_ISFIFO(r.st_mode)||marker<1||marker>3)return 2;
    dprintf(2,"child %d resolving device\n",getpid());const auto device=exactDevice();dprintf(2,"child %d resolved %u\n",getpid(),device);Worker w;w.writer=role=="writer";w.marker=marker;w.mode=marker;
    AudioDeviceIOProcID proc=nullptr;unsigned step=1;
    dprintf(2,"child %d creating ioproc\n",getpid());auto status=device?AudioDeviceCreateIOProcID(device,Worker::io,&w,&proc):kAudioHardwareBadDeviceError;
    dprintf(2,"child %d created ioproc %d\n",getpid(),status);for(auto scope:{kAudioObjectPropertyScopeInput,kAudioObjectPropertyScopeOutput}){
        if(status)break;const UInt32 enabled=(scope==kAudioObjectPropertyScopeOutput)==w.writer;
        AudioHardwareIOProcStreamUsage usage{reinterpret_cast<void*>(proc),1,{enabled}};auto a=address(kAudioDevicePropertyIOProcStreamUsage,scope);
        dprintf(2,"child %d usage scope %u\n",getpid(),scope);step=scope==kAudioObjectPropertyScopeInput?2:4;status=AudioObjectSetPropertyData(device,&a,0,nullptr,sizeof(usage),&usage);UInt32 size=sizeof(usage);
        if(!status){++step;status=AudioObjectGetPropertyData(device,&a,0,nullptr,&size,&usage);}
        if(!status&&(size!=sizeof(usage)||usage.mNumberStreams!=1||usage.mStreamIsOn[0]!=enabled))status=kAudioHardwareIllegalOperationError;
    }
    if(!status){step=6;dprintf(2,"child %d starting\n",getpid());status=AudioDeviceStart(device,proc);dprintf(2,"child %d started %d\n",getpid(),status);}
    std::string ack=status?("{\"startupError\":true,\"step\":"+std::to_string(step)+",\"osStatus\":"+std::to_string(status)+"}\n"):"READY\n";write(101,ack.data(),ack.size());
    if(status){if(proc)AudioDeviceDestroyIOProcID(device,proc);return 1;}
    char cmd=0;while(!status&&read(100,&cmd,1)==1){if(cmd=='q')break;if(cmd>='0'&&cmd<='3'){w.mode=unsigned(cmd-'0');write(101,"OK\n",3);}else if(cmd=='s'){UInt32 running=0;get(device,kAudioDevicePropertyDeviceIsRunning,running);AudioTimeStamp stamp{};const auto clockStatus=AudioDeviceGetCurrentTime(device,&stamp);dprintf(2,"child %d snapshot running=%u clockStatus=%d sample=%.0f host=%llu\n",getpid(),running,clockStatus,stamp.mSampleTime,stamp.mHostTime);const auto s=w.report()+"\n";write(101,s.data(),s.size());}else status=kAudioHardwareIllegalOperationError;}
    if(proc){const auto stop=AudioDeviceStop(device,proc),destroy=AudioDeviceDestroyIOProcID(device,proc);if(!status)status=stop?stop:destroy;}
    const auto s=w.report()+"\n";write(101,s.data(),s.size());return status?1:0;
}
struct Child {pid_t pid=0;int command=-1,report=-1;bool live=false;std::string role,startupError;};
std::string line(int fd){std::string out;for(unsigned i=0;i<8192;++i){pollfd p{fd,POLLIN,0};if(poll(&p,1,30000)!=1)return {};char c=0;if(read(fd,&c,1)!=1)return {};if(c=='\n')return out;out+=c;}return {};}
bool send(Child& c,char command,std::string& response){if(!c.live||write(c.command,&command,1)!=1)return false;response=line(c.report);return !response.empty();}
bool spawnChild(const char* executable,Child& c,const char* role,unsigned marker){int commands[2],reports[2];if(pipe(commands))return false;if(pipe(reports)){close(commands[0]);close(commands[1]);return false;}// Keep source pipe descriptors away from the fixed child protocol FDs.
    // Core Audio can already own >=100 descriptors in this parent. Closing an
    // original pipe numbered 100/101 after dup2 would close the child protocol.
    std::array<int*,4> ends{&commands[0],&commands[1],&reports[0],&reports[1]};
    bool copied=true;for(auto* end:ends){const int high=fcntl(*end,F_DUPFD_CLOEXEC,200);if(high<0){copied=false;break;}close(*end);*end=high;}
    if(!copied){for(auto* end:ends)close(*end);return false;}posix_spawn_file_actions_t actions;posix_spawn_file_actions_init(&actions);posix_spawn_file_actions_adddup2(&actions,commands[0],100);posix_spawn_file_actions_adddup2(&actions,reports[1],101);for(int fd:{commands[0],commands[1],reports[0],reports[1]})posix_spawn_file_actions_addclose(&actions,fd);
    const auto value=std::to_string(marker);std::array<char*,7> args{const_cast<char*>(executable),const_cast<char*>("--worker"),const_cast<char*>(role),const_cast<char*>(value.c_str()),const_cast<char*>("--authorize-synthetic"),const_cast<char*>(selectedUID.c_str()),nullptr};const auto result=posix_spawn(&c.pid,executable,&actions,nullptr,args.data(),environ);posix_spawn_file_actions_destroy(&actions);close(commands[0]);close(reports[1]);c.command=commands[1];c.report=reports[0];c.role=role;c.live=result==0;if(!c.live){close(c.command);close(c.report);return false;}const auto ready=line(c.report);if(ready=="READY")return true;
    c.startupError=ready.starts_with("{\"startupError\":")?ready:"{\"startupError\":true,\"step\":0,\"osStatus\":0}";
    kill(c.pid,SIGKILL);int childStatus=0;waitpid(c.pid,&childStatus,0);c.live=false;close(c.command);close(c.report);return false;
}
bool killOwned(Child& c,int signal){if(!c.live)return false;const auto killed=kill(c.pid,signal);int status=0;const auto waited=waitpid(c.pid,&status,0);c.live=false;close(c.command);close(c.report);return killed==0&&waited==c.pid&&WIFSIGNALED(status)&&WTERMSIG(status)==signal;}
bool quit(Child& c,std::string& report){if(!send(c,'q',report))return false;int status=0;const auto waited=waitpid(c.pid,&status,0);c.live=false;close(c.command);close(c.report);return waited==c.pid&&WIFEXITED(status)&&WEXITSTATUS(status)==0;}
}
int main(int argc,char** argv){signal(SIGPIPE,SIG_IGN);if(argc==6&&std::string(argv[1])=="--worker"&&(std::string(argv[2])=="writer"||std::string(argv[2])=="reader")&&std::string(argv[4])=="--authorize-synthetic"){selectedUID=argv[5];if(selectedUID!=nativeUID&&selectedUID!="BlackHole2ch_UID")return 2;return worker(argv[2],unsigned(atoi(argv[3])));}
    std::string path;bool authorized=false,requireIdle=false,negative=false,legacy=false;for(int i=1;i<argc;++i){const std::string arg=argv[i];if(arg=="--authorize-synthetic")authorized=true;else if(arg=="--require-idle")requireIdle=true;else if(arg=="--negative-control")negative=true;else if(arg=="--legacy-baseline")legacy=true;else if(arg=="--uid"&&i+1<argc)selectedUID=argv[++i];else if(arg=="--json"&&i+1<argc)path=argv[++i];else return 2;}if(!authorized||!requireIdle||path.empty()||(selectedUID!=nativeUID&&!(legacy&&selectedUID=="BlackHole2ch_UID")))return 2;const int fd=open(path.c_str(),O_WRONLY|O_CREAT|O_EXCL,0600);if(fd<0)return 2;const auto device=exactDevice();std::string reason;if(!device||!idle(device,reason)){const std::string s="{\"status\":\"BLOCKED\",\"reason\":\"exact native device unavailable or not idle\"}\n";write(fd,s.data(),s.size());close(fd);return 3;}
    std::array<Child,5> children;std::vector<std::string> evidence;bool pass=true,killedProducerA=false,killedProducerB=false,killedConsumer=false;const auto began=std::chrono::steady_clock::now();
    auto start=[&](unsigned index,const char* role,unsigned marker){if(!pass)return;pass=spawnChild(argv[0],children[index],role,marker);if(!pass&&!children[index].startupError.empty())evidence.push_back(children[index].startupError);};
    auto wait=[&](unsigned seconds){for(unsigned tick=0;tick<seconds*2&&pass;++tick){std::this_thread::sleep_for(std::chrono::milliseconds(500));std::vector<pid_t> owned;for(const auto& c:children)if(c.live)owned.push_back(c.pid);if(!idle(device,reason,true,owned))pass=false;}};
    auto mode=[&](unsigned index,char value){std::string r;if(pass)pass=send(children[index],value,r)&&r=="OK";};
    auto snapshot=[&](unsigned index){std::string r;if(pass){pass=send(children[index],'s',r);if(pass){evidence.push_back(r);pass=r.find("\"pass\":true")!=std::string::npos;}}};
    // Explicit one-second transition windows are counted separately. Strict
    // every-frame startup/drain boundaries are covered by NativeSuite N02.
    start(0,"reader",1);wait(2);mode(0,'0');start(1,"writer",negative?3:2);wait(1);mode(0,'2');wait(2);
    mode(0,'0');if(pass)pass=killedProducerA=killOwned(children[1],SIGKILL);wait(1);mode(0,'1');wait(2);
    mode(0,'0');start(2,"writer",3);wait(1);mode(0,'3');wait(2);snapshot(0);
    if(pass)pass=killedConsumer=killOwned(children[0],SIGKILL);wait(1);snapshot(2);start(3,"reader",3);wait(2);snapshot(3);
    mode(3,'0');if(pass)pass=killedProducerB=killOwned(children[2],SIGKILL);wait(1);mode(3,'1');wait(2);snapshot(3);
    std::string report;if(pass){pass=quit(children[3],report);evidence.push_back(report);}
    start(4,"reader",1);wait(2);snapshot(4);if(pass){pass=quit(children[4],report);evidence.push_back(report);}
    // On any failure, terminate only children created by this invocation.
    for(auto& c:children)if(c.live){std::string ignored;if(!quit(c,ignored)){if(c.live)killOwned(c,SIGKILL);}if(!ignored.empty())evidence.push_back(ignored);}
    std::ostringstream s;s<<"{\"status\":\""<<(pass?"PASS":"FAIL")<<"\",\"uid\":\""<<selectedUID<<"\",\"negativeControl\":"<<(negative?"true":"false")<<",\"durationSeconds\":"<<std::chrono::duration<double>(std::chrono::steady_clock::now()-began).count()<<",\"producerSIGKILL\":"<<(killedProducerA&&killedProducerB?"true":"false")<<",\"consumerSIGKILL\":"<<(killedConsumer?"true":"false")<<",\"transitionWindowSeconds\":1,\"transitionPolicy\":\"all frames counted; exact constant oracle suspended only during explicitly commanded marker/drain transitions; N02 covers exact frame boundaries\",\"reports\":[";for(unsigned i=0;i<evidence.size();++i){if(i)s<<',';s<<evidence[i];}s<<"]}\n";const auto data=s.str();const auto written=write(fd,data.data(),data.size());close(fd);printf("status=%s\n",pass?"PASS":"FAIL");return pass&&written==ssize_t(data.size())?0:1;
}
