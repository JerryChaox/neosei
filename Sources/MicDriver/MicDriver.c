// The "Neosei Microphone" audio driver (an AudioServerPlugIn, loaded by coreaudiod's driver service).
//
// Two devices share one clock and one ring buffer: a visible microphone that every app can record from,
// and a hidden output that Neosei plays the phone's voice into. A microphone made of a process tap needs
// no driver, but then every recording app needs the System Audio Recording permission and hears silence without it.

#include <CoreAudio/AudioServerPlugIn.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <string.h>

enum {
    kMicDevice = 2,
    kMicStream = 3,
    kFeedDevice = 4,
    kFeedStream = 5,
};

#define kSampleRate 48000.0
#define kZeroTimeStampPeriod 4800u
// Also the longest stretch between a write and its read.
#define kRingFrames 48000u

static _Atomic(UInt32) gRefCount = 0;

static os_unfair_lock gStateLock = OS_UNFAIR_LOCK_INIT;
static UInt32 gMicClients = 0;
static UInt32 gFeedClients = 0;
/// Host time of sample 0, shared by both devices so that a sample time means the same on each.
static _Atomic(UInt64) gAnchor = 0;
static Float64 gTicksPerFrame = 0;

static os_unfair_lock gRingLock = OS_UNFAIR_LOCK_INIT;
static Float32 gRing[kRingFrames];
/// Sample time just past the newest frame in the ring.
static SInt64 gWrittenEnd = 0;

// MARK: - Ring

static void ringReset(void) {
    os_unfair_lock_lock(&gRingLock);
    memset(gRing, 0, sizeof gRing);
    gWrittenEnd = 0;
    os_unfair_lock_unlock(&gRingLock);
}

static void ringWrite(SInt64 start, const Float32 *frames, UInt32 count) {
    if (start < 0 || count > kRingFrames) return;
    os_unfair_lock_lock(&gRingLock);
    // Whatever was skipped still holds audio from one lap ago.
    SInt64 gap = start - gWrittenEnd;
    if (gap > kRingFrames) gap = kRingFrames;
    for (SInt64 t = start - gap; t < start; t++) gRing[t % kRingFrames] = 0;
    for (UInt32 i = 0; i < count; i++) gRing[(start + i) % kRingFrames] = frames[i];
    if (start + count > gWrittenEnd) gWrittenEnd = start + count;
    os_unfair_lock_unlock(&gRingLock);
}

static void ringRead(SInt64 start, Float32 *frames, UInt32 count) {
    os_unfair_lock_lock(&gRingLock);
    for (UInt32 i = 0; i < count; i++) {
        SInt64 t = start + i;
        Boolean held = t >= 0 && t < gWrittenEnd && t >= gWrittenEnd - (SInt64)kRingFrames;
        frames[i] = held ? gRing[t % kRingFrames] : 0;
    }
    os_unfair_lock_unlock(&gRingLock);
}

// MARK: - Properties

static Boolean isDevice(AudioObjectID object) { return object == kMicDevice || object == kFeedDevice; }
static Boolean isStream(AudioObjectID object) { return object == kMicStream || object == kFeedStream; }

static AudioStreamBasicDescription streamFormat(void) {
    return (AudioStreamBasicDescription){
        .mSampleRate = kSampleRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket = sizeof(Float32),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = sizeof(Float32),
        .mChannelsPerFrame = 1,
        .mBitsPerChannel = 8 * sizeof(Float32),
    };
}

/// The largest value any property here returns.
typedef union {
    UInt32 u32;
    Float64 f64;
    CFStringRef string;
    AudioClassID classID;
    AudioObjectID objects[4];
    UInt32 channels[2];
    AudioValueRange range;
    AudioStreamBasicDescription format;
    AudioStreamRangedDescription rangedFormat;
    AudioChannelLayout layout;
} PropertyValue;

/// The one place that knows every property: fills `value` and its size, or says the object has no such property.
/// A CFString comes back retained, for the caller to own.
static Boolean copyProperty(AudioObjectID object, const AudioObjectPropertyAddress *address, PropertyValue *value, UInt32 *size) {
    memset(value, 0, sizeof *value);
    Boolean mic = object == kMicDevice || object == kMicStream;
    AudioObjectPropertyScope scope = address->mScope;

#define RETURN_VALUE(field, v) do { value->field = (v); *size = sizeof value->field; return true; } while (0)
#define RETURN_STRING(s) do { value->string = CFRetain(CFSTR(s)); *size = sizeof(CFStringRef); return true; } while (0)
#define RETURN_NOTHING() do { *size = 0; return true; } while (0)

    if (object == kAudioObjectPlugInObject) {
        switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: RETURN_VALUE(classID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: RETURN_VALUE(classID, kAudioPlugInClassID);
        case kAudioObjectPropertyOwner: RETURN_VALUE(u32, kAudioObjectUnknown);
        case kAudioObjectPropertyManufacturer: RETURN_STRING("Neosei");
        case kAudioPlugInPropertyResourceBundle: RETURN_STRING("");
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyClockDeviceList: RETURN_NOTHING();
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
            value->objects[0] = kMicDevice;
            value->objects[1] = kFeedDevice;
            *size = 2 * sizeof(AudioObjectID);
            return true;
        default: return false;
        }
    }

    if (isDevice(object)) {
        AudioObjectPropertyScope ownScope = mic ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
        Boolean hasStream = scope == kAudioObjectPropertyScopeGlobal || scope == ownScope;
        switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: RETURN_VALUE(classID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: RETURN_VALUE(classID, kAudioDeviceClassID);
        case kAudioObjectPropertyOwner: RETURN_VALUE(u32, kAudioObjectPlugInObject);
        case kAudioObjectPropertyManufacturer: RETURN_STRING("Neosei");
        case kAudioObjectPropertyName:
            if (mic) RETURN_STRING("Neosei Microphone");
            RETURN_STRING("Neosei Microphone Feed");
        case kAudioDevicePropertyDeviceUID:
            if (mic) RETURN_STRING("com.jerrychaox.neosei.microphone");
            RETURN_STRING("com.jerrychaox.neosei.microphone.feed");
        case kAudioDevicePropertyModelUID: RETURN_STRING("com.jerrychaox.neosei.microphone.model");
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams:
            if (!hasStream) RETURN_NOTHING();
            RETURN_VALUE(u32, mic ? kMicStream : kFeedStream);
        case kAudioObjectPropertyControlList: RETURN_NOTHING();
        case kAudioDevicePropertyTransportType: RETURN_VALUE(u32, kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices: RETURN_VALUE(u32, object);
        // Not zero, which would mean unknown: both devices run off one clock.
        case kAudioDevicePropertyClockDomain: RETURN_VALUE(u32, 'neos');
        case kAudioDevicePropertyDeviceIsAlive: RETURN_VALUE(u32, 1);
        case kAudioDevicePropertyDeviceIsRunning: {
            os_unfair_lock_lock(&gStateLock);
            UInt32 clients = mic ? gMicClients : gFeedClients;
            os_unfair_lock_unlock(&gStateLock);
            RETURN_VALUE(u32, clients > 0);
        }
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: RETURN_VALUE(u32, mic && scope == kAudioObjectPropertyScopeInput);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: RETURN_VALUE(u32, 0);
        case kAudioDevicePropertyIsHidden: RETURN_VALUE(u32, !mic);
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset: RETURN_VALUE(u32, 0);
        case kAudioDevicePropertyNominalSampleRate: RETURN_VALUE(f64, kSampleRate);
        case kAudioDevicePropertyAvailableNominalSampleRates:
            RETURN_VALUE(range, ((AudioValueRange){ kSampleRate, kSampleRate }));
        case kAudioDevicePropertyZeroTimeStampPeriod: RETURN_VALUE(u32, kZeroTimeStampPeriod);
        case kAudioDevicePropertyPreferredChannelsForStereo:
            value->channels[0] = value->channels[1] = 1;
            *size = sizeof value->channels;
            return true;
        case kAudioDevicePropertyPreferredChannelLayout:
            value->layout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono;
            *size = offsetof(AudioChannelLayout, mChannelDescriptions);
            return true;
        default: return false;
        }
    }

    if (isStream(object)) {
        switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: RETURN_VALUE(classID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: RETURN_VALUE(classID, kAudioStreamClassID);
        case kAudioObjectPropertyOwner: RETURN_VALUE(u32, mic ? kMicDevice : kFeedDevice);
        case kAudioObjectPropertyOwnedObjects: RETURN_NOTHING();
        case kAudioStreamPropertyIsActive: RETURN_VALUE(u32, 1);
        case kAudioStreamPropertyDirection: RETURN_VALUE(u32, mic ? 1 : 0);
        case kAudioStreamPropertyTerminalType:
            RETURN_VALUE(u32, mic ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeLine);
        case kAudioStreamPropertyStartingChannel: RETURN_VALUE(u32, 1);
        case kAudioStreamPropertyLatency: RETURN_VALUE(u32, 0);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: RETURN_VALUE(format, streamFormat());
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            RETURN_VALUE(rangedFormat, ((AudioStreamRangedDescription){ streamFormat(), { kSampleRate, kSampleRate } }));
        default: return false;
        }
    }
    return false;
}

static void releaseValue(const AudioObjectPropertyAddress *address, PropertyValue *value) {
    switch (address->mSelector) {
    case kAudioObjectPropertyManufacturer:
    case kAudioObjectPropertyName:
    case kAudioPlugInPropertyResourceBundle:
    case kAudioDevicePropertyDeviceUID:
    case kAudioDevicePropertyModelUID:
        if (value->string) CFRelease(value->string);
    default: break;
    }
}

static Boolean hasProperty(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client, const AudioObjectPropertyAddress *address) {
    if (address->mSelector == kAudioPlugInPropertyTranslateUIDToDevice) return object == kAudioObjectPlugInObject;
    PropertyValue value;
    UInt32 size;
    if (!copyProperty(object, address, &value, &size)) return false;
    releaseValue(address, &value);
    return true;
}

static OSStatus isPropertySettable(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client, const AudioObjectPropertyAddress *address, Boolean *settable) {
    if (!hasProperty(driver, object, client, address)) return kAudioHardwareUnknownPropertyError;
    // Settable in name: there is one rate and one format, and choosing it is a success.
    *settable = address->mSelector == kAudioDevicePropertyNominalSampleRate
        || address->mSelector == kAudioStreamPropertyVirtualFormat
        || address->mSelector == kAudioStreamPropertyPhysicalFormat;
    return kAudioHardwareNoError;
}

static OSStatus getPropertyDataSize(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client, const AudioObjectPropertyAddress *address, UInt32 qualifierSize, const void *qualifier, UInt32 *size) {
    if (object == kAudioObjectPlugInObject && address->mSelector == kAudioPlugInPropertyTranslateUIDToDevice) {
        *size = sizeof(AudioObjectID);
        return kAudioHardwareNoError;
    }
    PropertyValue value;
    if (!copyProperty(object, address, &value, size)) return kAudioHardwareUnknownPropertyError;
    releaseValue(address, &value);
    return kAudioHardwareNoError;
}

static OSStatus getPropertyData(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client, const AudioObjectPropertyAddress *address, UInt32 qualifierSize, const void *qualifier, UInt32 capacity, UInt32 *size, void *data) {
    if (object == kAudioObjectPlugInObject && address->mSelector == kAudioPlugInPropertyTranslateUIDToDevice) {
        if (qualifierSize != sizeof(CFStringRef) || !qualifier || capacity < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
        AudioObjectID found = kAudioObjectUnknown;
        const AudioObjectID devices[] = { kMicDevice, kFeedDevice };
        for (int i = 0; i < 2; i++) {
            PropertyValue uid;
            UInt32 uidSize;
            AudioObjectPropertyAddress uidAddress = { kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
            copyProperty(devices[i], &uidAddress, &uid, &uidSize);
            if (CFEqual(uid.string, *(const CFStringRef *)qualifier)) found = devices[i];
            CFRelease(uid.string);
        }
        *(AudioObjectID *)data = found;
        *size = sizeof(AudioObjectID);
        return kAudioHardwareNoError;
    }

    PropertyValue value;
    UInt32 available;
    if (!copyProperty(object, address, &value, &available)) return kAudioHardwareUnknownPropertyError;
    // A list may be asked for in part; anything else has to fit whole.
    Boolean isList = address->mSelector == kAudioObjectPropertyOwnedObjects || address->mSelector == kAudioPlugInPropertyDeviceList
        || address->mSelector == kAudioDevicePropertyStreams || address->mSelector == kAudioDevicePropertyRelatedDevices
        || address->mSelector == kAudioDevicePropertyAvailableNominalSampleRates
        || address->mSelector == kAudioStreamPropertyAvailableVirtualFormats
        || address->mSelector == kAudioStreamPropertyAvailablePhysicalFormats;
    if (capacity < available) {
        if (!isList) {
            releaseValue(address, &value);
            return kAudioHardwareBadPropertySizeError;
        }
        UInt32 item = sizeof(AudioObjectID);
        if (address->mSelector == kAudioDevicePropertyAvailableNominalSampleRates) item = sizeof(AudioValueRange);
        if (isStream(object) && address->mSelector != kAudioObjectPropertyOwnedObjects) item = sizeof(AudioStreamRangedDescription);
        available = capacity / item * item;
    }
    memcpy(data, &value, available);
    *size = available;
    return kAudioHardwareNoError;
}

static OSStatus setPropertyData(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client, const AudioObjectPropertyAddress *address, UInt32 qualifierSize, const void *qualifier, UInt32 size, const void *data) {
    if (isDevice(object) && address->mSelector == kAudioDevicePropertyNominalSampleRate) {
        if (size != sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        return *(const Float64 *)data == kSampleRate ? kAudioHardwareNoError : kAudioHardwareIllegalOperationError;
    }
    if (isStream(object) && (address->mSelector == kAudioStreamPropertyVirtualFormat || address->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        if (size != sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
        const AudioStreamBasicDescription *wanted = data;
        AudioStreamBasicDescription only = streamFormat();
        Boolean same = wanted->mSampleRate == only.mSampleRate && wanted->mFormatID == only.mFormatID
            && wanted->mFormatFlags == only.mFormatFlags && wanted->mChannelsPerFrame == only.mChannelsPerFrame
            && wanted->mBitsPerChannel == only.mBitsPerChannel;
        return same ? kAudioHardwareNoError : kAudioDeviceUnsupportedFormatError;
    }
    return hasProperty(driver, object, client, address) ? kAudioHardwareUnsupportedOperationError : kAudioHardwareUnknownPropertyError;
}

// MARK: - IO

static OSStatus startIO(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client) {
    if (!isDevice(device)) return kAudioHardwareBadObjectError;
    os_unfair_lock_lock(&gStateLock);
    if (gMicClients + gFeedClients == 0) {
        ringReset();
        atomic_store(&gAnchor, mach_absolute_time());
    }
    if (device == kMicDevice) gMicClients++; else gFeedClients++;
    os_unfair_lock_unlock(&gStateLock);
    return kAudioHardwareNoError;
}

static OSStatus stopIO(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client) {
    if (!isDevice(device)) return kAudioHardwareBadObjectError;
    os_unfair_lock_lock(&gStateLock);
    UInt32 *clients = device == kMicDevice ? &gMicClients : &gFeedClients;
    if (*clients > 0) (*clients)--;
    os_unfair_lock_unlock(&gStateLock);
    return kAudioHardwareNoError;
}

static OSStatus getZeroTimeStamp(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client, Float64 *sampleTime, UInt64 *hostTime, UInt64 *seed) {
    if (!isDevice(device)) return kAudioHardwareBadObjectError;
    UInt64 anchor = atomic_load(&gAnchor);
    Float64 ticksPerPeriod = gTicksPerFrame * kZeroTimeStampPeriod;
    UInt64 periods = (UInt64)((Float64)(mach_absolute_time() - anchor) / ticksPerPeriod);
    *sampleTime = (Float64)(periods * kZeroTimeStampPeriod);
    *hostTime = anchor + (UInt64)((Float64)periods * ticksPerPeriod);
    // A restarted clock is a different one.
    *seed = anchor;
    return kAudioHardwareNoError;
}

static OSStatus willDoIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client, UInt32 operation, Boolean *willDo, Boolean *inPlace) {
    if (!isDevice(device)) return kAudioHardwareBadObjectError;
    *willDo = operation == (device == kMicDevice ? kAudioServerPlugInIOOperationReadInput : kAudioServerPlugInIOOperationWriteMix);
    *inPlace = true;
    return kAudioHardwareNoError;
}

static OSStatus beginIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client, UInt32 operation, UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle) {
    return kAudioHardwareNoError;
}

static OSStatus doIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID device, AudioObjectID stream, UInt32 client, UInt32 operation, UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle, void *mainBuffer, void *secondaryBuffer) {
    if (device == kMicDevice && operation == kAudioServerPlugInIOOperationReadInput) {
        ringRead((SInt64)cycle->mInputTime.mSampleTime, mainBuffer, frames);
    } else if (device == kFeedDevice && operation == kAudioServerPlugInIOOperationWriteMix) {
        ringWrite((SInt64)cycle->mOutputTime.mSampleTime, mainBuffer, frames);
    }
    return kAudioHardwareNoError;
}

static OSStatus endIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client, UInt32 operation, UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle) {
    return kAudioHardwareNoError;
}

// MARK: - Plug-in

static OSStatus initialize(AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef host) {
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    gTicksPerFrame = 1e9 / kSampleRate * timebase.denom / timebase.numer;
    return kAudioHardwareNoError;
}

static OSStatus createDevice(AudioServerPlugInDriverRef driver, CFDictionaryRef description, const AudioServerPlugInClientInfo *client, AudioObjectID *device) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus destroyDevice(AudioServerPlugInDriverRef driver, AudioObjectID device) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus deviceClientChanged(AudioServerPlugInDriverRef driver, AudioObjectID device, const AudioServerPlugInClientInfo *client) {
    return kAudioHardwareNoError;
}

static OSStatus deviceConfigurationChange(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt64 action, void *info) {
    return kAudioHardwareNoError;
}

static HRESULT queryInterface(void *driver, REFIID iid, LPVOID *interface);
static ULONG addRef(void *driver) { return atomic_fetch_add(&gRefCount, 1) + 1; }
static ULONG release(void *driver) { return atomic_fetch_sub(&gRefCount, 1) - 1; }

static AudioServerPlugInDriverInterface gInterface = {
    NULL, queryInterface, addRef, release,
    initialize, createDevice, destroyDevice, deviceClientChanged, deviceClientChanged,
    deviceConfigurationChange, deviceConfigurationChange,
    hasProperty, isPropertySettable, getPropertyDataSize, getPropertyData, setPropertyData,
    startIO, stopIO, getZeroTimeStamp, willDoIOOperation, beginIOOperation, doIOOperation, endIOOperation,
};
static AudioServerPlugInDriverInterface *gInterfacePointer = &gInterface;

static HRESULT queryInterface(void *driver, REFIID iid, LPVOID *interface) {
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, iid);
    Boolean known = CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requested);
    if (!known) {
        *interface = NULL;
        return E_NOINTERFACE;
    }
    addRef(driver);
    *interface = &gInterfacePointer;
    return S_OK;
}

/// Named in Info.plist as the factory for `kAudioServerPlugInTypeUUID`.
__attribute__((visibility("default")))
void *NeoseiMicDriverCreate(CFAllocatorRef allocator, CFUUIDRef type) {
    return CFEqual(type, kAudioServerPlugInTypeUUID) ? &gInterfacePointer : NULL;
}
