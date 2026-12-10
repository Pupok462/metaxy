// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original native QA.
#include "ProbeHAL.hpp"
#import <AVFoundation/AVFoundation.h>
#include <AudioUnit/AudioUnit.h>
#include <atomic>
#include <cmath>
#include <fcntl.h>
#include <fstream>
#include <sstream>
#include <thread>
#include <chrono>
using namespace between::probe;
namespace {
struct Metrics {
    std::atomic<uint64_t> frames{0},nonfinite{0},crossings{0},sourceFrames{0},errors{0};
    double squares=0,previous=0;uint64_t first=UINT64_MAX,last=0;
};
bool route(AVAudioIONode* node,AudioDeviceID device,bool assign=false) {
    auto unit=node.audioUnit;if(!unit)return false;
    if(assign&&AudioUnitSetProperty(unit,kAudioOutputUnitProperty_CurrentDevice,kAudioUnitScope_Global,0,&device,sizeof(device)))return false;
    AudioDeviceID actual=0;UInt32 bytes=sizeof(actual);
    return AudioUnitGetProperty(unit,kAudioOutputUnitProperty_CurrentDevice,kAudioUnitScope_Global,0,&actual,&bytes)==0&&actual==device;
}
bool matches(AVAudioFormat* format,AudioDeviceID device) {
    Float64 rate=0;return format&&get(device,kAudioDevicePropertyNominalSampleRate,rate)&&rate==48000;
}
}
int main(int argc,char** argv) {
    @autoreleasepool {
        std::string uid,path;bool authorized=false,requireIdle=false;int seconds=5;
        for(int i=1;i<argc;++i){std::string flag=argv[i];if(flag=="--authorize-synthetic")authorized=true;else if(flag=="--require-idle")requireIdle=true;else if(i+1<argc){std::string v=argv[++i];if(flag=="--uid")uid=v;else if(flag=="--json")path=v;else if(flag=="--duration")seconds=atoi(v.c_str());else return 2;}else return 2;}
        if(uid!="audio.between.virtual-microphone.native.v1"||path.empty()||!authorized||!requireIdle||seconds<3||seconds>60)return 2;
        int fd=open(path.c_str(),O_WRONLY|O_CREAT|O_EXCL,0600);if(fd<0)return 2;
        std::vector<AudioObjectID> devices;AudioObjectID device=0;std::string reason;
        bool safe=ids(1,kAudioHardwarePropertyDevices,devices);
        for(auto id:devices)if(string(id,kAudioDevicePropertyDeviceUID)==uid){if(device)safe=false;device=id;}
        safe=safe&&device&&formats(device,kAudioObjectPropertyScopeInput)&&formats(device,kAudioObjectPropertyScopeOutput)&&idle(device,reason);
        std::ostringstream report;report<<"{\"uid\":\""<<uid<<"\",\"signal\":\"synthetic 1000 Hz, amplitude 0.03125, no physical device opened\",\"cases\":[";
        bool all=safe;unsigned caseNumber=0;
        for(int channels:{1,2})for(int rate:{16000,24000,44100,48000})for(auto common:{AVAudioPCMFormatInt16,AVAudioPCMFormatFloat32}) {
            if(!safe)break;
            bool pass=true;std::string failure;Metrics metrics;
            AVAudioEngine* engine=[[AVAudioEngine alloc] init];
            @try {
                AVAudioInputNode* input=engine.inputNode;AVAudioOutputNode* output=engine.outputNode;
                if(!route(input,device,true)||!route(output,device,true)) {pass=false;failure="explicit native route failed";}
                AVAudioFormat* client=[[AVAudioFormat alloc] initWithCommonFormat:common sampleRate:rate channels:channels interleaved:NO];
                AVAudioFormat* floating=[[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:rate channels:channels interleaved:NO];
                const AVAudioFrameCount length=rate*2;
                AVAudioPCMBuffer* original=[[AVAudioPCMBuffer alloc] initWithPCMFormat:client frameCapacity:length];original.frameLength=length;
                for(int ch=0;ch<channels;++ch)for(unsigned i=0;i<length;++i){const float v=.03125f*std::sin(2*3.14159265358979323846*1000*i/rate);if(common==AVAudioPCMFormatInt16)original.int16ChannelData[ch][i]=int16_t(std::lround(v*32768));else original.floatChannelData[ch][i]=v;}
                AVAudioPCMBuffer* source=original;
                if(common==AVAudioPCMFormatInt16){source=[[AVAudioPCMBuffer alloc] initWithPCMFormat:floating frameCapacity:length];AVAudioConverter* converter=[[AVAudioConverter alloc] initFromFormat:client toFormat:floating];NSError* e=nil;if(![converter convertToBuffer:source fromBuffer:original error:&e]||e){pass=false;failure="Int16 source conversion failed";}}
                auto* m=&metrics;
                AVAudioSourceNode* node=[[AVAudioSourceNode alloc] initWithFormat:floating renderBlock:^OSStatus(BOOL*,const AudioTimeStamp*,AVAudioFrameCount n,AudioBufferList* buffers){
                    const uint64_t begin=m->sourceFrames.fetch_add(n);
                    if(buffers->mNumberBuffers!=unsigned(channels)){++m->errors;return noErr;}
                    for(unsigned ch=0;ch<buffers->mNumberBuffers;++ch){if(!buffers->mBuffers[ch].mData||buffers->mBuffers[ch].mDataByteSize<n*4){++m->errors;continue;}auto* data=static_cast<float*>(buffers->mBuffers[ch].mData);for(unsigned i=0;i<n;++i)data[i]=source.floatChannelData[ch][(begin+i)%length];}return noErr;
                }];
                [engine attachNode:node];[engine connect:node to:engine.mainMixerNode format:floating];
                [engine connect:engine.mainMixerNode to:output format:[output inputFormatForBus:0]];
                // Device reassignment updates the hardware scope; installTap
                // explicitly configures the client scope to that same format.
                AVAudioFormat* native=[input inputFormatForBus:0];
                if(!matches(native,device)||native.sampleRate!=48000||native.channelCount!=2){pass=false;failure="native engine format changed";fprintf(stderr,"input hardware=%s client=%s output=%s TCC=%ld\n",[input inputFormatForBus:0].description.UTF8String,native.description.UTF8String,[output outputFormatForBus:0].description.UTF8String,long([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]));}
                AVAudioConverter* capture=[[AVAudioConverter alloc] initFromFormat:native toFormat:client];
                if(!capture){pass=false;failure="client capture converter unavailable";}
                [input installTapOnBus:0 bufferSize:512 format:native block:^(AVAudioPCMBuffer* buffer,AVAudioTime*){
                    auto* converted=[[AVAudioPCMBuffer alloc] initWithPCMFormat:client frameCapacity:AVAudioFrameCount(std::ceil(buffer.frameLength*double(rate)/48000)+256)];
                    __block bool supplied=false;NSError* e=nil;
                    const auto result=[capture convertToBuffer:converted error:&e withInputFromBlock:^AVAudioBuffer*(AVAudioPacketCount,AVAudioConverterInputStatus* status){if(supplied){*status=AVAudioConverterInputStatus_NoDataNow;return nil;}supplied=true;*status=AVAudioConverterInputStatus_HaveData;return buffer;}];
                    if(e||result==AVAudioConverterOutputStatus_Error){++m->errors;return;}
                    const auto begin=m->frames.fetch_add(converted.frameLength);
                    for(unsigned i=0;i<converted.frameLength;++i){const double value=common==AVAudioPCMFormatInt16?converted.int16ChannelData[0][i]/32768.0:converted.floatChannelData[0][i];if(!std::isfinite(value)){++m->nonfinite;continue;}m->squares+=value*value;if(std::fabs(value)>.001){if(m->first==UINT64_MAX)m->first=begin+i;m->last=begin+i;}if(m->previous<=0&&value>0)++m->crossings;m->previous=value;}
                }];
                NSError* error=nil;
                if(pass&&!idle(device,reason)){pass=false;failure="bus became occupied before start";}
                if(pass&&![engine startAndReturnError:&error]){pass=false;failure="AVAudioEngine start failed";}
                if(pass&&(!route(input,device)||!route(output,device))){pass=false;failure="active route readback failed";}
                if(pass)for(int second=0;second<seconds;++second){std::this_thread::sleep_for(std::chrono::seconds(1));if(!idle(device,reason,true)){pass=false;failure="consumer visibility changed";break;}}
                [engine stop];[input removeTapOnBus:0];
                if(!route(input,device)||!route(output,device)||!matches(native,device)){pass=false;failure="route/native rate readback failed";}
            } @catch(NSException* exception) {pass=false;failure="AVAudioEngine exception";[engine stop];fprintf(stderr,"conversion exception: %s\n",exception.name.UTF8String);}
            const auto frames=metrics.frames.load();const double rms=frames?std::sqrt(metrics.squares/frames):0;
            const double hz=metrics.last>metrics.first?double(metrics.crossings)*rate/(metrics.last-metrics.first):0;
            pass=pass&&metrics.errors==0&&metrics.nonfinite==0&&frames>=unsigned(rate*(seconds-1))&&rms>.015&&rms<.03&&hz>980&&hz<1020;
            if(!pass&&failure.empty())failure="captured count, finite PCM, RMS or frequency outside declared bounds";
            if(caseNumber++)report<<',';
            report<<"{\"status\":\""<<(pass?"PASS":"FAIL")<<"\",\"clientRate\":"<<rate<<",\"channels\":"<<channels<<",\"encoding\":\""<<(common==AVAudioPCMFormatInt16?"Int16":"Float32")<<"\",\"frames\":"<<frames<<",\"sourceFrames\":"<<metrics.sourceFrames<<",\"errors\":"<<metrics.errors<<",\"nonfinite\":"<<metrics.nonfinite<<",\"rms\":"<<rms<<",\"measuredFrequencyHz\":"<<hz<<",\"failure\":\""<<failure<<"\"}";
            all=all&&pass;printf("conversion rate=%d channels=%d encoding=%s status=%s frequency=%.3f\n",rate,channels,common==AVAudioPCMFormatInt16?"Int16":"Float32",pass?"PASS":"FAIL",hz);fflush(stdout);
            if(!idle(device,reason))safe=false;
        }
        report<<"],\"status\":\""<<(all&&safe&&caseNumber==16?"PASS":"FAIL")<<"\",\"casesRun\":"<<caseNumber<<",\"preflight\":\""<<(safe?"complete":reason)<<"\",\"measurementScope\":\"client AVAudioEngine/AVAudioConverter; exact bit transport separately tested\"}\n";
        const auto data=report.str();const auto n=write(fd,data.data(),data.size());close(fd);return all&&safe&&caseNumber==16&&n==ssize_t(data.size())?0:1;
    }
}
