// Copyright (c) 2026 Vladimir Novikov. Original plugin-local ABI diagnostic.
// Does not call the Core Audio client API, create clients/IOProcs, or start IO.
#import <Foundation/Foundation.h>
#include "Plugin.hpp"
#include <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <signal.h>
#include <unistd.h>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <stdexcept>
#include <vector>
static const char* image=nullptr;
static NSString* binarySHA=nil;
static NSString* sourceSHA=nil;
static int output=-1; static unsigned attempted=0,passed=0,hostCallbacks=0;
static void require(bool ok,const char* why){if(!ok)throw std::runtime_error(why);}
static void record(NSDictionary* row){
 NSMutableDictionary* r=[row mutableCopy];r[@"unixTime"]=@([[NSDate date] timeIntervalSince1970]);
 NSError* e=nil;NSData* b=[NSJSONSerialization dataWithJSONObject:r options:NSJSONWritingSortedKeys error:&e];require(b!=nil,"JSON failed");
 const char* p=(const char*)b.bytes;size_t n=b.length;
 while(n){ssize_t k=write(output,p,n);require(k>0,"write evidence failed");p+=k;n-=size_t(k);}require(write(output,"\n",1)==1&&fsync(output)==0,"flush failed");
}
static NSDictionary* disk(){
 int fd=open(image,O_RDONLY|O_NOFOLLOW|O_NONBLOCK);require(fd>=0,"image open failed");struct stat a{},z{};
 bool ok=fstat(fd,&a)==0&&S_ISREG(a.st_mode)&&a.st_uid==0&&(a.st_mode&0022)==0&&a.st_nlink==1&&a.st_size>0&&a.st_size<=16*1024*1024;
 std::vector<unsigned char> b(ok?size_t(a.st_size):0);size_t n=0;
 while(ok&&n<b.size()){ssize_t k=read(fd,b.data()+n,b.size()-n);if(k<=0)ok=false;else n+=size_t(k);}
 ok=ok&&fstat(fd,&z)==0&&a.st_dev==z.st_dev&&a.st_ino==z.st_ino&&a.st_size==z.st_size&&a.st_mode==z.st_mode&&a.st_uid==z.st_uid&&a.st_mtimespec.tv_sec==z.st_mtimespec.tv_sec&&a.st_mtimespec.tv_nsec==z.st_mtimespec.tv_nsec;close(fd);require(ok,"image unstable/unsafe");
 unsigned char h[32];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
 CC_SHA256(b.data(),CC_LONG(b.size()),h);
#pragma clang diagnostic pop
 char hex[65];for(unsigned i=0;i<32;++i)std::snprintf(hex+2*i,3,"%02x",h[i]);NSString* hash=[NSString stringWithUTF8String:hex];require([hash isEqual:binarySHA],"image SHA mismatch");
 return @{@"path":[NSString stringWithUTF8String:image],@"sha256":hash,@"device":@(a.st_dev),@"inode":@(a.st_ino),@"size":@(a.st_size),@"uid":@(a.st_uid),@"mode":@(a.st_mode),@"mtimeSeconds":@(a.st_mtimespec.tv_sec),@"mtimeNanoseconds":@(a.st_mtimespec.tv_nsec)};
}
static OSStatus changed(AudioServerPlugInHostRef,AudioObjectID,UInt32,const AudioObjectPropertyAddress*){++hostCallbacks;return kAudioHardwareUnsupportedOperationError;}
static OSStatus storageRead(AudioServerPlugInHostRef,CFStringRef,CFPropertyListRef* out){++hostCallbacks;if(out)*out=nullptr;return kAudioHardwareUnsupportedOperationError;}
static OSStatus storageWrite(AudioServerPlugInHostRef,CFStringRef,CFPropertyListRef){++hostCallbacks;return kAudioHardwareUnsupportedOperationError;}
static OSStatus storageErase(AudioServerPlugInHostRef,CFStringRef){++hostCallbacks;return kAudioHardwareUnsupportedOperationError;}
static OSStatus request(AudioServerPlugInHostRef,AudioObjectID,UInt64,void*){++hostCallbacks;return kAudioHardwareUnsupportedOperationError;}
struct Local {
 void* library=nullptr;AudioServerPlugInDriverRef driver=nullptr;AudioServerPlugInDriverInterface* api=nullptr;bool queried=false;
 AudioServerPlugInHostInterface host{changed,storageRead,storageWrite,storageErase,request};
 ~Local(){if(api&&driver){if(queried)api->Release(driver);api->Release(driver);}if(library)dlclose(library);}
 void open(){library=dlopen(image,RTLD_NOW|RTLD_LOCAL);require(library!=nullptr,"dlopen failed");
 using Factory=void*(*)(CFAllocatorRef,CFUUIDRef);auto factory=reinterpret_cast<Factory>(dlsym(library,"BetweenNativeFactory"));require(factory!=nullptr,"factory missing");
 Dl_info info{};require(dladdr(reinterpret_cast<void*>(factory),&info)&&info.dli_fname&&std::strcmp(info.dli_fname,image)==0,"factory image mismatch");
 require(factory(nullptr,nullptr)==nullptr&&factory(nullptr,IUnknownUUID)==nullptr,"wrong factory type accepted");
 driver=static_cast<AudioServerPlugInDriverRef>(factory(nullptr,kAudioServerPlugInTypeUUID));require(driver&&*driver,"factory returned null");api=*driver;void* result=nullptr;
 require(api->QueryInterface(driver,CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID),&result)==S_OK&&result==driver,"QueryInterface mismatch");queried=true;
 require(api->Initialize(driver,&host)==noErr,"Initialize failed");
 }
};
static AudioObjectPropertyAddress address(AudioObjectPropertySelector s){return {s,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};}
template<class T> static T readProperty(Local& l,AudioObjectID object,AudioObjectPropertySelector selector){
 auto a=address(selector);require(l.api->HasProperty(l.driver,object,getpid(),&a),"missing property");UInt32 size=0;
 require(l.api->GetPropertyDataSize(l.driver,object,getpid(),&a,0,nullptr,&size)==noErr&&size==sizeof(T),"property size failed");T value{};UInt32 used=0;
 OSStatus rc=l.api->GetPropertyData(l.driver,object,getpid(),&a,0,nullptr,sizeof(value),&used,&value);require(rc==noErr&&used==sizeof(value),"property read failed");return value;
}
static NSDictionary* asbd(AudioStreamBasicDescription f){require(std::isfinite(f.mSampleRate),"nonfinite ASBD");return @{@"rate":@(f.mSampleRate),@"formatID":@(f.mFormatID),@"flags":@(f.mFormatFlags),@"bytesPerPacket":@(f.mBytesPerPacket),@"framesPerPacket":@(f.mFramesPerPacket),@"bytesPerFrame":@(f.mBytesPerFrame),@"channels":@(f.mChannelsPerFrame),@"bits":@(f.mBitsPerChannel),@"reserved":@(f.mReserved)};}
static NSDictionary* snapshot(Local& l){
 NSMutableArray* formats=[NSMutableArray array];for(auto object:{between::inputID,between::outputID})for(auto selector:{kAudioStreamPropertyVirtualFormat,kAudioStreamPropertyPhysicalFormat}){
 auto f=readProperty<AudioStreamBasicDescription>(l,object,selector);require(between::validFormat(f),"ASBD changed");[formats addObject:@{@"object":@(object),@"selector":@(selector),@"asbd":asbd(f)}];}
 CFStringRef device=readProperty<CFStringRef>(l,between::deviceID,kAudioDevicePropertyDeviceUID);require(device&&CFGetTypeID(device)==CFStringGetTypeID(),"invalid UID");NSString* uid=CFBridgingRelease(device);require([uid isEqual:[NSString stringWithUTF8String:between::uid]],"UID mismatch");
 CFStringRef bundle=readProperty<CFStringRef>(l,kAudioObjectPlugInObject,kAudioPlugInPropertyBundleID);require(bundle&&CFGetTypeID(bundle)==CFStringGetTypeID(),"invalid bundle");NSString* bundleID=CFBridgingRelease(bundle);require([bundleID isEqual:[NSString stringWithUTF8String:between::bundleID]],"bundle mismatch");
 CFDictionaryRef report=readProperty<CFDictionaryRef>(l,between::deviceID,AudioObjectPropertySelector(0x62747270));require(report&&CFGetTypeID(report)==CFDictionaryGetTypeID(),"invalid identity report");NSDictionary* r=CFBridgingRelease(report);
 Float64 rate=readProperty<Float64>(l,between::deviceID,kAudioDevicePropertyNominalSampleRate);auto running=readProperty<UInt32>(l,between::deviceID,kAudioDevicePropertyDeviceIsRunning);
 require(rate==48000&&running==0&&[r[@"sourceManifestSha256"] isEqual:sourceSHA]&&[r[@"schemaVersion"] isEqual:@2]&&[r[@"enabled"] isEqual:@0]&&[r[@"count"] isEqual:@0]&&hostCallbacks==0,"local source/state/telemetry/callback mismatch");
 return @{@"nominalRate":@(rate),@"formats":formats,@"uid":uid,@"bundleID":bundleID,@"sourceManifestSHA256":r[@"sourceManifestSha256"],@"schemaVersion":r[@"schemaVersion"],@"telemetryEnabled":r[@"enabled"],@"callbacks":r[@"count"],@"running":@(running)};
}
static NSDictionary* descriptor(AudioObjectID object,AudioObjectPropertySelector selector,id requested,UInt32 size,bool invalid){
 NSString* role=object==between::deviceID?@"device":object==between::inputID?@"input":@"output";
 NSString* property=selector==kAudioDevicePropertyNominalSampleRate?@"nominal":selector==kAudioStreamPropertyVirtualFormat?@"virtual":@"physical";
 return @{@"role":role,@"property":property,@"requested":requested,@"bytes":@(size),@"invalid":@(invalid),@"scope":@(kAudioObjectPropertyScopeGlobal),@"element":@0};
}
static void one(Local& l,NSDictionary* baseline,AudioObjectID object,AudioObjectPropertySelector selector,const void* value,UInt32 size,id requested,NSString* name,bool invalid){
 auto before=snapshot(l);require([before isEqual:baseline],"pre-case state drift");auto a=address(selector);Boolean writable=false;
 auto query=l.api->IsPropertySettable(l.driver,object,getpid(),&a,&writable);require(query==noErr&&writable,"not settable");
 record(@{@"event":@"setter-intent",@"name":name,@"object":@(object),@"selector":@(selector),@"scope":@(a.mScope),@"element":@(a.mElement),@"requestedBytes":@(size),@"requested":requested,@"invalid":@(invalid),@"descriptor":descriptor(object,selector,requested,size,invalid)});
 ++attempted;OSStatus rc=l.api->SetPropertyData(l.driver,object,getpid(),&a,0,nullptr,size,value);OSStatus expected=invalid?OSStatus(kAudioDeviceUnsupportedFormatError):OSStatus(noErr);
 record(@{@"event":@"setter-return",@"name":name,@"osStatus":@(rc),@"expectedOSStatus":@(expected)});auto after=snapshot(l);bool unchanged=[after isEqual:before];
 record(@{@"event":@"case-result",@"name":name,@"invalid":@(invalid),@"osStatus":@(rc),@"expectedOSStatus":@(expected),@"unchanged":@(unchanged),@"state":after,@"pass":@(unchanged&&rc==expected)});require(unchanged&&rc==expected,"direct ABI setter outcome mismatch");++passed;
}
static bool exactSHA(const char* s){if(std::strlen(s)!=64)return false;for(size_t i=0;i<64;++i)if(!((s[i]>='0'&&s[i]<='9')||(s[i]>='a'&&s[i]<='f')))return false;return true;}
static void expired(int){_exit(124);}
int main(int argc,char** argv){@autoreleasepool{
 if(argc!=9||std::strcmp(argv[1],"--image")||argv[2][0]!='/'||std::strcmp(argv[3],"--source-manifest-sha256")||!exactSHA(argv[4])||std::strcmp(argv[5],"--binary-sha256")||!exactSHA(argv[6])||std::strcmp(argv[7],"--jsonl")||argv[8][0]!='/'||geteuid()==0){std::fprintf(stderr,"usage (non-root): NativePluginABI --image ABSOLUTE_IMAGE --source-manifest-sha256 SHA256 --binary-sha256 SHA256 --jsonl NEW_ABSOLUTE_FILE\n");return 2;}
 image=argv[2];sourceSHA=[NSString stringWithUTF8String:argv[4]];binarySHA=[NSString stringWithUTF8String:argv[6]];
 output=open(argv[8],O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600);if(output<0)return 2;
 signal(SIGALRM,expired);alarm(15);int rc=1;
 try{
 auto before=disk();record(@{@"event":@"start",@"component":@"plugin-local-abi",@"pid":@(getpid()),@"uid":@(getuid()),@"euid":@(geteuid()),@"imageBefore":before,@"expectedSource":sourceSHA,@"expectedBinary":binarySHA,@"schemaVersion":@2,@"scope":@"process-local AudioServerPlugIn ABI only",@"systemAudioObjectCalls":@0,@"ioClients":@0,@"ioStartCalls":@0});
 {Local l;l.open();require([disk() isEqual:before],"image changed around dlopen");auto baseline=snapshot(l);record(@{@"event":@"baseline",@"objects":@{@"device":@(between::deviceID),@"input":@(between::inputID),@"output":@(between::outputID)},@"state":baseline,@"factory":@"BetweenNativeFactory",@"interfaceQueryPassed":@YES});
 Float64 rate=48000;one(l,baseline,between::deviceID,kAudioDevicePropertyNominalSampleRate,&rate,sizeof(rate),@(rate),@"nominal-supported",false);
 for(Float64 value:{16000.,24000.,44100.})one(l,baseline,between::deviceID,kAudioDevicePropertyNominalSampleRate,&value,sizeof(value),@(value),[NSString stringWithFormat:@"nominal-reject-%.0f",value],true);
 for(auto object:{between::inputID,between::outputID})for(auto selector:{kAudioStreamPropertyVirtualFormat,kAudioStreamPropertyPhysicalFormat}){
 NSString* prefix=[NSString stringWithFormat:@"object-%u-selector-%u",object,selector];auto f=between::format();one(l,baseline,object,selector,&f,sizeof(f),asbd(f),[prefix stringByAppendingString:@"-supported"],false);
 for(Float64 value:{16000.,24000.,44100.}){f=between::format();f.mSampleRate=value;one(l,baseline,object,selector,&f,sizeof(f),asbd(f),[prefix stringByAppendingFormat:@"-rate-%.0f",value],true);}
 f=between::format();f.mChannelsPerFrame=1;f.mBytesPerFrame=f.mBytesPerPacket=4;one(l,baseline,object,selector,&f,sizeof(f),asbd(f),[prefix stringByAppendingString:@"-mono"],true);
 f=between::format();f.mFormatFlags=kAudioFormatFlagIsSignedInteger|kAudioFormatFlagIsPacked|kAudioFormatFlagsNativeEndian;f.mBitsPerChannel=16;f.mBytesPerFrame=f.mBytesPerPacket=4;one(l,baseline,object,selector,&f,sizeof(f),asbd(f),[prefix stringByAppendingString:@"-int16"],true);}
 require([snapshot(l) isEqual:baseline]&&attempted==28&&passed==28&&hostCallbacks==0,"incomplete matrix");}
 auto after=disk();require([before isEqual:after]&&hostCallbacks==0,"image changed after dlclose");
 record(@{@"event":@"terminal",@"status":@"PASS_PLUGIN_LOCAL_ABI_ONLY",@"casesPassed":@(passed),@"settersAttempted":@(attempted),@"invalidCases":@23,@"supportedNoopControls":@5,@"hostCallbacks":@(hostCallbacks),@"imageAfter":after,@"nativeN05Credit":@0});rc=0;
 }catch(const std::exception& e){try{record(@{@"event":@"terminal",@"status":@"FAIL",@"reason":[NSString stringWithUTF8String:e.what()],@"casesPassed":@(passed),@"settersAttempted":@(attempted),@"nativeN05Credit":@0});}catch(...){}}
 alarm(0);close(output);return rc;
}}
