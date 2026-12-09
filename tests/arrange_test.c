#include "fake_coregraphics.h"
// clang-format off
#include "../Sources/core.h"
#include "../Sources/arrange.h"
// clang-format on
#include <assert.h>
#include <stdlib.h>
static struct {
    double x, y, w, h;
} scr[4] = {{0}, {-1440, 300, 1440, 900}, {0, 0, 1920, 1200}, {1920, 0, 1080, 1920}};
static int total = 2, mirror = 0;
static int nx[4], ny[4];
CGError CGGetOnlineDisplayList(uint32_t m, CGDirectDisplayID *o, uint32_t *n) {
    *n = 0;
    for (int d = total; d > 0; d--)
        o[(*n)++] = d;
    return 0;
}
int CGDisplayIsBuiltin(CGDirectDisplayID d) { return d == 1; }
int CGDisplayIsActive(CGDirectDisplayID d) { return 1; }
uint32_t CGDisplayVendorNumber(CGDirectDisplayID d) { return 1; }
CGRect CGDisplayBounds(CGDirectDisplayID d) {
    CGRect r = {{scr[d].x, scr[d].y}, {scr[d].w, scr[d].h}};
    return r;
}
CGDirectDisplayID CGDisplayMirrorsDisplay(CGDirectDisplayID d) { return d == 1 ? mirror : 0; }
CGDirectDisplayID CGMainDisplayID(void) { return 2; }
CGError CGBeginDisplayConfiguration(CGDisplayConfigRef *c) {
    *c = 0;
    return 0;
}
CGError CGCancelDisplayConfiguration(CGDisplayConfigRef c) { return 0; }
CGError CGConfigureDisplayOrigin(CGDisplayConfigRef c, CGDirectDisplayID d, int32_t x, int32_t y) {
    nx[d] = x;
    ny[d] = y;
    return 0;
}
CGError CGCompleteDisplayConfiguration(CGDisplayConfigRef c, int o) {
    for (int d = 1; d <= total; d++) {
        scr[d].x = nx[d];
        scr[d].y = ny[d];
    }
    return 0;
}
static bool touch(DisplayBox a, DisplayBox b) {
    double ox = fmin(a.x + a.w, b.x + b.w) - fmax(a.x, b.x), oy = fmin(a.y + a.h, b.y + b.h) - fmax(a.y, b.y);
    return (fabs(ox) < .5 && oy > 50) || (fabs(oy) < .5 && ox > 50);
}
int main(void) {
    CGDirectDisplayID id[16];
    DisplayBox b[16], r;
    assert(arrangeable(id, b) == 2 && id[0] == 1 && id[1] == 2);
    puts("ok  list, sorted by id");
    DisplayBox len = b[1];
    struct {
        const char *n;
        double x, y, ex, ey;
    } c[] = {{"right", 1700, 180, 1920, 150},
             {"left", -1300, -20, -1440, 0},
             {"below", 300, 1000, 240, 1200},
             {"above", 250, -700, 240, -900},
             {"bottom aligned", 2000, 290, 1920, 300}};
    for (int i = 0; i < 5; i++) {
        DisplayBox m = {c[i].x, c[i].y, 1440, 900};
        assert(snapBox(m, &len, 1, 100, false, &r));
        if (r.x != c[i].ex || r.y != c[i].ey) {
            printf("FAIL %s %g %g\n", c[i].n, r.x, r.y);
            return 1;
        }
        printf("ok  drop %s -> (%g, %g)\n", c[i].n, r.x, r.y);
    }
    srand(1);
    int none = 0;
    int seen[128] = {0};
    for (int k = 0; k < 300000; k++) {
        int n = 1 + k % 2;
        DisplayBox o[2] = {len, {scr[3].x, scr[3].y, scr[3].w, scr[3].h}};
        DisplayBox m = {rand() % 9000 - 4500, rand() % 8000 - 4000, 1440, 900}, r2;
        if (!snapBox(m, o, n, rand() % 150, k & 1, &r)) {
            none++;
            continue;
        }
        bool t = false;
        for (int i = 0; i < n; i++) {
            assert(!overlaps(r, o[i]));
            t |= touch(r, o[i]);
        }
        assert(t);
        Guide g;
        if (k & 1) {
            assert(findGuide(r, o, n, &g));
            seen[(int)g.text[0]]++;
        }
        assert(snapBox(r, o, n, 1, k & 1, &r2) && r2.x == r.x && r2.y == r.y);
    }
    assert(!none);
    puts("ok  300000 random drops: always touching, never overlapping, stable");
    assert(seen['T'] && seen['B'] && seen['L'] && seen['R'] && seen['C']);
    puts("ok  magnet: every drop lands exactly aligned; top, bottom, left, right, center all reachable");
    {
        struct {
            double x, y, ex, ey;
            const char *t;
        } q[] = {{1700, -200, 1920, 0, "Top edges aligned"},
                 {1700, 170, 1920, 150, "Centers aligned"},
                 {1900, 420, 1920, 300, "Bottom edges aligned"},
                 {-100, 1000, 0, 1200, "Left edges aligned"},
                 {800, 1300, 480, 1200, "Right edges aligned"}};
        for (int i = 0; i < 5; i++) {
            DisplayBox m = {q[i].x, q[i].y, 1440, 900};
            Guide g;
            assert(snapBox(m, &len, 1, 0, true, &r) && r.x == q[i].ex && r.y == q[i].ey &&
                   findGuide(r, &len, 1, &g) && !strcmp(g.text, q[i].t));
            printf("ok  magnet -> (%g, %g) %s, guide at %g\n", r.x, r.y, g.text, g.at);
        }
        DisplayBox s = {1920, 0, 1920, 1200};
        Guide g;
        assert(findGuide(s, &len, 1, &g) && !strcmp(g.text, "Perfectly aligned"));
        DisplayBox u = {1920, 70, 1440, 900};
        assert(!findGuide(u, &len, 1, &g));
        puts("ok  same size -> perfectly aligned; unaligned -> no guide");
    }
    b[0] = (DisplayBox){1920, 150, 1440, 900};
    assert(!applyArrangement(id, b, 2));
    assert(scr[2].x == 0 && scr[2].y == 0 && scr[1].x == 1920 && scr[1].y == 150);
    puts("ok  MacBook moved, main stays at (0,0)");
    arrangeable(id, b);
    b[1] = (DisplayBox){-1920 + 1920, -1200 + 150, 1920, 1200};
    b[0] = (DisplayBox){0, 150, 1440, 900};
    assert(!applyArrangement(id, b, 2));
    assert(scr[2].x == 0 && scr[2].y == 0 && scr[1].x == 0 && scr[1].y == 1200);
    puts("ok  main dragged: main stays at (0,0), MacBook below");
    mirror = 2;
    assert(arrangeable(id, b) == 1);
    mirror = 0;
    off[0].id = 1;
    offCount = 1;
    assert(arrangeable(id, b) == 1 && id[0] == 2);
    puts("ok  mirrored / turned-off display not offered");
}
