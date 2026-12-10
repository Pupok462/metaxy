// Copyright (c) 2026 Vladimir Novikov. Original independent N05 diagnostic.
// No stream creation, defaults setter or recovery writes. Exact build identities are required at runtime.
#import <Foundation/Foundation.h>
#include <CoreAudio/CoreAudio.h>
#include <CommonCrypto/CommonDigest.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <signal.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <stdexcept>
#include <string>
#include <vector>

static NSString *const UID = @"audio.between.virtual-microphone.native.v1";
static NSString *SOURCE = nil; // Set once after strict CLI validation, before any HAL call.
static NSString *BINARY = nil;
static const char *IMAGE = nullptr;
static NSArray *DEFAULTS=nil;
static int logFD = -1;
static unsigned writesAttempted = 0, casesPassed = 0;
static void need(bool ok, const char *why) { if (!ok) throw std::runtime_error(why); }
static AudioObjectPropertyAddress addr(AudioObjectPropertySelector s, AudioObjectPropertyScope scope=kAudioObjectPropertyScopeGlobal) { return {s,scope,kAudioObjectPropertyElementMain}; }
static void record(NSDictionary *value) {
    NSMutableDictionary *v=[value mutableCopy]; v[@"unixTime"]=@([[NSDate date] timeIntervalSince1970]);
    NSError *error=nil; NSData *data=[NSJSONSerialization dataWithJSONObject:v options:NSJSONWritingSortedKeys error:&error];
    need(data!=nil,"JSON serialization failed");
    const char *p=(const char *)data.bytes; size_t left=data.length;
    while(left) { ssize_t n=write(logFD,p,left); need(n>0,"evidence write failed"); p+=n; left-=size_t(n); }
    need(write(logFD,"\n",1)==1 && fsync(logFD)==0,"evidence flush failed");
}
template<class T> static T get(AudioObjectID object, AudioObjectPropertySelector s, AudioObjectPropertyScope scope=kAudioObjectPropertyScopeGlobal) {
    T v{}; auto a=addr(s,scope); UInt32 n=sizeof(v); OSStatus rc=AudioObjectGetPropertyData(object,&a,0,nullptr,&n,&v);
    if(rc!=noErr || n!=sizeof(v)) { record(@{@"event":@"read-error",@"object":@(object),@"selector":@(s),@"scope":@(scope),@"osStatus":@(rc),@"bytes":@(n)}); throw std::runtime_error("HAL scalar read failed"); } return v;
}
static std::vector<AudioObjectID> ids(AudioObjectID object, AudioObjectPropertySelector s, AudioObjectPropertyScope scope=kAudioObjectPropertyScopeGlobal) {
    auto a=addr(s,scope); UInt32 n=0; need(AudioObjectGetPropertyDataSize(object,&a,0,nullptr,&n)==noErr && n<=65536 && n%sizeof(AudioObjectID)==0,"HAL list size failed");
    std::vector<AudioObjectID> v(n/sizeof(AudioObjectID)); UInt32 actual=n; AudioObjectID emptyStorage{};
    OSStatus rc=AudioObjectGetPropertyData(object,&a,0,nullptr,&actual,n?v.data():&emptyStorage);
    if(rc!=noErr || actual!=n) {
        record(@{@"event":@"list-read-error",@"object":@(object),@"selector":@(s),@"scope":@(scope),@"requestedBytes":@(n),@"actualBytes":@(actual),@"osStatus":@(rc)});
        throw std::runtime_error("HAL list changed/unavailable");
    }
    return v;
}
static NSString *uid(AudioObjectID device) {
    CFStringRef ref=get<CFStringRef>(device,kAudioDevicePropertyDeviceUID);
    need(ref && CFGetTypeID(ref)==CFStringGetTypeID(),"invalid device UID"); return CFBridgingRelease(ref);
}
static NSDictionary *imageMetadata() {
    int fd=open(IMAGE,O_RDONLY|O_NOFOLLOW|O_NONBLOCK); need(fd>=0,"native image open failed");
    struct stat before{},after{}; bool ok=fstat(fd,&before)==0 && S_ISREG(before.st_mode) && before.st_uid==0 && (before.st_mode&0022)==0 && before.st_nlink==1 && before.st_size>0 && before.st_size<=16*1024*1024;
    std::vector<unsigned char> bytes(ok?size_t(before.st_size):0); size_t got=0;
    while(ok && got<bytes.size()) { ssize_t n=read(fd,bytes.data()+got,bytes.size()-got); if(n<=0)ok=false; else got+=size_t(n); }
    ok=ok && fstat(fd,&after)==0 && before.st_dev==after.st_dev && before.st_ino==after.st_ino && before.st_mode==after.st_mode && before.st_uid==after.st_uid && before.st_size==after.st_size && before.st_mtimespec.tv_sec==after.st_mtimespec.tv_sec && before.st_mtimespec.tv_nsec==after.st_mtimespec.tv_nsec;
    close(fd); need(ok,"native image changed/unreadable"); unsigned char digest[CC_SHA256_DIGEST_LENGTH];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_SHA256(bytes.data(),CC_LONG(bytes.size()),digest);
#pragma clang diagnostic pop
    char hex[65];for(size_t i=0;i<32;++i)std::snprintf(hex+i*2,3,"%02x",digest[i]);NSString *hash=[NSString stringWithUTF8String:hex];
    return @{@"path":[NSString stringWithUTF8String:IMAGE],@"sha256":hash,@"device":@(before.st_dev),@"inode":@(before.st_ino),@"size":@(before.st_size),@"uid":@(before.st_uid),@"mode":@(before.st_mode),@"mtimeSeconds":@(before.st_mtimespec.tv_sec),@"mtimeNanoseconds":@(before.st_mtimespec.tv_nsec)};
}
static NSDictionary *format(AudioStreamBasicDescription f) {
    need(std::isfinite(f.mSampleRate),"nonfinite ASBD");
    return @{@"rate":@(f.mSampleRate),@"formatID":@(f.mFormatID),@"flags":@(f.mFormatFlags),@"bytesPerPacket":@(f.mBytesPerPacket),@"framesPerPacket":@(f.mFramesPerPacket),@"bytesPerFrame":@(f.mBytesPerFrame),@"channels":@(f.mChannelsPerFrame),@"bits":@(f.mBitsPerChannel),@"reserved":@(f.mReserved)};
}
static AudioStreamBasicDescription supported() { AudioStreamBasicDescription f{};f.mSampleRate=48000;f.mFormatID=kAudioFormatLinearPCM;f.mFormatFlags=kAudioFormatFlagsNativeFloatPacked;f.mBytesPerPacket=8;f.mFramesPerPacket=1;f.mBytesPerFrame=8;f.mChannelsPerFrame=2;f.mBitsPerChannel=32;return f; }
struct State { AudioObjectID device=0; std::array<AudioObjectID,2> streams{}; NSDictionary *stable=nil; };
static State snapshot(NSString *label) {
    State s; NSMutableArray *devices=[NSMutableArray array],*processes=[NSMutableArray array],*formats=[NSMutableArray array]; bool idle=true;
    auto ds=ids(kAudioObjectSystemObject,kAudioHardwarePropertyDevices);need(!ds.empty(),"empty device inventory");
    for(auto d:ds) { NSString *u=uid(d); UInt32 run=get<UInt32>(d,kAudioDevicePropertyDeviceIsRunningSomewhere); idle=idle && run==0;
        [devices addObject:@{@"id":@(d),@"uid":u,@"running":@(run)}]; if([u isEqual:UID]) {need(s.device==0,"duplicate native UID");s.device=d;} }
    need(s.device!=0,"native UID absent");
    for(auto p:ids(kAudioObjectSystemObject,kAudioHardwarePropertyProcessObjectList)) { pid_t pid=get<pid_t>(p,kAudioProcessPropertyPID); UInt32 in=get<UInt32>(p,kAudioProcessPropertyIsRunningInput),out=get<UInt32>(p,kAudioProcessPropertyIsRunningOutput);
        need(pid>0,"invalid audio PID"); auto inputs=ids(p,kAudioProcessPropertyDevices,kAudioObjectPropertyScopeInput), outputs=ids(p,kAudioProcessPropertyDevices,kAudioObjectPropertyScopeOutput);
        for(auto d:inputs)need(std::find(ds.begin(),ds.end(),d)!=ds.end(),"unknown process input device");for(auto d:outputs)need(std::find(ds.begin(),ds.end(),d)!=ds.end(),"unknown process output device");
        idle=idle && in==0 && out==0;[processes addObject:@{@"object":@(p),@"pid":@(pid),@"input":@(in),@"output":@(out)}]; }
    NSMutableArray *defaults=[NSMutableArray array];for(auto sel:{kAudioHardwarePropertyDefaultInputDevice,kAudioHardwarePropertyDefaultOutputDevice,kAudioHardwarePropertyDefaultSystemOutputDevice}) {auto d=get<AudioObjectID>(kAudioObjectSystemObject,sel);need(std::find(ds.begin(),ds.end(),d)!=ds.end(),"default outside inventory");[defaults addObject:@{@"selector":@(sel),@"id":@(d),@"uid":uid(d)}];}
    NSArray *expected=DEFAULTS;
    bool pinnedDefaults=true;for(NSUInteger i=0;i<3;++i)pinnedDefaults=pinnedDefaults && [defaults[i][@"uid"] isEqual:expected[i]];
    unsigned i=0;for(auto scope:{kAudioObjectPropertyScopeInput,kAudioObjectPropertyScopeOutput}) {auto streams=ids(s.device,kAudioDevicePropertyStreams,scope);need(streams.size()==1,"expected one stream per direction");s.streams[i++]=streams[0];need(get<AudioObjectID>(streams[0],kAudioObjectPropertyOwner)==s.device,"stream owner mismatch");
        for(auto sel:{kAudioStreamPropertyVirtualFormat,kAudioStreamPropertyPhysicalFormat})[formats addObject:@{@"stream":@(streams[0]),@"scope":@(scope),@"selector":@(sel),@"asbd":format(get<AudioStreamBasicDescription>(streams[0],sel))}]; }
    need(s.streams[0]!=s.streams[1],"duplicate input/output stream");
    CFPropertyListRef ref=get<CFPropertyListRef>(s.device,AudioObjectPropertySelector(0x62747270));need(ref && CFGetTypeID(ref)==CFDictionaryGetTypeID(),"invalid loaded identity");NSDictionary *loaded=CFBridgingRelease(ref);
    NSDictionary *disk=imageMetadata();NSString *hash=disk[@"sha256"]; Float64 rate=get<Float64>(s.device,kAudioDevicePropertyNominalSampleRate);need(std::isfinite(rate),"nonfinite native rate");
    s.stable=@{@"device":@(s.device),@"uid":UID,@"inputStream":@(s.streams[0]),@"outputStream":@(s.streams[1]),@"defaults":defaults,@"formats":formats,@"nominalRate":@(rate),@"binarySHA256":hash,@"imageMetadata":disk,@"loadedSource":loaded[@"sourceManifestSha256"]?:[NSNull null],@"loadedSchemaVersion":loaded[@"schemaVersion"]?:[NSNull null],@"telemetryEnabled":loaded[@"enabled"]?:[NSNull null]};
    record(@{@"event":@"snapshot",@"label":label,@"state":s.stable,@"devices":devices,@"processes":processes,@"strictIdle":@(idle),@"pinnedDefaults":@(pinnedDefaults)});
    need(idle,"active HAL; refuse further writes");need(pinnedDefaults,"defaults differ from explicit approved UIDs");need([loaded[@"schemaVersion"] isEqual:@2] && [hash isEqual:BINARY] && [loaded[@"sourceManifestSha256"] isEqual:SOURCE] && [loaded[@"enabled"] isKindOfClass:[NSNumber class]] && [loaded[@"enabled"] intValue]==0,"exact binary/source or disabled telemetry mismatch");
    need(rate==48000,"nominal rate changed");for(NSDictionary *row in formats)need([row[@"asbd"] isEqual:format(supported())],"supported stream ASBD changed");return s;
}
// Separate client observation: ACK_NO_CHANGE_OBSERVED is never REJECTED.
static bool listenerCleanupFailed=false;
static std::atomic<unsigned> notifications{0};
static OSStatus formatNotice(AudioObjectID, UInt32, const AudioObjectPropertyAddress*, void*) {
    notifications.fetch_add(1,std::memory_order_relaxed);return noErr;
}
struct PropertyListener {
    AudioObjectID object; AudioObjectPropertyAddress property; bool active=false;
    PropertyListener(AudioObjectID o,AudioObjectPropertyAddress p):object(o),property(p) {need(AudioObjectAddPropertyListener(object,&property,formatNotice,nullptr)==noErr,"listener registration failed");active=true;}
    bool remove() {if(!active)return true;active=false;bool ok=AudioObjectRemovePropertyListener(object,&property,formatNotice,nullptr)==noErr;if(!ok)listenerCleanupFailed=true;return ok;}
    ~PropertyListener(){if(active&&!remove())listenerCleanupFailed=true;}
};
static NSDictionary* descriptor(const State& baseline,AudioObjectID object,AudioObjectPropertySelector selector,id requested,UInt32 size,bool invalid) {
    NSString* role=object==baseline.device?@"device":object==baseline.streams[0]?@"input":@"output";
    NSString* property=selector==kAudioDevicePropertyNominalSampleRate?@"nominal":selector==kAudioStreamPropertyVirtualFormat?@"virtual":@"physical";
    return @{@"role":role,@"property":property,@"requested":requested,@"bytes":@(size),@"invalid":@(invalid),@"scope":@(kAudioObjectPropertyScopeGlobal),@"element":@0};
}
static void one(const State& baseline, AudioObjectID object, AudioObjectPropertySelector selector, const void *data, UInt32 bytes, id requested, NSString *name, bool rejection) {
    State before=snapshot([name stringByAppendingString:@"/before"]);need([before.stable isEqual:baseline.stable],"identity/default/state drift before setter");auto a=addr(selector);Boolean settable=false;
    OSStatus query=AudioObjectIsPropertySettable(object,&a,&settable);record(@{@"event":@"settable",@"case":name,@"object":@(object),@"selector":@(selector),@"osStatus":@(query),@"settable":@(settable)});need(query==noErr && settable,"property not writable");
    record(@{@"event":@"write-intent",@"case":name,@"object":@(object),@"selector":@(selector),@"scope":@(a.mScope),@"element":@(a.mElement),@"bytes":@(bytes),@"requested":requested,@"expectRejection":@(rejection),@"descriptor":descriptor(baseline,object,selector,requested,bytes,rejection)});
    notifications.store(0,std::memory_order_relaxed);PropertyListener listener(object,a);
    ++writesAttempted;OSStatus rc=AudioObjectSetPropertyData(object,&a,0,nullptr,bytes,data);
    record(@{@"event":@"write-return",@"case":name,@"osStatus":@(rc)});
    auto settleStart=std::chrono::steady_clock::now(); // Full post-return observation; setter time cannot consume it.
    while(std::chrono::duration<double>(std::chrono::steady_clock::now()-settleStart).count()<2.0) usleep(20000);
    need(listener.remove(),"property listener removal failed");double seconds=std::chrono::duration<double>(std::chrono::steady_clock::now()-settleStart).count();unsigned notices=notifications.load(std::memory_order_relaxed);
    record(@{@"event":@"settle-observation",@"case":name,@"listenerNotifications":@(notices),@"seconds":@(seconds)});
    State after=snapshot([name stringByAppendingString:@"/after"]);bool unchanged=[after.stable isEqual:before.stable];bool unsupportedStream=rejection && (selector==kAudioStreamPropertyVirtualFormat||selector==kAudioStreamPropertyPhysicalFormat);
    NSString* outcome=!rejection&&rc==noErr?@"SUPPORTED_NOOP":rejection&&rc==kAudioDeviceUnsupportedFormatError?@"REJECTED":unsupportedStream&&rc==noErr?@"ACK_NO_CHANGE_OBSERVED":@"UNEXPECTED_STATUS";
    bool observed=unchanged&&notices==0&&seconds>=2.0&&![outcome isEqual:@"UNEXPECTED_STATUS"]&&!listenerCleanupFailed;
    record(@{@"event":@"case-result",@"case":name,@"osStatus":@(rc),@"expectedCallbackOSStatus":@(rejection?OSStatus(kAudioDeviceUnsupportedFormatError):OSStatus(noErr)),@"outcome":outcome,@"unchanged":@(unchanged),@"listenerNotifications":@(notices),@"observationSeconds":@(seconds),@"componentObservationPass":@(observed)});
    need(observed,"client status/state/notification observation mismatch; no recovery writes");++casesPassed;
}
static bool exactSHA256(const char *value) {
    if(std::strlen(value)!=64)return false;
    for(size_t i=0;i<64;++i)if(!((value[i]>='0'&&value[i]<='9')||(value[i]>='a'&&value[i]<='f')))return false;
    return true;
}
static void deadline(int) { _exit(124); } // Missing terminal is FAIL, never inferred PASS.
int main(int argc,char **argv) {
    @autoreleasepool {
        if(argc!=18 || std::strcmp(argv[1],"--uid") || ![[NSString stringWithUTF8String:argv[2]] isEqual:UID] ||
           std::strcmp(argv[3],"--source-manifest-sha256") || !exactSHA256(argv[4]) ||
           std::strcmp(argv[5],"--binary-sha256") || !exactSHA256(argv[6]) ||
           std::strcmp(argv[7],"--image") || argv[8][0]!='/' ||
           std::strcmp(argv[9],"--default-input-uid") || !argv[10][0] ||
           std::strcmp(argv[11],"--default-output-uid") || !argv[12][0] ||
           std::strcmp(argv[13],"--default-system-output-uid") || !argv[14][0] ||
           std::strcmp(argv[15],"--jsonl") || argv[16][0]!='/' || std::strcmp(argv[17],"--authorize-property-probe") || geteuid()==0) {
            std::fprintf(stderr,"usage (non-root): NativeFormatRejection --uid audio.between.virtual-microphone.native.v1 --source-manifest-sha256 SHA256 --binary-sha256 SHA256 --image ABSOLUTE_IMAGE --default-input-uid UID --default-output-uid UID --default-system-output-uid UID --jsonl NEW_ABSOLUTE_FILE --authorize-property-probe\n");return 2;
        }
        SOURCE=[NSString stringWithUTF8String:argv[4]];BINARY=[NSString stringWithUTF8String:argv[6]];IMAGE=argv[8];
        DEFAULTS=@[[NSString stringWithUTF8String:argv[10]],[NSString stringWithUTF8String:argv[12]],[NSString stringWithUTF8String:argv[14]]];
        logFD=open(argv[16],O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600);if(logFD<0)return 2;
        signal(SIGALRM,deadline);alarm(120);
        int rc=1;auto started=std::chrono::steady_clock::now();
        try {
            record(@{@"event":@"start",@"component":@"native-client-observation",@"approvedDefaults":DEFAULTS,@"imagePath":[NSString stringWithUTF8String:IMAGE],@"schemaVersion":@2,@"pid":@(getpid()),@"euid":@(geteuid()),@"nativeUID":UID,@"expectedSource":SOURCE,@"expectedBinary":BINARY,@"noAudioStreams":@YES,@"defaultSetters":@0,@"deadlineSeconds":@120,@"observationWindowSeconds":@2.0});
            State baseline=snapshot(@"initial");
            Float64 nominal=48000;one(baseline,baseline.device,kAudioDevicePropertyNominalSampleRate,&nominal,sizeof(nominal),@(nominal),@"nominal-supported-noop",false);
            for(Float64 rate:{16000.,24000.,44100.})one(baseline,baseline.device,kAudioDevicePropertyNominalSampleRate,&rate,sizeof(rate),@(rate),[NSString stringWithFormat:@"nominal-reject-%.0f",rate],true);
            for(auto stream:baseline.streams)for(auto sel:{kAudioStreamPropertyVirtualFormat,kAudioStreamPropertyPhysicalFormat}) {
                NSString *prefix=[NSString stringWithFormat:@"stream-%u-selector-%u",stream,sel];auto f=supported();one(baseline,stream,sel,&f,sizeof(f),format(f),[prefix stringByAppendingString:@"-supported-noop"],false);
                for(Float64 rate:{16000.,24000.,44100.}) {f=supported();f.mSampleRate=rate;one(baseline,stream,sel,&f,sizeof(f),format(f),[prefix stringByAppendingFormat:@"-rate-%.0f",rate],true);}
                f=supported();f.mChannelsPerFrame=1;f.mBytesPerFrame=f.mBytesPerPacket=4;one(baseline,stream,sel,&f,sizeof(f),format(f),[prefix stringByAppendingString:@"-mono"],true);
                f=supported();f.mFormatFlags=kAudioFormatFlagIsSignedInteger|kAudioFormatFlagIsPacked|kAudioFormatFlagsNativeEndian;f.mBitsPerChannel=16;f.mBytesPerFrame=f.mBytesPerPacket=4;one(baseline,stream,sel,&f,sizeof(f),format(f),[prefix stringByAppendingString:@"-int16"],true);
            }
            State final=snapshot(@"final");need([final.stable isEqual:baseline.stable] && writesAttempted==28 && casesPassed==28 && !listenerCleanupFailed,"incomplete exact case set");
            double elapsed=std::chrono::duration<double>(std::chrono::steady_clock::now()-started).count();need(elapsed<120.0,"client deadline reached before terminal");
            record(@{@"event":@"terminal",@"elapsedSeconds":@(elapsed),@"status":@"PASS_CLIENT_STATE_OBSERVATION",@"casesPassed":@(casesPassed),@"writesAttempted":@(writesAttempted),@"negativeCases":@23,@"supportedNoopControls":@5,@"claim":@"client acknowledgement/current-state observation only; ACK is not driver rejection",@"nativeN05Credit":@0,@"listenerCleanupFailed":@(listenerCleanupFailed)});rc=0;
        } catch(const std::exception& e) {try {record(@{@"event":@"terminal",@"status":@"FAIL",@"reason":[NSString stringWithUTF8String:e.what()],@"casesPassed":@(casesPassed),@"writesAttempted":@(writesAttempted),@"automaticRollback":@NO,@"listenerCleanupFailed":@(listenerCleanupFailed)});} catch(...){} }
        alarm(0);close(logFD);return rc;
    }
}
