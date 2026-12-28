#import <Foundation/Foundation.h>
#import <VLCKit/VLCMediaPlayer.h>
#include "MinedAudioBridge.h"

/// YES means the request was accepted. VLC writes the image asynchronously.
FOUNDATION_EXPORT BOOL SeiunRequestVideoSnapshot(VLCMediaPlayer * _Nonnull player,
                                               NSString * _Nonnull path, int width, int height);
