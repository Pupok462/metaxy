// Original offline control. Includes the actual N05 implementation while
// replacing both property-list HAL APIs with in-memory stubs. No HAL call runs.
#import <Foundation/Foundation.h>
#include <CoreAudio/CoreAudio.h>
static UInt32 queryBytes=0, returnedBytes=0;
static OSStatus sizeStatus=noErr, dataStatus=noErr;
static bool pointerPresent=false;
static unsigned dataCalls=0;
static OSStatus mockListSize(AudioObjectID,const AudioObjectPropertyAddress*,UInt32,const void*,UInt32 *bytes) {
    *bytes=queryBytes;return sizeStatus;
}
static OSStatus mockListData(AudioObjectID,const AudioObjectPropertyAddress*,UInt32,const void*,UInt32 *bytes,void *data) {
    ++dataCalls;pointerPresent=data!=nullptr;
    if(!data)return kAudioHardwareIllegalOperationError;
    if(queryBytes==2*sizeof(AudioObjectID)) {
        auto *ids=static_cast<AudioObjectID*>(data);ids[0]=80;ids[1]=81;
    }
    *bytes=returnedBytes;return dataStatus;
}
#define AudioObjectGetPropertyDataSize mockListSize
#define AudioObjectGetPropertyData mockListData
#define main n05_program_not_executed
#include "../NativeFormatRejection.mm"
#undef main
#undef AudioObjectGetPropertyData
#undef AudioObjectGetPropertyDataSize

int main(int argc,char **argv) {
    @autoreleasepool {
        // Only the caller's NEW external evidence file is written.
        if(argc!=2 || argv[1][0]!='/')return 2;
        logFD=open(argv[1],O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600);
        if(logFD<0)return 2;
        try {
            need(exactSHA256(std::string(64,'a').c_str()),"valid SHA refused");
            for(const auto& value:{std::string(63,'a'),std::string(65,'a'),std::string(64,'A'),std::string(64,'g')})
                need(!exactSHA256(value.c_str()),"invalid SHA accepted");
            auto reset=[](UInt32 wanted,UInt32 actual,OSStatus sizeRC=noErr,OSStatus dataRC=noErr){
                queryBytes=wanted;returnedBytes=actual;sizeStatus=sizeRC;dataStatus=dataRC;
                dataCalls=0;pointerPresent=false;
            };
            reset(0,0);auto empty=ids(12,34);
            need(empty.empty() && pointerPresent && dataCalls==1,"zero list must call getter with non-null storage");
            reset(8,8);auto pair=ids(12,34);
            need(pair.size()==2 && pair[0]==80 && pair[1]==81 && dataCalls==1,"nonempty list changed");
            auto refused=[](){
                try { (void)ids(12,34);return false; }
                catch(const std::runtime_error&) { return true; }
            };
            reset(0,0,noErr,kAudioHardwareIllegalOperationError);need(refused(),"zero getter error accepted");
            reset(0,4);need(refused(),"zero list changed size accepted");
            reset(8,0);need(refused(),"nonempty returned size drift accepted");
            reset(0,0,kAudioHardwareIllegalOperationError);need(refused() && dataCalls==0,"size query error accepted");
            reset(3,3);need(refused() && dataCalls==0,"unaligned size accepted");
            reset(65540,65540);need(refused() && dataCalls==0,"oversized list accepted");
            record(@{@"status":@"PASS_OFFLINE_MOCK_ONLY",@"actualN05ImplementationIncluded":@YES,
                     @"HALCalled":@NO,@"nativeN05":@"NOT_RUN"});
            close(logFD);return 0;
        } catch(const std::exception& e) {
            std::fprintf(stderr,"%s\n",e.what());close(logFD);return 1;
        }
    }
}
