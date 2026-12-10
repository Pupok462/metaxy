// SPDX-License-Identifier: GPL-3.0-only
// Isolated HAL host: never installs the plug-in or opens system audio devices.
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "FAIL: %s (line %d)\n", #x, __LINE__); exit(1); } } while (0)
static OSStatus copyStorage(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef *value) {
    (void)host; (void)key; *value = NULL; return noErr;
}
static void get(AudioServerPlugInDriverRef driver, AudioObjectID object,
                AudioObjectPropertySelector selector, AudioObjectPropertyScope scope,
                UInt32 size, void *value) {
    AudioObjectPropertyAddress address = {selector, scope, kAudioObjectPropertyElementMain};
    UInt32 actual = 0;
    CHECK((*driver)->GetPropertyData(driver, object, 0, &address, 0, NULL, size, &actual, value) == noErr);
    CHECK(actual == size);
}
static void text(AudioServerPlugInDriverRef driver, AudioObjectID object,
                 AudioObjectPropertySelector selector, CFStringRef expected) {
    CFStringRef value = NULL;
    get(driver, object, selector, kAudioObjectPropertyScopeGlobal, sizeof(value), &value);
    CHECK(value && CFEqual(value, expected));
    CFRelease(value);
}
int main(int argc, char **argv) {
    CHECK(argc == 2);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)argv[1], strlen(argv[1]), true);
    CFBundleRef bundle = CFBundleCreate(NULL, url);
    CHECK(bundle && CFBundleLoadExecutable(bundle));
    CHECK(CFEqual(CFBundleGetIdentifier(bundle), CFSTR("audio.between.VirtualMicrophone")));
    typedef void *(*Factory)(CFAllocatorRef, CFUUIDRef);
    Factory create = (Factory)CFBundleGetFunctionPointerForName(bundle, CFSTR("Between_Create"));
    CHECK(create);
    AudioServerPlugInDriverRef driver = create(NULL, kAudioServerPlugInTypeUUID);
    CHECK(driver && !create(NULL, kAudioServerPlugInDriverInterfaceUUID));
    AudioServerPlugInHostInterface host = {0};
    host.CopyFromStorage = copyStorage;
    CHECK((*driver)->Initialize(driver, &host) == noErr);
    AudioObjectID device = 0;
    get(driver, kAudioObjectPlugInObject, kAudioPlugInPropertyDeviceList,
        kAudioObjectPropertyScopeGlobal, sizeof(device), &device);
    CHECK(device != 0);
    text(driver, device, kAudioObjectPropertyName, CFSTR("Metaxy"));
    text(driver, device, kAudioDevicePropertyDeviceUID, CFSTR("Between_UID"));
    UInt32 transport = 0, systemDefault = 1;
    get(driver, device, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, sizeof(transport), &transport);
    CHECK(transport == kAudioDeviceTransportTypeVirtual);
    get(driver, device, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioObjectPropertyScopeOutput, sizeof(systemDefault), &systemDefault);
    CHECK(!systemDefault);
    CFURLRef icon = NULL;
    get(driver, device, kAudioDevicePropertyIcon, kAudioObjectPropertyScopeGlobal, sizeof(icon), &icon);
    CHECK(icon && CFURLResourceIsReachable(icon, NULL));
    CFRelease(icon);
    AudioObjectID input = 0, output = 0;
    get(driver, device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, sizeof(input), &input);
    get(driver, device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, sizeof(output), &output);
    for (int stream = 0; stream < 2; ++stream) {
        AudioStreamBasicDescription format = {0};
        get(driver, stream ? output : input, kAudioStreamPropertyVirtualFormat,
            kAudioObjectPropertyScopeGlobal, sizeof(format), &format);
        CHECK(format.mChannelsPerFrame == 2 && format.mSampleRate == 48000);
        CHECK(format.mFormatID == kAudioFormatLinearPCM && format.mBitsPerChannel == 32);
    }
    puts("PASS: independent factory, Metaxy identity, icon, virtual stereo 48 kHz");
    Boolean supported = false, inPlace = false;
    CHECK((*driver)->WillDoIOOperation(driver, device, 1, kAudioServerPlugInIOOperationWriteMix, &supported, &inPlace) == noErr);
    CHECK(supported && inPlace);
    enum { frames = 512, samples = frames * 2 };
    Float32 written[samples], read[samples];
    for (int pass = 0; pass < 3; ++pass) {
        CHECK((*driver)->StartIO(driver, device, 1) == noErr);
        AudioServerPlugInIOCycleInfo cycle = {0};
        // Ring wrap (upstream ring has 16384 frames), then multiple sessions.
        cycle.mOutputTime.mSampleTime = 16384 - 128 + pass * 32768;
        cycle.mInputTime.mSampleTime = cycle.mOutputTime.mSampleTime;
        for (int i = 0; i < samples; ++i) written[i] = sinf((Float32)i * 0.17f) * 0.25f;
        CHECK((*driver)->DoIOOperation(driver, device, output, 1, kAudioServerPlugInIOOperationWriteMix,
                                      frames, &cycle, written, NULL) == noErr);
        memset(read, 0, sizeof(read));
        CHECK((*driver)->DoIOOperation(driver, device, input, 1, kAudioServerPlugInIOOperationReadInput,
                                      frames, &cycle, read, NULL) == noErr);
        for (int i = 0; i < samples; ++i) CHECK(fabsf(read[i] - written[i]) < 0.000001f);
        cycle.mInputTime.mSampleTime += frames;
        CHECK((*driver)->DoIOOperation(driver, device, input, 1, kAudioServerPlugInIOOperationReadInput,
                                      frames, &cycle, read, NULL) == noErr);
        for (int i = 0; i < samples; ++i) CHECK(read[i] == 0);
        CHECK((*driver)->StopIO(driver, device, 1) == noErr);
    }
    puts("PASS: stereo sample round trip across ring wrap, silence after producer, three start/stop cycles");
    CFRelease(bundle);
    CFRelease(url);
    return 0;
}
