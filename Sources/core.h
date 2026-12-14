// Logic for turning displays on and off. No user interface.
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#define MAX_DISPLAYS 16
#define SETTLE 3.0   // seconds to let macOS apply a change
#define CONFIRM 1.5  // how long a monitor must be gone before we believe it was unplugged
#define REOPEN_WAIT 3.0   // after the lid opens, let macOS bring the built-in screen back itself
#define REOPEN_TIME 30.0  // and keep checking for this long

// The app defines DO_LOG to write to the system log; the tests leave it silent.
#ifndef DO_LOG
#define DO_LOG(...) do { if (0) printf(__VA_ARGS__); } while (0)
#endif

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

static bool lidIsClosed = false;               // set by the app from the lid sensor
static CGDirectDisplayID reopen[MAX_DISPLAYS]; // built-in screens to check once the lid opens
static int reopenCount = 0;
static double reopenUntil = -1, lastRetry = -1;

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
    for (int i = reopenCount - 1; i >= 0; i--)  // the user wants it off again: stop bringing it back
        if (reopen[i] == d) reopen[i] = reopen[--reopenCount];
    DO_LOG("turned display %u off", d);
    lastAction = now;
    missingSince = -1;
    return kCGErrorSuccess;
}

static CGError turnOn(CGDirectDisplayID d, double now) {
    int i = offIndex(d);
    if (i < 0) return kCGErrorSuccess;
    CGError err = setEnabled(d, true);
    DO_LOG("turning display %u on: %d", d, err);
    lastAction = now;
    // IllegalArgument: the display is already on or is not physically there.
    if (err == kCGErrorSuccess || err == kCGErrorIllegalArgument) {
        // Keep the built-in display listed until reconcile() sees it is really back.
        if (!off[i].builtin) forget(i);
    }
    return err;
}

static void turnOnAll(double now) {
    for (int i = offCount - 1; i >= 0; i--) {
        CGError err = setEnabled(off[i].id, true);
        DO_LOG("no usable screen, turning display %u on: %d", off[i].id, err);
    }
    lastAction = now;
}

static bool isShowing(CGDirectDisplayID d) {
    CGDirectDisplayID ids[MAX_DISPLAYS];
    int n = realDisplays(ids);
    for (int i = 0; i < n; i++)
        if (ids[i] == d) return CGDisplayIsActive(d) != 0;
    return false;
}

// The lid closed. The built-in screen is dark now anyway, so it is handed back to macOS
// at once, while the external monitor still works. Then wherever the lid is opened next,
// macOS shows the picture on it by itself. Returns true if the list changed.
static bool lidClosed(double now) {
    bool changed = false;
    for (int i = offCount - 1; i >= 0; i--) {
        if (!off[i].builtin) continue;
        CGError err = setEnabled(off[i].id, true);
        DO_LOG("lid closed, turning built-in display %u back on: %d", off[i].id, err);
        bool listed = false;
        for (int k = 0; k < reopenCount; k++) listed |= reopen[k] == off[i].id;
        if (!listed && reopenCount < MAX_DISPLAYS) reopen[reopenCount++] = off[i].id;
        forget(i);
        changed = true;
    }
    if (changed) {
        lastAction = now;
        missingSince = -1;
    }
    return changed;
}

static void lidOpened(double now) {
    if (reopenCount == 0) return;
    reopenUntil = now + REOPEN_TIME;
    lastRetry = now;
    DO_LOG("lid opened, checking %d built-in display(s)", reopenCount);
}

// After the lid opens, makes sure the built-in screen really came back, and asks
// macOS again every few seconds if it did not. Returns true when the check is over.
static bool checkReopen(double now) {
    if (reopenCount == 0 || lidIsClosed) return false;
    if (reopenUntil < 0) lidOpened(now);  // the lid-open event was missed
    for (int i = reopenCount - 1; i >= 0; i--)
        if (isShowing(reopen[i])) {
            DO_LOG("built-in display %u is back", reopen[i]);
            reopen[i] = reopen[--reopenCount];
        }
    if (reopenCount > 0 && now >= reopenUntil) {
        DO_LOG("built-in display did not come back after %.0f s", REOPEN_TIME);
        reopenCount = 0;
    }
    if (reopenCount == 0) {
        reopenUntil = -1;
        return true;
    }
    if (now - lastRetry >= REOPEN_WAIT) {
        lastRetry = now;
        for (int i = 0; i < reopenCount; i++) {
            CGError err = setEnabled(reopen[i], true);
            DO_LOG("built-in display %u still dark, turning it on again: %d", reopen[i], err);
        }
    }
    return false;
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

// Called every second while any display is off or a lid check is going on.
// Returns true if something changed.
static bool tick(double now) {
    bool changed = checkReopen(now);
    if (now - lastAction < SETTLE) return changed;
    changed |= reconcile();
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
