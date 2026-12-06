#import "CAudioListener.h"
#import <Foundation/Foundation.h>

dispatch_block_t FMObserveAudioProperty(AudioObjectID object, AudioObjectPropertyAddress address,
                                       dispatch_queue_t queue, AudioObjectPropertyListenerBlock callback, OSStatus *status) {
    // HAL matches block identity. Bridging a Swift closure at two different calls creates different blocks.
    AudioObjectPropertyListenerBlock listener = [callback copy];
    OSStatus added = AudioObjectAddPropertyListenerBlock(object, &address, queue, listener);
    if (status) *status = added;
    if (added != noErr) return nil;
    return ^{
        AudioObjectRemovePropertyListenerBlock(object, &address, queue, listener);
    };
}
