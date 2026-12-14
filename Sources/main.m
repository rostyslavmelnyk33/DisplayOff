// DisplayOff: turns off the display you pick and turns it back on when no other screen is left.
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <ServiceManagement/ServiceManagement.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/IOMessage.h>
#import <IOKit/pwr_mgt/IOPM.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <dlfcn.h>
#import <os/log.h>
#import <time.h>
#import <unistd.h>

// What the app does goes to the system log, for when something goes wrong:
//   log show --last 2h --predicate 'subsystem == "local.displayoff"'
static os_log_t displayLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("local.displayoff", "displays"); });
    return log;
}
#define DO_LOG(...) os_log(displayLog(), __VA_ARGS__)

#import "core.h"
#import "arrange.h"

static NSString *const kOffKey = @"offDisplays";
static NSString *const kNoLoginKey = @"userDisabledLogin";

// A clock that stops while the Mac is asleep.
static double now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

static void loadPrivateFunction(void) {
    void *lib = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW);
    if (lib) configureEnabled = (ConfigureEnabledFn)dlsym(lib, "CGSConfigureDisplayEnabled");
    if (configureEnabled) return;
    lib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW);
    if (lib) configureEnabled = (ConfigureEnabledFn)dlsym(lib, "SLSConfigureDisplayEnabled");
}

// MARK: - Lid

static io_service_t powerRoot;  // IOPMrootDomain: knows whether the lid is closed
static io_connect_t powerPort;  // answers macOS before sleep

static BOOL lidSensorClosed(void) {
    if (!powerRoot) return NO;
    CFTypeRef value = IORegistryEntryCreateCFProperty(powerRoot, CFSTR("AppleClamshellState"), kCFAllocatorDefault, 0);
    BOOL closed = value && CFGetTypeID(value) == CFBooleanGetTypeID() && CFBooleanGetValue(value);
    if (value) CFRelease(value);
    return closed;
}

// The list of turned-off displays is saved so it survives a crash.
static void save(void) {
    NSMutableArray *list = [NSMutableArray array];
    for (int i = 0; i < offCount; i++)
        [list addObject:@{@"id": @(off[i].id), @"builtin": @(off[i].builtin), @"name": @(off[i].name)}];
    [NSUserDefaults.standardUserDefaults setObject:list forKey:kOffKey];
    [NSUserDefaults.standardUserDefaults synchronize];
}

static void load(void) {
    [NSUserDefaults.standardUserDefaults synchronize];
    offCount = 0;
    for (NSDictionary *d in [NSUserDefaults.standardUserDefaults arrayForKey:kOffKey]) {
        if (offCount == MAX_DISPLAYS) break;
        OffDisplay *o = &off[offCount++];
        o->id = [d[@"id"] unsignedIntValue];
        o->builtin = [d[@"builtin"] boolValue];
        snprintf(o->name, sizeof o->name, "%s", [d[@"name"] UTF8String] ?: "?");
    }
}

// Guard: a separate process that waits for the app to end. If the app was force quit
// or crashed, the guard turns the displays back on.
static int runGuard(pid_t parent) {
    setsid();
    while (kill(parent, 0) == 0) sleep(1);
    for (int attempt = 0; attempt < 20; attempt++) {
        load();
        if (reconcile()) save();
        if (offCount == 0) return 0;
        turnOnAll(now());
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 3, false);
        sleep(1);
    }
    return 1;
}

// MARK: - Animation

static BOOL reduceMotion(void) { return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion; }

static NSColor *accentBlue(void) { return [NSColor colorWithSRGBRed:0.29 green:0.49 blue:1.00 alpha:1]; }  // #4A7DFF

// Moves a layer property to a new value, starting from what is on screen right now.
static void animate(CALayer *layer, NSString *key, id value, BOOL spring, BOOL animated) {
    if (animated && !reduceMotion()) {
        CALayer *shown = layer.presentationLayer ?: layer;
        CABasicAnimation *a;
        if (spring) {
            CASpringAnimation *s = [CASpringAnimation animationWithKeyPath:key];
            s.mass = 1;
            s.stiffness = 340;
            s.damping = 19;
            s.duration = s.settlingDuration;
            a = s;
        } else {
            a = [CABasicAnimation animationWithKeyPath:key];
            a.duration = 0.25;
        }
        a.fromValue = [shown valueForKeyPath:key];
        a.toValue = value;
        [layer addAnimation:a forKey:key];
    } else {
        [layer removeAnimationForKey:key];
    }
    [layer setValue:value forKeyPath:key];
}

// Changes layers without Core Animation's own default animations.
static void withoutImplicitAnimations(dispatch_block_t changes) {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    changes();
    [CATransaction commit];
}

// MARK: - Switch

static const CGFloat kTrackW = 36, kTrackH = 20, kInset = 2, kKnob = 16, kKnobPressed = 20;

// Drawn with Core Animation layers, so it stays smooth even while
// the app is busy switching displays.
@interface SwitchView : NSView
@property (nonatomic, readonly) BOOL on;
@property (nonatomic) BOOL pressed;
- (void)setOn:(BOOL)on animated:(BOOL)animated;
- (void)shake;
@end

@implementation SwitchView {
    CALayer *_root, *_track, *_ring, *_knob;
    CAGradientLayer *_fill;
    CAShapeLayer *_glyph;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.layer = [CALayer layer];
    self.wantsLayer = YES;
    CGRect bounds = CGRectMake(0, 0, kTrackW, kTrackH);
    NSColor *blue = accentBlue();
    NSColor *indigo = [NSColor colorWithSRGBRed:0.40 green:0.37 blue:1.00 alpha:1];  // #665EFF

    _root = [CALayer layer];
    _root.frame = bounds;
    [self.layer addSublayer:_root];

    _ring = [CALayer layer];  // wave that spreads out when turned on
    _ring.frame = bounds;
    _ring.cornerRadius = kTrackH / 2;
    _ring.borderWidth = 2;
    _ring.borderColor = blue.CGColor;
    _ring.opacity = 0;

    _track = [CALayer layer];
    _track.frame = bounds;
    _track.cornerRadius = kTrackH / 2;
    _track.backgroundColor = [NSColor colorWithSRGBRed:0.5 green:0.5 blue:0.55 alpha:0.45].CGColor;

    _fill = [CAGradientLayer layer];
    _fill.frame = bounds;
    _fill.cornerRadius = kTrackH / 2;
    _fill.colors = @[(__bridge id)blue.CGColor, (__bridge id)indigo.CGColor];
    _fill.startPoint = CGPointMake(0, 1);
    _fill.endPoint = CGPointMake(1, 0);

    _knob = [CALayer layer];
    _knob.bounds = CGRectMake(0, 0, kKnob, kKnob);
    _knob.position = CGPointMake(kInset + kKnob / 2, kTrackH / 2);
    _knob.cornerRadius = kKnob / 2;
    _knob.backgroundColor = NSColor.whiteColor.CGColor;
    _knob.shadowColor = NSColor.blackColor.CGColor;
    _knob.shadowOpacity = 0.3f;
    _knob.shadowRadius = 1.5;
    _knob.shadowOffset = CGSizeMake(0, -1);

    _glyph = [CAShapeLayer layer];  // power symbol on the knob
    _glyph.bounds = CGRectMake(0, 0, kKnob, kKnob);
    _glyph.position = _knob.position;
    _glyph.contentsScale = 2;
    _glyph.fillColor = NULL;
    _glyph.lineWidth = 1.3;
    _glyph.lineCap = kCALineCapRound;
    CGFloat c = kKnob / 2;
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathAddArc(path, NULL, c, c, 3.6, 130 * M_PI / 180, 410 * M_PI / 180, false);
    CGPathMoveToPoint(path, NULL, c, c + 0.8);
    CGPathAddLineToPoint(path, NULL, c, c + 4.7);
    _glyph.path = path;
    CGPathRelease(path);

    for (CALayer *l in @[_ring, _track, _fill, _knob, _glyph]) [_root addSublayer:l];
    [self layoutAnimated:NO];
    return self;
}

- (void)layoutAnimated:(BOOL)animated {
    CGFloat w = _pressed ? kKnobPressed : kKnob;  // the knob stretches while pressed
    CGFloat x = _on ? kTrackW - kInset - w / 2 : kInset + w / 2;
    NSColor *ink = _on ? [NSColor colorWithSRGBRed:0.36 green:0.42 blue:1.00 alpha:1]
                       : [NSColor colorWithSRGBRed:0.55 green:0.55 blue:0.60 alpha:1];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    animate(_knob, @"bounds.size.width", @(w), YES, animated);
    animate(_knob, @"position.x", @(x), YES, animated);
    animate(_glyph, @"position.x", @(x), YES, animated);
    animate(_glyph, @"strokeColor", (__bridge id)ink.CGColor, NO, animated);
    animate(_fill, @"opacity", @(_on ? 1.0 : 0.0), NO, animated);
    [CATransaction commit];
}

- (void)setPressed:(BOOL)pressed {
    if (pressed == _pressed) return;
    _pressed = pressed;
    [self layoutAnimated:YES];
}

- (void)setOn:(BOOL)on animated:(BOOL)animated {
    if (on == _on) return;
    _on = on;
    [self layoutAnimated:animated];
    if (!animated || reduceMotion()) return;

    // The knob "rolls": its symbol makes a full turn in the direction of travel.
    CABasicAnimation *roll = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
    roll.fromValue = @(on ? 2 * M_PI : -2 * M_PI);
    roll.toValue = @0;
    roll.duration = 0.5;
    roll.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [_glyph addAnimation:roll forKey:@"roll"];

    if (!on) return;
    CABasicAnimation *grow = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    grow.fromValue = @1.0;
    grow.toValue = @1.4;
    CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
    fade.fromValue = @0.8;
    fade.toValue = @0.0;
    CAAnimationGroup *wave = [CAAnimationGroup animation];
    wave.animations = @[grow, fade];
    wave.duration = 0.55;
    wave.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [_ring addAnimation:wave forKey:@"wave"];
}

// "Not allowed": the switch shakes its head.
- (void)shake {
    CAKeyframeAnimation *a = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
    a.values = @[@0, @(-5), @5, @(-4), @3, @0];
    a.duration = 0.35;
    [_root addAnimation:a forKey:@"shake"];
}

@end

// MARK: - Menu rows

static const CGFloat kRowW = 280;

// A menu row that highlights under the pointer and is clickable as a whole.
@interface HoverRow : NSView
- (instancetype)initWithHeight:(CGFloat)height;
- (void)setDown:(BOOL)down;  // the mouse button is held on the row
- (void)activate;            // the row was clicked
@end

@implementation HoverRow {
    NSBox *_hover;
}

- (instancetype)initWithHeight:(CGFloat)h {
    if (!(self = [super initWithFrame:NSMakeRect(0, 0, kRowW, h)])) return nil;
    self.autoresizingMask = NSViewWidthSizable;

    _hover = [[NSBox alloc] initWithFrame:NSInsetRect(self.bounds, 5, 1)];
    _hover.boxType = NSBoxCustom;
    _hover.titlePosition = NSNoTitle;
    _hover.borderWidth = 0;
    _hover.cornerRadius = 8;
    _hover.fillColor = [NSColor colorWithSRGBRed:0.5 green:0.5 blue:0.55 alpha:0.18];
    _hover.autoresizingMask = NSViewWidthSizable;
    _hover.hidden = YES;
    [self addSubview:_hover];
    [self addTrackingArea:[[NSTrackingArea alloc]
        initWithRect:NSZeroRect
             options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect
               owner:self
            userInfo:nil]];
    return self;
}

- (void)setDown:(BOOL)down {}
- (void)activate {}

- (NSView *)hitTest:(NSPoint)p { return [super hitTest:p] ? self : nil; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)mouseEntered:(NSEvent *)e { _hover.hidden = NO; }
- (void)mouseExited:(NSEvent *)e { _hover.hidden = YES; }
- (void)mouseDown:(NSEvent *)e { [self setDown:YES]; }
- (void)mouseUp:(NSEvent *)e {
    [self setDown:NO];
    if (NSPointInRect([self convertPoint:e.locationInWindow fromView:nil], self.bounds)) [self activate];
}
- (BOOL)isAccessibilityElement { return YES; }
- (BOOL)accessibilityPerformPress { [self activate]; return YES; }

@end

// A row with an icon, a title and a switch.
@interface RowView : HoverRow
@property (nonatomic) BOOL locked;                     // last screen: cannot be turned off
@property (nonatomic, copy) void (^onToggle)(BOOL on);
- (instancetype)initWithSymbol:(NSString *)symbol title:(NSString *)title height:(CGFloat)height;
- (void)setOn:(BOOL)on subtitle:(NSString *)subtitle animated:(BOOL)animated;
@end

@implementation RowView {
    SwitchView *_switch;
    NSImageView *_icon;
    NSTextField *_title, *_subtitle;
}

- (instancetype)initWithSymbol:(NSString *)symbol title:(NSString *)title height:(CGFloat)h {
    if (!(self = [super initWithHeight:h])) return nil;
    _icon = [[NSImageView alloc] initWithFrame:NSMakeRect(14, (h - 22) / 2, 26, 22)];
    _icon.image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];

    CGFloat textW = kRowW - 48 - kTrackW - 26;
    _title = [NSTextField labelWithString:title];
    _title.font = [NSFont menuFontOfSize:0];
    _title.lineBreakMode = NSLineBreakByTruncatingTail;
    _title.autoresizingMask = NSViewWidthSizable;
    _title.frame = NSMakeRect(48, (h - 17) / 2, textW, 17);

    _subtitle = [NSTextField labelWithString:@""];
    _subtitle.font = [NSFont systemFontOfSize:11];
    _subtitle.textColor = NSColor.secondaryLabelColor;
    _subtitle.autoresizingMask = NSViewWidthSizable;
    _subtitle.frame = NSMakeRect(48, h / 2 - 16, textW, 14);

    _switch = [[SwitchView alloc]
        initWithFrame:NSMakeRect(kRowW - kTrackW - 16, (h - kTrackH) / 2, kTrackW, kTrackH)];
    _switch.autoresizingMask = NSViewMinXMargin;

    for (NSView *v in @[_icon, _title, _subtitle, _switch]) [self addSubview:v];
    return self;
}

- (void)setOn:(BOOL)on subtitle:(NSString *)subtitle animated:(BOOL)animated {
    [_switch setOn:on animated:animated];
    _icon.contentTintColor = on ? NSColor.labelColor : NSColor.tertiaryLabelColor;
    _title.textColor = on ? NSColor.labelColor : NSColor.secondaryLabelColor;
    _subtitle.stringValue = subtitle ?: @"";
    if (subtitle) [_title setFrameOrigin:NSMakePoint(48, NSHeight(self.bounds) / 2 - 1)];
}

- (void)activate {
    if (_locked) {
        [_switch shake];
        return;
    }
    BOOL on = !_switch.on;
    [_switch setOn:on animated:YES];
    if (_onToggle) _onToggle(on);
}

- (void)setDown:(BOOL)down { _switch.pressed = down && !_locked; }

- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityCheckBoxRole; }
- (NSString *)accessibilityLabel { return _title.stringValue; }
- (id)accessibilityValue { return @(_switch.on); }

@end

// A thin row with an arrow that opens and closes the extra section.
@interface ChevronRow : HoverRow
@property (nonatomic) BOOL expanded;
@property (nonatomic, copy) void (^onClick)(void);
@end

@implementation ChevronRow {
    CAShapeLayer *_arrow;
}

- (instancetype)initWithHeight:(CGFloat)h {
    if (!(self = [super initWithHeight:h])) return nil;
    NSView *host = [[NSView alloc] initWithFrame:NSMakeRect((kRowW - 16) / 2, (h - 16) / 2, 16, 16)];
    host.autoresizingMask = NSViewMinXMargin | NSViewMaxXMargin;
    host.layer = [CALayer layer];
    host.wantsLayer = YES;

    _arrow = [CAShapeLayer layer];
    _arrow.frame = CGRectMake(0, 0, 16, 16);
    _arrow.contentsScale = 2;
    _arrow.fillColor = NULL;
    _arrow.strokeColor = [NSColor colorWithSRGBRed:0.58 green:0.58 blue:0.63 alpha:1].CGColor;
    _arrow.lineWidth = 1.8;
    _arrow.lineCap = kCALineCapRound;
    _arrow.lineJoin = kCALineJoinRound;
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathMoveToPoint(path, NULL, 3, 10);
    CGPathAddLineToPoint(path, NULL, 8, 6);
    CGPathAddLineToPoint(path, NULL, 13, 10);
    _arrow.path = path;
    CGPathRelease(path);
    [host.layer addSublayer:_arrow];
    [self addSubview:host];
    return self;
}

- (void)setExpanded:(BOOL)expanded {
    if (expanded == _expanded) return;
    _expanded = expanded;
    withoutImplicitAnimations(^{
        animate(self->_arrow, @"transform.rotation.z", @(expanded ? M_PI : 0), YES, YES);
    });
}

- (void)setDown:(BOOL)down {
    withoutImplicitAnimations(^{ animate(self->_arrow, @"transform.scale", @(down ? 0.75 : 1), YES, YES); });
}
- (void)activate { if (_onClick) _onClick(); }

- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityDisclosureTriangleRole; }
- (NSString *)accessibilityLabel { return @"More"; }
- (id)accessibilityValue { return @(_expanded); }

@end

// A row with an icon and a title that does something when clicked.
@interface ActionRow : HoverRow
@property (nonatomic, copy) void (^onClick)(void);
- (instancetype)initWithSymbols:(NSArray<NSString *> *)symbols title:(NSString *)title height:(CGFloat)height;
@end

@implementation ActionRow {
    NSString *_name;
}

- (instancetype)initWithSymbols:(NSArray<NSString *> *)symbols title:(NSString *)title height:(CGFloat)h {
    if (!(self = [super initWithHeight:h])) return nil;
    _name = title;
    NSImage *image = nil;
    for (NSString *symbol in symbols)  // the first symbol this macOS has
        if (!image) image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
    NSImageView *icon = [[NSImageView alloc] initWithFrame:NSMakeRect(14, (h - 22) / 2, 26, 22)];
    icon.image = image;

    NSTextField *label = [NSTextField labelWithString:title];
    label.font = [NSFont menuFontOfSize:0];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.autoresizingMask = NSViewWidthSizable;
    label.frame = NSMakeRect(48, (h - 17) / 2, kRowW - 48 - 40, 17);

    NSImageView *arrow = [[NSImageView alloc] initWithFrame:NSMakeRect(kRowW - 30, (h - 12) / 2, 12, 12)];
    arrow.image = [NSImage imageWithSystemSymbolName:@"chevron.right" accessibilityDescription:nil];
    arrow.contentTintColor = NSColor.tertiaryLabelColor;
    arrow.autoresizingMask = NSViewMinXMargin;

    for (NSView *v in @[icon, label, arrow]) [self addSubview:v];
    return self;
}

- (void)activate { if (_onClick) _onClick(); }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityButtonRole; }
- (NSString *)accessibilityLabel { return _name; }

@end

// MARK: - Arranging displays

static NSString *displayName(CGDirectDisplayID d) {
    for (NSScreen *s in NSScreen.screens)
        if ([s.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == d) return s.localizedName;
    return CGDisplayIsBuiltin(d) ? @"Built-in Display" : [NSString stringWithFormat:@"Display %u", d];
}

static const CGFloat kArrangeH = 172, kHintH = 18;

// Small tiles that stand for the displays. Drag one to where the real screen is on the desk.
@interface ArrangeView : NSView
@property (nonatomic, copy) void (^onError)(CGError err);
- (void)reloadAnimated:(BOOL)animated;  // read the positions from macOS
- (void)appear;
@end

@implementation ArrangeView {
    int _count;
    CGDirectDisplayID _ids[MAX_DISPLAYS], _main;
    DisplayBox _boxes[MAX_DISPLAYS];
    NSMutableArray<CALayer *> *_tiles;
    CAShapeLayer *_ghost;  // outline of the place where the tile will land
    CALayer *_guide;       // line along the aligned edges or centers
    CATextLayer *_hint;
    CGFloat _scale;
    BOOL _busy;            // being dragged, or a new arrangement is not applied yet
    NSInteger _ticket;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.autoresizingMask = NSViewWidthSizable;
    self.layer = [CALayer layer];
    self.wantsLayer = YES;
    _tiles = [NSMutableArray array];
    [self reloadAnimated:NO];
    return self;
}

// Menus follow the system appearance: white details on dark, black on light.
- (NSColor *)ink:(CGFloat)alpha {
    NSAppearanceName name = [NSApp.effectiveAppearance
        bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
    CGFloat white = [name isEqual:NSAppearanceNameDarkAqua] ? 1 : 0;
    return [NSColor colorWithSRGBRed:white green:white blue:white alpha:alpha];
}

- (CATextLayer *)text:(NSString *)string size:(CGFloat)size alpha:(CGFloat)alpha {
    CATextLayer *t = [CATextLayer layer];
    t.string = string;
    t.font = (__bridge CFTypeRef)[NSFont systemFontOfSize:size];
    t.fontSize = size;
    t.foregroundColor = [self ink:alpha].CGColor;
    t.alignmentMode = kCAAlignmentCenter;
    t.truncationMode = kCATruncationEnd;
    t.contentsScale = 2;
    return t;
}

- (CALayer *)tileFor:(CGDirectDisplayID)d width:(CGFloat)w height:(CGFloat)h {
    CALayer *tile = [CALayer layer];
    tile.bounds = CGRectMake(0, 0, w, h);
    tile.cornerRadius = 7;
    tile.backgroundColor = [self ink:0.12].CGColor;
    tile.borderWidth = 1;
    tile.borderColor = [self ink:0.22].CGColor;
    tile.shadowColor = NSColor.blackColor.CGColor;
    tile.shadowRadius = 8;
    tile.shadowOffset = CGSizeMake(0, -3);
    tile.shadowOpacity = 0;

    BOOL builtin = CGDisplayIsBuiltin(d) != 0;
    NSImage *symbol = [NSImage imageWithSystemSymbolName:builtin ? @"laptopcomputer" : @"display"
                                accessibilityDescription:nil];
    NSImageSymbolConfiguration *look = [[NSImageSymbolConfiguration
        configurationWithPointSize:16 weight:NSFontWeightRegular]
        configurationByApplyingConfiguration:[NSImageSymbolConfiguration
            configurationWithPaletteColors:@[[self ink:0.85]]]];
    symbol = [symbol imageWithSymbolConfiguration:look] ?: symbol;
    CALayer *icon = [CALayer layer];
    icon.contents = [symbol layerContentsForContentsScale:2];
    icon.contentsGravity = kCAGravityResizeAspect;
    icon.frame = CGRectMake(w / 2 - 12, h / 2 - 3, 24, 18);
    [tile addSublayer:icon];

    CATextLayer *name = [self text:builtin ? @"MacBook" : displayName(d) size:10 alpha:0.65];
    name.frame = CGRectMake(5, h / 2 - 20, w - 10, 13);
    [tile addSublayer:name];

    if (d == _main) {  // the main display has a menu bar, like in System Settings
        CALayer *bar = [CALayer layer];
        bar.frame = CGRectMake(7, h - 6, w - 14, 2);
        bar.cornerRadius = 1;
        bar.backgroundColor = [self ink:0.45].CGColor;
        [tile addSublayer:bar];
    }
    return tile;
}

- (void)reloadAnimated:(BOOL)animated {
    if (_busy) return;
    CGDirectDisplayID ids[MAX_DISPLAYS], mainID = CGMainDisplayID();
    DisplayBox boxes[MAX_DISPLAYS];
    int n = arrangeable(ids, boxes);
    BOOL same = n == _count && mainID == _main && _tiles.count == (NSUInteger)n;
    for (int i = 0; same && i < n; i++)
        same = ids[i] == _ids[i] && boxes[i].w == _boxes[i].w && boxes[i].h == _boxes[i].h;
    _count = n;
    _main = mainID;
    memcpy(_ids, ids, sizeof ids);
    memcpy(_boxes, boxes, sizeof boxes);
    if (!same) withoutImplicitAnimations(^{ [self rebuildTiles]; });
    [self layoutAnimated:animated && same];
}

- (void)rebuildTiles {
    for (CALayer *l in _tiles) [l removeFromSuperlayer];
    [_tiles removeAllObjects];
    [_ghost removeFromSuperlayer];
    [_guide removeFromSuperlayer];
    [_hint removeFromSuperlayer];

    // The scale fits every possible arrangement, so tiles never change size.
    double w = 1, h = 1, widest = 1;
    for (int i = 0; i < _count; i++) {
        w += _boxes[i].w;
        h += _boxes[i].h;
        widest = fmax(widest, _boxes[i].w);
    }
    _scale = fmin(fmin((kRowW - 28) / w, (kArrangeH - kHintH - 16) / h), 132 / widest);

    _ghost = [CAShapeLayer layer];
    _ghost.fillColor = [accentBlue() colorWithAlphaComponent:0.14].CGColor;
    _ghost.strokeColor = accentBlue().CGColor;
    _ghost.lineWidth = 1.5;
    _ghost.lineDashPattern = @[@4, @3];
    _ghost.contentsScale = 2;
    _ghost.hidden = YES;
    [self.layer addSublayer:_ghost];

    for (int i = 0; i < _count; i++) {
        CALayer *tile = [self tileFor:_ids[i] width:_boxes[i].w * _scale - 2 height:_boxes[i].h * _scale - 2];
        [_tiles addObject:tile];
        [self.layer addSublayer:tile];
    }
    _guide = [CALayer layer];
    _guide.backgroundColor = accentBlue().CGColor;
    _guide.cornerRadius = 0.75;
    _guide.opacity = 0;
    _guide.zPosition = -1;
    [self.layer addSublayer:_guide];

    _hint = [self text:@"" size:10 alpha:0.5];
    [self.layer addSublayer:_hint];
    [self showGuide:NULL in:unionOf(_boxes, MAX(_count, 1))];
}

// Where a macOS coordinate is in the view when the whole arrangement is centred.
- (CGPoint)pointAtX:(double)x y:(double)y in:(DisplayBox)all {
    return CGPointMake(NSMidX(self.bounds) + (x - all.x - all.w / 2) * _scale,
                       (NSHeight(self.bounds) - kHintH) / 2 - (y - all.y - all.h / 2) * _scale);
}

- (CGPoint)centerOf:(DisplayBox)b in:(DisplayBox)all {
    return [self pointAtX:b.x + b.w / 2 y:b.y + b.h / 2 in:all];
}

// The line on top of the aligned edges, and its name in the hint. NULL brings back the usual hint.
- (void)showGuide:(const Guide *)g in:(DisplayBox)all {
    if (!g) {
        _hint.string = _count > 1 ? @"Hold \u2325 or \u2318 to align perfectly" : @"Turn on a second display to arrange";
        _hint.foregroundColor = [self ink:0.5].CGColor;
        animate(_guide, @"opacity", @0, NO, _guide.opacity > 0);
        return;
    }
    _hint.string = @(g->text);
    _hint.foregroundColor = accentBlue().CGColor;
    CGPoint a = [self pointAtX:g->horizontal ? g->from : g->at y:g->horizontal ? g->at : g->from in:all];
    CGPoint b = [self pointAtX:g->horizontal ? g->to : g->at y:g->horizontal ? g->at : g->to in:all];
    _guide.frame = g->horizontal ? CGRectMake(a.x - 8, a.y - 0.75, b.x - a.x + 16, 1.5)
                                 : CGRectMake(a.x - 0.75, b.y - 8, 1.5, a.y - b.y + 16);
    animate(_guide, @"opacity", @1, NO, YES);
}

- (void)move:(CALayer *)layer to:(CGPoint)p animated:(BOOL)animated {
    animate(layer, @"position.x", @(p.x), YES, animated);
    animate(layer, @"position.y", @(p.y), YES, animated);
}

- (void)layoutAnimated:(BOOL)animated { [self layoutExcept:-1 animated:animated]; }

// The dragged tile follows the mouse, so it is skipped and the ghost takes its place.
- (void)layoutExcept:(int)dragged animated:(BOOL)animated {
    if (_count == 0) return;
    DisplayBox all = unionOf(_boxes, _count);
    withoutImplicitAnimations(^{
        for (int i = 0; i < self->_count; i++)
            [self move:i == dragged ? self->_ghost : self->_tiles[i]
                    to:[self centerOf:self->_boxes[i] in:all]
              animated:animated];
        self->_hint.frame = CGRectMake(0, NSHeight(self.bounds) - 15, NSWidth(self.bounds), 13);
    });
}

- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    if (_tiles.count && !_busy) [self layoutAnimated:NO];
}

- (void)appear {
    withoutImplicitAnimations(^{
        for (CALayer *tile in self->_tiles) {
            CASpringAnimation *pop = [CASpringAnimation animationWithKeyPath:@"transform.scale"];
            pop.fromValue = @0.8;
            pop.toValue = @1;
            pop.mass = 1;
            pop.stiffness = 260;
            pop.damping = 17;
            pop.duration = pop.settlingDuration;
            CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
            fade.fromValue = @0;
            fade.toValue = @1;
            fade.duration = 0.2;
            [tile addAnimation:fade forKey:@"opacity"];
            if (!reduceMotion()) [tile addAnimation:pop forKey:@"transform.scale"];
        }
    });
}

- (void)lift:(CALayer *)tile up:(BOOL)up {
    withoutImplicitAnimations(^{
        tile.zPosition = up ? 10 : 0;
        animate(tile, @"transform.scale", @(up ? 1.06 : 1), YES, YES);
        animate(tile, @"shadowOpacity", @(up ? 0.45 : 0), NO, YES);
        tile.borderColor = up ? accentBlue().CGColor : [self ink:0.22].CGColor;
        tile.borderWidth = up ? 1.5 : 1;
    });
}

- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }

- (void)mouseDown:(NSEvent *)event {
    NSPoint start = [self convertPoint:event.locationInWindow fromView:nil];
    int picked = -1;
    for (int i = 0; i < _count; i++)
        if (CGRectContainsPoint(_tiles[i].frame, start)) picked = i;
    if (picked < 0 || _count < 2) return;

    _busy = YES;
    NSInteger ticket = ++_ticket;  // a new drag cancels an arrangement that is still waiting
    CALayer *tile = _tiles[picked];
    CGPoint home = tile.position;
    DisplayBox from = _boxes[picked], others[MAX_DISPLAYS];
    int n = 0;
    for (int i = 0; i < _count; i++)
        if (i != picked) others[n++] = _boxes[i];
    [self lift:tile up:YES];

    // Like a slider, the view reads mouse events itself until the button is released.
    NSWindow *window = self.window;
    NSPoint p = start;
    BOOL dragging = NO, magnet = NO, done = NO;
    CFTimeInterval released = 0;  // when the key was let go
    while (!done && self.window) @autoreleasepool {
        // The short timeout notices Option or Command even while the mouse stands still.
        NSEvent *e = [window nextEventMatchingMask:NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp
                                         untilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]
                                            inMode:NSEventTrackingRunLoopMode
                                           dequeue:YES];
        if (e ? e.type == NSEventTypeLeftMouseUp : (NSEvent.pressedMouseButtons & 1) == 0) {
            done = YES;
            continue;
        }
        if (e) p = [self convertPoint:e.locationInWindow fromView:nil];
        CGFloat dx = p.x - start.x, dy = p.y - start.y;
        if (!dragging && hypot(dx, dy) < 3) continue;

        BOOL held = (NSEvent.modifierFlags & (NSEventModifierFlagOption | NSEventModifierFlagCommand)) != 0;
        BOOL switched = held != magnet, first = !dragging;
        if (!e && !switched) continue;
        if (switched && !held) released = CACurrentMediaTime();
        magnet = held;
        dragging = YES;

        DisplayBox wanted = from, landing;
        wanted.x += dx / _scale;
        wanted.y -= dy / _scale;
        BOOL changed = NO;
        if (snapBox(wanted, others, n, 7 / _scale, magnet, &landing)) {
            changed = landing.x != _boxes[picked].x || landing.y != _boxes[picked].y;
            _boxes[picked] = landing;
        }
        if (first || changed) [self layoutExcept:picked animated:YES];
        if (first) withoutImplicitAnimations(^{ [self showGhostFor:tile]; });
        if (first || changed || switched) {
            DisplayBox all = unionOf(_boxes, _count);
            Guide guide;
            BOOL aligned = findGuide(_boxes[picked], others, n, &guide);
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            [self showGuide:aligned ? &guide : NULL in:all];
            [CATransaction commit];
            if (aligned && !first)  // a light tap in the trackpad
                [NSHapticFeedbackManager.defaultPerformer performFeedbackPattern:NSHapticFeedbackPatternAlignment
                                                                 performanceTime:NSHapticFeedbackPerformanceTimeNow];
        }

        // The magnet pulls the tile to the exact place; otherwise the tile follows the mouse.
        if (magnet) {
            if (first || changed || switched)
                withoutImplicitAnimations(^{ [self move:tile to:self->_ghost.position animated:YES]; });
        } else {
            CGFloat halfW = tile.bounds.size.width / 2, halfH = tile.bounds.size.height / 2;
            CGPoint at = CGPointMake(fmax(halfW, fmin(NSWidth(self.bounds) - halfW, home.x + dx)),
                                     fmax(halfH, fmin(NSHeight(self.bounds) - kHintH - halfH, home.y + dy)));
            BOOL glide = CACurrentMediaTime() - released < 0.25;
            withoutImplicitAnimations(^{ [self move:tile to:at animated:glide]; });
        }
    }

    [self lift:tile up:NO];
    withoutImplicitAnimations(^{
        self->_ghost.hidden = YES;
        [self showGuide:NULL in:unionOf(self->_boxes, self->_count)];
    });
    [self layoutAnimated:YES];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (ticket == self->_ticket) [self apply:ticket];
    });
}

- (void)showGhostFor:(CALayer *)tile {
    CGRect shape = CGRectInset(tile.bounds, 0.75, 0.75);
    CGFloat radius = fmin(7, fmin(shape.size.width, shape.size.height) / 2 - 0.1);
    CGPathRef path = CGPathCreateWithRoundedRect(shape, radius, radius, NULL);
    _ghost.bounds = tile.bounds;
    _ghost.path = path;
    _ghost.hidden = NO;
    [self move:_ghost to:_ghost.position animated:NO];  // appear in place instead of flying in
    CGPathRelease(path);
}

- (void)apply:(NSInteger)ticket {
    CGDirectDisplayID ids[MAX_DISPLAYS];
    DisplayBox now[MAX_DISPLAYS];
    int n = arrangeable(ids, now);
    BOOL same = n == _count, moved = NO;
    for (int i = 0; same && i < n; i++) same = ids[i] == _ids[i];
    for (int i = 1; same && i < n; i++)
        if (fabs((now[i].x - now[0].x) - (_boxes[i].x - _boxes[0].x)) >= 1 ||
            fabs((now[i].y - now[0].y) - (_boxes[i].y - _boxes[0].y)) >= 1) moved = YES;
    if (!same || !moved) {  // a display has gone, or the tile came back to its place
        _busy = NO;
        [self reloadAnimated:YES];
        return;
    }
    CGError err = applyArrangement(_ids, _boxes, _count);
    if (err != kCGErrorSuccess && _onError) _onError(err);
    // Give macOS a moment, then show the arrangement it really ended up with.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (ticket != self->_ticket) return;
        self->_busy = NO;
        [self reloadAnimated:YES];
    });
}

@end

// MARK: - Touch Bar button

static NSString *const kQuickActionName = @"Toggle Built-in Display";

// A Quick Action is an Automator workflow in ~/Library/Services. macOS offers it in the
// Touch Bar's Quick Actions, in the Services menu and in keyboard shortcuts. This one runs
// `open -g displayoff://toggle`, which the app handles in -runCommand:.
static NSURL *quickActionURL(void) {
    NSURL *library = [NSFileManager.defaultManager URLsForDirectory:NSLibraryDirectory
                                                          inDomains:NSUserDomainMask].firstObject;
    NSString *name = [kQuickActionName stringByAppendingString:@".workflow"];
    return [[library URLByAppendingPathComponent:@"Services" isDirectory:YES] URLByAppendingPathComponent:name
                                                                                              isDirectory:YES];
}

// One "Run Shell Script" step. Its details are read from the action that this macOS has.
static NSDictionary *shellScriptStep(NSString *command) {
    NSString *bundle = @"/System/Library/Automator/Run Shell Script.action";
    NSDictionary *info =
        [NSDictionary dictionaryWithContentsOfFile:[bundle stringByAppendingPathComponent:@"Contents/Info.plist"]] ?: @{};
    NSDictionary *strings = @{@"Container": @"List", @"Types": @[@"com.apple.cocoa.string"]};
    NSMutableDictionary *accepts = [(info[@"AMAccepts"] ?: strings) mutableCopy];
    accepts[@"Optional"] = @YES;
    NSString *version = info[@"CFBundleShortVersionString"] ?: info[@"CFBundleVersion"] ?: @"2.0.3";
    id category = info[@"AMCategory"];
    NSDictionary *parameters = @{
        @"COMMAND_STRING": command,
        @"CheckedForUserDefaultShell": @YES,
        @"inputMethod": @0,
        @"shell": @"/bin/zsh",
        @"source": @"",
    };
    NSMutableDictionary *properties = [NSMutableDictionary dictionary];
    for (NSString *key in parameters) properties[key] = @{};
    return @{
        @"action": @{
            @"AMAccepts": accepts,
            @"AMActionVersion": version,
            @"AMApplication": [info[@"AMApplication"] isKindOfClass:NSString.class] ? @[info[@"AMApplication"]]
                                                                                 : info[@"AMApplication"] ?: @[@"Automator"],
            @"AMParameterProperties": properties,
            @"AMProvides": info[@"AMProvides"] ?: strings,
            @"ActionBundlePath": bundle,
            @"ActionName": @"Run Shell Script",
            @"ActionParameters": parameters,
            @"BundleIdentifier": info[@"CFBundleIdentifier"] ?: @"com.apple.RunShellScript",
            @"CFBundleVersion": info[@"CFBundleVersion"] ?: version,
            @"CanShowSelectedItemsWhenRun": @NO,
            @"CanShowWhenRun": @YES,
            @"Category": [category isKindOfClass:NSArray.class] ? category
                         : category                            ? @[category]
                                                               : @[@"AMCategoryUtilities"],
            @"Class Name": info[@"NSPrincipalClass"] ?: @"RunShellScriptAction",
            @"InputUUID": NSUUID.UUID.UUIDString,
            @"OutputUUID": NSUUID.UUID.UUIDString,
            @"UUID": NSUUID.UUID.UUIDString,
            @"UnlocalizedApplications": @[@"Automator"],
            @"arguments": @{},
            @"isViewVisible": @1,
            @"location": @"300.000000:250.000000",
            @"nibPath": [bundle stringByAppendingPathComponent:@"Contents/Resources/Base.lproj/main.nib"],
        },
        @"isViewVisible": @1,
    };
}

// Writes the Quick Action (replacing an older copy) and tells macOS about it.
static NSError *installQuickAction(void) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *workflow = quickActionURL(), *contents = [workflow URLByAppendingPathComponent:@"Contents"];
    NSDictionary *automator =
        [NSDictionary dictionaryWithContentsOfFile:@"/System/Applications/Automator.app/Contents/Info.plist"] ?: @{};
    NSDictionary *document = @{
        @"AMApplicationBuild": automator[@"CFBundleVersion"] ?: @"523",
        @"AMApplicationVersion": automator[@"CFBundleShortVersionString"] ?: @"2.10",
        @"AMDocumentVersion": @"2",
        @"actions": @[shellScriptStep(@"open -g \"displayoff://toggle\"")],
        @"connectors": @{},
        @"workflowMetaData": @{
            @"applicationBundleIDsByPath": @{},
            @"applicationPaths": @[],
            @"inputTypeIdentifier": @"com.apple.Automator.nothing",
            @"outputTypeIdentifier": @"com.apple.Automator.nothing",
            @"presentationMode": @15,
            @"processesInput": @NO,
            @"serviceInputTypeIdentifier": @"com.apple.Automator.nothing",
            @"serviceOutputTypeIdentifier": @"com.apple.Automator.nothing",
            @"serviceProcessesInput": @NO,
            @"useAutomaticInputType": @NO,
            @"workflowTypeIdentifier": @"com.apple.Automator.servicesMenu",
        },
    };
    NSDictionary *service = @{
        @"NSServices": @[@{@"NSMenuItem": @{@"default": kQuickActionName}, @"NSMessage": @"runWorkflowAsService"}],
    };
    NSError *error = nil;
    [files removeItemAtURL:workflow error:nil];
    if (![files createDirectoryAtURL:contents withIntermediateDirectories:YES attributes:nil error:&error] ||
        ![service writeToURL:[contents URLByAppendingPathComponent:@"Info.plist"] error:&error] ||
        ![document writeToURL:[contents URLByAppendingPathComponent:@"document.wflow"] error:&error]) {
        DO_LOG("could not add the Quick Action: %{public}s", error.localizedDescription.UTF8String);
        return error;
    }
    NSTask *refresh = [NSTask launchedTaskWithExecutableURL:[NSURL fileURLWithPath:@"/System/Library/CoreServices/pbs"]
                                                  arguments:@[@"-update"]
                                                      error:nil
                                         terminationHandler:nil];
    [refresh waitUntilExit];
    DO_LOG("added the Quick Action at %{public}s", workflow.path.UTF8String);
    return nil;
}

// MARK: - App

@interface App : NSObject <NSApplicationDelegate, NSMenuDelegate>
- (void)lidChanged:(BOOL)closed;
@end

@implementation App {
    NSStatusItem *_item;
    NSTimer *_timer;
    NSTask *_guard;
    id _activity;

    BOOL _menuOpen, _expanded, _launched;
    NSMutableArray<NSString *> *_early;  // commands that arrived before the app was ready
    ChevronRow *_chevron;
    NSMenuItem *_chevronItem;
    ArrangeView *_arrange;
    NSArray<NSMenuItem *> *_extras;  // shown when the arrow is open
    RowView *_loginRow;
    dispatch_queue_t _loginQueue;
    NSInteger _loginTicket;
    NSNumber *_loginWanted;  // set while a login change is in progress
    NSArray<NSNumber *> *_shown;                               // displays in the menu, in order
    NSMutableDictionary<NSNumber *, RowView *> *_rows;
    NSMutableDictionary<NSNumber *, NSNumber *> *_wanted;      // where the user moved each switch
    NSMutableDictionary<NSNumber *, NSNumber *> *_pending;     // switches not applied yet
    NSInteger _counter;
}

// macOS reports lid changes and coming sleep through IOKit. Both callbacks run on the main queue.
static void lidMessage(void *app, io_service_t service, natural_t type, void *argument) {
    if (type == kIOPMMessageClamshellStateChange)
        [(__bridge App *)app lidChanged:((uintptr_t)argument & kClamshellStateBit) != 0];
}

static void powerMessage(void *app, io_service_t service, natural_t type, void *argument) {
    if (type == kIOMessageSystemWillSleep) {
        // A closed lid without a monitor sends the Mac to sleep right away, sometimes before
        // the lid message arrives. Hand the built-in screen back before letting it sleep.
        [(__bridge App *)app lidChanged:lidSensorClosed()];
        IOAllowPowerChange(powerPort, (long)argument);
    } else if (type == kIOMessageCanSystemSleep) {
        IOAllowPowerChange(powerPort, (long)argument);
    }
}

- (void)watchLid {
    powerRoot = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"));
    if (powerRoot) {
        IONotificationPortRef port = IONotificationPortCreate(kIOMainPortDefault);
        IONotificationPortSetDispatchQueue(port, dispatch_get_main_queue());
        io_object_t note;
        IOServiceAddInterestNotification(port, powerRoot, kIOGeneralInterest, lidMessage, (__bridge void *)self, &note);
    }
    IONotificationPortRef sleepPort;
    io_object_t sleepNote;
    powerPort = IORegisterForSystemPower((__bridge void *)self, &sleepPort, powerMessage, &sleepNote);
    if (powerPort) IONotificationPortSetDispatchQueue(sleepPort, dispatch_get_main_queue());
    lidIsClosed = lidSensorClosed();
    if (lidIsClosed && lidClosed(now())) [self stateChanged];
}

- (void)lidChanged:(BOOL)closed {
    if (closed == lidIsClosed) return;
    lidIsClosed = closed;
    if (closed) {
        if (lidClosed(now())) [self stateChanged];
    } else {
        lidOpened(now());
        [self stateChanged];
    }
}

// Commands come as links, for example from the Touch Bar button: open -g displayoff://toggle
- (void)applicationWillFinishLaunching:(NSNotification *)n {
    _early = [NSMutableArray array];
    [NSAppleEventManager.sharedAppleEventManager setEventHandler:self
                                                     andSelector:@selector(openLink:reply:)
                                                   forEventClass:kInternetEventClass
                                                      andEventID:kAEGetURL];
}

- (void)openLink:(NSAppleEventDescriptor *)event reply:(NSAppleEventDescriptor *)reply {
    NSURL *link = [NSURL URLWithString:[event paramDescriptorForKeyword:keyDirectObject].stringValue ?: @""];
    NSString *command = link.host ?: [link.resourceSpecifier stringByTrimmingCharactersInSet:
                                          [NSCharacterSet characterSetWithCharactersInString:@"/"]];
    command = command.lowercaseString ?: @"";
    if (_launched) [self runCommand:command];
    else [_early addObject:command];
}

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    _item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    _loginQueue = dispatch_queue_create("local.displayoff.login", DISPATCH_QUEUE_SERIAL);
    _rows = [NSMutableDictionary dictionary];
    _wanted = [NSMutableDictionary dictionary];
    _pending = [NSMutableDictionary dictionary];
    NSMenu *menu = [NSMenu new];
    menu.delegate = self;
    menu.autoenablesItems = NO;
    _item.menu = menu;

    NSNotificationCenter *nc = NSWorkspace.sharedWorkspace.notificationCenter;
    [nc addObserver:self selector:@selector(willSleep:) name:NSWorkspaceWillSleepNotification object:nil];
    [nc addObserver:self selector:@selector(didWake:) name:NSWorkspaceDidWakeNotification object:nil];

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(screensChanged:)
                                               name:NSApplicationDidChangeScreenParametersNotification
                                             object:nil];
    load();
    [self stateChanged];
    [self watchLid];
    _launched = YES;
    for (NSString *command in _early) [self runCommand:command];
    [_early removeAllObjects];
    if (!configureEnabled)
        [self alert:@"This version of macOS can't turn displays off"
               info:@"The system function ConfigureDisplayEnabled was not found."
               then:nil];
    // The installer opens the app this way to enable launch at login.
    // If the user turned it off in the menu, an update does not bring it back.
    if ([NSProcessInfo.processInfo.arguments containsObject:@"--enable-login"] &&
        ![NSUserDefaults.standardUserDefaults boolForKey:kNoLoginKey])
        [self setLaunchAtLogin:YES ticket:++_loginTicket];
}

- (BOOL)launchesAtLogin { return SMAppService.mainAppService.status == SMAppServiceStatusEnabled; }

// Talks to macOS on a background queue: the request can take a while and would freeze
// the animation. The result is ignored if the switch has been moved again since.
- (void)setLaunchAtLogin:(BOOL)on ticket:(NSInteger)ticket {
    dispatch_async(_loginQueue, ^{
        SMAppService *service = SMAppService.mainAppService;
        NSError *error = nil;
        if (on != (service.status == SMAppServiceStatusEnabled)) {
            if (on) [service registerAndReturnError:&error];
            else [service unregisterAndReturnError:&error];
        }
        BOOL enabled = service.status == SMAppServiceStatusEnabled;
        NSString *reason = error.localizedDescription ?: @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            if (ticket != self->_loginTicket) return;
            self->_loginWanted = nil;
            [self->_loginRow setOn:enabled subtitle:nil animated:YES];
            if (enabled != on) [self explainLoginItems:reason];
        });
    });
}

- (void)explainLoginItems:(NSString *)reason {
    [self alert:@"Launch at Login needs your approval"
           info:[NSString stringWithFormat:@"Login Items will open now. Turn DisplayOff on or off there. If it "
                                            "isn't listed, add it from Applications with the + button.\n\n%@",
                                           reason]
           then:^{ [SMAppService openSystemSettingsLoginItems]; }];
}

- (void)applicationWillTerminate:(NSNotification *)n {
    if (offCount) turnOnAll(now());  // keep the list: the guard checks that the screen is really back
}

// A monitor needs time to wake up, so pause the check around sleep.
- (void)willSleep:(NSNotification *)n { graceUntil = now() + 15; missingSince = -1; }
- (void)didWake:(NSNotification *)n {
    graceUntil = now() + 5;
    missingSince = -1;
    [self lidChanged:lidSensorClosed()];
}

- (void)stateChanged {
    save();
    NSString *symbol = offCount ? @"laptopcomputer.slash" : @"laptopcomputer";
    NSImage *image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:@"DisplayOff"]
                  ?: [NSImage imageWithSystemSymbolName:@"display" accessibilityDescription:@"DisplayOff"];
    image.template = YES;
    _item.button.image = image;

    BOOL watching = offCount || reopenCount;
    if (watching && !_timer) {
        // Without this, macOS may nap a background app and delay the timer.
        _activity = [NSProcessInfo.processInfo
            beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
                              reason:@"Watching for the external display"];
        _timer = [NSTimer timerWithTimeInterval:1 target:self selector:@selector(onTimer:) userInfo:nil repeats:YES];
        [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
    } else if (!watching && _timer) {
        [_timer invalidate];
        _timer = nil;
        [NSProcessInfo.processInfo endActivity:_activity];
        _activity = nil;
    }
    [self refreshRows];
}

- (void)onTimer:(NSTimer *)t {
    [self lidChanged:lidSensorClosed()];  // in case a lid message was missed
    if (tick(now())) [self stateChanged];
    else [self refreshRows];
}

- (BOOL)startGuard {
    if (_guard.isRunning) return YES;
    _guard = [NSTask new];
    _guard.executableURL = NSBundle.mainBundle.executableURL;
    _guard.arguments = @[@"--guard", [NSString stringWithFormat:@"%d", getpid()]];
    return [_guard launchAndReturnError:nil];
}

// On and off displays together, built-in first. The order does not depend on state,
// so rows never jump and a turned-off display stays in place.
- (NSArray<NSNumber *> *)displayOrder {
    NSMutableArray<NSNumber *> *order = [NSMutableArray array];
    CGDirectDisplayID ids[MAX_DISPLAYS];
    int n = realDisplays(ids);
    for (int i = 0; i < n; i++) [order addObject:@(ids[i])];
    for (int i = 0; i < offCount; i++)
        if (![order containsObject:@(off[i].id)]) [order addObject:@(off[i].id)];
    [order sortUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        BOOL ba = [self isBuiltin:a.unsignedIntValue], bb = [self isBuiltin:b.unsignedIntValue];
        if (ba != bb) return ba ? NSOrderedAscending : NSOrderedDescending;
        return [a compare:b];
    }];
    return order;
}

- (BOOL)isBuiltin:(CGDirectDisplayID)d {
    int i = offIndex(d);
    return i >= 0 ? off[i].builtin : CGDisplayIsBuiltin(d) != 0;
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    if (!_menuOpen) [self rebuildMenu];
}
- (void)menuWillOpen:(NSMenu *)menu { _menuOpen = YES; }
- (void)menuDidClose:(NSMenu *)menu { _menuOpen = _expanded = NO; }
- (void)screensChanged:(NSNotification *)n { [self refreshRows]; }

- (void)rebuildMenu {
    NSMenu *menu = _item.menu;
    [menu removeAllItems];
    [_rows removeAllObjects];
    [menu addItem:[self itemWith:[self headerView]]];

    _shown = [self displayOrder];
    __weak App *weak = self;
    for (NSNumber *key in _shown) {
        CGDirectDisplayID d = key.unsignedIntValue;
        int i = offIndex(d);
        NSString *name = i >= 0 ? @(off[i].name) : displayName(d);
        RowView *row = [[RowView alloc] initWithSymbol:[self isBuiltin:d] ? @"laptopcomputer" : @"display"
                                                 title:name
                                                height:40];
        row.onToggle = ^(BOOL on) { [weak switchDisplay:d name:name on:on]; };
        _rows[key] = row;
        [menu addItem:[self itemWith:row]];
        [self updateRow:key animated:NO];
    }

    _chevron = [[ChevronRow alloc] initWithHeight:20];
    _chevron.onClick = ^{ [weak toggleExtras]; };
    _chevronItem = [self itemWith:_chevron];
    [menu addItem:_chevronItem];

    _arrange = [[ArrangeView alloc] initWithFrame:NSMakeRect(0, 0, kRowW, kArrangeH)];
    _arrange.onError = ^(CGError err) {
        [weak alert:@"macOS rejected the arrangement" info:[NSString stringWithFormat:@"Error code: %d", err] then:nil];
    };
    _loginRow = [[RowView alloc] initWithSymbol:@"power" title:@"Launch at Login" height:30];
    [_loginRow setOn:_loginWanted ? _loginWanted.boolValue : self.launchesAtLogin subtitle:nil animated:NO];
    _loginRow.onToggle = ^(BOOL on) { [weak switchLogin:on]; };
    ActionRow *touchBar = [[ActionRow alloc] initWithSymbols:@[@"touchbar", @"hand.tap"]
                                                      title:@"Touch Bar Button"
                                                     height:30];
    touchBar.onClick = ^{ [weak setUpTouchBar]; };
    _extras = @[[self itemWith:_arrange], [self itemWith:touchBar], [self itemWith:_loginRow]];
    if (_expanded) [self showExtras];

    [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *quit = [menu addItemWithTitle:@"Quit and Turn All On" action:@selector(terminate:) keyEquivalent:@"q"];
    quit.target = NSApp;
}

- (NSView *)headerView {
    NSView *view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kRowW, 24)];
    view.autoresizingMask = NSViewWidthSizable;
    NSTextField *title = [NSTextField labelWithString:@"Displays"];
    title.font = [NSFont boldSystemFontOfSize:12];
    title.textColor = NSColor.secondaryLabelColor;
    title.frame = NSMakeRect(14, 4, 120, 16);
    NSTextField *author = [NSTextField labelWithString:@"made by rs"];
    author.font = [NSFont systemFontOfSize:11];
    author.textColor = NSColor.tertiaryLabelColor;
    author.alignment = NSTextAlignmentRight;
    author.frame = NSMakeRect(kRowW - 136, 4, 120, 15);
    author.autoresizingMask = NSViewMinXMargin;
    [view addSubview:title];
    [view addSubview:author];
    return view;
}

- (NSMenuItem *)itemWith:(NSView *)view {
    NSMenuItem *it = [NSMenuItem new];
    it.view = view;
    return it;
}

- (void)showExtras {
    _chevron.expanded = YES;
    NSInteger at = [_item.menu indexOfItem:_chevronItem];
    for (NSMenuItem *it in _extras) [_item.menu insertItem:it atIndex:++at];
}

- (void)toggleExtras {
    _expanded = !_expanded;
    if (_expanded) {
        [_arrange reloadAnimated:NO];
        [self showExtras];
        [_arrange appear];
    } else {
        _chevron.expanded = NO;
        for (NSMenuItem *it in _extras) [_item.menu removeItem:it];
    }
}

- (void)updateRow:(NSNumber *)key animated:(BOOL)animated {
    CGDirectDisplayID d = key.unsignedIntValue;
    BOOL isOn = offIndex(d) < 0;
    BOOL on = _wanted[key] ? _wanted[key].boolValue : isOn;
    RowView *row = _rows[key];
    row.locked = isOn && usableExcept(d) == 0;
    NSString *text = on != isOn ? (on ? @"Turning on…" : @"Turning off…")
                   : row.locked ? @"Only active display"
                   : on         ? @"On"
                                : @"Off";
    [row setOn:on subtitle:text animated:animated];
}

// Makes the switches match the real state of the displays.
- (void)refreshRows {
    for (NSNumber *key in _wanted.allKeys) {
        if (_pending[key]) continue;
        BOOL isOn = offIndex(key.unsignedIntValue) < 0;
        if (_wanted[key].boolValue == isOn || now() - lastAction > 8) [_wanted removeObjectForKey:key];
    }
    if (!_menuOpen) return;
    if (![[self displayOrder] isEqual:_shown]) {
        [self rebuildMenu];
        return;
    }
    for (NSNumber *key in _shown) [self updateRow:key animated:YES];
    [_arrange reloadAnimated:YES];
}

// Let the animation finish first, then switch: screens flicker at that moment.
- (void)switchDisplay:(CGDirectDisplayID)d name:(NSString *)name on:(BOOL)on {
    NSNumber *key = @(d), *ticket = @(++_counter);
    _wanted[key] = @(on);
    _pending[key] = ticket;
    [self updateRow:key animated:YES];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (![self->_pending[key] isEqual:ticket]) return;  // the switch was moved again
        [self->_pending removeObjectForKey:key];
        [self applyDisplay:d name:name on:on];
    });
}

- (void)applyDisplay:(CGDirectDisplayID)d name:(NSString *)name on:(BOOL)on {
    NSNumber *key = @(d);
    CGError err = kCGErrorSuccess;
    if (on) {
        err = turnOn(d, now());
        if (err == kCGErrorIllegalArgument) err = kCGErrorSuccess;
    } else if (usableExcept(d) > 0) {
        if (![self startGuard]) {
            [_wanted removeObjectForKey:key];
            [self refreshRows];
            [self alert:@"Couldn't start the black screen protection" info:@"The display was not turned off." then:nil];
            return;
        }
        err = turnOff(d, name.UTF8String, now());
    }
    // The timer confirms the built-in display once the screen is really back.
    if (!on || err != kCGErrorSuccess) [_wanted removeObjectForKey:key];
    [self stateChanged];
    if (err != kCGErrorSuccess)
        [self alert:@"macOS rejected the change" info:[NSString stringWithFormat:@"Error code: %d", err] then:nil];
}

// toggle, on and off act on the built-in display; all-on turns every display on.
- (void)runCommand:(NSString *)command {
    DO_LOG("command: %{public}s", command.UTF8String);
    if ([command isEqual:@"all-on"]) {
        NSMutableArray<NSNumber *> *ids = [NSMutableArray array];
        for (int i = 0; i < offCount; i++) [ids addObject:@(off[i].id)];
        for (NSNumber *d in ids) [self applyDisplay:d.unsignedIntValue name:displayName(d.unsignedIntValue) on:YES];
        return;
    }
    CGDirectDisplayID builtin = 0;
    BOOL isOff = NO;
    for (int i = 0; i < offCount && !builtin; i++)
        if (off[i].builtin) builtin = off[i].id, isOff = YES;
    CGDirectDisplayID ids[MAX_DISPLAYS];
    int n = realDisplays(ids);
    for (int i = 0; i < n && !builtin; i++)
        if (CGDisplayIsBuiltin(ids[i])) builtin = ids[i];

    BOOL on;
    if ([command isEqual:@"toggle"]) on = isOff;
    else if ([command isEqual:@"on"]) on = YES;
    else if ([command isEqual:@"off"]) on = NO;
    else {
        DO_LOG("unknown command");
        NSBeep();
        return;
    }
    if (!builtin) {
        DO_LOG("no built-in display to switch (is the lid closed?)");
        NSBeep();
        return;
    }
    if (on == !isOff) return;  // already like that
    if (!on && usableExcept(builtin) == 0) {
        DO_LOG("the built-in display is the only screen, leaving it on");
        NSBeep();
        return;
    }
    [self applyDisplay:builtin name:displayName(builtin) on:on];
}

- (void)setUpTouchBar {
    NSError *error = installQuickAction();
    if (error) {
        [self alert:@"Couldn't add the Touch Bar button" info:error.localizedDescription then:nil];
        return;
    }
    NSString *steps = [NSString stringWithFormat:
        @"It is a Quick Action called \u201c%@\u201d. To put it on the Touch Bar:\n\n"
         "1. In Keyboard settings, which open now, click Touch Bar Settings, then Customize Control Strip.\n"
         "2. Drag the Quick Actions button into the Touch Bar.\n"
         "3. Tap Quick Actions, then %@.\n\n"
         "If it isn't listed, turn it on in Privacy & Security \u203a Extensions \u203a Touch Bar. "
         "You can also give it a key combination in Keyboard Shortcuts \u203a Services \u203a General.",
        kQuickActionName, kQuickActionName];
    [self alert:@"The Touch Bar button is ready"
           info:steps
           then:^{
               [NSWorkspace.sharedWorkspace
                   openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.Keyboard-Settings.extension"]];
           }];
}

// Only the last click counts: each new click makes the earlier ones void.
- (void)switchLogin:(BOOL)on {
    NSInteger ticket = ++_loginTicket;
    _loginWanted = @(on);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (ticket != self->_loginTicket) return;
        [NSUserDefaults.standardUserDefaults setBool:!on forKey:kNoLoginKey];
        [self setLaunchAtLogin:on ticket:ticket];
    });
}

// The menu has to close before a window can appear, so show it slightly later.
- (void)alert:(NSString *)text info:(NSString *)info then:(dispatch_block_t)then {
    [_item.menu cancelTracking];
    dispatch_block_t show = ^{
        NSAlert *a = [NSAlert new];
        a.messageText = text;
        a.informativeText = info;
        [NSApp activateIgnoringOtherApps:YES];
        [a runModal];
        if (then) then();
    };
    [self performSelector:@selector(run:) withObject:[show copy] afterDelay:0.1];
}
- (void)run:(dispatch_block_t)block { block(); }

@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        loadPrivateFunction();
        if (argc == 3 && strcmp(argv[1], "--guard") == 0) return runGuard(atoi(argv[2]));
        if (argc == 2 && strcmp(argv[1], "--install-quick-action") == 0) return installQuickAction() ? 1 : 0;
        static App *delegate;
        delegate = [App new];
        NSApplication.sharedApplication.delegate = delegate;
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp run];
    }
    return 0;
}
