// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Original probe support.
#pragma once
#include <CoreAudio/CoreAudio.h>
#include <vector>

namespace between::probe {
// Control-thread only. A successful empty size query is a complete empty list.
// Core Audio rejects GetPropertyData with a null zero-length destination on some
// process objects. Never turn that into an unknown-consumer false positive.
template<class Size, class Data>
bool readIDs(AudioObjectID object, AudioObjectPropertySelector selector,
             AudioObjectPropertyScope scope, std::vector<AudioObjectID>& result,
             Size sizeQuery, Data dataQuery) {
    result.clear();
    AudioObjectPropertyAddress address{selector, scope, kAudioObjectPropertyElementMain};
    UInt32 bytes = 0;
    if (sizeQuery(object, &address, 0, nullptr, &bytes) != noErr ||
        bytes % sizeof(AudioObjectID) || bytes > 1024 * 1024) return false;
    if (!bytes) return true;
    const auto expected = bytes;
    result.resize(bytes / sizeof(AudioObjectID));
    if (dataQuery(object, &address, 0, nullptr, &bytes, result.data()) != noErr || bytes != expected) {
        result.clear(); // Including a list changing between the two queries.
        return false;
    }
    return true;
}
inline bool ids(AudioObjectID object, AudioObjectPropertySelector selector,
                AudioObjectPropertyScope scope, std::vector<AudioObjectID>& result) {
    return readIDs(object, selector, scope, result,
                   AudioObjectGetPropertyDataSize, AudioObjectGetPropertyData);
}
}
