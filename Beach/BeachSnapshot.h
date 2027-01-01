#import <Foundation/Foundation.h>

#import <MobileVLCKit/MobileVLCKit.h>

FOUNDATION_EXPORT BOOL BeachSaveSnapshot(VLCMediaPlayer * _Nonnull player,
                                         NSString * _Nonnull path, int width);

/// A single-use player whose native input can be closed synchronously off-main.
@interface BeachVLCPlayer : NSObject
- (nullable instancetype)init;
@property (nonatomic, readonly, strong, nonnull) VLCMediaPlayer *player;
/// On main, after the final media assignment. Drain the main queue before stopAndWait.
- (void)prepareForStop;
- (void)stopAndWait;
@end
