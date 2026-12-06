#import "CAudioListener.h"
#import <Foundation/Foundation.h>

dispatch_block_t FMObserveAudioProperty(AudioObjectID object, AudioObjectPropertyAddress address,
                                       dispatch_queue_t queue, AudioObjectPropertyListenerBlock callback) {
    // HAL matches block identity. Bridging a Swift closure at two different calls creates different blocks.
    AudioObjectPropertyListenerBlock listener = [callback copy];
    if (AudioObjectAddPropertyListenerBlock(object, &address, queue, listener) != noErr) return nil;
    return ^{
        AudioObjectRemovePropertyListenerBlock(object, &address, queue, listener);
    };
}
