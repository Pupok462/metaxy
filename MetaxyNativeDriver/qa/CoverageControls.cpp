// Original QA negative controls, exercising actual derived IO callback with synthetic buffers.
// Including the client does not start HAL: no native_latency_entry invocation.
#define main native_latency_entry_not_called
#include "NativeLatencyTimedGuard.cpp"
#undef main
#include <memory>
int main(){
    unsigned checks=0;bool pass=true;
    auto check=[&](bool value){++checks;pass=pass&&value;};
    auto run=[&](int silenceAt,bool allSilent){
        auto state=std::make_unique<State>();mach_timebase_info_data_t tb{};mach_timebase_info(&tb);state->nanosPerTick=static_cast<long double>(tb.numer)/tb.denom;
        Client writer,reader;writer.state=reader.state=state.get();writer.writer=true;
        std::array<float,20> zeros{};std::array<float,16> pcm{};
        AudioTimeStamp t{};t.mFlags=kAudioTimeStampSampleTimeValid|kAudioTimeStampHostTimeValid;
        auto input=[&](uint64_t first,UInt32 count,float* data){AudioBufferList list{1,{{2,count*8,data}}};t.mSampleTime=Float64(first);t.mHostTime=mach_absolute_time();return Client::io(0,nullptr,&list,&t,nullptr,nullptr,&reader);};
        input(90,10,zeros.data());
        AudioBufferList output{1,{{2,64,pcm.data()}}};t.mSampleTime=100;t.mHostTime=mach_absolute_time();Client::io(0,nullptr,nullptr,nullptr,&output,&t,&writer);
        if(allSilent)pcm.fill(0);else if(silenceAt>=0){pcm[size_t(silenceAt)*2]=0;pcm[size_t(silenceAt)*2+1]=0;}
        input(100,8,pcm.data());input(108,10,zeros.data());
        check(state->producerBounds.first==100&&state->producerBounds.end==108&&state->producerBounds.frames==8);
        check(state->readerBounds.first==90&&state->readerBounds.end==118&&state->readerBounds.frames==28);
        check(state->gaps==0&&state->invalid==0&&state->bad==0);
        const auto classified=state->zeroRanges.classify(state->producerBounds);
        check(classified.startup==10&&classified.drain==10);
        const bool clean=state->zeroRanges.completeAndClean(state->producerBounds);
        check(clean==(!allSilent&&silenceAt<0));
        check(classified.active==(allSilent?8:((silenceAt>=0)?1:0)));
        check(state->matched+state->silence==state->readerBounds.frames);
    };
    run(-1,false);run(0,false);run(3,false);run(7,false);run(-1,true);
    metaxyqa::SampleBounds bounds;bounds.observe(100,8);metaxyqa::ZeroRanges<2> overflow;overflow.observe(10);overflow.observe(12);overflow.observe(14);
    check(overflow.overflow==1&&!overflow.completeAndClean(bounds));
    metaxyqa::ZeroRanges<> boundary;boundary.observe(99);boundary.observe(108);check(boundary.completeAndClean(bounds));
    boundary.observe(107);check(!boundary.completeAndClean(bounds));
    std::printf("{\"status\":\"%s\",\"checks\":%u,\"audioStarted\":false,\"oracle\":\"actual derived latency IO callback synthetic input; startup/drain valid, isolated first/middle/last silent active frame and all-active silence fail\"}\n",pass?"PASS":"FAIL",checks);
    return pass?0:1;
}
