// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original code; see PROVENANCE.md.
#pragma once
#include <atomic>
#include <cstdint>
#include <cstddef>
#include <cstring>
#include <cmath>
#include <limits>

namespace between {
inline constexpr uint32_t rate = 48000, channels = 2, bytesPerFrame = 8;
inline constexpr uint32_t capacity = 16384, maxFrames = 4096, delay = 0, period = 16384;
static_assert(std::atomic<uint64_t>::is_always_lock_free);
struct Diagnostics {
    std::atomic<uint64_t> writes{0}, reads{0}, collisions{0}, invalid{0};
    static void increment(std::atomic<uint64_t>& x, uint64_t n = 1) noexcept {
        auto old = x.load(std::memory_order_relaxed);
        const auto next = old > UINT64_MAX - n ? UINT64_MAX : old + n;
        x.compare_exchange_strong(old, next, std::memory_order_relaxed); // bounded, approximate under contention
    }
};
struct Snapshot { uint64_t sequence=0, epoch=0, anchor=0, seed=0; bool valid=false; };
struct Stamp { double sample=0; uint64_t host=0, seed=0; };
class Clock {
    std::atomic<uint64_t> sequence_{0}, epoch_{0}, anchor_{0}, seed_{0};
    uint32_t numer_=1, denom_=1; // initialized once, before publication; immutable thereafter
public:
    void configure(uint32_t numer, uint32_t denom) noexcept { numer_=numer; denom_=denom; }
    // Sole control writer, protected by external control mutex.
    void transition(bool running, uint64_t now) noexcept {
        sequence_.fetch_add(1);
        auto next = seed_.load() + 1;
        if (next == 0) next = 1;
        seed_.store(next); anchor_.store(now); epoch_.store(running ? next : 0);
        sequence_.fetch_add(1);
    }
    Snapshot snapshot() const noexcept {
        for (unsigned attempt=0; attempt<2; ++attempt) {
            Snapshot s; s.sequence=sequence_.load();
            if (s.sequence & 1) continue;
            s.epoch=epoch_.load(); s.anchor=anchor_.load(); s.seed=seed_.load();
            if (sequence_.load()==s.sequence) { s.valid=s.epoch!=0; return s; }
        }
        return {};
    }
    bool unchanged(const Snapshot& s) const noexcept { return s.valid && sequence_.load()==s.sequence; }
    bool timestamp(uint64_t now, Stamp& out) const noexcept {
        const auto s=snapshot();
        if (!s.valid || now<s.anchor || !numer_ || !denom_) return false;
        const long double frames=(static_cast<long double>(now-s.anchor)*numer_*rate)/(static_cast<long double>(denom_)*1000000000.L);
        const auto intervals=std::floor(frames/period);
        const auto sample=intervals*period;
        const auto ticks=std::floor(sample*1000000000.L*denom_/(static_cast<long double>(rate)*numer_));
        if (sample>4503599627370495.L || ticks>static_cast<long double>(UINT64_MAX-s.anchor)) return false;
        out={static_cast<double>(sample),s.anchor+static_cast<uint64_t>(ticks),s.seed};
        return unchanged(s);
    }
};
inline bool sampleIndex(double value, uint64_t& index) noexcept {
    if (!std::isfinite(value) || value<0 || value>4503599627370495.0) return false;
    const auto integral=std::floor(value);
    if (value-integral>0.000001) return false;
    index=static_cast<uint64_t>(integral); return true;
}
class Transport {
    struct alignas(32) Slot {
        std::atomic<uint64_t> sequence{0}, sample{UINT64_MAX}, epoch{0}, bits{0};
    };
    Slot slots_[capacity];
public:
    Diagnostics diagnostics;
    bool write(uint64_t epoch, uint64_t start, uint32_t frames, const void* data) noexcept {
        if (!epoch || !data || frames>maxFrames || start>UINT64_MAX-frames) return false;
        const auto* bytes=static_cast<const unsigned char*>(data);
        for(uint32_t i=0;i<frames;++i) {
            auto& slot=slots_[(start+i)%capacity]; auto seq=slot.sequence.load();
            if ((seq&1) || seq>UINT64_MAX-2 || !slot.sequence.compare_exchange_strong(seq,seq+1)) {
                Diagnostics::increment(diagnostics.collisions); continue;
            }
            uint64_t bits; std::memcpy(&bits,bytes+size_t(i)*bytesPerFrame,bytesPerFrame);
            slot.sample.store(start+i); slot.epoch.store(epoch); slot.bits.store(bits); slot.sequence.store(seq+2);
        }
        Diagnostics::increment(diagnostics.writes,frames); return true;
    }
    bool read(uint64_t epoch, uint64_t start, uint32_t frames, void* data) noexcept {
        if (!data || frames>maxFrames || start>UINT64_MAX-frames) return false;
        auto* bytes=static_cast<unsigned char*>(data);
        for(uint32_t i=0;i<frames;++i) {
            auto& slot=slots_[(start+i)%capacity]; const auto seq=slot.sequence.load();
            const auto tag=slot.sample.load(), generation=slot.epoch.load(), payload=slot.bits.load();
            const bool match=epoch && !(seq&1) && seq==slot.sequence.load() && tag==start+i && generation==epoch;
            const uint64_t result=match?payload:0;
            std::memcpy(bytes+size_t(i)*bytesPerFrame,&result,bytesPerFrame);
            // Missing intervals are normal idle silence, not an underflow error.
        }
        Diagnostics::increment(diagnostics.reads,frames); return true;
    }
};
static_assert(sizeof(Transport)<8*1024*1024);
}
