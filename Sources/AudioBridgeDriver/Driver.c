// A virtual microphone. Core Audio loads it into a process of its own; the app feeds it through a property.
//
// It has three fixed objects: the plug-in, one device, and the device's one input stream. Nothing about them
// ever changes, so only the clock and the audio need a lock.

#include "AudioBridgeDriver.h"

#include <mach/mach_time.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <string.h>

enum { kDevice = 2, kStream = 3 };
/// A power of two. More than a second, far beyond what is ever handed over early or read late.
enum { kRingSize = 65536 };
enum { kZeroTimeStampPeriod = 16384 };

static AudioServerPlugInDriverInterface gInterface;
static AudioServerPlugInDriverInterface *gInterfacePointer = &gInterface;
static atomic_uint gReferences = 0;

static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
// Guarded by gLock.
static UInt32 gRunning = 0;
static UInt64 gStartHostTime = 0;
static Float32 gSamples[kRingSize];
/// The position each slot was written for. A slot with another position is old, and read as silence.
static SInt64 gPositions[kRingSize];

static Float64 TicksPerSample(void) {
    static Float64 ticks = 0;
    if (ticks == 0) {
        mach_timebase_info_data_t base;
        mach_timebase_info(&base);
        ticks = 1e9 * base.denom / base.numer / kAudioBridgeSampleRate;
    }
    return ticks;
}

// MARK: Life cycle

static HRESULT QueryInterface(void *driver, REFIID uuid, LPVOID *outInterface) {
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, uuid);
    Boolean isKnown = CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requested);
    if (!isKnown) return E_NOINTERFACE;
    atomic_fetch_add(&gReferences, 1);
    *outInterface = &gInterfacePointer;
    return S_OK;
}

static ULONG AddRef(void *driver) { return atomic_fetch_add(&gReferences, 1) + 1; }
static ULONG Release(void *driver) { return atomic_fetch_sub(&gReferences, 1) - 1; }

static OSStatus Initialize(AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef host) {
    TicksPerSample();
    return noErr;
}

static OSStatus CreateDevice(AudioServerPlugInDriverRef driver, CFDictionaryRef description,
                             const AudioServerPlugInClientInfo *client, AudioObjectID *outDevice) {
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus DestroyDevice(AudioServerPlugInDriverRef driver, AudioObjectID device) {
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus AddOrRemoveClient(AudioServerPlugInDriverRef driver, AudioObjectID device,
                                  const AudioServerPlugInClientInfo *client) {
    return device == kDevice ? noErr : kAudioHardwareBadObjectError;
}
static OSStatus ConfigurationChange(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt64 action, void *info) {
    return device == kDevice ? noErr : kAudioHardwareBadObjectError;
}

// MARK: Properties

/// Room for the largest property value.
typedef union {
    UInt32 number;
    UInt32 numbers[2];
    Float64 rate;
    CFTypeRef object;
    AudioValueRange range;
    AudioStreamBasicDescription format;
    AudioStreamRangedDescription rangedFormat;
    AudioServerPlugInCustomPropertyInfo customProperty;
    AudioChannelLayout layout;
} Value;

static AudioStreamBasicDescription Format(void) {
    return (AudioStreamBasicDescription){
        .mSampleRate = kAudioBridgeSampleRate, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4, .mChannelsPerFrame = 1, .mBitsPerChannel = 32,
    };
}

/// Puts the value into `v` and its size into `size`. Returned objects are owned by the caller.
/// `qualifier` is only used for translating a UID.
static OSStatus Read(AudioObjectID object, const AudioObjectPropertyAddress *address, const void *qualifier,
                     Value *v, UInt32 *size) {
#define RETURN(field, value) do { v->field = (value); *size = sizeof v->field; return noErr; } while (0)
#define RETURN_NOTHING do { *size = 0; return noErr; } while (0)
    const Boolean isInput = address->mScope != kAudioObjectPropertyScopeOutput;
    const AudioObjectPropertySelector selector = address->mSelector;

    if (selector == kAudioObjectPropertyBaseClass) RETURN(number, kAudioObjectClassID);
    if (selector == kAudioObjectPropertyManufacturer && object != kStream) RETURN(object, CFSTR("Audio Bridge"));

    switch (object) {
    case kAudioObjectPlugInObject:
        switch (selector) {
        case kAudioObjectPropertyClass: RETURN(number, kAudioPlugInClassID);
        case kAudioObjectPropertyOwner: RETURN(number, kAudioObjectUnknown);
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: RETURN(number, kDevice);
        case kAudioPlugInPropertyBoxList: RETURN_NOTHING;
        case kAudioPlugInPropertyResourceBundle: RETURN(object, CFSTR(""));
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            CFStringRef uid = qualifier ? *(const CFStringRef *)qualifier : NULL;
            RETURN(number, uid && CFEqual(uid, CFSTR(kAudioBridgeDeviceUID)) ? kDevice : kAudioObjectUnknown);
        }
        }
        return kAudioHardwareUnknownPropertyError;

    case kDevice:
        switch (selector) {
        case kAudioObjectPropertyClass: RETURN(number, kAudioDeviceClassID);
        case kAudioObjectPropertyOwner: RETURN(number, kAudioObjectPlugInObject);
        case kAudioObjectPropertyName: RETURN(object, CFSTR("Audio Bridge"));
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams:
            if (!isInput) RETURN_NOTHING;
            RETURN(number, kStream);
        case kAudioObjectPropertyControlList: RETURN_NOTHING;
        case kAudioDevicePropertyDeviceUID: RETURN(object, CFSTR(kAudioBridgeDeviceUID));
        case kAudioDevicePropertyModelUID: RETURN(object, CFSTR("local.audio-bridge.model"));
        case kAudioDevicePropertyTransportType: RETURN(number, kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices: RETURN(number, kDevice);
        case kAudioDevicePropertyClockDomain: RETURN(number, 0);
        case kAudioDevicePropertyDeviceIsAlive: RETURN(number, 1);
        case kAudioDevicePropertyDeviceIsRunning: {
            os_unfair_lock_lock(&gLock);
            UInt32 isRunning = gRunning > 0;
            os_unfair_lock_unlock(&gLock);
            RETURN(number, isRunning);
        }
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: RETURN(number, isInput);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: RETURN(number, 0);
        case kAudioDevicePropertyLatency: RETURN(number, 0);
        case kAudioDevicePropertySafetyOffset: RETURN(number, isInput ? kAudioBridgeSafetyOffset : 0);
        case kAudioDevicePropertyNominalSampleRate: RETURN(rate, kAudioBridgeSampleRate);
        case kAudioDevicePropertyAvailableNominalSampleRates:
            RETURN(range, ((AudioValueRange){kAudioBridgeSampleRate, kAudioBridgeSampleRate}));
        case kAudioDevicePropertyIsHidden: RETURN(number, 0);
        case kAudioDevicePropertyZeroTimeStampPeriod: RETURN(number, kZeroTimeStampPeriod);
        case kAudioDevicePropertyPreferredChannelsForStereo:
            v->numbers[0] = v->numbers[1] = 1;
            *size = sizeof v->numbers;
            return noErr;
        case kAudioDevicePropertyPreferredChannelLayout:
            RETURN(layout, ((AudioChannelLayout){
                .mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions, .mNumberChannelDescriptions = 1,
                .mChannelDescriptions = {{.mChannelLabel = kAudioChannelLabel_Mono}},
            }));
        case kAudioObjectPropertyCustomPropertyInfoList:
            RETURN(customProperty, ((AudioServerPlugInCustomPropertyInfo){
                kAudioBridgePropertyAudio, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
                kAudioServerPlugInCustomPropertyDataTypeNone,
            }));
        // Only for handing audio over. There is nothing to read back.
        case kAudioBridgePropertyAudio: RETURN(object, CFDataCreate(NULL, NULL, 0));
        }
        return kAudioHardwareUnknownPropertyError;

    case kStream:
        switch (selector) {
        case kAudioObjectPropertyClass: RETURN(number, kAudioStreamClassID);
        case kAudioObjectPropertyOwner: RETURN(number, kDevice);
        case kAudioObjectPropertyOwnedObjects: RETURN_NOTHING;
        case kAudioStreamPropertyIsActive: RETURN(number, 1);
        case kAudioStreamPropertyDirection: RETURN(number, 1);
        case kAudioStreamPropertyTerminalType: RETURN(number, kAudioStreamTerminalTypeMicrophone);
        case kAudioStreamPropertyStartingChannel: RETURN(number, 1);
        case kAudioStreamPropertyLatency: RETURN(number, 0);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: RETURN(format, Format());
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            RETURN(rangedFormat, ((AudioStreamRangedDescription){
                Format(), {kAudioBridgeSampleRate, kAudioBridgeSampleRate},
            }));
        }
        return kAudioHardwareUnknownPropertyError;
    }
    return kAudioHardwareBadObjectError;
#undef RETURN
#undef RETURN_NOTHING
}

static Boolean IsObject(AudioObjectID object, AudioObjectPropertySelector selector) {
    switch (selector) {
    case kAudioObjectPropertyManufacturer:
    case kAudioObjectPropertyName: return true;
    case kAudioPlugInPropertyResourceBundle: return object == kAudioObjectPlugInObject;
    case kAudioDevicePropertyDeviceUID:
    case kAudioDevicePropertyModelUID:
    case kAudioBridgePropertyAudio: return object == kDevice;
    }
    return false;
}

static void ReleaseValue(AudioObjectID object, AudioObjectPropertySelector selector, Value *v) {
    if (IsObject(object, selector)) CFRelease(v->object);
}

static Boolean HasProperty(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                           const AudioObjectPropertyAddress *address) {
    Value v;
    UInt32 size;
    if (Read(object, address, NULL, &v, &size) != noErr) return false;
    ReleaseValue(object, address->mSelector, &v);
    return true;
}

static OSStatus IsPropertySettable(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                                   const AudioObjectPropertyAddress *address, Boolean *outIsSettable) {
    if (!HasProperty(driver, object, client, address)) return kAudioHardwareUnknownPropertyError;
    *outIsSettable = object == kDevice && address->mSelector == kAudioBridgePropertyAudio;
    return noErr;
}

static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                                    const AudioObjectPropertyAddress *address, UInt32 qualifierSize,
                                    const void *qualifier, UInt32 *outSize) {
    Value v;
    OSStatus status = Read(object, address, qualifierSize == sizeof(CFStringRef) ? qualifier : NULL, &v, outSize);
    if (status == noErr) ReleaseValue(object, address->mSelector, &v);
    return status;
}

static OSStatus GetPropertyData(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                                const AudioObjectPropertyAddress *address, UInt32 qualifierSize, const void *qualifier,
                                UInt32 room, UInt32 *outSize, void *outData) {
    Value v;
    UInt32 size;
    OSStatus status = Read(object, address, qualifierSize == sizeof(CFStringRef) ? qualifier : NULL, &v, &size);
    if (status != noErr) return status;
    if (room < size) {
        ReleaseValue(object, address->mSelector, &v);
        // A list may be asked for in part. Every list here has at most one entry, so the part is empty.
        *outSize = 0;
        return IsObject(object, address->mSelector) || room > 0 ? kAudioHardwareBadPropertySizeError : noErr;
    }
    memcpy(outData, &v, size);
    *outSize = size;
    return noErr;
}

/// Files the audio under the positions that belong to its moments.
static OSStatus TakeAudio(CFTypeRef value) {
    if (!value || CFGetTypeID(value) != CFDataGetTypeID()) return kAudioHardwareIllegalOperationError;
    const CFIndex length = CFDataGetLength(value) - (CFIndex)sizeof(AudioBridgeAudioHeader);
    if (length < 0 || length % sizeof(Float32) || length / sizeof(Float32) > kRingSize) {
        return kAudioHardwareBadPropertySizeError;
    }
    const UInt8 *bytes = CFDataGetBytePtr(value);
    const SInt64 count = length / sizeof(Float32);
    AudioBridgeAudioHeader header;
    memcpy(&header, bytes, sizeof header);

    os_unfair_lock_lock(&gLock);
    if (gRunning > 0) {
        const SInt64 first = llround((Float64)(SInt64)(header.startHostTime - gStartHostTime) / TicksPerSample())
            + header.firstSample;
        for (SInt64 i = 0; i < count; i++) {
            const SInt64 position = first + i;
            if (position < 0) continue;
            memcpy(&gSamples[position % kRingSize], bytes + sizeof header + i * sizeof(Float32), sizeof(Float32));
            gPositions[position % kRingSize] = position;
        }
    }
    os_unfair_lock_unlock(&gLock);
    return noErr;
}

static OSStatus SetPropertyData(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                                const AudioObjectPropertyAddress *address, UInt32 qualifierSize, const void *qualifier,
                                UInt32 size, const void *data) {
    if (object == kDevice && address->mSelector == kAudioBridgePropertyAudio) {
        return size == sizeof(CFTypeRef) ? TakeAudio(*(const CFTypeRef *)data) : kAudioHardwareBadPropertySizeError;
    }
    return HasProperty(driver, object, client, address) ? kAudioHardwareUnsupportedOperationError
                                                        : kAudioHardwareUnknownPropertyError;
}

// MARK: Audio

static OSStatus StartIO(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client) {
    if (device != kDevice) return kAudioHardwareBadObjectError;
    os_unfair_lock_lock(&gLock);
    if (gRunning++ == 0) {
        gStartHostTime = mach_absolute_time();
        for (int i = 0; i < kRingSize; i++) gPositions[i] = -1;
    }
    os_unfair_lock_unlock(&gLock);
    return noErr;
}

static OSStatus StopIO(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client) {
    if (device != kDevice) return kAudioHardwareBadObjectError;
    os_unfair_lock_lock(&gLock);
    if (gRunning > 0) gRunning--;
    os_unfair_lock_unlock(&gLock);
    return noErr;
}

/// The clock is the Mac's own clock, counted in samples since the start.
static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client,
                                 Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed) {
    if (device != kDevice) return kAudioHardwareBadObjectError;
    os_unfair_lock_lock(&gLock);
    const UInt64 start = gStartHostTime;
    os_unfair_lock_unlock(&gLock);
    const Float64 ticksPerPeriod = TicksPerSample() * kZeroTimeStampPeriod;
    const UInt64 periods = (UInt64)((Float64)(mach_absolute_time() - start) / ticksPerPeriod);
    *outSampleTime = (Float64)periods * kZeroTimeStampPeriod;
    *outHostTime = start + (UInt64)((Float64)periods * ticksPerPeriod);
    *outSeed = 1;
    return noErr;
}

static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client,
                                  UInt32 operation, Boolean *outWillDo, Boolean *outIsInPlace) {
    *outWillDo = operation == kAudioServerPlugInIOOperationReadInput;
    *outIsInPlace = true;
    return noErr;
}

static OSStatus BeginOrEndIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client,
                                      UInt32 operation, UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle) {
    return noErr;
}

static OSStatus DoIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID device, AudioObjectID stream,
                              UInt32 client, UInt32 operation, UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle,
                              void *mainBuffer, void *secondaryBuffer) {
    if (operation != kAudioServerPlugInIOOperationReadInput) return noErr;
    Float32 *output = mainBuffer;
    const SInt64 first = (SInt64)cycle->mInputTime.mSampleTime;
    os_unfair_lock_lock(&gLock);
    for (UInt32 i = 0; i < frames; i++) {
        const SInt64 position = first + i;
        const SInt64 slot = position & (kRingSize - 1);
        output[i] = position >= 0 && gPositions[slot] == position ? gSamples[slot] : 0;
    }
    os_unfair_lock_unlock(&gLock);
    return noErr;
}

static AudioServerPlugInDriverInterface gInterface = {
    NULL, QueryInterface, AddRef, Release, Initialize, CreateDevice, DestroyDevice, AddOrRemoveClient, AddOrRemoveClient,
    ConfigurationChange, ConfigurationChange, HasProperty, IsPropertySettable, GetPropertyDataSize, GetPropertyData,
    SetPropertyData, StartIO, StopIO, GetZeroTimeStamp, WillDoIOOperation, BeginOrEndIOOperation, DoIOOperation,
    BeginOrEndIOOperation,
};

void *AudioBridgeDriverCreate(CFAllocatorRef allocator, CFUUIDRef typeID) {
    if (!CFEqual(typeID, kAudioServerPlugInTypeUUID)) return NULL;
    atomic_fetch_add(&gReferences, 1);
    return &gInterfacePointer;
}
