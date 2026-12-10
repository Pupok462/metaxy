// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original read-only HAL inventory.
#include "ProbeHAL.hpp"
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <unistd.h>
using namespace between::probe;
namespace {
std::string quoted(const std::string& text) {
    std::string result="\"";
    for(unsigned char c:text) {
        if(c=='\"'||c=='\\') { result+='\\';result+=c; }
        else if(c<32) { char escaped[7];std::snprintf(escaped,sizeof(escaped),"\\u%04x",c);result+=escaped; }
        else result+=c;
    }
    return result+'\"';
}
const char* boolean(bool value) { return value?"true":"false"; }
void list(const std::vector<AudioObjectID>& values) {
    std::printf("[");for(size_t i=0;i<values.size();++i)std::printf("%s%u",i?",":"",values[i]);std::printf("]");
}
}
int snapshot(unsigned long long sequence) {
    AudioObjectID input=0,output=0,system=0;
    bool defaults=get(kAudioObjectSystemObject,kAudioHardwarePropertyDefaultInputDevice,input);
    defaults=get(kAudioObjectSystemObject,kAudioHardwarePropertyDefaultOutputDevice,output)&&defaults;
    defaults=get(kAudioObjectSystemObject,kAudioHardwarePropertyDefaultSystemOutputDevice,system)&&defaults;
    std::vector<AudioObjectID> devices,processes;
    const bool devicesComplete=ids(kAudioObjectSystemObject,kAudioHardwarePropertyDevices,devices);
    const bool processesComplete=ids(kAudioObjectSystemObject,kAudioHardwarePropertyProcessObjectList,processes);
    bool detailsComplete=true;
    std::printf("{\"observerPID\":%d,\"sequence\":%llu,\"schemaVersion\":1,\"readOnly\":true,\"devicesComplete\":%s,\"processesComplete\":%s,\"defaultsComplete\":%s,\"defaultInputUID\":%s,\"defaultOutputUID\":%s,\"defaultSystemOutputUID\":%s,\"devices\":[",
        getpid(),sequence,boolean(devicesComplete),boolean(processesComplete),boolean(defaults),quoted(string(input,kAudioDevicePropertyDeviceUID)).c_str(),quoted(string(output,kAudioDevicePropertyDeviceUID)).c_str(),quoted(string(system,kAudioDevicePropertyDeviceUID)).c_str());
    bool comma=false;
    for(auto device:devices) {
        UInt32 running=0;const auto uid=string(device,kAudioDevicePropertyDeviceUID);
        const bool known=get(device,kAudioDevicePropertyDeviceIsRunningSomewhere,running)&&!uid.empty();
        detailsComplete=detailsComplete&&known;
        std::printf("%s{\"id\":%u,\"uid\":%s,\"runningKnown\":%s,\"running\":%u}",comma?",":"",device,quoted(uid).c_str(),boolean(known),running);comma=true;
    }
    std::printf("],\"processes\":[");comma=false;
    for(auto process:processes) {
        pid_t pid=0;UInt32 in=0,out=0;std::vector<AudioObjectID> inputs,outputs;
        bool known=get(process,kAudioProcessPropertyPID,pid);
        known=get(process,kAudioProcessPropertyIsRunningInput,in)&&known;
        known=get(process,kAudioProcessPropertyIsRunningOutput,out)&&known;
        known=ids(process,kAudioProcessPropertyDevices,inputs,kAudioObjectPropertyScopeInput)&&known;
        known=ids(process,kAudioProcessPropertyDevices,outputs,kAudioObjectPropertyScopeOutput)&&known;
        // An active direction without visible devices cannot establish isolation.
        known=known&&pid>0&&(!in||!inputs.empty())&&(!out||!outputs.empty());
        detailsComplete=detailsComplete&&known;
        std::printf("%s{\"objectID\":%u,\"pid\":%d,\"known\":%s,\"input\":%u,\"output\":%u,\"inputDevices\":",comma?",":"",process,pid,boolean(known),in,out);
        list(inputs);std::printf(",\"outputDevices\":");list(outputs);std::printf("}");comma=true;
    }
    std::printf("],\"detailsComplete\":%s}\n",boolean(detailsComplete));
    return devicesComplete&&processesComplete&&defaults&&detailsComplete?0:3;
}

// stdin/stdout request protocol. Reading HAL properties cannot start an IOProc.
// A failed/incomplete snapshot is returned intact; the Python strict decision
// rejects it. PID stays stable from before the idle guard until after teardown.
int main(int argc,char** argv) {
    if(argc==1)return snapshot(0);
    if(argc!=2||std::strcmp(argv[1],"--watch-stdin"))return 2;
    char line[128];
    while(std::fgets(line,sizeof(line),stdin)){
        char* end=nullptr;const auto sequence=std::strtoull(line,&end,10);
        if(end==line||(*end!='\n'&&*end!='\0'))return 2;
        snapshot(sequence);std::fflush(stdout);
    }
    return std::ferror(stdin)?3:0;
}
