#include "PRBSSequence.hpp"
#include <bit>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <set>
using namespace metaxy::qa::sequence;
unsigned checks=0;
void check(bool yes,const char* what){++checks;if(!yes){std::fprintf(stderr,"FAIL: %s\n",what);std::exit(1);}}
uint64_t bits(std::array<float,2> x){return std::bit_cast<uint64_t>(x);}
auto sample(uint64_t i,unsigned w=0,unsigned g=1,unsigned e=0){return pcm(w,g,e,stateAt(i));}
auto mix(uint64_t a,uint64_t b,unsigned ga=1,unsigned gb=1,unsigned e=0){auto x=sample(a,0,ga,e),y=sample(b,1,gb,e);return std::array<float,2>{x[0]+y[0],x[1]+y[1]};}
int main(){
    bool prime=true;for(uint32_t d=2;uint64_t(d)*d<=period;++d)if(period%d==0)prime=false;
    check(prime,"period prime (trial division)");check(stateAt(period)==1,"T^p(seed)=seed");check(step(1)!=1,"seed not fixed: exact period p");
    uint32_t slow=1;Cursor c;for(uint64_t i=0;i<10000;++i){if(c.at(i)!=slow||stateAt(i)!=slow){check(false,"independent shift register/cursor/jump parity");}slow=((slow<<1)&period)|(((slow>>30)^(slow>>27))&1U);}check(true,"10000 scalar/cursor/jump states");
    for(auto i:{0ULL,1ULL,255ULL,32767ULL,32768ULL,48000ULL,1382400000ULL,2147483646ULL})check(c.at(i)==stateAt(i),"seek/reset/end cursor parity");
    check(!valid(0,1,0,period),"wrap refused");check(valid(1,4,1,period-1),"maximum valid identity/index");
    check(!valid(2,1,0,0),"third writer refused");check(!valid(0,0,0,0)&&!valid(0,5,0,0),"generation bounds");check(!valid(0,1,2,0),"epoch bound");
    check(uint64_t(48000)*(28800+120)<period,"8h plus guard/drain bound");
    for(auto i:{0ULL,255ULL,32768ULL,48000ULL,1234567ULL}){
        for(auto offset:{32768ULL,65536ULL,1048576ULL,1382400000ULL}){
            check(bits(sample(i))!=bits(sample(i+offset)),"stale single writer rejected");
            check(bits(mix(i,i))!=bits(mix(i+offset,i)),"stale writer0 in exact HAL mix rejected");
            check(bits(mix(i,i))!=bits(mix(i,i+offset)),"stale writer1 in exact HAL mix rejected");
            check(bits(mix(i,i))!=bits(mix(i+offset,i+offset)),"common stale mixed timeline rejected");
        }
        std::set<uint64_t> identities;for(unsigned w=0;w<2;++w)for(unsigned g=1;g<=4;++g)for(unsigned e=0;e<2;++e)identities.insert(bits(sample(i,w,g,e)));
        check(identities.size()==16,"all writer/generation/epoch identities distinct");
        auto x=sample(i);check(bits(x)!=bits({x[1],x[0]}),"channel swap rejected");
        std::set<uint64_t> mixed;for(unsigned a=1;a<=4;++a)for(unsigned b=1;b<=4;++b)for(unsigned e=0;e<2;++e)mixed.insert(bits(mix(i,i,a,b,e)));
        check(mixed.size()==32,"mixed writer generations/epoch cannot swap/collide");
        check(bits(sample(i,0))!=bits(sample(i,1)),"wrong writer identity rejected");
        check(bits(mix(i,i))!=bits(sample(i)),"missing writer rejected");
    }
    // Test IEEE representation over states independent of recurrence, including maxima.
    for(uint32_t state:{1U,65535U,65536U,0x12345678U,period})for(unsigned a=1;a<=4;++a)for(unsigned b=1;b<=4;++b)for(unsigned e=0;e<2;++e){
        auto x=pcm(0,a,e,state),y=pcm(1,b,e,state);const uint32_t ln=(state&65535U)*128U+3U;const uint32_t rn=(state>>16)*512U+(a+4*e)+16*(b+4*e);
        check(double(x[0]+y[0])==std::ldexp(double(ln),-28)&&double(x[1]+y[1])==-std::ldexp(double(rn),-28),"exact Float32 HAL sum");
        check(x[0]>0&&x[1]<0&&std::fabs(x[0]+y[0])<0.063f&&std::fabs(x[1]+y[1])<0.063f,"nonzero stereo/quiet amplitude");
    }
    std::printf("{\"status\":\"PASS\",\"assertions\":%u,\"HALCalls\":0,\"audioStarted\":false}\n",checks);
}
