#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>

enum {
    Plugin = kAudioObjectPlugInObject,
    Device = 2,
    Stream = 3,
    SampleRate = 48000,
    TimestampPeriod = 16384,
    PrebufferFrames = 1920,
    MaxPacketFrames = 3840,
    QueueFrames = 8192,
    CycleFrames = 8192,
    PCMProperty = 'wmpc'
};

#define DEVICE_UID CFSTR("com.wristmic.audio.input")
#define DEVICE_NAME CFSTR("WristMicMac")

static AudioServerPlugInDriverInterface interface;
static AudioServerPlugInDriverInterface *driver = &interface;
static _Atomic UInt32 references;
static _Atomic UInt32 readers;
static _Atomic UInt64 anchor;
static _Atomic UInt64 clockSeed = 1;
static AudioServerPlugInHostRef host;
static os_unfair_lock lifecycleLock = OS_UNFAIR_LOCK_INIT;
static double ticksPerFrame;
static UInt64 staleTicks;

static os_unfair_lock audioLock = OS_UNFAIR_LOCK_INIT;
static int16_t audio[QueueFrames];
static UInt32 head, queued;
static bool primed;
static UInt64 latest;
static Float32 cycle[CycleFrames];
static Float64 cycleTime;
static UInt32 cycleSize;

static const AudioServerPlugInCustomPropertyInfo pcmInfo = {
    PCMProperty, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
    kAudioServerPlugInCustomPropertyDataTypeNone
};

static const AudioStreamBasicDescription format = {
    .mSampleRate = SampleRate,
    .mFormatID = kAudioFormatLinearPCM,
    .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
    .mBytesPerPacket = sizeof(Float32),
    .mFramesPerPacket = 1,
    .mBytesPerFrame = sizeof(Float32),
    .mChannelsPerFrame = 1,
    .mBitsPerChannel = 32
};

static UInt32 retain(void *unused) {
    return atomic_fetch_add(&references, 1) + 1;
}

static UInt32 release(void *unused) {
    UInt32 count = atomic_load(&references);
    while (count && !atomic_compare_exchange_weak(&references, &count, count - 1)) {}
    return count ? count - 1 : 0;
}

static HRESULT query(void *unused, REFIID requested, LPVOID *result) {
    if (result == NULL) return E_POINTER;
    *result = NULL;
    CFUUIDRef uuid = CFUUIDCreateFromUUIDBytes(kCFAllocatorDefault, requested);
    Boolean supported = CFEqual(uuid, IUnknownUUID) || CFEqual(uuid, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(uuid);
    if (!supported) return E_NOINTERFACE;
    *result = &driver;
    retain(NULL);
    return S_OK;
}

__attribute__((visibility("default")))
void *WristMicFactory(CFAllocatorRef allocator, CFUUIDRef requested) {
    if (!CFEqual(requested, kAudioServerPlugInTypeUUID)) return NULL;
    retain(NULL);
    return &driver;
}

static OSStatus initialize(AudioServerPlugInDriverRef unused, AudioServerPlugInHostRef backend) {
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    ticksPerFrame = (1e9 * timebase.denom / timebase.numer) / SampleRate;
    staleTicks = (UInt64)(ticksPerFrame * SampleRate / 3);
    atomic_store(&anchor, mach_absolute_time());
    host = backend;
    return noErr;
}

static OSStatus createDevice(AudioServerPlugInDriverRef d, CFDictionaryRef description,
                             const AudioServerPlugInClientInfo *client, AudioObjectID *result) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus destroyDevice(AudioServerPlugInDriverRef d, AudioObjectID id) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus deviceClient(AudioServerPlugInDriverRef d, AudioObjectID id,
                             const AudioServerPlugInClientInfo *client) {
    return id == Device ? noErr : kAudioHardwareBadObjectError;
}

static OSStatus configuration(AudioServerPlugInDriverRef d, AudioObjectID id, UInt64 action, void *info) {
    return kAudioHardwareUnsupportedOperationError;
}

static bool validObject(AudioObjectID id) { return id == Plugin || id == Device || id == Stream; }

static bool propertySize(AudioObjectID id, const AudioObjectPropertyAddress *address, UInt32 *size) {
    UInt32 scope = address->mScope;
    Boolean global = scope == kAudioObjectPropertyScopeGlobal;
    Boolean input = scope == kAudioObjectPropertyScopeInput;
    Boolean output = scope == kAudioObjectPropertyScopeOutput;
    if (!validObject(id) || address->mElement != kAudioObjectPropertyElementMain) return false;

    if (global) {
        switch (address->mSelector) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
                *size = sizeof(UInt32); return true;
            case kAudioObjectPropertyManufacturer:
            case kAudioObjectPropertyName:
                *size = sizeof(CFStringRef); return true;
            default: break;
        }
    }
    if (id == Plugin && global) {
        switch (address->mSelector) {
            case kAudioObjectPropertyOwnedObjects:
            case kAudioPlugInPropertyDeviceList:
            case kAudioPlugInPropertyTranslateUIDToDevice:
                *size = sizeof(AudioObjectID); return true;
            case kAudioPlugInPropertyResourceBundle:
                *size = sizeof(CFStringRef); return true;
            default: return false;
        }
    }
    if (id == Device && (global || input || output)) {
        switch (address->mSelector) {
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyStreams:
                *size = output ? 0 : sizeof(AudioObjectID); return true;
            case kAudioObjectPropertyControlList:
                *size = 0; return true;
            case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            case kAudioDevicePropertyLatency:
            case kAudioDevicePropertySafetyOffset:
                *size = sizeof(UInt32); return true;
            default: break;
        }
        if (!global) return false;
        switch (address->mSelector) {
            case kAudioDevicePropertyDeviceUID:
            case kAudioDevicePropertyModelUID:
            case kAudioDevicePropertyConfigurationApplication:
                *size = sizeof(CFStringRef); return true;
            case kAudioDevicePropertyRelatedDevices:
            case kAudioDevicePropertyTransportType:
            case kAudioDevicePropertyClockDomain:
            case kAudioDevicePropertyDeviceIsAlive:
            case kAudioDevicePropertyDeviceIsRunning:
            case kAudioDevicePropertyZeroTimeStampPeriod:
            case kAudioDevicePropertyClockAlgorithm:
            case kAudioDevicePropertyIsHidden:
                *size = sizeof(UInt32); return true;
            case kAudioDevicePropertyNominalSampleRate:
                *size = sizeof(Float64); return true;
            case kAudioDevicePropertyAvailableNominalSampleRates:
                *size = sizeof(AudioValueRange); return true;
            case kAudioObjectPropertyCustomPropertyInfoList:
                *size = sizeof(pcmInfo); return true;
            case PCMProperty:
                *size = sizeof(CFPropertyListRef); return true;
            default: return false;
        }
    }
    if (id == Stream && global) {
        switch (address->mSelector) {
            case kAudioObjectPropertyOwnedObjects:
                *size = 0; return true;
            case kAudioStreamPropertyIsActive:
            case kAudioStreamPropertyDirection:
            case kAudioStreamPropertyTerminalType:
            case kAudioStreamPropertyStartingChannel:
            case kAudioStreamPropertyLatency:
                *size = sizeof(UInt32); return true;
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat:
                *size = sizeof(format); return true;
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats:
                *size = sizeof(AudioStreamRangedDescription); return true;
            default: return false;
        }
    }
    return false;
}

static Boolean hasProperty(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid,
                           const AudioObjectPropertyAddress *address) {
    UInt32 size;
    return propertySize(id, address, &size);
}

static OSStatus isSettable(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid,
                          const AudioObjectPropertyAddress *address, Boolean *settable) {
    if (!validObject(id)) return kAudioHardwareBadObjectError;
    if (!hasProperty(d, id, pid, address)) return kAudioHardwareUnknownPropertyError;
    *settable = address->mSelector == PCMProperty;
    return noErr;
}

static OSStatus getSize(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid,
                        const AudioObjectPropertyAddress *address, UInt32 qualifierSize,
                        const void *qualifier, UInt32 *size) {
    if (!validObject(id)) return kAudioHardwareBadObjectError;
    return propertySize(id, address, size) ? noErr : kAudioHardwareUnknownPropertyError;
}

static OSStatus getProperty(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid,
                            const AudioObjectPropertyAddress *address, UInt32 qualifierSize,
                            const void *qualifier, UInt32 capacity, UInt32 *size, void *data) {
    OSStatus status = getSize(d, id, pid, address, qualifierSize, qualifier, size);
    if (status != noErr || *size == 0) return status;
    if (capacity < *size) return kAudioHardwareBadPropertySizeError;
    UInt32 *integer = data;
    CFStringRef *string = data;
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: *integer = kAudioObjectClassID; break;
        case kAudioObjectPropertyClass:
            *integer = id == Plugin ? kAudioPlugInClassID : id == Device ? kAudioDeviceClassID : kAudioStreamClassID;
            break;
        case kAudioObjectPropertyOwner:
            *integer = id == Plugin ? kAudioObjectUnknown : id == Device ? Plugin : Device; break;
        case kAudioObjectPropertyManufacturer: *string = CFSTR("WristMic"); break;
        case kAudioObjectPropertyName: *string = id == Stream ? CFSTR("Watch 输入") : DEVICE_NAME; break;
        case kAudioObjectPropertyOwnedObjects: *integer = id == Plugin ? Device : Stream; break;
        case kAudioPlugInPropertyDeviceList:
        case kAudioDevicePropertyRelatedDevices: *integer = Device; break;
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            if (qualifierSize != sizeof(CFStringRef) || qualifier == NULL) return kAudioHardwareBadPropertySizeError;
            CFStringRef uid = *(const CFStringRef *)qualifier;
            *integer = uid && CFEqual(uid, DEVICE_UID) ? Device : kAudioObjectUnknown;
            break;
        }
        case kAudioPlugInPropertyResourceBundle: *string = CFSTR(""); break;
        case kAudioDevicePropertyDeviceUID: *string = DEVICE_UID; break;
        case kAudioDevicePropertyModelUID: *string = CFSTR("com.wristmic.audio.model"); break;
        case kAudioDevicePropertyConfigurationApplication: *string = CFSTR("com.wristmic.mac"); break;
        case kAudioDevicePropertyTransportType: *integer = kAudioDeviceTransportTypeVirtual; break;
        case kAudioDevicePropertyDeviceIsAlive: *integer = 1; break;
        case kAudioDevicePropertyDeviceIsRunning: *integer = atomic_load(&readers) != 0; break;
        case kAudioDevicePropertyStreams: *integer = Stream; break;
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            *integer = address->mScope != kAudioObjectPropertyScopeOutput; break;
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
            *integer = 0; break;
        case kAudioDevicePropertyZeroTimeStampPeriod: *integer = TimestampPeriod; break;
        case kAudioDevicePropertyClockAlgorithm: *integer = kAudioDeviceClockAlgorithmRaw; break;
        case kAudioDevicePropertyNominalSampleRate: *(Float64 *)data = SampleRate; break;
        case kAudioDevicePropertyAvailableNominalSampleRates:
            *(AudioValueRange *)data = (AudioValueRange){SampleRate, SampleRate}; break;
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyStartingChannel: *integer = 1; break;
        case kAudioStreamPropertyTerminalType: *integer = kAudioStreamTerminalTypeMicrophone; break;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: *(AudioStreamBasicDescription *)data = format; break;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            *(AudioStreamRangedDescription *)data = (AudioStreamRangedDescription){format, {SampleRate, SampleRate}};
            break;
        case kAudioObjectPropertyCustomPropertyInfoList: *(AudioServerPlugInCustomPropertyInfo *)data = pcmInfo; break;
        case PCMProperty:
            // The transport property never returns captured audio.
            *(CFDataRef *)data = CFDataCreate(kCFAllocatorDefault, NULL, 0); break;
        default: return kAudioHardwareUnknownPropertyError;
    }
    return noErr;
}

static void clearAudio(void) {
    head = queued = cycleSize = 0;
    latest = 0;
    primed = false;
}

static OSStatus setProperty(AudioServerPlugInDriverRef d, AudioObjectID id, pid_t pid,
                            const AudioObjectPropertyAddress *address, UInt32 qualifierSize,
                            const void *qualifier, UInt32 size, const void *data) {
    Boolean settable;
    OSStatus status = isSettable(d, id, pid, address, &settable);
    if (status != noErr) return status;
    if (!settable) return kAudioHardwareIllegalOperationError;
    if (size != sizeof(CFPropertyListRef) || data == NULL) return kAudioHardwareBadPropertySizeError;
    CFDataRef pcm = *(const CFDataRef *)data;
    if (!pcm || CFGetTypeID(pcm) != CFDataGetTypeID()) return kAudioHardwareIllegalOperationError;
    CFIndex bytes = CFDataGetLength(pcm);
    if (bytes % 2 != 0 || bytes > MaxPacketFrames * 2) return kAudioHardwareBadPropertySizeError;

    os_unfair_lock_lock(&audioLock);
    if (bytes == 0) {
        clearAudio();
    } else {
        UInt64 now = mach_absolute_time();
        if (latest && now - latest > staleTicks) clearAudio();
        latest = now;
        UInt32 frames = (UInt32)bytes / 2;
        const UInt8 *source = CFDataGetBytePtr(pcm);
        UInt32 overflow = queued + frames > QueueFrames ? queued + frames - QueueFrames : 0;
        head = (head + overflow) % QueueFrames;
        queued -= overflow;
        UInt32 tail = (head + queued) % QueueFrames;
        UInt32 first = frames < QueueFrames - tail ? frames : QueueFrames - tail;
        memcpy(audio + tail, source, first * 2);
        memcpy(audio, source + first * 2, (frames - first) * 2);
        queued += frames;
    }
    os_unfair_lock_unlock(&audioLock);
    return noErr;
}

static void notifyRunning(void) {
    if (host == NULL || host->PropertiesChanged == NULL) return;
    AudioObjectPropertyAddress address = {kAudioDevicePropertyDeviceIsRunning,
                                         kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    host->PropertiesChanged(host, Device, 1, &address);
}

static OSStatus startIO(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client) {
    if (id != Device) return kAudioHardwareBadObjectError;
    os_unfair_lock_lock(&lifecycleLock);
    Boolean first = atomic_load(&readers) == 0;
    if (first) {
        atomic_store(&anchor, mach_absolute_time());
        atomic_fetch_add(&clockSeed, 1);
        os_unfair_lock_lock(&audioLock);
        cycleSize = 0;
        os_unfair_lock_unlock(&audioLock);
    }
    atomic_fetch_add(&readers, 1);
    os_unfair_lock_unlock(&lifecycleLock);
    if (first) notifyRunning();
    return noErr;
}

static OSStatus stopIO(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client) {
    if (id != Device) return kAudioHardwareBadObjectError;
    os_unfair_lock_lock(&lifecycleLock);
    UInt32 count = atomic_load(&readers);
    if (count > 0) atomic_fetch_sub(&readers, 1);
    os_unfair_lock_unlock(&lifecycleLock);
    if (count == 1) notifyRunning();
    return noErr;
}

static OSStatus zeroTimestamp(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client,
                             Float64 *sampleTime, UInt64 *hostTime, UInt64 *seed) {
    if (id != Device) return kAudioHardwareBadObjectError;
    UInt64 start = atomic_load(&anchor);
    UInt64 now = mach_absolute_time();
    double ticksPerPeriod = ticksPerFrame * TimestampPeriod;
    UInt64 periods = (UInt64)((double)(now - start) / ticksPerPeriod);
    *sampleTime = (Float64)periods * TimestampPeriod;
    *hostTime = start + (UInt64)((double)periods * ticksPerPeriod);
    *seed = atomic_load(&clockSeed);
    return noErr;
}

static OSStatus willIO(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client, UInt32 operation,
                        Boolean *willDo, Boolean *inPlace) {
    if (id != Device) return kAudioHardwareBadObjectError;
    *willDo = operation == kAudioServerPlugInIOOperationReadInput;
    *inPlace = true;
    return noErr;
}

static OSStatus ioBoundary(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 client,
                          UInt32 operation, UInt32 frames, const AudioServerPlugInIOCycleInfo *info) {
    return id == Device ? noErr : kAudioHardwareBadObjectError;
}

static OSStatus doIO(AudioServerPlugInDriverRef d, AudioObjectID id, AudioObjectID stream, UInt32 client,
                    UInt32 operation, UInt32 frames, const AudioServerPlugInIOCycleInfo *info,
                    void *main, void *secondary) {
    if (id != Device || stream != Stream) return kAudioHardwareBadObjectError;
    if (operation != kAudioServerPlugInIOOperationReadInput || main == NULL) return noErr;
    Float32 *output = main;
    memset(output, 0, frames * sizeof(Float32));
    if (frames > CycleFrames || !os_unfair_lock_trylock(&audioLock)) return noErr;

    if (latest && mach_absolute_time() - latest > staleTicks) clearAudio();
    Float64 sampleTime = info->mInputTime.mSampleTime;
    if (cycleSize == frames && cycleTime == sampleTime) {
        memcpy(output, cycle, frames * sizeof(Float32));
    } else {
        primed = primed || queued >= PrebufferFrames;
        if (primed) {
            UInt32 read = frames < queued ? frames : queued;
            for (UInt32 i = 0; i < read; ++i) {
                output[i] = (Float32)audio[(head + i) % QueueFrames] / 32768.0f;
            }
            head = (head + read) % QueueFrames;
            queued -= read;
            if (read < frames) primed = false;
        }
        memcpy(cycle, output, frames * sizeof(Float32));
        cycleSize = frames;
        cycleTime = sampleTime;
    }
    os_unfair_lock_unlock(&audioLock);
    return noErr;
}

static AudioServerPlugInDriverInterface interface = {
    .QueryInterface = query,
    .AddRef = retain,
    .Release = release,
    .Initialize = initialize,
    .CreateDevice = createDevice,
    .DestroyDevice = destroyDevice,
    .AddDeviceClient = deviceClient,
    .RemoveDeviceClient = deviceClient,
    .PerformDeviceConfigurationChange = configuration,
    .AbortDeviceConfigurationChange = configuration,
    .HasProperty = hasProperty,
    .IsPropertySettable = isSettable,
    .GetPropertyDataSize = getSize,
    .GetPropertyData = getProperty,
    .SetPropertyData = setProperty,
    .StartIO = startIO,
    .StopIO = stopIO,
    .GetZeroTimeStamp = zeroTimestamp,
    .WillDoIOOperation = willIO,
    .BeginIOOperation = ioBoundary,
    .DoIOOperation = doIO,
    .EndIOOperation = ioBoundary
};
