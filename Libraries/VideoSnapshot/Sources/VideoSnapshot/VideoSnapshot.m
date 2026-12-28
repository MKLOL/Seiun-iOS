#import "VideoSnapshot.h"

BOOL SeiunRequestVideoSnapshot(VLCMediaPlayer *player, NSString *path, int width, int height) {
    // The video output can disappear on VLC's decoder thread after hasVideoOut.
    // VLCKit raises an Objective-C exception for this race, outside Swift's do/catch.
    @try {
        [player saveVideoSnapshotAt:path withWidth:width andHeight:height];
        return YES;
    } @catch (NSException *exception) {
        if ([exception.name isEqualToString:@"Can't take a video snapshot"]) {
            return NO;
        }
        @throw;
    }
}
