// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original code; see PROVENANCE.md.
#pragma once
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <mach/mach_time.h>
#include <mutex>
#include <array>
#include "Core.hpp"
#include "Telemetry.hpp"

namespace between {
static_assert(std::atomic<uint32_t>::is_always_lock_free);
inline constexpr AudioObjectID deviceID=2, inputID=3, outputID=4;
inline constexpr const char* uid="audio.between.virtual-microphone.native.v1";
inline constexpr const char* bundleID="audio.between.VirtualMicrophone.Native";
inline constexpr const char* factoryUUID="A3D4C121-BC5E-4E0F-92AD-968BF709C6A1";
inline AudioStreamBasicDescription format() noexcept {
    return {48000,kAudioFormatLinearPCM,kAudioFormatFlagsNativeFloatPacked,8,1,8,2,32,0};
}
inline bool validFormat(const AudioStreamBasicDescription& f) noexcept {
    const auto good=format();
    return f.mSampleRate==good.mSampleRate && f.mFormatID==good.mFormatID && f.mFormatFlags==good.mFormatFlags &&
    f.mBytesPerPacket==8 && f.mFramesPerPacket==1 && f.mBytesPerFrame==8 && f.mChannelsPerFrame==2 && f.mBitsPerChannel==32 && f.mReserved==0;
}
struct Client { UInt32 id=0; bool used=false; };
struct State {
    std::mutex control;
    std::array<Client,128> clients{};
    uint32_t started=0;
    std::atomic<uint32_t> running{0};
    std::atomic<ULONG> references{1};
    AudioServerPlugInHostRef host=nullptr; // immutable once Initialize completes
    bool initialized=false;
    Clock clock;
    Transport transport;
    Telemetry telemetry;
};
State& state() noexcept;
bool knownObject(AudioObjectID id) noexcept;
bool driverOK(const void* p) noexcept;
Boolean hasProperty(AudioServerPlugInDriverRef,AudioObjectID,pid_t,const AudioObjectPropertyAddress*);
OSStatus settableProperty(AudioServerPlugInDriverRef,AudioObjectID,pid_t,const AudioObjectPropertyAddress*,Boolean*);
OSStatus propertySize(AudioServerPlugInDriverRef,AudioObjectID,pid_t,const AudioObjectPropertyAddress*,UInt32,const void*,UInt32*);
OSStatus getProperty(AudioServerPlugInDriverRef,AudioObjectID,pid_t,const AudioObjectPropertyAddress*,UInt32,const void*,UInt32,UInt32*,void*);
OSStatus setProperty(AudioServerPlugInDriverRef,AudioObjectID,pid_t,const AudioObjectPropertyAddress*,UInt32,const void*,UInt32,const void*);
}
