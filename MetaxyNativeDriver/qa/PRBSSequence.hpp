// Copyright (c) 2026 Vladimir Novikov. Original synthetic QA, no external code.
#pragma once
#include <array>
#include <cstdint>

namespace metaxy::qa::sequence {
// Fibonacci PRBS31, left-shift feedback bits30 XOR27, nonzero seed1.
// Transition characteristic x^31+x^3+1 (reciprocal of x^31+x^28+1).
// All 31 state bits are carried in stereo PCM, not merely in an oracle tag.
constexpr uint32_t period = 0x7fffffffU;
constexpr uint32_t step(uint32_t state) {
    return ((state << 1) & period) | (((state >> 30) ^ (state >> 27)) & 1U);
}
using Matrix = std::array<uint32_t,31>;
constexpr uint32_t matrixApply(const Matrix& matrix,uint32_t state) {
    uint32_t result=0;
    for(unsigned i=0;i<31;++i)if(state&(1U<<i))result^=matrix[i];
    return result;
}
constexpr auto powers=[] {
    std::array<Matrix,31> result{};
    for(unsigned i=0;i<31;++i)result[0][i]=step(1U<<i);
    for(unsigned p=1;p<31;++p)for(unsigned i=0;i<31;++i)
        result[p][i]=matrixApply(result[p-1],result[p-1][i]);
    return result;
}();
constexpr uint32_t stateAt(uint64_t index) {
    uint32_t state=1;
    for(unsigned p=0;p<31;++p)if(index&(uint64_t{1}<<p))state=matrixApply(powers[p],state);
    return state;
}
// Callback-private cursor. Adjacent samples cost one LFSR step. Jump-ahead is
// bounded (31x31 XORs maximum) only at first frame, gap, epoch reset or reopen.
struct Cursor {
    uint64_t next=UINT64_MAX;
    uint32_t state=1;
    uint32_t at(uint64_t index) {
        if(index!=next)state=stateAt(index);
        const auto result=state;state=step(state);next=index+1;return result;
    }
};
constexpr bool valid(unsigned writer,unsigned generation,unsigned epoch,uint64_t index) {
    return writer<2 && generation>=1 && generation<=4 && epoch<2 && index<period;
}
constexpr std::array<float,2> pcm(unsigned writer,unsigned generation,unsigned epoch,uint32_t state) {
    // Identity is disjoint base-16 digits for the two writers. Values 1..8
    // encode generation1..4 and epoch0..1; zero means writer absent.
    const uint32_t identity=(generation+4*epoch)<<(4*writer);
    const uint32_t left=(state&65535U)*64U+writer+1U;
    const uint32_t right=(state>>16)*256U+identity;
    // Each numerator <2^23, any two-writer sum <2^24. IEEE Float32 represents
    // each and the sum exactly; quiet power-of-two scaling introduces no error.
    return {float(left)*0x1p-28f,-float(right)*0x1p-28f};
}
static_assert(stateAt(period)==1 && step(1)!=1);
static_assert(uint64_t{48000}*(28800+120)<period);
} // namespace metaxy::qa::sequence
