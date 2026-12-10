// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original diagnostic code.
#pragma once
#include <array>
#include <bit>
#include <atomic>
#include <cstdint>

namespace between {
// Optional synthetic-bench metadata only. No PCM, paths, client names or logging.
// Control resets only while the device is stopped. Concurrent snapshots use
// atomic payloads and one bounded sequence validation; contested slots are omitted.
class Telemetry {
public:
    static constexpr uint32_t eventCapacity=4096, histogramSize=2049;
    struct Event {uint64_t ordinal=0,begin=0,end=0,sample=0,epoch=0;uint32_t operation=0,frames=0;};
private:
    struct Slot {
        std::atomic<uint64_t> sequence{0},ordinal{0},begin{0},end{0},sample{0},epoch{0},shape{0};
    };
    std::array<Slot,eventCapacity> events_{};
    std::array<std::atomic<uint64_t>,histogramSize> histogram_{}; // mach ticks, 128 ticks/bin
    std::atomic<uint64_t> count_{0},maximum_{0},lost_{0};
public:
    std::atomic<uint32_t> enabled{0};
    void reset() noexcept {
        count_=0;maximum_=0;lost_=0;
        for(auto& bin:histogram_)bin=0;
        for(auto& slot:events_){slot.sequence=0;slot.ordinal=0;}
    }
    void record(uint64_t begin,uint64_t end,uint64_t sample,uint64_t epoch,uint32_t operation,uint32_t frames) noexcept {
        const auto duration=end>=begin?end-begin:0;
        histogram_[duration/128<histogramSize?duration/128:histogramSize-1].fetch_add(1,std::memory_order_relaxed);
        // OR of power-of-two duration buckets is a conservative maximum bound.
        // Unlike a single CAS maximum, concurrent shorter updates cannot lose
        // a longer observation. No unbounded retry loop is needed.
        const auto width=std::bit_width(duration);
        maximum_.fetch_or(uint64_t(1)<<(width<63?width:63),std::memory_order_relaxed);
        const auto ordinal=count_.fetch_add(1,std::memory_order_relaxed)+1;
        auto& slot=events_[(ordinal-1)%eventCapacity];auto sequence=slot.sequence.load();
        if((sequence&1)||!slot.sequence.compare_exchange_strong(sequence,sequence+1)){lost_.fetch_add(1,std::memory_order_relaxed);return;}
        slot.ordinal=ordinal;slot.begin=begin;slot.end=end;slot.sample=sample;slot.epoch=epoch;slot.shape=(uint64_t(operation)<<32)|frames;slot.sequence=sequence+2;
    }
    uint64_t count() const noexcept{return count_.load();}
    uint64_t maximum() const noexcept{const auto mask=maximum_.load();if(!mask)return 0;const auto power=std::bit_width(mask)-1;return power==63?UINT64_MAX:uint64_t(1)<<power;}
    uint64_t lost() const noexcept{return lost_.load();}
    uint64_t bin(uint32_t index) const noexcept{return histogram_[index].load();}
    bool event(uint32_t index,Event& out) const noexcept {
        const auto& slot=events_[index];const auto sequence=slot.sequence.load();if(sequence&1)return false;
        const auto shape=slot.shape.load();
        out={slot.ordinal.load(),slot.begin.load(),slot.end.load(),slot.sample.load(),slot.epoch.load(),uint32_t(shape>>32),uint32_t(shape)};
        return out.ordinal&&slot.sequence.load()==sequence;
    }
};
}
