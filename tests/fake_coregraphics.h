#include <stdbool.h>
#include <stdint.h>
typedef uint32_t CGDirectDisplayID;
typedef int32_t CGError;
typedef struct cfg *CGDisplayConfigRef;
enum {
    kCGErrorSuccess = 0,
    kCGErrorIllegalArgument = 1001,
    kCGErrorCannotComplete = 1004,
    kCGErrorNotImplemented = 1006
};
enum { kCGConfigureForAppOnly = 0, kCGConfigureForSession = 1, kCGConfigurePermanently = 2 };
CGError CGGetOnlineDisplayList(uint32_t, CGDirectDisplayID *, uint32_t *);
int CGDisplayIsBuiltin(CGDirectDisplayID);
int CGDisplayIsActive(CGDirectDisplayID);
uint32_t CGDisplayVendorNumber(CGDirectDisplayID);
CGError CGBeginDisplayConfiguration(CGDisplayConfigRef *);
CGError CGCancelDisplayConfiguration(CGDisplayConfigRef);
CGError CGCompleteDisplayConfiguration(CGDisplayConfigRef, int);
typedef struct {
    struct {
        double x, y;
    } origin;
    struct {
        double width, height;
    } size;
} CGRect;
CGRect CGDisplayBounds(CGDirectDisplayID);
CGDirectDisplayID CGDisplayMirrorsDisplay(CGDirectDisplayID);
CGDirectDisplayID CGMainDisplayID(void);
CGError CGConfigureDisplayOrigin(CGDisplayConfigRef, CGDirectDisplayID, int32_t, int32_t);
