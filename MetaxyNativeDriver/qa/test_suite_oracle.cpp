#define main nativeSuiteMainNotExecuted
#include "NativeSuiteLongTimedGuard.cpp"
#undef main
#include <cstdlib>
int main(){
    auto oracle=std::make_unique<Oracle>();
    unsigned checks=0;auto require=[&](bool x){++checks;if(!x)std::exit(1);};
    constexpr uint64_t index=50000000;
    for(unsigned w=0;w<2;++w){auto& s=oracle->writers[w].intervals[0];s.generation=w+1;s.epoch=0;s.first=index;s.end=index+1;s.written[index%between::capacity]=index+1;}
    const auto state=metaxy::qa::sequence::stateAt(index);
    auto a=metaxy::qa::sequence::pcm(0,1,0,state),b=metaxy::qa::sequence::pcm(1,2,0,state);
    auto expected=oracle->expected(index,state);require(expected[0]==a[0]+b[0]&&expected[1]==a[1]+b[1]);
    auto stale=metaxy::qa::sequence::pcm(0,1,0,metaxy::qa::sequence::stateAt(index-32768));require(expected[0]!=stale[0]+b[0]||expected[1]!=stale[1]+b[1]);
    oracle->writers[1].intervals[0].written[index%between::capacity]=0;require(oracle->expected(index,state)==a);
    oracle->epoch=1;require(oracle->expected(index,state)==std::array<float,2>{});
    auto& s=oracle->writers[0].intervals[0];s.epoch=1;s.generation=3;require(oracle->expected(index,state)==metaxy::qa::sequence::pcm(0,3,1,state));require(oracle->expected(index,state)!=a);
    require(oracle->expected(index+1,metaxy::qa::sequence::stateAt(index+1))==std::array<float,2>{});
    Client client;require(!client.hardPCMError());
    for(auto* counter:{&client.mismatches,&client.invalid,&client.gaps,&client.timingTagMisses}) {
        *counter=1;require(client.hardPCMError());*counter=0;require(!client.hardPCMError());
    }
    client.zeroFrames=1;require(!client.hardPCMError()); // legitimate pre/post silence, not hard failure
    std::printf("{\"status\":\"PASS\",\"assertions\":%u,\"HALCalls\":0,\"audioStarted\":false}\n",checks);
}
