#import "BeachSnapshot.h"

BOOL BeachSaveSnapshot(VLCMediaPlayer *player, NSString *path, int width) {
    // VLCKit 3.6 raises an Objective-C exception if video output vanishes
    // between checking the player state and taking the snapshot.
    @try {
        [player saveVideoSnapshotAt:path withWidth:width andHeight:0];
        return YES;
    } @catch (NSException *exception) {
        if ([exception.name isEqualToString:@"Can't take a video snapshot"] &&
            [exception.reason isEqualToString:@"No video output"]) {
            return NO;
        }
        @throw;
    }
}
