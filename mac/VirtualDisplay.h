// Makes macOS believe an extra monitor is plugged in.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
@interface SGDisplay : NSObject
/// Sizes are in points. The picture has twice as many pixels each way. The first size is the preferred one.
/// The monitor stays connected for as long as this object is alive.
- (nullable instancetype)initWithName:(NSString *)name widths:(NSArray<NSNumber *> *)widths heights:(NSArray<NSNumber *> *)heights fps:(int32_t)fps;
@property (nonatomic, readonly) uint32_t displayID;
@end
NS_ASSUME_NONNULL_END
