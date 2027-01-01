#import "BeachSnapshot.h"
#import <MobileVLCKit/vlc/libvlc.h>
#import <MobileVLCKit/vlc/libvlc_renderer_discoverer.h>
#import <MobileVLCKit/vlc/libvlc_picture.h>
#import <MobileVLCKit/vlc/libvlc_media.h>
#import <MobileVLCKit/vlc/libvlc_media_player.h>

@implementation BeachVLCPlayer {
    libvlc_media_player_t *_native;
}

- (instancetype)init {
    if ((self = [super init])) {
        VLCLibrary *library = [VLCLibrary sharedLibrary];
        _native = libvlc_media_player_new(library.instance);
        if (!_native) return nil;
        // VLCKit 3.6.0 takes ownership and releases this instance in dealloc.
        _player = [[VLCMediaPlayer alloc] initWithLibVLCInstance:_native andLibrary:library];
        if (!_player) {
            libvlc_media_player_release(_native);
            return nil;
        }
    }
    return self;
}

- (void)prepareForStop {
    NSAssert([NSThread isMainThread], @"Retire VLC observers on main");
    _player.delegate = nil;
    // VLCKit's own audio-route handler can take the input lock to adjust latency.
    [[NSNotificationCenter defaultCenter] removeObserver:_player];
}

- (void)stopAndWait {
    NSAssert(![NSThread isMainThread], @"VLC video startup can wait for main");
    // Do not call -stop or replace media first. Both hand the input to an
    // async worker in 3.6.0. This path closes it and terminates vout inline.
    // Stopped can still queue isPlaying, which takes only the object lock.
    libvlc_media_player_stop(_native);
}

@end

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
