#include "fake_coregraphics.h"
// clang-format off
#include "../Sources/core.h"
// clang-format on
#include <assert.h>
// A pretend WindowServer: 1 = built-in, 2 = external, 99 = phantom
static struct {
    bool plugged, enabled;
} hw[100];
static int failNext;
static bool phantom = true;
static bool absentFails;   // macOS refuses to change a display that is not there (lid closed)
static bool phantomReal;   // the phantom display looks like a real one
static int changes;        // how many display changes macOS applied
static bool vis(int d) { return hw[d].plugged && hw[d].enabled; }
CGError CGGetOnlineDisplayList(uint32_t m, CGDirectDisplayID *o, uint32_t *n) {
    *n = 0;
    for (int d = 1; d < 99; d++)
        if (vis(d))
            o[(*n)++] = d;
    if (!*n && phantom)
        o[(*n)++] = 99;
    return 0;
}
int CGDisplayIsBuiltin(CGDirectDisplayID d) { return d == 1; }
int CGDisplayIsActive(CGDirectDisplayID d) { return d == 99 || vis(d); }
uint32_t CGDisplayVendorNumber(CGDirectDisplayID d) { return d == 99 ? (phantomReal ? 0x1234 : 0x756E6B6E) : d == 1 ? 0x610 : 0x30AE; }
static int pid = -1;
static bool pen;
CGError CGBeginDisplayConfiguration(CGDisplayConfigRef *c) {
    *c = 0;
    return 0;
}
CGError CGCancelDisplayConfiguration(CGDisplayConfigRef c) { return 0; }
static CGError conf(CGDisplayConfigRef c, CGDirectDisplayID d, bool e) {
    if (hw[d].enabled == e || (absentFails && !hw[d].plugged))
        return 1001;
    pid = d;
    pen = e;
    return 0;
}
CGError CGCompleteDisplayConfiguration(CGDisplayConfigRef c, int o) {
    if (failNext) {
        failNext--;
        return 1014;
    }
    hw[pid].enabled = pen;
    changes++;
    return 0;
}
static double t;
static void reset(void) {
    memset(hw, 0, sizeof hw);
    hw[1].plugged = hw[1].enabled = hw[2].plugged = hw[2].enabled = 1;
    offCount = 0;
    lastAction = -1000;
    missingSince = graceUntil = -1;
    failNext = 0;
    absentFails = phantomReal = false;
    changes = 0;
    reopenCount = 0;
    reopenUntil = lastRetry = -1;
    lidIsClosed = false;
    t = 100;
    configureEnabled = conf;
}
static void run(double s) {
    for (double e = t + s; t < e; t += 1)
        tick(t);
}
static double until(int d, double max) {
    double s = t;
    while (t - s < max && !vis(d)) {
        tick(t);
        t += 1;
    }
    return t - s;
}
int main(void) {
    reset();
    assert(!turnOff(1, "b", t));
    assert(!vis(1));
    run(60);
    assert(!vis(1) && offCount == 1);
    puts("ok  turned off and stays off");
    hw[2].plugged = 0;
    double d = until(1, 30);
    assert(vis(1));
    printf("ok  cable unplugged -> back on after ~%.0f s\n", d);
    run(5);
    assert(offCount == 0);
    reset();
    phantom = false;
    turnOff(1, "b", t);
    run(10);
    hw[2].plugged = 0;
    until(1, 30);
    assert(vis(1));
    phantom = true;
    puts("ok  same without a phantom display");
    reset();
    turnOff(1, "b", t);
    hw[2].plugged = 0;
    d = until(1, 30);
    assert(vis(1));
    printf("ok  unplugged right after turning off (~%.0f s)\n", d);
    reset();
    turnOff(1, "b", t);
    run(10);
    hw[2].plugged = 0;
    failNext = 3;
    d = until(1, 60);
    assert(vis(1));
    printf("ok  macOS refuses 3 times -> retried, back on (~%.0f s)\n", d);
    reset();
    hw[2].plugged = 0;
    assert(turnOff(1, "b", t) == 1004 && vis(1));
    puts("ok  the last screen cannot be turned off");
    reset();
    assert(!turnOff(2, "l", t));
    assert(turnOff(1, "b", t) == 1004 && vis(1));
    puts("ok  both screens cannot be turned off");
    assert(!turnOn(2, t) && vis(2) && offCount == 0);
    puts("ok  external turned on by hand");
    reset();
    turnOff(1, "b", t);
    run(5);
    assert(!turnOn(1, t) && vis(1));
    run(5);
    assert(offCount == 0);
    puts("ok  built-in turned on by hand");
    reset();
    turnOff(1, "b", t);
    run(10);
    hw[2].plugged = 0;
    run(1);
    hw[2].plugged = 1;
    run(20);
    assert(!vis(1));
    puts("ok  a brief signal loss changes nothing");
    reset();
    turnOff(1, "b", t);
    run(10);
    graceUntil = t + 5;
    hw[2].plugged = 0;
    run(4);
    hw[2].plugged = 1;
    run(20);
    assert(!vis(1));
    puts("ok  monitor slow to wake -> state kept");
    reset();
    turnOff(1, "b", t);
    run(10);
    graceUntil = t + 5;
    hw[2].plugged = 0;
    d = until(1, 30);
    assert(vis(1));
    printf("ok  unplugged during sleep -> back on ~%.0f s after wake\n", d);
    reset();
    failNext = 1;
    assert(turnOff(1, "b", t) == 1014 && offCount == 0 && vis(1));
    puts("ok  macOS refuses to turn off");
    reset();
    turnOff(1, "b", t);
    hw[1].enabled = 1;
    run(5);
    assert(offCount == 0);
    puts("ok  macOS turned it on itself -> list updated");
    reset();
    turnOff(2, "l", t);
    hw[2].plugged = 0;
    run(10);
    turnOn(2, t);
    assert(offCount == 0 && vis(1));
    puts("ok  a turned-off external was unplugged");
    reset();
    assert(!turnOff(1, "b", t));
    t += 1;
    assert(!turnOn(1, t) && vis(1) && offCount == 1);
    t += 1;
    assert(!turnOff(1, "b", t) && !vis(1) && offCount == 1);
    run(20);
    assert(!vis(1));
    hw[2].plugged = 0;
    until(1, 30);
    assert(vis(1));
    puts("ok  quick off-on-off, then unplugged");
    reset();
    turnOff(1, "b", t);
    assert(!turnOff(1, "b", t) && offCount == 1 && !vis(1));
    puts("ok  turned off twice");
    reset();
    turnOff(1, "b", t);
    t += .5;
    assert(!turnOn(1, t));
    assert(turnOff(2, "l", t) == 1004 && vis(2));
    puts("ok  external stays on until the built-in is back");
    // The lid: closing it unplugs the built-in screen, opening it plugs it back in.
    #define CLOSE_LID() (hw[1].plugged = 0, lidIsClosed = true, lidClosed(t))
    #define OPEN_LID() (hw[1].plugged = 1, lidIsClosed = false, lidOpened(t))

    // The reported case: lid closed at the desk, cable unplugged, lid opened elsewhere.
    for (int variant = 0; variant < 4; variant++) {
        reset();
        absentFails = variant & 1;  // macOS may refuse the change while the lid is closed
        phantomReal = variant & 2;  // and the phantom display may look real
        assert(!turnOff(1, "b", t));
        run(30);
        CLOSE_LID();
        run(5);
        assert(vis(2));
        hw[2].plugged = 0;  // cable out, the Mac sleeps
        graceUntil = t + 15;
        t += 3600;          // the clock stops during sleep, but tests can skip ahead
        OPEN_LID();
        graceUntil = t + 5;
        double d = until(1, 40);
        assert(vis(1));
        run(40);
        assert(offCount == 0 && reopenCount == 0);
        printf("ok  lid closed, unplugged, opened elsewhere -> screen on after %.0f s (%s%s)\n", d,
               absentFails ? "macOS refused while closed" : "turned on while closed",
               phantomReal ? ", phantom looks real" : "");
    }

    reset();
    assert(!turnOff(1, "b", t));
    run(10);
    CLOSE_LID();
    run(10);
    assert(vis(2) && offCount == 0);
    OPEN_LID();
    run(40);
    assert(vis(1) && vis(2) && reopenCount == 0);
    puts("ok  lid closed and opened at the desk -> both screens on");

    reset();
    assert(!turnOff(1, "b", t));
    run(10);
    absentFails = true;
    CLOSE_LID();
    run(10);
    OPEN_LID();
    until(1, 40);
    assert(reopenCount == 1);     // the app has not seen it come back yet
    assert(!turnOff(1, "b", t));  // and the user turns it off again right away
    run(40);
    assert(!vis(1) && offCount == 1);
    puts("ok  turned off again right after opening -> stays off");

    reset();
    assert(!turnOff(1, "b", t));
    run(10);
    absentFails = true;
    CLOSE_LID();
    run(10);
    hw[1].plugged = 0;  // the screen never comes back
    lidIsClosed = false;
    lidOpened(t);
    run(60);
    assert(reopenCount == 0);
    int before = changes;
    run(60);
    assert(changes == before);
    puts("ok  screen never comes back -> gives up after 30 s, no endless retries");

    reset();
    assert(!turnOff(1, "b", t));
    run(10);
    absentFails = true;
    CLOSE_LID();
    run(10);
    hw[1].plugged = 1;  // lid opened, but the event was missed
    lidIsClosed = false;
    assert(until(1, 40) < 40);
    puts("ok  lid-open event missed -> still turned on");

    reset();
    assert(!turnOff(1, "b", t));
    run(10);
    CLOSE_LID();
    before = changes;
    CLOSE_LID();
    run(20);
    assert(changes == before);
    OPEN_LID();
    run(20);
    assert(changes == before && vis(1));
    puts("ok  no needless display changes when the screen comes back by itself");

    reset();
    assert(!turnOff(2, "l", t));
    run(10);
    CLOSE_LID();
    assert(offCount == 1 && !vis(2));
    puts("ok  closing the lid leaves a turned-off external alone");
}
