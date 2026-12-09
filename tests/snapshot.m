// Draws the menu with two pretend displays and saves it as a PNG (used for docs/menu.png).
#import <Cocoa/Cocoa.h>

static CGRect pretendBounds(CGDirectDisplayID d) {
    return d == 1 ? CGRectMake(1920, 300, 1440, 900) : CGRectMake(0, 0, 1920, 1200);
}
static CGError pretendList(uint32_t max, CGDirectDisplayID *ids, uint32_t *count) {
    ids[0] = 1;
    ids[1] = 2;
    *count = 2;
    return kCGErrorSuccess;
}
#define CGGetOnlineDisplayList pretendList
#define CGDisplayBounds pretendBounds
#define CGDisplayIsBuiltin(d) ((d) == 1)
#define CGDisplayVendorNumber(d) 1
#define CGDisplayIsActive(d) 1
#define CGDisplayMirrorsDisplay(d) 0
#define CGMainDisplayID() 2
#define main displayOffMain
#include "../Sources/main.m"
#undef main

@interface App (Snapshot)
- (NSView *)headerView;
@end

static void letItDraw(double seconds) {
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        NSApp.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];

        RowView *mac = [[RowView alloc] initWithSymbol:@"laptopcomputer" title:@"Built-in Retina Display" height:40];
        RowView *external = [[RowView alloc] initWithSymbol:@"display" title:@"External Display" height:40];
        RowView *login = [[RowView alloc] initWithSymbol:@"power" title:@"Launch at Login" height:30];
        ChevronRow *chevron = [[ChevronRow alloc] initWithHeight:20];
        ArrangeView *arrange = [[ArrangeView alloc] initWithFrame:NSMakeRect(0, 0, kRowW, kArrangeH)];
        chevron.expanded = YES;
        [mac setOn:NO subtitle:@"Off" animated:NO];
        [external setOn:YES subtitle:@"Only active display" animated:NO];
        [login setOn:YES subtitle:nil animated:NO];
        if (argc > 2) [mac setOn:YES subtitle:@"On" animated:NO], [external setOn:YES subtitle:@"On" animated:NO];

        NSArray<NSView *> *rows = @[[[App new] headerView], mac, external, chevron, arrange, login];
        CGFloat height = 12;
        for (NSView *v in rows) height += NSHeight(v.frame);
        NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(100, 100, kRowW, height)
                                                       styleMask:NSWindowStyleMaskBorderless
                                                         backing:NSBackingStoreBuffered
                                                           defer:NO];
        NSView *content = window.contentView;
        content.wantsLayer = YES;
        content.layer.backgroundColor = [NSColor colorWithSRGBRed:0.16 green:0.16 blue:0.18 alpha:1].CGColor;
        content.layer.cornerRadius = 12;
        window.opaque = NO;
        window.backgroundColor = NSColor.clearColor;
        CGFloat y = height - 6;
        for (NSView *v in rows) {
            y -= NSHeight(v.frame);
            [v setFrameOrigin:NSMakePoint(0, y)];
            [content addSubview:v];
        }
        [window orderFrontRegardless];
        letItDraw(2);

        CGFloat scale = 2;
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
            pixelsWide:kRowW * scale pixelsHigh:height * scale bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES
            isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
        NSGraphicsContext *context = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
        CGContextScaleCTM(context.CGContext, scale, scale);
        [content.layer.presentationLayer ?: content.layer renderInContext:context.CGContext];
        [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:@(argv[1]) atomically:YES];
    }
    return 0;
}
