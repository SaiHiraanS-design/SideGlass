#import "Viewer.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import "AnnexB.h"

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

@implementation SGViewer {
    NSWindow *_window;
    AVSampleBufferDisplayLayer *_layer;
    CMVideoFormatDescriptionRef _format;
    void (^_closed)(void);
}

- (instancetype)initWithTitle:(NSString *)title closed:(void (^)(void))closed {
    if (!(self = [super init])) return nil;
    _closed = [closed copy];
    _layer = [[AVSampleBufferDisplayLayer alloc] init];
    _layer.videoGravity = AVLayerVideoGravityResizeAspect;
    _layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);

    NSRect area = NSMakeRect(0, 0, 960, 600);
    NSView *view = [[NSView alloc] initWithFrame:area];
    view.layer = _layer;
    view.wantsLayer = YES;

    _window = [[NSWindow alloc] initWithContentRect:area
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    _window.releasedWhenClosed = NO;
    _window.title = title;
    _window.contentView = view;
    _window.delegate = self;
    _window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
    [_window center];
    [_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [_window toggleFullScreen:nil];
    return self;
}

- (void)dealloc {
    if (_format) CFRelease(_format);
}

- (void)windowWillClose:(NSNotification *)notification {
    void (^closed)(void) = _closed;
    _closed = nil;
    if (closed) closed();
}

- (void)dismiss {
    _closed = nil;
    [_window close];
}

- (BOOL)show:(NSData *)video key:(BOOL)key {
    if (_layer.status == AVQueuedSampleBufferRenderingStatusFailed) {
        [_layer flush];
        if (!key) return NO;
    }
    size_t size = video.length;
    if (size == 0) return YES;
    NSMutableData *converted = [NSMutableData dataWithLength:size + 4 * (size / 4 + 1)];
    SGParameters found = {0};
    size_t n = SGConvert(video.bytes, size, converted.mutableBytes, &found);

    if (found.sps && found.pps) {
        const uint8_t *sets[2] = {found.sps, found.pps};
        const size_t sizes[2] = {found.spsSize, found.ppsSize};
        CMVideoFormatDescriptionRef format = NULL;
        if (CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault, 2, sets, sizes, 4, &format) != noErr) return NO;
        if (_format) CFRelease(_format);
        _format = format;
    }
    if (!_format) return NO;
    if (n == 0) return YES;

    CMBlockBufferRef block = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, n, kCFAllocatorDefault, NULL, 0, n,
                                           kCMBlockBufferAssureMemoryNowFlag, &block) != noErr) return NO;
    CMSampleBufferRef sample = NULL;
    CMSampleTimingInfo time = {kCMTimeInvalid, CMClockGetTime(CMClockGetHostTimeClock()), kCMTimeInvalid};
    BOOL ok = CMBlockBufferReplaceDataBytes(converted.bytes, block, 0, n) == noErr
        && CMSampleBufferCreateReady(kCFAllocatorDefault, block, _format, 1, 1, &time, 1, &n, &sample) == noErr;
    CFRelease(block);
    if (!ok) return NO;

    // Show it now instead of waiting for a scheduled time.
    CFArrayRef notes = CMSampleBufferGetSampleAttachmentsArray(sample, true);
    if (notes && CFArrayGetCount(notes) > 0) {
        CFMutableDictionaryRef note = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(notes, 0);
        CFDictionarySetValue(note, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
    }
    [_layer enqueueSampleBuffer:sample];
    CFRelease(sample);
    return _layer.status != AVQueuedSampleBufferRenderingStatusFailed;
}
@end
