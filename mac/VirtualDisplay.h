// Makes macOS believe an extra monitor is plugged in.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
@interface SGDisplay : NSObject
/// Width and height are in points. The picture has twice as many pixels each way.
/// The monitor stays connected for as long as this object is alive.
- (nullable instancetype)initWithName:(NSString *)name width:(int32_t)width height:(int32_t)height fps:(int32_t)fps;
@property (nonatomic, readonly) uint32_t displayID;
@end
NS_ASSUME_NONNULL_END
