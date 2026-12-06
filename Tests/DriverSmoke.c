#include <CoreAudio/AudioServerPlugIn.h>
#include <assert.h>
#include <dlfcn.h>
#include <stdio.h>
#include <unistd.h>

static AudioObjectPropertyAddress address(UInt32 selector, UInt32 scope) {
    return (AudioObjectPropertyAddress){selector, scope, kAudioObjectPropertyElementMain};
}

int main(int argc, const char **argv) {
    assert(argc == 2);
    void *bundle = dlopen(argv[1], RTLD_LOCAL | RTLD_NOW);
    if (!bundle) {
        fprintf(stderr, "%s\n", dlerror());
        return 1;
    }
    void *(*factory)(CFAllocatorRef, CFUUIDRef) = dlsym(bundle, "WristMicFactory");
    assert(factory);
    AudioServerPlugInDriverRef driver = factory(NULL, kAudioServerPlugInTypeUUID);
    assert(driver);
    AudioServerPlugInDriverInterface *api = *driver;
    AudioServerPlugInHostInterface host = {0};
    assert(api->Initialize(driver, &host) == noErr);

    AudioObjectPropertyAddress property = address(kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal);
    AudioObjectID device;
    UInt32 size;
    assert(api->GetPropertyData(driver, kAudioObjectPlugInObject, 0, &property, 0, NULL, sizeof(device), &size, &device) == noErr);
    assert(size == sizeof(device) && device != kAudioObjectUnknown);

    property = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput);
    AudioObjectID stream;
    assert(api->GetPropertyData(driver, device, 0, &property, 0, NULL, sizeof(stream), &size, &stream) == noErr);
    assert(size == sizeof(stream));
    property.mScope = kAudioObjectPropertyScopeOutput;
    assert(api->GetPropertyDataSize(driver, device, 0, &property, 0, NULL, &size) == noErr && size == 0);

    property = address(kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput);
    UInt32 supported;
    assert(api->GetPropertyData(driver, device, 0, &property, 0, NULL, sizeof(supported), &size, &supported) == noErr);
    assert(supported == 1);

    property = address(kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal);
    AudioStreamBasicDescription format;
    assert(api->GetPropertyData(driver, stream, 0, &property, 0, NULL, sizeof(format), &size, &format) == noErr);
    assert(format.mSampleRate == 48000 && format.mChannelsPerFrame == 1 && format.mBitsPerChannel == 32);
    assert(api->StartIO(driver, device, 1) == noErr);

    AudioServerPlugInIOCycleInfo info = {0};
    Float32 output[128];
    property = address('wmpc', kAudioObjectPropertyScopeGlobal);
    int16_t samples[2048];
    for (int index = 0; index < 2048; index++) samples[index] = (index % 2 == 0) ? 8192 : -16384;
    CFDataRef malformed = CFDataCreate(NULL, (UInt8 *)samples, 3);
    assert(api->SetPropertyData(driver, device, 0, &property, 0, NULL, sizeof(malformed), &malformed) != noErr);
    CFRelease(malformed);
    CFDataRef pcm = CFDataCreate(NULL, (UInt8 *)samples, sizeof(samples));
    CFDataRef clear = CFDataCreate(NULL, NULL, 0);
    assert(api->SetPropertyData(driver, device, 0, &property, 0, NULL, sizeof(pcm), &pcm) == noErr);
    for (UInt32 reader = 1; reader <= 2; reader++) {
        assert(api->DoIOOperation(driver, device, stream, reader, kAudioServerPlugInIOOperationReadInput, 128, &info, output, NULL) == noErr);
        assert(output[0] == 0.25f && output[1] == -0.5f);
    }

    CFDataRef readback;
    assert(api->GetPropertyData(driver, device, 0, &property, 0, NULL, sizeof(readback), &size, &readback) == noErr);
    assert(CFDataGetLength(readback) == 0);
    CFRelease(readback);
    assert(api->SetPropertyData(driver, device, 0, &property, 0, NULL, sizeof(clear), &clear) == noErr);
    assert(api->DoIOOperation(driver, device, stream, 1, kAudioServerPlugInIOOperationReadInput, 128, &info, output, NULL) == noErr);
    assert(output[0] == 0 && output[1] == 0);

    assert(api->SetPropertyData(driver, device, 0, &property, 0, NULL, sizeof(pcm), &pcm) == noErr);
    usleep(420000);
    assert(api->DoIOOperation(driver, device, stream, 1, kAudioServerPlugInIOOperationReadInput, 128, &info, output, NULL) == noErr);
    assert(output[0] == 0 && output[1] == 0);
    assert(api->StopIO(driver, device, 1) == noErr);
    CFRelease(pcm);
    CFRelease(clear);
    puts("Driver: device metadata, PCM, multiple reads, stop and timeout passed.");
}
