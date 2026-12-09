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
uint32_t CGDisplayVendorNumber(CGDirectDisplayID d) { return d == 99 ? 0x756E6B6E : d == 1 ? 0x610 : 0x30AE; }
static int pid = -1;
static bool pen;
CGError CGBeginDisplayConfiguration(CGDisplayConfigRef *c) {
    *c = 0;
    return 0;
}
CGError CGCancelDisplayConfiguration(CGDisplayConfigRef c) { return 0; }
static CGError conf(CGDisplayConfigRef c, CGDirectDisplayID d, bool e) {
    if (hw[d].enabled == e)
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
}
