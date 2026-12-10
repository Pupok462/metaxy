// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original synthetic tests.
#include "Plugin.hpp"
#include "ProbeSupport.hpp"
#include <CoreAudio/CoreAudio.h>
#include <dlfcn.h>
#include <cstdio>
#include <cstdlib>
#include <vector>
#include <map>
#include <memory>
#include <random>
#include <thread>
#include <chrono>
#include <algorithm>
#include <bit>
#include <unistd.h>
#ifdef METAXY_RT_HOOKS
using GuardFunction=void(*)(bool);
using CountFunction=uint64_t(*)();
using ResetFunction=void(*)();
static GuardFunction guardFunction=nullptr;
static CountFunction countFunction=nullptr;
static ResetFunction resetFunction=nullptr;
struct RT {RT(){guardFunction(true);}~RT(){guardFunction(false);}};
#else
struct RT {};
#endif
static const char* sentinelPath=nullptr;
using namespace between;
static std::atomic<uint64_t> checks{0};
#define CHECK(x) do {++checks;if(!(x)){fprintf(stderr,"FAIL %s:%d %s\n",__FILE__,__LINE__,#x);exit(1);}}while(0)
template<class F> static void test(const char* id,const char* expected,F fn) {
    const auto began=std::chrono::steady_clock::now(); const auto before=checks.load();fn();
    const double elapsed=std::chrono::duration<double>(std::chrono::steady_clock::now()-began).count();
    printf("{\"id\":\"%s\",\"status\":\"PASS\",\"checks\":%llu,\"durationSeconds\":%.6f,\"expected\":\"%s\",\"observed\":\"all assertions matched\"}\n",id,(unsigned long long)(checks.load()-before),elapsed,expected);fflush(stdout);
}
static uint64_t frame(uint64_t epoch,uint64_t sample) {
    // Finite Float32 bit patterns; each channel encodes a different absolute marker.
    const uint32_t a=0x3f000000U|uint32_t((sample*2654435761ULL+epoch*101)&0x7fffff);
    const uint32_t b=0xbf000000U|uint32_t((sample*2246822519ULL+epoch*103)&0x7fffff);
    return uint64_t(a)|(uint64_t(b)<<32);
}
static void core(uint64_t seed) {
    test("TU17","native process inventory accepts empty lists; scoped malformed racing or failed queries fail closed",[&]{
        UInt32 reported=0,returned=0;OSStatus sizeStatus=0,dataStatus=0;unsigned calls=0;
        auto size=[&](AudioObjectID id,const AudioObjectPropertyAddress* a,UInt32,const void*,UInt32* bytes){CHECK(id==123&&a->mSelector==kAudioProcessPropertyDevices&&a->mScope==kAudioObjectPropertyScopeInput);*bytes=reported;return sizeStatus;};
        auto data=[&](AudioObjectID,const AudioObjectPropertyAddress*,UInt32,const void*,UInt32* bytes,void* out){++calls;CHECK(out!=nullptr);if(*bytes>=4)static_cast<AudioObjectID*>(out)[0]=42;*bytes=returned;return dataStatus;};
        std::vector<AudioObjectID> values{99};
        auto read=[&]{return probe::readIDs(123,kAudioProcessPropertyDevices,kAudioObjectPropertyScopeInput,values,size,data);};
        CHECK(read()&&values.empty()&&calls==0);
        reported=returned=4;CHECK(read()&&values==std::vector<AudioObjectID>{42}&&calls==1);
        reported=3;CHECK(!read()&&values.empty()&&calls==1);
        reported=1024*1024+4;CHECK(!read()&&values.empty()&&calls==1);
        reported=4;sizeStatus=kAudioHardwareBadObjectError;CHECK(!read()&&values.empty()&&calls==1);
        sizeStatus=0;returned=0;CHECK(!read()&&values.empty()&&calls==2);
        returned=4;dataStatus=kAudioHardwareIllegalOperationError;CHECK(!read()&&values.empty()&&calls==3);
    });
    auto transport=std::make_unique<Transport>();
    test("TU02","native PCM bits including signed zero extremes and isolated nonfinite preserved",[&]{
        std::vector<uint64_t> x(4096),y(4096);for(size_t i=0;i<x.size();++i)x[i]=frame(1,i);
        x[0]=0x8000000000000000ULL;x[1]=0xff7fffff7f7fffffULL;x[2]=0xff8000007fc00001ULL;
        CHECK(transport->write(1,0,x.size(),x.data()));CHECK(transport->read(1,0,y.size(),y.data()));CHECK(x==y);
        std::mt19937_64 random(seed);
        for(int kind=0;kind<3;++kind){
            for(uint32_t i=0;i<x.size();++i){
                float left=kind==0?(i==17?0.5f:0.f):kind==1?float(i)/8192.f:float(int32_t(random()))/4294967296.f;
                float right=kind==0?(i==31?-0.25f:0.f):kind==1?-float(i)/16384.f:float(int32_t(random()))/4294967296.f;
                x[i]=uint64_t(std::bit_cast<uint32_t>(left))|(uint64_t(std::bit_cast<uint32_t>(right))<<32);
            }
            CHECK(transport->write(4+kind,0,x.size(),x.data()));CHECK(transport->read(4+kind,0,y.size(),y.data()));CHECK(x==y);
        }
    });
    test("TU03","missing holes old epoch and unwritten tail are zero; canaries intact",[&]{
        uint64_t y[6]{9,9,9,9,9,0x9876};CHECK(transport->read(2,0,5,y));for(int i=0;i<5;++i)CHECK(y[i]==0);CHECK(y[5]==0x9876);
        uint64_t x=frame(3,7);CHECK(transport->write(3,7,1,&x));CHECK(transport->read(3,6,3,y));CHECK(y[0]==0&&y[1]==x&&y[2]==0);
    });
    test("TU04","wrap overlap split merge all boundary sizes max plus one rejected",[&]{
        for(uint32_t n:{1,31,64,127,128,255,256,511,512,1024,4096}) {
            std::vector<uint64_t>x(n),y(n+1,0x1234);for(uint32_t i=0;i<n;++i)x[i]=frame(n,capacity-1+i);
            CHECK(transport->write(n,capacity-1,n,x.data()));CHECK(transport->read(n,capacity-1,n,y.data()));
            CHECK(std::equal(x.begin(),x.end(),y.begin()));CHECK(y[n]==0x1234);
            CHECK(transport->write(n,capacity*4-1,n,x.data()));CHECK(transport->read(n,capacity-1,n,y.data()));for(uint32_t i=0;i<n;++i)CHECK(y[i]==0);
        }
        // Random split writes and differently split reads across the ring boundary.
        std::mt19937_64 random(seed);std::vector<uint64_t> x(7000),y(7000);
        for(uint64_t i=0;i<x.size();++i)x[i]=frame(17,capacity-2000+i);
        for(uint32_t pos=0;pos<x.size();){auto n=std::min<uint32_t>(1+random()%511,x.size()-pos);CHECK(transport->write(17,capacity-2000+pos,n,x.data()+pos));pos+=n;}
        for(uint32_t pos=0;pos<y.size();){auto n=std::min<uint32_t>(1+random()%257,y.size()-pos);CHECK(transport->read(17,capacity-2000+pos,n,y.data()+pos));pos+=n;}
        CHECK(x==y);
        uint64_t canary=17;CHECK(!transport->read(1,0,maxFrames+1,&canary));CHECK(canary==17);
    });
    test("TU05","four independent readers with different block sizes receive identical absolute intervals",[&]{
        std::vector<uint64_t>x(4096);for(uint32_t i=0;i<4096;++i)x[i]=frame(41,i);CHECK(transport->write(41,0,4096,x.data()));
        for(uint32_t block:{31,127,256,511}) for(uint32_t pos=0;pos<4096;) {
            const auto n=std::min(block,4096-pos);std::vector<uint64_t>y(n);CHECK(transport->read(41,pos,n,y.data()));CHECK(std::equal(y.begin(),y.end(),x.begin()+pos));pos+=n;
        }
    });
    test("TU06","clock rational oracle boundaries repeated time 8h 24h 30d seed epoch",[&]{
        for(auto tb:{std::pair{1U,1U},std::pair{125U,3U},std::pair{1U,3U}}) {
            Clock clock;clock.configure(tb.first,tb.second);clock.transition(true,100);Stamp last{};
            for(uint64_t ns:{0ULL,1ULL,341333333ULL,341333334ULL,28800000000000ULL,86400000000000ULL,2592000000000000ULL}) {
                const uint64_t ticks=ns*tb.second/tb.first;Stamp a,b;CHECK(clock.timestamp(100+ticks,a));CHECK(clock.timestamp(100+ticks,b));
                // Independent integer rational oracle (implementation uses floating point).
                const unsigned __int128 numerator=static_cast<unsigned __int128>(ticks)*tb.first*48000;
                const unsigned __int128 denominator=static_cast<unsigned __int128>(tb.second)*1000000000*period;
                const uint64_t expected=static_cast<uint64_t>(numerator/denominator)*period;
                const uint64_t hostExpected=100+static_cast<uint64_t>(static_cast<unsigned __int128>(expected)*1000000000*tb.second/(48000ULL*tb.first));
                CHECK(a.sample==expected&&a.host==hostExpected);CHECK(a.sample==b.sample&&a.host==b.host&&a.seed==b.seed);CHECK(a.sample>=last.sample&&a.host>=last.host);last=a;
            }
            auto snapshot=clock.snapshot();clock.transition(false,200);CHECK(!clock.unchanged(snapshot));Stamp a;CHECK(!clock.timestamp(300,a));clock.transition(true,400);CHECK(clock.timestamp(400,a));CHECK(a.seed!=snapshot.seed&&a.sample==0);CHECK(!clock.timestamp(399,a));
        }
    });
    test("TU07","invalid sample times overflow bounds and null buffers fail closed",[&]{
        uint64_t i=0;for(double v:{-1.,0.5,double(NAN),double(INFINITY),double(-INFINITY),4503599627370496.})CHECK(!sampleIndex(v,i));
        CHECK(sampleIndex(0,i)&&i==0);CHECK(sampleIndex(4096,i)&&i==4096);
        CHECK(!transport->write(1,UINT64_MAX,2,&i));CHECK(!transport->read(1,UINT64_MAX,2,&i));CHECK(!transport->read(1,0,1,nullptr));
    });
    (void)seed;
}
using Factory=void*(*)(CFAllocatorRef,CFUUIDRef);
struct Host {
    void* library;
    AudioServerPlugInDriverRef driver;
    AudioServerPlugInDriverInterface* api;
    static inline std::atomic<uint32_t> notifications{0};
    static OSStatus changed(AudioServerPlugInHostRef,AudioObjectID object,UInt32 n,const AudioObjectPropertyAddress* a) {CHECK(object==deviceID&&n==1&&a->mSelector==kAudioDevicePropertyDeviceIsRunning);++notifications;return noErr;}
    static OSStatus copy(AudioServerPlugInHostRef,CFStringRef,CFPropertyListRef* out) {*out=nullptr;return kAudioHardwareUnsupportedOperationError;}
    static OSStatus write(AudioServerPlugInHostRef,CFStringRef,CFPropertyListRef){return kAudioHardwareUnsupportedOperationError;}
    static OSStatus erase(AudioServerPlugInHostRef,CFStringRef){return kAudioHardwareUnsupportedOperationError;}
    static OSStatus request(AudioServerPlugInHostRef,AudioObjectID,UInt64,void*) {CHECK(false);return 0;}
    AudioServerPlugInHostInterface host{changed,copy,write,erase,request};
    explicit Host(const char* path) {
        library=dlopen(path,RTLD_NOW|RTLD_LOCAL);if(!library){fprintf(stderr,"dlopen: %s\n",dlerror());exit(1);}
        const auto factory=reinterpret_cast<Factory>(dlsym(library,"BetweenNativeFactory"));CHECK(factory);
        CHECK(factory(nullptr,nullptr)==nullptr);CHECK(factory(nullptr,IUnknownUUID)==nullptr);
        driver=static_cast<AudioServerPlugInDriverRef>(factory(nullptr,kAudioServerPlugInTypeUUID));CHECK(driver);api=*driver;
        CHECK(api->Initialize(driver,&host)==0);
    }
    void client(UInt32 id,bool add=true){AudioServerPlugInClientInfo c{id,getpid(),true,nullptr};CHECK((add?api->AddDeviceClient:api->RemoveDeviceClient)(driver,deviceID,&c)==0);}
    void start(UInt32 id){CHECK(api->StartIO(driver,deviceID,id)==0);}
    void stop(UInt32 id){CHECK(api->StopIO(driver,deviceID,id)==0);}
    OSStatus io(bool read,double sample,uint32_t n,void* data,AudioTimeStampFlags flags=kAudioTimeStampSampleTimeValid) {
        AudioServerPlugInIOCycleInfo c{};c.mInputTime.mSampleTime=sample;c.mOutputTime.mSampleTime=sample;c.mInputTime.mFlags=flags;c.mOutputTime.mFlags=flags;
        [[maybe_unused]] RT guard;return api->DoIOOperation(driver,deviceID,read?inputID:outputID,1,read?kAudioServerPlugInIOOperationReadInput:kAudioServerPlugInIOOperationWriteMix,n,&c,data,nullptr);
    }
};
static const AudioObjectPropertySelector selectors[]={
    kAudioObjectPropertyBaseClass,kAudioObjectPropertyClass,kAudioObjectPropertyOwner,kAudioObjectPropertyName,kAudioObjectPropertyManufacturer,kAudioObjectPropertyOwnedObjects,
    kAudioPlugInPropertyBundleID,kAudioPlugInPropertyDeviceList,kAudioPlugInPropertyTranslateUIDToDevice,kAudioPlugInPropertyResourceBundle,
    kAudioDevicePropertyDeviceUID,kAudioDevicePropertyModelUID,kAudioDevicePropertyTransportType,kAudioDevicePropertyClockDomain,kAudioDevicePropertyDeviceIsAlive,kAudioDevicePropertyDeviceIsRunning,kAudioDevicePropertyIsHidden,kAudioDevicePropertyClockIsStable,kAudioDevicePropertyClockAlgorithm,kAudioDevicePropertyZeroTimeStampPeriod,kAudioDevicePropertyNominalSampleRate,kAudioDevicePropertyAvailableNominalSampleRates,kAudioObjectPropertyControlList,kAudioDevicePropertyRelatedDevices,kAudioDevicePropertyIcon,kAudioDevicePropertyStreams,kAudioDevicePropertyLatency,kAudioDevicePropertySafetyOffset,kAudioDevicePropertyDeviceCanBeDefaultDevice,kAudioDevicePropertyDeviceCanBeDefaultSystemDevice,kAudioDevicePropertyPreferredChannelsForStereo,
    kAudioStreamPropertyIsActive,kAudioStreamPropertyDirection,kAudioStreamPropertyTerminalType,kAudioStreamPropertyStartingChannel,kAudioStreamPropertyLatency,kAudioStreamPropertyVirtualFormat,kAudioStreamPropertyPhysicalFormat,kAudioStreamPropertyAvailableVirtualFormats,kAudioStreamPropertyAvailablePhysicalFormats,
    kAudioObjectPropertyCustomPropertyInfoList,'bten','btrp',kAudioDevicePropertyStreamConfiguration,kAudioDevicePropertyBufferFrameSize,kAudioDevicePropertyIOProcStreamUsage,0x7fffffff};
static void hostTests(Host& h) {
    auto d=h.driver;auto* a=h.api;
    test("TU18","optional metadata is bounded atomic and PCM-free; controls require idle and payload ownership is explicit",[&]{
        auto telemetry=std::make_unique<Telemetry>();
        CHECK(sizeof(Telemetry)<512*1024);telemetry->reset();
        {[[maybe_unused]] RT guard;telemetry->record(100,123,456,2,1,256);}
        CHECK(telemetry->count()==1&&telemetry->maximum()>=23&&telemetry->maximum()<=46);
        Telemetry::Event event;CHECK(telemetry->event(0,event)&&event.sample==456&&event.operation==1&&event.frames==256&&event.ordinal==1);
        std::array<std::thread,4> writers;
        for(unsigned i=0;i<4;++i)writers[i]=std::thread([&,i]{for(unsigned n=0;n<10000;++n)telemetry->record(n,n+20+i,n,i,2,128);});
        for(auto& writer:writers)writer.join();CHECK(telemetry->count()==40001&&telemetry->maximum()>=23);
        uint64_t total=0;for(unsigned i=0;i<Telemetry::histogramSize;++i)total+=telemetry->bin(i);CHECK(total==40001);
        telemetry->reset();CHECK(telemetry->count()==0&&telemetry->maximum()==0);
        AudioObjectPropertyAddress enabled{'bten',kAudioObjectPropertyScopeGlobal,0},report{'btrp',kAudioObjectPropertyScopeGlobal,0};UInt32 used=0;CFNumberRef number=nullptr;int32_t value=-1;
        CHECK(a->GetPropertyData(d,deviceID,0,&enabled,0,nullptr,sizeof(number),&used,&number)==0&&number);
        CHECK(CFNumberGetValue(number,kCFNumberSInt32Type,&value)&&value==0);CFRelease(number);
        auto setEnabled=[&](int32_t integer){auto n=CFNumberCreate(kCFAllocatorDefault,kCFNumberSInt32Type,&integer);auto status=a->SetPropertyData(d,deviceID,0,&enabled,0,nullptr,sizeof(n),&n);CFRelease(n);return status;};
        CHECK(setEnabled(2)!=0);CHECK(setEnabled(1)==0);
        h.client(18);h.start(18);CHECK(setEnabled(0)!=0);
        uint64_t samples[256]{};CHECK(h.io(false,0,256,samples)==0);CHECK(h.io(true,delay,256,samples)==0);
        AudioServerPlugInIOCycleInfo cycle{};Float64 ts;UInt64 ht,seed;
        {[[maybe_unused]] RT guard;
         CHECK(a->GetZeroTimeStamp(d,deviceID,18,&ts,&ht,&seed)==0);
         CHECK(a->BeginIOOperation(d,deviceID,18,kAudioServerPlugInIOOperationCycle,256,&cycle)==0);
         CHECK(a->EndIOOperation(d,deviceID,18,kAudioServerPlugInIOOperationCycle,256,&cycle)==0);}
        h.stop(18);h.client(18,false);
        CFDictionaryRef dictionary=nullptr;CHECK(a->GetPropertyData(d,deviceID,0,&report,0,nullptr,sizeof(dictionary),&used,&dictionary)==0&&dictionary);
        CHECK(CFGetTypeID(dictionary)==CFDictionaryGetTypeID());int64_t count=0;
        CHECK(CFNumberGetValue(static_cast<CFNumberRef>(CFDictionaryGetValue(dictionary,CFSTR("count"))),kCFNumberSInt64Type,&count)&&count==5);
        CHECK(CFArrayGetCount(static_cast<CFArrayRef>(CFDictionaryGetValue(dictionary,CFSTR("events"))))==5);CFRelease(dictionary);
        CHECK(setEnabled(0)==0);
    });
    test("TU01","fixed ASBD incompatible rates channels and encodings rejected without mutation",[&]{
        for(auto stream:{inputID,outputID})for(auto selector:{kAudioStreamPropertyVirtualFormat,kAudioStreamPropertyPhysicalFormat}) {
            AudioObjectPropertyAddress p{selector,kAudioObjectPropertyScopeGlobal,0};const auto good=format();
            CHECK(a->SetPropertyData(d,stream,0,&p,0,nullptr,sizeof(good),&good)==0);
            for(int variant=0;variant<4;++variant){auto bad=good;if(variant==0)bad.mSampleRate=44100;if(variant==1)bad.mChannelsPerFrame=1;if(variant==2)bad.mBitsPerChannel=16;if(variant==3)bad.mFormatFlags=0;CHECK(a->SetPropertyData(d,stream,0,&p,0,nullptr,sizeof(bad),&bad)!=0);}
            AudioStreamBasicDescription actual{};UInt32 used=0;CHECK(a->GetPropertyData(d,stream,0,&p,0,nullptr,sizeof(actual),&used,&actual)==0);CHECK(validFormat(actual));
        }
    });
    test("TU08","1000 balanced device leases and coalesced HAL client handoff preserve epoch",[&]{
        for(UInt32 i=0;i<1000;++i){
            h.client(10);h.client(10);h.client(11);h.start(10);h.start(10);
            double sample;UInt64 host,seed,seed2;
            CHECK(a->GetZeroTimeStamp(d,deviceID,10,&sample,&host,&seed)==0);
            h.start(11);h.stop(10);h.stop(10);
            CHECK(a->GetZeroTimeStamp(d,deviceID,11,&sample,&host,&seed2)==0&&seed==seed2);
            h.stop(11);h.stop(11); // stopped duplicate is a no-op, never underflows
            CHECK(a->GetZeroTimeStamp(d,deviceID,11,&sample,&host,&seed2)!=0);
            h.client(10,false);h.client(11,false);
            // Observed real HAL: only first client receives StartIO, it dies,
            // another registered client survives and receives final StopIO.
            h.client(10);h.client(11);h.start(10);
            CHECK(a->GetZeroTimeStamp(d,deviceID,10,&sample,&host,&seed)==0);
            uint64_t marker=frame(i+1,0),actual=0;CHECK(h.io(false,0,1,&marker)==0);
            h.client(10,false);
            CHECK(a->GetZeroTimeStamp(d,deviceID,11,&sample,&host,&seed2)==0&&seed==seed2);
            CHECK(h.io(true,delay,1,&actual)==0&&actual==frame(i+1,0)&&marker==0);
            h.client(12);CHECK(a->GetZeroTimeStamp(d,deviceID,12,&sample,&host,&seed2)==0&&seed==seed2);
            h.stop(11);CHECK(a->GetZeroTimeStamp(d,deviceID,12,&sample,&host,&seed2)!=0);
            actual=123;CHECK(h.io(true,delay,1,&actual)==0&&actual==0);
            h.start(12);CHECK(a->GetZeroTimeStamp(d,deviceID,12,&sample,&host,&seed2)==0&&seed!=seed2);
            actual=123;CHECK(h.io(true,delay,1,&actual)==0&&actual==0);
            h.stop(12);h.client(11,false);h.client(12,false);
        }
        CHECK(a->StartIO(d,deviceID,999)!=0);CHECK(a->StopIO(d,deviceID,999)!=0);
        for(UInt32 id=100;id<228;++id)h.client(id);AudioServerPlugInClientInfo full{999,0,true,nullptr};CHECK(a->AddDeviceClient(d,deviceID,&full)!=0);for(UInt32 id=100;id<228;++id)h.client(id,false);
    });
    test("TU09","property matrix sizes scopes elements CF ownership negative buffers and qualifiers",[&]{
        uint32_t supported=0;
        for(AudioObjectID object:{1U,2U,3U,4U,999U})for(auto selector:selectors)for(AudioObjectPropertyScope scope:std::initializer_list<AudioObjectPropertyScope>{kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyScopeInput,kAudioObjectPropertyScopeOutput,kAudioObjectPropertyScopeWildcard})for(UInt32 element:{0U,1U,UINT32_MAX}) {
            AudioObjectPropertyAddress p{selector,scope,element};const bool exists=a->HasProperty(d,object,0,&p);
            UInt32 qs=0;const void* q=nullptr;CFStringRef target=CFSTR("audio.between.virtual-microphone.native.v1");if(selector==kAudioPlugInPropertyTranslateUIDToDevice){qs=sizeof(target);q=&target;}
            UInt32 size=0;Boolean settable=false;auto status=a->GetPropertyDataSize(d,object,0,&p,qs,q,&size);
            if(!exists){CHECK(status!=0);CHECK(a->IsPropertySettable(d,object,0,&p,&settable)!=0);continue;}
            ++supported;CHECK(status==0&&size<=256);CHECK(a->IsPropertySettable(d,object,0,&p,&settable)==0);
            alignas(8) unsigned char buffer[272];std::memset(buffer,0xa5,sizeof(buffer));UInt32 used=0;
            CHECK(a->GetPropertyData(d,object,0,&p,qs,q,size,&used,buffer)==0);CHECK(used==size);for(size_t j=size;j<sizeof(buffer);++j)CHECK(buffer[j]==0xa5);
            const bool cf=selector==kAudioObjectPropertyName||selector==kAudioObjectPropertyManufacturer||selector==kAudioPlugInPropertyBundleID||selector==kAudioPlugInPropertyResourceBundle||selector==kAudioDevicePropertyDeviceUID||selector==kAudioDevicePropertyModelUID||selector==kAudioDevicePropertyIcon||selector=='btrp'||selector=='bten';
            if(cf){CFTypeRef item;std::memcpy(&item,buffer,sizeof(item));CHECK(item&&CFGetTypeID(item)>0);if(selector==kAudioDevicePropertyIcon)CHECK(CFURLResourceIsReachable(static_cast<CFURLRef>(item),nullptr));}
            if(settable) {CHECK(a->SetPropertyData(d,object,0,&p,0,nullptr,size,buffer)==0);CHECK(a->SetPropertyData(d,object,0,&p,0,nullptr,size-1,buffer)!=0);}
            else CHECK(a->SetPropertyData(d,object,0,&p,0,nullptr,size,buffer)!=0);
            if(cf){CFTypeRef item;std::memcpy(&item,buffer,sizeof(item));CFRelease(item);}
            if(size && selector!=kAudioObjectPropertyOwnedObjects&&selector!=kAudioPlugInPropertyDeviceList&&selector!=kAudioDevicePropertyStreams&&selector!=kAudioDevicePropertyRelatedDevices)CHECK(a->GetPropertyData(d,object,0,&p,qs,q,size-1,&used,buffer)!=0);

        }
        CHECK(supported>70);
        AudioObjectPropertyAddress owned{kAudioObjectPropertyOwnedObjects,kAudioObjectPropertyScopeGlobal,0};UInt32 size;AudioClassID klass=kAudioDeviceClassID;CHECK(a->GetPropertyDataSize(d,deviceID,0,&owned,sizeof(klass),&klass,&size)==0&&size==0);klass=kAudioStreamClassID;CHECK(a->GetPropertyDataSize(d,deviceID,0,&owned,sizeof(klass),&klass,&size)==0&&size==8);
        alignas(8) unsigned char unaligned[sizeof(klass)+1]{};std::memcpy(unaligned+1,&klass,sizeof(klass));
        CHECK(a->GetPropertyDataSize(d,deviceID,0,&owned,sizeof(klass),unaligned+1,&size)==0&&size==8);
    });
    test("TU10","actual factory interface refcount fixed topology configuration and notification lifecycle",[&]{
        void* iface=nullptr;CHECK(a->QueryInterface(d,CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID),&iface)==S_OK&&iface==d);CHECK(a->Release(d)>=1);CHECK(a->QueryInterface(d,CFUUIDGetUUIDBytes(kAudioServerPlugInTypeUUID),&iface)==E_NOINTERFACE&&iface==nullptr);
        CHECK(a->Initialize(d,&h.host)==0);AudioObjectID out=999;AudioServerPlugInClientInfo info{1,0,true,nullptr};CFDictionaryRef description=CFDictionaryCreate(nullptr,nullptr,nullptr,0,nullptr,nullptr);CHECK(a->CreateDevice(d,description,&info,&out)!=0&&out==0);CFRelease(description);CHECK(a->DestroyDevice(d,deviceID)!=0);CHECK(a->PerformDeviceConfigurationChange(d,deviceID,1,nullptr)!=0);CHECK(a->AbortDeviceConfigurationChange(d,deviceID,1,nullptr)!=0);
        const auto before=Host::notifications.load();h.client(1);h.start(1);h.start(1);h.stop(1);h.stop(1);h.client(1,false);CHECK(Host::notifications.load()==before+2);
        // HAL may reuse consumed mixed storage after a resynchronization.
        // The unwritten prefix must stay silent, while a fresh partial refill
        // survives for every reader. This is independent of client scheduling.
        {
            h.client(1);h.start(1);
            constexpr uint32_t half=256,n=2*half;
            std::array<uint64_t,n+1> mix{},received{};
            mix[n]=0x93c7;received[n]=0x6a28;
            for(uint32_t i=0;i<n;++i)mix[i]=frame(94,i);
            CHECK(h.io(false,0,n,mix.data())==0);
            for(unsigned reader=0;reader<4;++reader) {
                CHECK(h.io(true,delay,n,received.data())==0);
                for(uint32_t i=0;i<n;++i)CHECK(received[i]==frame(94,i));
            }
            for(uint32_t i=0;i<half;++i)mix[half+i]=frame(95,capacity+half+i);
            CHECK(h.io(false,capacity,n,mix.data())==0);
            for(unsigned reader=0;reader<4;++reader) {
                CHECK(h.io(true,capacity+delay,n,received.data())==0);
                for(uint32_t i=0;i<n;++i)CHECK(received[i]==(i<half?0:frame(95,capacity+i)));
            }
            for(uint32_t i=0;i<n;++i)CHECK(mix[i]==0);
            CHECK(mix[n]==0x93c7&&received[n]==0x6a28);
            h.stop(1);h.client(1,false);
        }
        for(uint32_t quantum:{128,256,512,1024,4096}) {
            h.client(1);h.start(1);std::vector<uint64_t> input(quantum),output(quantum);
            for(uint64_t cycle=0;cycle<12;++cycle) {
                const uint64_t source=cycle*quantum;
                // Read before this cycle's future write; the exact source is
                // committed two cycles earlier, startup and skipped write zero.
                CHECK(h.io(true,double(source),quantum,input.data())==0);
                for(uint32_t i=0;i<quantum;++i)CHECK(input[i]==(cycle<2||cycle==7?0:frame(93,source+i)));
                for(uint32_t i=0;i<quantum;++i)output[i]=frame(93,source+2*quantum+i);
                if(cycle!=5)CHECK(h.io(false,double(source+2*quantum),quantum,output.data())==0);
            }
            AudioObjectPropertyAddress latency{kAudioDevicePropertyLatency,kAudioObjectPropertyScopeInput,0};UInt32 value=99,used=0;
            CHECK(a->GetPropertyData(d,deviceID,0,&latency,0,nullptr,sizeof(value),&used,&value)==0&&value==0);
            h.stop(1);h.client(1,false);
        }
    });
    test("TU16","invalid operations startup and rate sets preserve subsequent exact PCM",[&]{
        h.client(1);h.start(1);uint64_t x[513],y[514];for(uint32_t i=0;i<513;++i)x[i]=frame(50,i);Boolean will=true,inplace=false;
        CHECK(a->WillDoIOOperation(d,deviceID,1,0x123,&will,&inplace)==0&&!will&&inplace);
        for(double t:{-1.,0.25,double(NAN),double(INFINITY),4503599627370496.}){y[0]=123;CHECK(h.io(true,t,1,y)!=0&&y[0]==0);}
        CHECK(h.io(true,0,1,y,0)!=0);y[0]=123;CHECK(h.io(true,0,4097,y)!=0&&y[0]==123);
        AudioObjectPropertyAddress p{kAudioDevicePropertyNominalSampleRate,kAudioObjectPropertyScopeGlobal,0};double bad=44100;CHECK(a->SetPropertyData(d,deviceID,0,&p,0,nullptr,8,&bad)!=0);
        y[513]=0x9876;CHECK(h.io(false,0,513,x)==0);CHECK(h.io(true,delay,513,y)==0);for(uint32_t i=0;i<513;++i)CHECK(y[i]==frame(50,i)&&x[i]==0);CHECK(y[513]==0x9876);
        CHECK(h.io(true,delay+513,1,y)==0&&y[0]==0);h.stop(1);h.start(1);CHECK(h.io(true,delay,513,y)==0);for(uint32_t i=0;i<513;++i)CHECK(y[i]==0);h.stop(1);h.client(1,false);
    });
    test("TU12","all realtime callbacks exercised with zero intercepted allocation free lock IO sleep",[&]{
#ifdef METAXY_RT_HOOKS
        void* sentinel=dlopen(sentinelPath,RTLD_NOW|RTLD_LOCAL);CHECK(sentinel);
        auto exercise=reinterpret_cast<void(*)()>(dlsym(sentinel,"MetaxyTestForbiddenCalls"));CHECK(exercise);
        {RT guard;exercise();}fprintf(stderr,"RT sentinel intercepted: %llu\n",(unsigned long long)countFunction());CHECK(countFunction()>=10);resetFunction();
        // Same dynamic-library binding as the plugin; a dead interposer cannot yield PASS.
#endif
        h.client(1);h.start(1);uint64_t x[256]{},y[256]{};AudioServerPlugInIOCycleInfo c{};Float64 sample;UInt64 host,seed;
        // TLS and dynamic linkage warmed before measurement.
        h.io(false,0,256,x);h.io(true,delay,256,y);
        for(uint32_t i=0;i<10000;++i){OSStatus one,two,three;{[[maybe_unused]] RT guard;one=a->GetZeroTimeStamp(d,deviceID,1,&sample,&host,&seed);two=a->BeginIOOperation(d,deviceID,1,kAudioServerPlugInIOOperationCycle,256,&c);three=a->EndIOOperation(d,deviceID,1,kAudioServerPlugInIOOperationThread,256,&c);}CHECK(one==0&&two==0&&three==0);CHECK(h.io(false,i*256,256,x)==0);CHECK(h.io(true,i*256+delay,256,y)==0);}
#ifdef METAXY_RT_HOOKS
        CHECK(countFunction()==0);
#else
        printf("{\"instrumentation\":\"sanitizer run; hooks verified by separate instrumented build\"}\n");
#endif
        h.stop(1);h.client(1,false);
    });
}
static void stress(Host& h) {
    test("TU11","concurrent four readers writer properties and lifecycle reset no torn wrong-tag frames",[&]{
        h.client(1);h.start(1);std::atomic<bool> done{false};std::atomic<uint64_t> published{0},errors{0};
        std::thread writer([&]{uint64_t x[64];for(uint64_t pos=0;pos<2000000;pos+=64){for(uint64_t i=0;i<64;++i)x[i]=frame(77,pos+i);if(h.io(false,pos,64,x)!=0)++errors;published.store(pos+64);}done=true;});
        std::vector<std::thread> readers;
        for(int r=0;r<4;++r)readers.emplace_back([&,r]{uint64_t y[127];while(!done.load()){const auto end=published.load();const uint64_t pos=end>512+uint64_t(r*31)?end-512-uint64_t(r*31):0;if(h.io(true,pos+delay,127,y)!=0)++errors;for(uint32_t i=0;i<127;++i)if(y[i]!=0&&y[i]!=frame(77,pos+i))++errors;}});
        std::thread control([&]{for(unsigned i=0;i<2000;++i){AudioServerPlugInClientInfo c{2,getpid(),true,nullptr};if(h.api->AddDeviceClient(h.driver,deviceID,&c)!=0)++errors;if(h.api->StartIO(h.driver,deviceID,2)!=0)++errors;if(h.api->StopIO(h.driver,deviceID,2)!=0)++errors;if(h.api->RemoveDeviceClient(h.driver,deviceID,&c)!=0)++errors;AudioObjectPropertyAddress p{kAudioDevicePropertyDeviceIsRunning,kAudioObjectPropertyScopeGlobal,0};UInt32 out,used;if(h.api->GetPropertyData(h.driver,deviceID,0,&p,0,nullptr,4,&used,&out)!=0)++errors;}});
        writer.join();for(auto& t:readers)t.join();control.join();CHECK(errors==0);
        // A silent inactive implementation must not pass the concurrent oracle.
        uint64_t tail[64];CHECK(h.io(true,2000000-64+delay,64,tail)==0);
        for(uint32_t i=0;i<64;++i)CHECK(tail[i]==frame(77,2000000-64+i));
        h.stop(1);h.client(1,false);
        // Last-stop/reset concurrently with callbacks. Only marker-or-silence permitted.
        h.client(1);h.start(1);done=false;
        std::thread reset([&]{for(unsigned i=0;i<2000;++i){h.api->StopIO(h.driver,deviceID,1);h.api->StartIO(h.driver,deviceID,1);}done=true;});
        uint64_t x=0,y=0;while(!done.load()){x=frame(81,0);CHECK(h.io(false,0,1,&x)==0);CHECK(h.io(true,delay,1,&y)==0);CHECK(y==0||y==frame(81,0));}reset.join();h.stop(1);h.client(1,false);
    });
}
static void fuzz(Host& h,uint64_t seed) {
    std::mt19937_64 random(seed);
    test("TU13","one million independent map-oracle operations retention epoch wrap bounded storage",[&]{
        auto t=std::make_unique<Transport>();std::map<uint64_t,uint64_t> reference;uint64_t epoch=1,next=0;uint64_t x[17],y[18];
        for(uint64_t op=0;op<1000000;++op) {
            if(op%10000==0){++epoch;reference.clear();}
            const uint32_t n=1+random()%17;const bool writing=random()%2;
            if(writing){for(uint32_t i=0;i<n;++i){x[i]=frame(epoch,next+i);reference[next+i]=x[i];}CHECK(t->write(epoch,next,n,x));next+=n;while(!reference.empty()&&reference.begin()->first+capacity<next)reference.erase(reference.begin());}
            else {const uint64_t pos=next>capacity+50?next-capacity-50+random()%(capacity+100):random()%(next+50);y[n]=123;CHECK(t->read(epoch,pos,n,y));for(uint32_t i=0;i<n;++i){auto found=reference.find(pos+i);const uint64_t expected=found==reference.end()||pos+i+capacity<next?0:found->second;CHECK(y[i]==expected);}CHECK(y[n]==123);}
        }
        CHECK(sizeof(Transport)<8*1024*1024);
    });
    test("TU14","100000 ABI property IO format combinations negative corpus canaries clean sanitizer",[&]{
        h.client(1);h.start(1);
        for(uint32_t i=0;i<100000;++i){const AudioObjectID id=1+random()%6;AudioObjectPropertyAddress p{selectors[random()%(sizeof(selectors)/sizeof(*selectors))],random()%2?kAudioObjectPropertyScopeGlobal:kAudioObjectPropertyScopeInput,UInt32(random()%3)};alignas(8) unsigned char data[272];memset(data,0xa5,sizeof(data));UInt32 used=0,size=UInt32(random()%257);CFStringRef target=CFSTR("unrelated-uid");UInt32 qs=p.mSelector==kAudioPlugInPropertyTranslateUIDToDevice?sizeof(target):0;const void* q=qs?&target:nullptr;
            const auto result=h.api->GetPropertyData(h.driver,id,0,&p,qs,q,size,&used,data);for(uint32_t j=size;j<sizeof(data);++j)CHECK(data[j]==0xa5);
            if(!result&&(p.mSelector==kAudioObjectPropertyName||p.mSelector==kAudioObjectPropertyManufacturer||p.mSelector==kAudioPlugInPropertyBundleID||p.mSelector==kAudioPlugInPropertyResourceBundle||p.mSelector==kAudioDevicePropertyDeviceUID||p.mSelector==kAudioDevicePropertyModelUID||p.mSelector==kAudioDevicePropertyIcon||p.mSelector=='btrp'||p.mSelector=='bten')){CFTypeRef value;memcpy(&value,data,sizeof(value));CFRelease(value);}
            if(i%5==0){uint64_t y[3]{7,7,0xfeed};const double times[]{-1.,NAN,INFINITY,0.125,double(random()%100000)};h.io(true,times[random()%5],2,y);CHECK(y[2]==0xfeed);}
        }
        h.stop(1);h.client(1,false);
    });
}
int main(int argc,char** argv) {
    if(argc!=5){fprintf(stderr,"usage: Tests BUNDLE_BINARY suites seed sentinel\n");return 2;}
    sentinelPath=argv[4];
#ifdef METAXY_RT_HOOKS
    guardFunction=reinterpret_cast<GuardFunction>(dlsym(RTLD_DEFAULT,"MetaxyRTGuard"));
    countFunction=reinterpret_cast<CountFunction>(dlsym(RTLD_DEFAULT,"MetaxyRTCount"));
    resetFunction=reinterpret_cast<ResetFunction>(dlsym(RTLD_DEFAULT,"MetaxyRTReset"));
    CHECK(guardFunction&&countFunction&&resetFunction);
#endif
    const std::string suites=argv[2];const auto seed=strtoull(argv[3],nullptr,10);
    if(suites.find("core")!=std::string::npos)core(seed);
    Host h(argv[1]);if(suites.find("host")!=std::string::npos)hostTests(h);
    if(suites.find("stress")!=std::string::npos)stress(h);
    if(suites.find("fuzz")!=std::string::npos)fuzz(h,seed);
    // Do not unload the process-lifetime singleton while any host object could refer to it.
    return 0;
}
