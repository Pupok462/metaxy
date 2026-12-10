// Copyright (c) 2026 Vladimir Novikov. All rights reserved.
// Original passive QA observer. No audio API, power assertion or sleep request.
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <mach/mach_time.h>
#include <array>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <fcntl.h>
#include <unistd.h>

namespace {
struct Event { const char* name; uint64_t absolute, continuous; double wall; };
std::array<Event, 256> events;
size_t produced=0, consumed=0;
bool awaitingWake=false, overflow=false;
io_connect_t root=IO_OBJECT_NULL;
volatile std::sig_atomic_t stopped=0;
void stop(int) { stopped=1; }
void append(const char* name) {
    if(produced==events.size()) { overflow=true;return; }
    timespec time{};clock_gettime(CLOCK_REALTIME,&time);
    events[produced++]={name,mach_absolute_time(),mach_continuous_time(),double(time.tv_sec)+double(time.tv_nsec)/1e9};
}
void power(void*,io_service_t,natural_t message,void* argument) {
    // Acknowledge promptly; do not veto sleep or perform IO during early wake.
    if(message==kIOMessageCanSystemSleep || message==kIOMessageSystemWillSleep)
        IOAllowPowerChange(root,reinterpret_cast<intptr_t>(argument));
    switch(message) {
        case kIOMessageCanSystemSleep:append("canSystemSleep");break;
        case kIOMessageSystemWillSleep:awaitingWake=true;append("willSleep");break;
        case kIOMessageSystemWillPowerOn:append("willPowerOn");break;
        case kIOMessageSystemHasPoweredOn:append("hasPoweredOn");awaitingWake=false;break;
        case kIOMessageSystemWillNotSleep:append("willNotSleep");awaitingWake=false;break;
        default:break;
    }
}
void drain(FILE* stream) {
    if(awaitingWake)return; // Early-wake notification must not trigger disk IO.
    while(consumed<produced) {
        const auto& event=events[consumed++];
        std::fprintf(stream,"{\"event\":\"%s\",\"wallSeconds\":%.9f,\"absoluteTicks\":%llu,\"continuousTicks\":%llu}\n",
            event.name,event.wall,(unsigned long long)event.absolute,(unsigned long long)event.continuous);
    }
    std::fflush(stream);
}
}
int main(int argc,char** argv) {
    if(argc!=5 || std::strcmp(argv[1],"--jsonl") || std::strcmp(argv[3],"--timeout"))return 2;
    char* end=nullptr;const long timeout=std::strtol(argv[4],&end,10);
    if(!end || *end || timeout<1 || timeout>7200)return 2;
    const int fd=open(argv[2],O_WRONLY|O_CREAT|O_EXCL,0600);if(fd<0)return 2;
    FILE* stream=fdopen(fd,"w");if(!stream){close(fd);return 2;}
    std::signal(SIGINT,stop);std::signal(SIGTERM,stop);
    IONotificationPortRef port=nullptr;io_object_t notifier=IO_OBJECT_NULL;
    root=IORegisterForSystemPower(nullptr,&port,power,&notifier);
    if(!root || !port || !notifier){std::fprintf(stream,"{\"event\":\"registrationFailed\"}\n");std::fclose(stream);return 3;}
    CFRunLoopAddSource(CFRunLoopGetCurrent(),IONotificationPortGetRunLoopSource(port),kCFRunLoopCommonModes);
    mach_timebase_info_data_t tb{};mach_timebase_info(&tb);
    const auto began=mach_continuous_time();
    std::fprintf(stream,"{\"event\":\"registered\",\"pid\":%d,\"timebaseNumer\":%u,\"timebaseDenom\":%u}\n",getpid(),tb.numer,tb.denom);
    std::fflush(stream);
    while(!stopped && !overflow && (mach_continuous_time()-began)*(long double)tb.numer/tb.denom/1e9L<timeout) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode,.25,true);drain(stream);
    }
    IODeregisterForSystemPower(&notifier);
    CFRunLoopRemoveSource(CFRunLoopGetCurrent(),IONotificationPortGetRunLoopSource(port),kCFRunLoopCommonModes);
    IONotificationPortDestroy(port);IOServiceClose(root);
    awaitingWake=false;drain(stream);
    std::fprintf(stream,"{\"event\":\"stopped\",\"overflow\":%s}\n",overflow?"true":"false");
    std::fclose(stream);return overflow?1:0;
}
