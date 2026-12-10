// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original synthetic QA.
#include "ProbeHAL.hpp"
#include <fcntl.h>
#include <cstdio>
#include <unistd.h>
using namespace between::probe;
int main(int argc,char** argv){
    std::string mode,uid,path;bool authorized=false,requireIdle=false;
    for(int i=1;i<argc;++i){const std::string arg=argv[i];if(arg=="--authorize-synthetic")authorized=true;else if(arg=="--require-idle")requireIdle=true;else if(i+1<argc){const std::string value=argv[++i];if(arg=="--uid")uid=value;else if(arg=="--mode")mode=value;else if(arg=="--plist")path=value;else return 2;}else return 2;}
    if(!authorized||uid!="audio.between.virtual-microphone.native.v1"||(mode!="enable"&&mode!="disable"&&mode!="dump"))return 2;
    std::vector<AudioObjectID> devices;AudioObjectID device=0;if(!ids(1,kAudioHardwarePropertyDevices,devices))return 3;
    for(auto id:devices)if(string(id,kAudioDevicePropertyDeviceUID)==uid){if(device)return 3;device=id;}if(!device)return 3;
    if(mode!="dump"){
        std::string reason;if(!requireIdle||!idle(device,reason)){fprintf(stderr,"known idle native bus required\n");return 3;}
        const int32_t enabled=mode=="enable";auto number=CFNumberCreate(kCFAllocatorDefault,kCFNumberSInt32Type,&enabled);auto a=address('bten');const auto status=AudioObjectSetPropertyData(device,&a,0,nullptr,sizeof(number),&number);CFRelease(number);
        CFNumberRef reply=nullptr;int32_t actual=2;const bool received=get(device,'bten',reply);const bool decoded=received&&reply&&CFGetTypeID(reply)==CFNumberGetTypeID()&&CFNumberGetValue(reply,kCFNumberSInt32Type,&actual);if(reply)CFRelease(reply);const bool pass=!status&&decoded&&actual==enabled;printf("status=%s osStatus=%d enabled=%u\n",pass?"PASS":"FAIL",int(status),actual);return pass?0:1;
    }
    if(path.empty())return 2;const int fd=open(path.c_str(),O_WRONLY|O_CREAT|O_EXCL,0600);if(fd<0)return 2;
    CFPropertyListRef report=nullptr;UInt32 bytes=sizeof(report);auto a=address('btrp');const auto status=AudioObjectGetPropertyData(device,&a,0,nullptr,&bytes,&report);
    if(status||bytes!=sizeof(report)||!report){close(fd);return 1;}
    CFErrorRef error=nullptr;auto data=CFPropertyListCreateData(kCFAllocatorDefault,report,kCFPropertyListXMLFormat_v1_0,0,&error);CFRelease(report);
    if(error)CFRelease(error);if(!data){close(fd);return 1;}
    const auto size=CFDataGetLength(data);const auto written=write(fd,CFDataGetBytePtr(data),size);CFRelease(data);close(fd);return written==size?0:1;
}
