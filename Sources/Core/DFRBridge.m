#import "DFRBridge.h"
#import <dlfcn.h>

typedef void (*BarOSDFRCloseBoxFn)(BOOL);
typedef void (*BarOSPresentPlacementFn)(id, SEL, NSTouchBar *, long long, NSTouchBarItemIdentifier);
typedef void (*BarOSPresentStandardFn)(id, SEL, NSTouchBar *, NSTouchBarItemIdentifier);
typedef void (*BarOSDismissModalFn)(id, SEL, NSTouchBar *);

void BarOSDisableCloseBox(void) {
    static dispatch_once_t onceToken;
    static BarOSDFRCloseBoxFn closeBoxFn = NULL;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen(
            "/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation",
            RTLD_LAZY
        );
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

    SEL fullWidthSel = NSSelectorFromString(
        @"presentSystemModalTouchBar:placement:systemTrayItemIdentifier:"
    );
    if ([tbClass respondsToSelector:fullWidthSel]) {
        IMP imp = [tbClass methodForSelector:fullWidthSel];
        if (imp != NULL) {
            BarOSPresentPlacementFn fn = (BarOSPresentPlacementFn)(void *)imp;
            // placement = 1 spans the full 1004x30pt Touch Bar width (like Siri).
            fn(tbClass, fullWidthSel, bar, 1, trayIdentifier);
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

    return NO;
}

void BarOSDismissTouchBar(NSTouchBar *bar) {
    Class tbClass = [NSTouchBar class];
    SEL dismissSel = NSSelectorFromString(@"dismissSystemModalTouchBar:");
    if ([tbClass respondsToSelector:dismissSel]) {
        IMP imp = [tbClass methodForSelector:dismissSel];
        if (imp != NULL) {
            BarOSDismissModalFn fn = (BarOSDismissModalFn)(void *)imp;
            fn(tbClass, dismissSel, bar);
        }
    }
}
