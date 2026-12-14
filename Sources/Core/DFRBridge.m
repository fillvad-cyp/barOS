#import "DFRBridge.h"
#import <dlfcn.h>
#import <string.h>
#import <sys/sysctl.h>

_Static_assert(sizeof(NSInteger) == sizeof(long long), "BarOS requires 64-bit LP64 ABI (arm64 / x86_64)");

typedef void (*BarOSDFRCloseBoxFn)(BOOL);
typedef CGSize (*BarOSDFRScreenSizeFn)(void);
typedef void (*BarOSPresentPlacementFn)(id, SEL, NSTouchBar *, NSInteger, NSTouchBarItemIdentifier);
typedef void (*BarOSPresentStandardFn)(id, SEL, NSTouchBar *, NSTouchBarItemIdentifier);
typedef void (*BarOSDismissModalFn)(id, SEL, NSTouchBar *);

static void *BarOSLoadDFRFoundationHandle(void) {
    static dispatch_once_t onceToken;
    static void *dfrHandle = NULL;
    dispatch_once(&onceToken, ^{
        dfrHandle = dlopen(
            "/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation",
            RTLD_LAZY
        );
    });
    return dfrHandle;
}

static BOOL BarOSModelHasTouchBarHardware(void) {
    char model[64];
    size_t len = sizeof(model) - 1;
    memset(model, 0, sizeof(model));
    if (sysctlbyname("hw.model", model, &len, NULL, 0) != 0 || len == 0) {
        return NO;
    }
    model[sizeof(model) - 1] = '\0';

    static const char *const kTouchBarModels[] = {
        "MacBookPro13,2", // 13" 2016 Touch Bar
        "MacBookPro13,3", // 15" 2016 Touch Bar
        "MacBookPro14,2", // 13" 2017 Touch Bar
        "MacBookPro14,3", // 15" 2017 Touch Bar
        "MacBookPro15,1", // 15" 2018 / 2019 Touch Bar
        "MacBookPro15,2", // 13" 2018 / 2019 Touch Bar (4 TB3)
        "MacBookPro15,3", // 15" 2019 Vega Touch Bar
        "MacBookPro15,4", // 13" 2019 Touch Bar (2 TB3)
        "MacBookPro16,1", // 16" 2019 Touch Bar
        "MacBookPro16,2", // 13" 2020 Intel Touch Bar (4 TB3)
        "MacBookPro16,3", // 13" 2020 Intel Touch Bar (2 TB3)
        "MacBookPro16,4", // 16" 2019 (5600M) Touch Bar
        "MacBookPro17,1", // 13" M1 Touch Bar
        "Mac14,7",        // 13" M2 Touch Bar
    };

    const size_t count = sizeof(kTouchBarModels) / sizeof(kTouchBarModels[0]);
    for (size_t i = 0; i < count; i++) {
        if (strcmp(model, kTouchBarModels[i]) == 0) {
            return YES;
        }
    }
    return NO;
}

static BOOL BarOSHasTouchBarModalSelectors(void) {
    Class tbClass = [NSTouchBar class];
    if (tbClass == Nil) {
        return NO;
    }

    SEL fullWidthSel = NSSelectorFromString(
        @"presentSystemModalTouchBar:placement:systemTrayItemIdentifier:"
    );
    SEL standardSel = NSSelectorFromString(
        @"presentSystemModalTouchBar:systemTrayItemIdentifier:"
    );
    return [tbClass respondsToSelector:fullWidthSel] || [tbClass respondsToSelector:standardSel];
}

BOOL BarOSHasDFRHardware(void) {
    static dispatch_once_t onceToken;
    static BOOL hasDFR = NO;
    dispatch_once(&onceToken, ^{
        if (!BarOSModelHasTouchBarHardware()) {
            hasDFR = NO;
            return;
        }
        if (BarOSLoadDFRFoundationHandle() == NULL) {
            hasDFR = NO;
            return;
        }
        hasDFR = BarOSHasTouchBarModalSelectors();
    });
    return hasDFR;
}

static BOOL BarOSModelLacksPhysicalEsc(void) {
    char model[64];
    size_t len = sizeof(model) - 1;
    memset(model, 0, sizeof(model));
    if (sysctlbyname("hw.model", model, &len, NULL, 0) != 0 || len == 0) {
        return NO;
    }
    model[sizeof(model) - 1] = '\0';

    static const char *const kNoPhysicalEscModels[] = {
        "MacBookPro13,2",
        "MacBookPro13,3",
        "MacBookPro14,2",
        "MacBookPro14,3",
        "MacBookPro15,1",
        "MacBookPro15,2",
        "MacBookPro15,3",
        "MacBookPro15,4",
    };
    const size_t count = sizeof(kNoPhysicalEscModels) / sizeof(kNoPhysicalEscModels[0]);
    for (size_t i = 0; i < count; i++) {
        if (strcmp(model, kNoPhysicalEscModels[i]) == 0) {
            return YES;
        }
    }
    return NO;
}

CGSize BarOSGetTouchBarPlacementSize(void) {
    static dispatch_once_t onceToken;
    static CGSize cachedSize;
    dispatch_once(&onceToken, ^{
        // Physical full-width Touch Bar OLED dimensions:
        // - 2016-2019 models without physical Esc (MacBookPro13,* / 14,* / 15,*): 1085x30 pt (2170x60 px)
        // - 2019 16" (MacBookPro16,1/16,4), 2020 13" (16,2/16,3), M1 (17,1), M2 (Mac14,7): 1004x30 pt (2008x60 px)
        // Note: DFRGetScreenSize() returns 1085 even on 16" 2019, and DFRGetScreenRectForPlacement(1)
        // returns 319 inside LSUIElement GUI apps, so we compute exact hardware width + snap to
        // window.frame.width dynamically once attached in BarCanvasView.
        CGFloat height = 30.0;
        void *handle = BarOSLoadDFRFoundationHandle();
        if (handle != NULL) {
            BarOSDFRScreenSizeFn sizeFn =
                (BarOSDFRScreenSizeFn)dlsym(handle, "DFRGetScreenSize");
            if (sizeFn != NULL) {
                CGSize sz = sizeFn();
                if (sz.height >= 20.0 && sz.height <= 60.0) {
                    height = sz.height;
                }
            }
        }
        CGFloat width = BarOSModelLacksPhysicalEsc() ? 1085.0 : 1004.0;
        cachedSize = CGSizeMake(width, height);
    });
    return cachedSize;
}

void BarOSDisableCloseBox(void) {
    static dispatch_once_t onceToken;
    static BarOSDFRCloseBoxFn closeBoxFn = NULL;
    dispatch_once(&onceToken, ^{
        void *handle = BarOSLoadDFRFoundationHandle();
        if (handle != NULL) {
            closeBoxFn = (BarOSDFRCloseBoxFn)dlsym(
                handle,
                "DFRSystemModalShowsCloseBoxWhenFrontMost"
            );
        }
    });
    if (closeBoxFn != NULL) {
        closeBoxFn(NO);
    }
}

BOOL BarOSPresentFullWidthTouchBar(NSTouchBar *bar, NSString *trayIdentifier) {
    Class tbClass = [NSTouchBar class];
    if (tbClass == Nil) {
        return NO;
    }

    @try {
        SEL fullWidthSel = NSSelectorFromString(
            @"presentSystemModalTouchBar:placement:systemTrayItemIdentifier:"
        );
        if ([tbClass respondsToSelector:fullWidthSel]) {
            IMP imp = [tbClass methodForSelector:fullWidthSel];
            if (imp != NULL) {
                BarOSPresentPlacementFn fn = (BarOSPresentPlacementFn)(void *)imp;
                // placement = 1 spans the full Touch Bar width (like Siri).
                fn(tbClass, fullWidthSel, bar, (NSInteger)1, trayIdentifier);
                return YES;
            }
        }

        SEL standardSel = NSSelectorFromString(
            @"presentSystemModalTouchBar:systemTrayItemIdentifier:"
        );
        if ([tbClass respondsToSelector:standardSel]) {
            IMP imp = [tbClass methodForSelector:standardSel];
            if (imp != NULL) {
                BarOSPresentStandardFn fn = (BarOSPresentStandardFn)(void *)imp;
                fn(tbClass, standardSel, bar, trayIdentifier);
                return YES;
            }
        }
    } @catch (NSException *exception) {
        (void)exception;
        return NO;
    }

    return NO;
}

void BarOSDismissTouchBar(NSTouchBar *bar) {
    Class tbClass = [NSTouchBar class];
    if (tbClass == Nil) {
        return;
    }

    @try {
        SEL dismissSel = NSSelectorFromString(@"dismissSystemModalTouchBar:");
        if ([tbClass respondsToSelector:dismissSel]) {
            IMP imp = [tbClass methodForSelector:dismissSel];
            if (imp != NULL) {
                BarOSDismissModalFn fn = (BarOSDismissModalFn)(void *)imp;
                fn(tbClass, dismissSel, bar);
            }
        }
    } @catch (NSException *exception) {
        (void)exception;
    }
}
