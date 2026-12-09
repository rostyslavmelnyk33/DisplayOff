// Logic for arranging displays. Coordinates are macOS global ones: y grows downwards.
#include <math.h>

typedef struct { double x, y, w, h; } DisplayBox;

static bool overlaps(DisplayBox a, DisplayBox b) {
    return a.x < b.x + b.w - 0.5 && b.x < a.x + a.w - 0.5 && a.y < b.y + b.h - 0.5 && b.y < a.y + a.h - 0.5;
}

static DisplayBox unionOf(const DisplayBox *b, int n) {
    double x0 = b[0].x, y0 = b[0].y, x1 = x0 + b[0].w, y1 = y0 + b[0].h;
    for (int i = 1; i < n; i++) {
        x0 = fmin(x0, b[i].x);
        y0 = fmin(y0, b[i].y);
        x1 = fmax(x1, b[i].x + b[i].w);
        y1 = fmax(y1, b[i].y + b[i].h);
    }
    return (DisplayBox){x0, y0, x1 - x0, y1 - y0};
}

// The three exact positions along a shared edge: start, end and middle of the neighbour.
static double stopAt(int i, double len, double other, double otherLen) {
    return round(i == 0 ? other : i == 1 ? other + otherLen - len : other + (otherLen - len) / 2);
}

// Free position along a shared edge: keeps enough contact for the pointer to cross,
// and settles on an exact position when it is closer than `align`.
static double slide(double pos, double len, double other, double otherLen, double align) {
    double contact = fmin(len, otherLen) * 0.2;
    pos = fmax(other - len + contact, fmin(other + otherLen - contact, pos));
    double best = pos;
    for (int i = 0; i < 3; i++) {
        double distance = fabs(stopAt(i, len, other, otherLen) - pos);
        if (distance < align) {
            align = distance;
            best = stopAt(i, len, other, otherLen);
        }
    }
    return round(best);
}

// Nearest place for `m` that touches another display and overlaps none.
// With `magnet`, only exact positions count: corner to corner or centre to centre.
static bool snapBox(DisplayBox m, const DisplayBox *others, int n, double align, bool magnet, DisplayBox *out) {
    double best = INFINITY;
    for (int i = 0; i < n; i++) {
        DisplayBox o = others[i];
        for (int side = 0; side < 4; side++)
            for (int stop = 0; stop < (magnet ? 3 : 1); stop++) {
                DisplayBox c = m;
                if (side < 2) {
                    c.x = side ? o.x + o.w : o.x - m.w;
                    c.y = magnet ? stopAt(stop, m.h, o.y, o.h) : slide(m.y, m.h, o.y, o.h, align);
                } else {
                    c.y = side == 3 ? o.y + o.h : o.y - m.h;
                    c.x = magnet ? stopAt(stop, m.w, o.x, o.w) : slide(m.x, m.w, o.x, o.w, align);
                }
                bool free = true;
                for (int k = 0; k < n; k++)
                    if (overlaps(c, others[k])) free = false;
                double distance = hypot(c.x - m.x, c.y - m.y);
                if (free && distance < best) {
                    best = distance;
                    *out = c;
                }
            }
    }
    return best < INFINITY;
}

// A line that shows how `m` is lined up with a neighbour it touches.
typedef struct {
    const char *text;
    bool horizontal;
    double at, from, to;
} Guide;

static bool findGuide(DisplayBox m, const DisplayBox *others, int n, Guide *g) {
    for (int i = 0; i < n; i++) {
        DisplayBox o = others[i];
        bool beside = (fabs(m.x + m.w - o.x) < 1 || fabs(o.x + o.w - m.x) < 1) && m.y < o.y + o.h && o.y < m.y + m.h;
        bool stacked = (fabs(m.y + m.h - o.y) < 1 || fabs(o.y + o.h - m.y) < 1) && m.x < o.x + o.w && o.x < m.x + m.w;
        if (!beside && !stacked) continue;
        double a = beside ? m.y : m.x, la = beside ? m.h : m.w, b = beside ? o.y : o.x, lb = beside ? o.h : o.w;
        bool start = fabs(a - b) < 1, end = fabs(a + la - b - lb) < 1, middle = fabs(a + la / 2 - b - lb / 2) < 1;
        if (!start && !end && !middle) continue;
        g->horizontal = beside;
        g->from = beside ? fmin(m.x, o.x) : fmin(m.y, o.y);
        g->to = beside ? fmax(m.x + m.w, o.x + o.w) : fmax(m.y + m.h, o.y + o.h);
        g->at = start == end ? b + lb / 2 : start ? b : b + lb;
        g->text = start && end ? "Perfectly aligned"
                : start        ? (beside ? "Top edges aligned" : "Left edges aligned")
                : end          ? (beside ? "Bottom edges aligned" : "Right edges aligned")
                               : "Centers aligned";
        return true;
    }
    return false;
}

// Displays that are on and not mirroring another one, ordered by ID.
static int arrangeable(CGDirectDisplayID ids[MAX_DISPLAYS], DisplayBox boxes[MAX_DISPLAYS]) {
    CGDirectDisplayID all[MAX_DISPLAYS];
    int n = realDisplays(all), count = 0;
    for (int i = 0; i < n; i++) {
        CGRect r = CGDisplayBounds(all[i]);
        if (offIndex(all[i]) >= 0 || CGDisplayMirrorsDisplay(all[i]) != 0 || r.size.width < 1) continue;
        int k = count++;
        for (; k > 0 && ids[k - 1] > all[i]; k--) {
            ids[k] = ids[k - 1];
            boxes[k] = boxes[k - 1];
        }
        ids[k] = all[i];
        boxes[k] = (DisplayBox){r.origin.x, r.origin.y, r.size.width, r.size.height};
    }
    return count;
}

// The main display is the one at (0, 0), so everything is shifted to keep it there.
static CGError applyArrangement(const CGDirectDisplayID *ids, const DisplayBox *boxes, int n) {
    int anchor = 0;
    for (int i = 0; i < n; i++)
        if (ids[i] == CGMainDisplayID()) anchor = i;
    CGDisplayConfigRef config;
    CGError err = CGBeginDisplayConfiguration(&config);
    if (err != kCGErrorSuccess) return err;
    for (int i = 0; i < n; i++) {
        err = CGConfigureDisplayOrigin(config, ids[i], (int32_t)lround(boxes[i].x - boxes[anchor].x),
                                       (int32_t)lround(boxes[i].y - boxes[anchor].y));
        if (err != kCGErrorSuccess) {
            CGCancelDisplayConfiguration(config);
            return err;
        }
    }
    return CGCompleteDisplayConfiguration(config, kCGConfigurePermanently);
}
