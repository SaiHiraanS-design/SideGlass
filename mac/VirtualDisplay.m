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

- (nullable instancetype)initWithName:(NSString *)name width:(int32_t)w height:(int32_t)h fps:(int32_t)fps {
    if (!(self = [super init])) return nil;
    Class Display = NSClassFromString(@"CGVirtualDisplay");
    Class Descriptor = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class Settings = NSClassFromString(@"CGVirtualDisplaySettings");
    Class Mode = NSClassFromString(@"CGVirtualDisplayMode");
    if (!Display || !Descriptor || !Settings || !Mode) return nil;

    @try {
        CGVirtualDisplayDescriptor *d = [[Descriptor alloc] init];
        d.queue = dispatch_get_main_queue();
        d.name = name;
        d.maxPixelsWide = (unsigned int)w;
        d.maxPixelsHigh = (unsigned int)h;
        d.sizeInMillimeters = CGSizeMake(w * 25.4 / 110.0, h * 25.4 / 110.0);
        d.redPrimary = CGPointMake(0.640, 0.330);
        d.greenPrimary = CGPointMake(0.300, 0.600);
        d.bluePrimary = CGPointMake(0.150, 0.060);
        d.whitePoint = CGPointMake(0.3127, 0.3290);
        d.vendorID = 0x5347;
        d.productID = 0x0001;
        d.serialNum = 1;            // stays the same so macOS remembers where you placed the screen

        _display = [[Display alloc] initWithDescriptor:d];
        if (!_display) return nil;

        // Full size first, then two sizes with bigger text for System Settings > Displays.
        NSMutableArray *modes = [NSMutableArray array];
        const double steps[] = {1.0, 0.8, 2.0 / 3.0};
        for (int i = 0; i < 3; i++) {
            NSUInteger mw = (NSUInteger)(w * steps[i]) & ~1UL, mh = (NSUInteger)(h * steps[i]) & ~1UL;
            [modes addObject:[[Mode alloc] initWithWidth:mw height:mh refreshRate:fps]];
        }
        CGVirtualDisplaySettings *s = [[Settings alloc] init];
        s.hiDPI = 0;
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
