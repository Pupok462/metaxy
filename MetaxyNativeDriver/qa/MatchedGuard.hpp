// Copyright (c) 2026 Vladimir Novikov. Original QA control-thread evidence only.
#pragma once
#include <chrono>
#include <csignal>
#include <fcntl.h>
#include <poll.h>
#include <sstream>
#include <iomanip>
#include <unistd.h>
namespace metaxyqa {
inline double guardHostSeconds(){mach_timebase_info_data_t t{};mach_timebase_info(&t);return double(static_cast<long double>(mach_absolute_time())*t.numer/t.denom/1000000000.L);}
using GuardClock=std::chrono::steady_clock;
inline double guardSeconds(GuardClock::time_point p){return std::chrono::duration<double>(p.time_since_epoch()).count();}
class GuardLog {
    int fd_=-1; bool enabled_=false,good_=true; unsigned count_=0;
public:
    GuardLog(const std::string& path,const std::string& uid,bool idle):enabled_(!path.empty()){
        if(!enabled_)return;
        fd_=open(path.c_str(),O_WRONLY|O_CREAT|O_EXCL,0600);good_=fd_>=0;
        std::ostringstream s;s<<"{\"event\":\"start\",\"pid\":"<<getpid()<<",\"uid\":"<<std::quoted(uid)<<",\"guardOnly\":"<<(idle?"true":"false")<<",\"periodSeconds\":1}";emit(s.str());
    }
    ~GuardLog(){if(fd_>=0)close(fd_);}
    bool ok()const{return good_;}
    bool emit(const std::string& value){if(!enabled_)return true;if(!good_)return false;const auto line=value+"\n";good_=write(fd_,line.data(),line.size())==ssize_t(line.size());return good_;}
    bool tick(AudioObjectID device,std::string& reason,bool selfAllowed,GuardClock::time_point due){
        // Same original predicate, no additional HAL reads. Logging is outside IOProc.
        between::probe::IdleWork work;const double hostBegin=guardHostSeconds();const auto begin=GuardClock::now();const bool accepted=between::probe::idle(device,reason,selfAllowed,{},&work);const auto end=GuardClock::now();const double hostEnd=guardHostSeconds();
        const double late=std::chrono::duration<double>(begin-due).count();
        const bool timing=late>=0&&late<1&&end<due+std::chrono::seconds(1);
        std::ostringstream s;s.precision(17);s<<"{\"event\":\"tick\",\"index\":"<<count_++<<",\"due\":"<<guardSeconds(due)<<",\"begin\":"<<guardSeconds(begin)<<",\"end\":"<<guardSeconds(end)<<",\"hostBegin\":"<<hostBegin<<",\"hostEnd\":"<<hostEnd<<",\"accepted\":"<<(accepted?"true":"false")<<",\"timingOK\":"<<(timing?"true":"false")<<",\"logicalQueries\":"<<work.logicalQueries<<",\"halCalls\":"<<work.dataQueries<<",\"selfCount\":"<<work.selfCount<<",\"selfDeviceLists\":"<<work.selfDeviceLists<<",\"foreign\":[";
        for(unsigned i=0;i<work.foreignPIDs.size();++i){if(i)s<<',';s<<"["<<work.foreignPIDs[i]<<','<<work.foreignDeviceCounts[i]<<']';}s<<"]}";
        return emit(s.str())&&accepted&&timing;
    }
    bool ready(){return emit("{\"event\":\"ready\"}");}
    bool finish(bool accepted){std::ostringstream s;s.precision(17);s<<"{\"event\":\"end\",\"count\":"<<count_<<",\"time\":"<<guardHostSeconds()<<",\"accepted\":"<<(accepted?"true":"false")<<"}";return emit(s.str())&&accepted;}
};
inline bool guardOnly(AudioObjectID device,std::string& reason,GuardLog& log,int duration,volatile std::sig_atomic_t& interrupted){
    // Reached before any LegacyControls, State, Client, setter or IOProc construction.
    const auto began=GuardClock::now();auto next=began;
    if(!log.tick(device,reason,false,next)||!log.ready())return log.finish(false);
    next+=std::chrono::seconds(1);
    while(!interrupted&&GuardClock::now()<began+std::chrono::seconds(duration+90)){
        const auto now=GuardClock::now();if(now>=next){if(!log.tick(device,reason,false,next))return log.finish(false);next+=std::chrono::seconds(1);continue;}
        pollfd input{STDIN_FILENO,POLLIN,0};const int ms=std::max(1,int(std::chrono::duration_cast<std::chrono::milliseconds>(next-now).count()));const int rc=poll(&input,1,ms);
        if(rc<0)return log.finish(false);
        if(rc>0){char c=0;if(!(input.revents&POLLIN)||read(STDIN_FILENO,&c,1)!=1||c!='E')return log.finish(false);return log.finish(GuardClock::now()-began>=std::chrono::seconds(duration));}
    }
    return log.finish(false);
}
}
