// The full-screen window that shows the Windows laptop's screen on the Mac.
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN
@interface SGViewer : NSObject <NSWindowDelegate>
/// Use on the main thread. `closed` runs when the person closes the window.
- (instancetype)initWithTitle:(NSString *)title closed:(void (^)(void))closed;
/// Closes the window without calling `closed`.
- (void)dismiss;
/// Any thread. Returns NO when it can't continue without a full picture.
- (BOOL)show:(NSData *)video key:(BOOL)key;
@end
NS_ASSUME_NONNULL_END
