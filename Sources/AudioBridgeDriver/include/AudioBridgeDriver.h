#ifndef AUDIO_BRIDGE_DRIVER_H
#define AUDIO_BRIDGE_DRIVER_H

#include <CoreAudio/AudioServerPlugIn.h>

// What the app and the driver agree on.

#define kAudioBridgeDeviceUID "local.audio-bridge.microphone"
#define kAudioBridgeSampleRate 48000

/// Takes the audio that the microphone delivers next, as a CFData: an AudioBridgeAudioHeader, then the samples
/// (Float32, mono). Audio handed over this way is never played, so no app that records the
/// sound of other apps, such as Screen Sharing, can pick it up.
enum { kAudioBridgePropertyAudio = 'abau' };

/// Every sample belongs to a moment: `firstSample` samples after `startHostTime`. Counting from one start keeps
/// consecutive pieces free of rounding gaps.
typedef struct {
    UInt64 startHostTime;
    SInt64 firstSample;
} AudioBridgeAudioHeader;

/// How long after its moment a sample may still be handed over, in samples.
enum { kAudioBridgeSafetyOffset = 960 };

/// The entry point that Core Audio calls, named in the driver's Info.plist.
void *AudioBridgeDriverCreate(CFAllocatorRef allocator, CFUUIDRef typeID);

#endif
