#import <CoreAudio/CoreAudio.h>

// Returns the cancellation block for one successful registration; status, when given, gets what Core Audio answered.
dispatch_block_t _Nullable FMObserveAudioProperty(AudioObjectID object, AudioObjectPropertyAddress address,
                                                 dispatch_queue_t _Nonnull queue, AudioObjectPropertyListenerBlock _Nonnull callback,
                                                 OSStatus *_Nullable status);
