# N09 absolute PCM protocol

Scope: original QA oracle only. Driver timing, RT source and thresholds do not change. This proof and its pure controls do not establish native acceptance. The base suite is the sealed pre-correction source retained in the result archive. The old 32768-frame affine period is replaced, not exempted.

## Period and absolute sequence

Define T(s)=((s<<1)&0x7fffffff) | (((s>>30) XOR (s>>27))&1), seed=1. This is the explicit Fibonacci31 recurrence; transition characteristic is x^31+x^3+1, reciprocal of x^31+x^28+1. T is linear over GF(2). The fixed constexpr matrices store T^(2^k), obtained by squaring the scalar transition, not a runtime table generator.

The pure test verifies p=2147483647 is prime by trial division through sqrt(p); jump p returns seed1, and T(1)=2 differs from1. Therefore the minimal seed orbit divides prime p and is not1: its exact period is p. This proves all p states in the orbit are unique and nonzero. Scalar recurrence versus jump and callback cursor are independently compared over10000 successive indices and boundary jumps. No exhaustive2-billion-step run is needed.

48000*(28800+120)=1388160000 < p. Absolute callback range [index,index+n) must lie below p: the suite records invalid and FAIL instead of allowing modulo wrap, even if a host starts with unexpectedly large sample time. Reader looks up sequence at index-driverDelay; writer uses actual output sample index. State T^index(1) is therefore an injective absolute sequence code over the accepted index domain, carried in PCM itself. It is not just the existing side-channel tag.

## Exact stereo and identities

For state s, lo=s&65535, hi=s>>16; writer w∈{0,1}, generation g∈[1,4], epoch e∈{0,1}:

    leftNumerator = 64*lo + w+1
    rightNumerator = 256*hi + ((g+4*e) << (4*w))
    PCM = (leftNumerator, -rightNumerator) * 2^-28

Both channels are nonzero with opposite signs; a swap cannot match. Left remainder identifies writer, right disjoint base16 digit identifies its generation/epoch. Quotients recover all31 PRBS-state bits. Different accepted indices, writer IDs, generations or epochs cannot give equal single-writer stereo values. In particular stale offsets32768,65536,1048576,1382400000 are rejected, not merely made unlikely.

Every individual numerator is <2^23; any sum of two contributions is <2^24. Integer→Float32, scaling by2^-28, and the HAL Float32 sum are all exact. The mixed level stays below0.0625 full scale. Markers sum without carry into PRBS fields (left max3<64; right max136<256). At a common timeline index, two-writer state sums retain twice each state half, hence different common stale timelines cannot alias. Replacing only one writer by stale PCM cannot match while the other is unchanged: exact addition has no rounding cancellation here. Writer0/1 generation digits cannot swap/cancel.

Honest limit: arbitrary two independently corrupted writer indices can have equal sums of state halves. No claim of universally invertible two-writer mixtures is made (finite stereo PCM cannot encode arbitrary independent histories). N09 is exactly one writer, so its full accepted-domain stale-sequence proof is injective. N04 uses known simultaneous current writers and exact mixed expected values. Zero-before/after-writer still uses the existing written-interval/tag oracle.

## Ownership, timing and churn

Each Client owns one Cursor; only that IOProc writes it. The control thread never inspects/mutates it. Existing stop/destroy/start barriers keep old/new callbacks from sharing a concurrent cursor during reader reopen. Adjacent frames advance one constant-cost LFSR step. Nonadjacent first frame/gap/epoch reset/churn jumps from absolute index using immutable31x31 tables (3844 bytes, bounded961 inner iterations). No callback allocation, lock, system call or log added. Tables are constant-initialized; no first-use static lock.

Existing producer written/writtenAt atomics and generation/epoch/interval ownership are unchanged. Reader timing still compares exact producer callback timestamps for the current absolute frame. Existing real no-writer zeros, timeline gap checks, stream-usage guards and final quantum restoration remain unchanged. New index/identity overflow is a hard invalid counter, never success.

Periodic reader churn remains every60s on reader3; writers and other readers continue. No timing threshold, warmup exclusion, duration, reader count or failure predicate was relaxed. Signal amplitude/distribution and test-client callback cost changed; native/performance evidence must be recollected after integration, never relabel old evidence.

## Fail-fast

Parent explicitly requested an existing-loop correction: every1s control iteration observes only atomic mismatches/invalid/gaps/timingTagMisses using relaxed loads, latches OSStatus failure and follows the original stop/close/restore/report path. These counters are monotonic per run. Raw counts remain in the final report. Legitimate zeroFrames are not a hard error. Nonatomic trend fields remain read only after stop. Scheduler/HAL guard latency means this is checked at the next completed control iteration, not a hard wall-clock1s deadline. A last-iteration race is still caught by unchanged final failure predicates. No acceptance threshold changed.

## Maintained inputs and validation

PRBSSequence.hpp, NativeSuiteLongTimedGuard.cpp, test_prbs_sequence.cpp, test_suite_oracle.cpp and test_prbs_oracle.py are maintained directly under qa/. Every file enters the complete canonical source inventory and QA input binding. The pure runner compiles the two pure controls in a fresh external output; the native suite entrypoint is not invoked. Fresh standalone, QA and installed identities are required before native collection; previous native reports remain historical.

The initial absolute index must leave enough of the finite accepted domain for the requested run. For 8h+120s at48kHz, index <=759323647 is a sufficient conservative budget. The callback fails closed on any eventual out-of-domain index; startup does not reserve the whole future budget. A high initial native timeline can therefore fail collection and cannot produce a false PASS through wrapping.
