// Apple has no public way to add a monitor from an app, so this uses the same private
// CoreGraphics classes other second-screen apps use. They are looked up while running: if a macOS
// update removes them, SideGlass shows an error instead of crashing.
#import "VirtualDisplay.h"
#import <CoreGraphics/CoreGraphics.h>

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(CGFloat)refreshRate;
@end
@interface CGVirtualDisplaySettings : NSObject
@property (retain, nonatomic) NSArray *modes;
@property (nonatomic) unsigned int hiDPI;
@end
@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic) dispatch_queue_t queue;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum;
@end
@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) unsigned int displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

@implementation SGDisplay {
    CGVirtualDisplay *_display;
}

- (nullable instancetype)initWithName:(NSString *)name widths:(NSArray<NSNumber *> *)widths heights:(NSArray<NSNumber *> *)heights fps:(int32_t)fps {
    if (!(self = [super init])) return nil;
    if (widths.count == 0 || widths.count != heights.count) return nil;
    int32_t w = 0, h = 0;           // the largest size
    for (NSUInteger i = 0; i < widths.count; i++) {
        w = MAX(w, widths[i].intValue);
        h = MAX(h, heights[i].intValue);
    }
    Class Display = NSClassFromString(@"CGVirtualDisplay");
    Class Descriptor = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class Settings = NSClassFromString(@"CGVirtualDisplaySettings");
    Class Mode = NSClassFromString(@"CGVirtualDisplayMode");
    if (!Display || !Descriptor || !Settings || !Mode) return nil;

    @try {
        CGVirtualDisplayDescriptor *d = [[Descriptor alloc] init];
        d.queue = dispatch_get_main_queue();
        d.name = name;
        d.maxPixelsWide = (unsigned int)w * 2;
        d.maxPixelsHigh = (unsigned int)h * 2;
        d.sizeInMillimeters = CGSizeMake(w * 25.4 / 140.0, h * 25.4 / 140.0);
        d.redPrimary = CGPointMake(0.640, 0.330);
        d.greenPrimary = CGPointMake(0.300, 0.600);
        d.bluePrimary = CGPointMake(0.150, 0.060);
        d.whitePoint = CGPointMake(0.3127, 0.3290);
        d.vendorID = 0x5347;
        d.productID = 0x0003;
        d.serialNum = (unsigned int)w;   // stays the same so macOS remembers where you placed the screen

        _display = [[Display alloc] initWithDescriptor:d];
        if (!_display) return nil;

        // hiDPI = every point is drawn with 2 x 2 pixels, like a MacBook's own screen.
        CGVirtualDisplaySettings *s = [[Settings alloc] init];
        s.hiDPI = 1;
        NSMutableArray *modes = [NSMutableArray array];
        for (NSUInteger i = 0; i < widths.count; i++) {
            [modes addObject:[[Mode alloc] initWithWidth:widths[i].unsignedIntegerValue
                                                  height:heights[i].unsignedIntegerValue refreshRate:fps]];
        }
        s.modes = modes;
        if (![_display applySettings:s] || _display.displayID == 0) return nil;
        _displayID = _display.displayID;
    } @catch (NSException *e) {
        NSLog(@"SideGlass: virtual display failed: %@", e);
        return nil;
    }
    return self;
}
@end
