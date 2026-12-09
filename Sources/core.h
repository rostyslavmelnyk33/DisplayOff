// Logic for turning displays on and off. No user interface.
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#define MAX_DISPLAYS 16
#define SETTLE 3.0   // seconds to let macOS apply a change
#define CONFIRM 1.5  // how long a monitor must be gone before we believe it was unplugged

typedef struct {
    CGDirectDisplayID id;
    bool builtin;
    char name[128];
} OffDisplay;

// Private macOS function with no public equivalent (looked up at launch).
typedef CGError (*ConfigureEnabledFn)(CGDisplayConfigRef, CGDirectDisplayID, bool);
static ConfigureEnabledFn configureEnabled;

static OffDisplay off[MAX_DISPLAYS];  // displays turned off by this app
static int offCount = 0;
static double lastAction = -1000;     // when we last changed anything
static double missingSince = -1;      // since when there has been no usable screen
static double graceUntil = -1;        // pause around sleep so a monitor has time to wake up

// After the last monitor is unplugged, macOS may report a "phantom" display.
// Its vendor is a four-letter code (> 0xFFFF), not a real 16-bit number.
static bool isReal(CGDirectDisplayID d) {
    return CGDisplayIsBuiltin(d) || CGDisplayVendorNumber(d) <= 0xFFFF;
}

static int realDisplays(CGDirectDisplayID out[MAX_DISPLAYS]) {
    CGDirectDisplayID all[MAX_DISPLAYS];
    uint32_t n = 0;
    int count = 0;
    if (CGGetOnlineDisplayList(MAX_DISPLAYS, all, &n) != kCGErrorSuccess) return 0;
    for (uint32_t i = 0; i < n; i++)
        if (isReal(all[i])) out[count++] = all[i];
    return count;
}

static int offIndex(CGDirectDisplayID d) {
    for (int i = 0; i < offCount; i++)
        if (off[i].id == d) return i;
    return -1;
}

static void forget(int i) {
    memmove(&off[i], &off[i + 1], sizeof(OffDisplay) * (size_t)(offCount - i - 1));
    offCount--;
}

// How many screens actually show a picture, not counting `except`.
static int usableExcept(CGDirectDisplayID except) {
    CGDirectDisplayID ids[MAX_DISPLAYS];
    int n = realDisplays(ids), usable = 0;
    for (int i = 0; i < n; i++)
        if (ids[i] != except && offIndex(ids[i]) < 0) usable++;
    return usable;
}

static CGError setEnabled(CGDirectDisplayID d, bool enabled) {
    if (!configureEnabled) return kCGErrorNotImplemented;
    CGDisplayConfigRef config;
    CGError err = CGBeginDisplayConfiguration(&config);
    if (err != kCGErrorSuccess) return err;
    err = configureEnabled(config, d, enabled);
    if (err != kCGErrorSuccess) {
        CGCancelDisplayConfiguration(config);
        return err;
    }
    return CGCompleteDisplayConfiguration(config, kCGConfigurePermanently);
}

// The last usable screen cannot be turned off: returns kCGErrorCannotComplete.
static CGError turnOff(CGDirectDisplayID d, const char *name, double now) {
    if (usableExcept(d) == 0) return kCGErrorCannotComplete;
    int known = offIndex(d);
    if (known < 0 && offCount == MAX_DISPLAYS) return kCGErrorCannotComplete;
    OffDisplay entry = {.id = d, .builtin = CGDisplayIsBuiltin(d)};
    snprintf(entry.name, sizeof entry.name, "%s", name);
    CGError err = setEnabled(d, false);
    // A display from our list may already be off; that is not an error.
    if (known >= 0 && err == kCGErrorIllegalArgument) err = kCGErrorSuccess;
    if (err != kCGErrorSuccess) return err;
    if (known < 0) off[offCount++] = entry;
    lastAction = now;
    missingSince = -1;
    return kCGErrorSuccess;
}

static CGError turnOn(CGDirectDisplayID d, double now) {
    int i = offIndex(d);
    if (i < 0) return kCGErrorSuccess;
    CGError err = setEnabled(d, true);
    lastAction = now;
    // IllegalArgument: the display is already on or is not physically there.
    if (err == kCGErrorSuccess || err == kCGErrorIllegalArgument) {
        // Keep the built-in display listed until reconcile() sees it is really back.
        if (!off[i].builtin) forget(i);
    }
    return err;
}

static void turnOnAll(double now) {
    for (int i = offCount - 1; i >= 0; i--) setEnabled(off[i].id, true);
    lastAction = now;
}

// Removes displays that are working again from the list.
static bool reconcile(void) {
    CGDirectDisplayID ids[MAX_DISPLAYS];
    int n = realDisplays(ids);
    bool changed = false;
    for (int i = 0; i < n; i++) {
        int k = offIndex(ids[i]);
        if (k >= 0 && CGDisplayIsActive(ids[i])) {
            forget(k);
            changed = true;
        }
    }
    return changed;
}

// Called every second while any display is off. Returns true if the list changed.
static bool tick(double now) {
    if (now - lastAction < SETTLE) return false;
    bool changed = reconcile();
    if (offCount == 0 || usableExcept(0) > 0) {
        missingSince = -1;
        return changed;
    }
    if (now < graceUntil) return changed;
    if (missingSince < 0) missingSince = now;
    // No usable screen: turn everything on and repeat until it works.
    if (now - missingSince >= CONFIRM) turnOnAll(now);
    return changed;
}
