// Copyright (c) 2026 Vladimir Novikov. Original bounded synthetic QA accounting.
#pragma once
#include <array>
#include <algorithm>
#include <cstdint>
#include <sstream>
namespace metaxyqa {
struct SampleBounds {
    uint64_t first=UINT64_MAX,end=0,frames=0;
    void observe(uint64_t start,uint64_t count){if(first==UINT64_MAX)first=start;end=start+count;frames+=count;}
    bool contiguous()const{return first!=UINT64_MAX&&end>=first&&end-first==frames&&frames>0;}
};
struct ZeroRange {uint64_t first=0,end=0;};
struct ZeroCounts {uint64_t recorded=0,active=0,startup=0,drain=0;};
template<size_t Capacity=4096> struct ZeroRanges {
    // Exclusively reader-owned until IOProc stop/destroy; no callback allocation.
    std::array<ZeroRange,Capacity> ranges{};
    uint64_t count=0,total=0,overflow=0;
    void observe(uint64_t sample){
        ++total;
        if(sample==UINT64_MAX){++overflow;return;}
        if(count&&ranges[count-1].end==sample){++ranges[count-1].end;return;}
        if(count==Capacity){++overflow;return;}
        ranges[count++]={sample,sample+1};
    }
    ZeroCounts classify(const SampleBounds& producer)const{
        ZeroCounts c;
        for(uint64_t i=0;i<count;++i){const auto& r=ranges[i];c.recorded+=r.end-r.first;
            const auto a=std::max(r.first,producer.first),b=std::min(r.end,producer.end);
            if(b>a)c.active+=b-a;
            if(r.first<producer.first)c.startup+=std::min(r.end,producer.first)-r.first;
            if(r.end>producer.end)c.drain+=r.end-std::max(r.first,producer.end);
        }return c;
    }
    bool completeAndClean(const SampleBounds& producer)const{
        const auto c=classify(producer);
        return producer.contiguous()&&!overflow&&c.recorded==total&&c.active==0&&c.recorded==c.startup+c.drain;
    }
    std::string json(const SampleBounds& producer,const SampleBounds& reader)const{
        const auto c=classify(producer);std::ostringstream s;
        s<<"{\"schemaVersion\":1,\"mapping\":\"exact same absolute sample frame; all matched lag must be zero\",\"producerFirstSample\":"<<producer.first<<",\"producerEndExclusiveSample\":"<<producer.end<<",\"producerFrames\":"<<producer.frames<<",\"readerFirstSample\":"<<reader.first<<",\"readerEndExclusiveSample\":"<<reader.end<<",\"readerFrames\":"<<reader.frames<<",\"zeroFrames\":"<<total<<",\"recordedZeroFrames\":"<<c.recorded<<",\"activeZeroFrames\":"<<c.active<<",\"startupZeroFrames\":"<<c.startup<<",\"drainZeroFrames\":"<<c.drain<<",\"rangeCapacity\":"<<Capacity<<",\"overflowFrames\":"<<overflow<<",\"warmupFramesExcluded\":0,\"ranges\":[";
        for(uint64_t i=0;i<count;++i){if(i)s<<',';s<<"{\"firstSample\":"<<ranges[i].first<<",\"endExclusiveSample\":"<<ranges[i].end<<'}';}
        s<<"]}";return s.str();
    }
};
}
