#ifndef BAROS_DFR_BRIDGE_H
#define BAROS_DFR_BRIDGE_H

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

/// Hides the system modal close ("X") button when BarOS's full-width Touch Bar is frontmost.
void BarOSDisableCloseBox(void);

/// Presents the given NSTouchBar as a full-width system modal Touch Bar (placement = 1),
/// falling back to the standard system modal selector if needed.
BOOL BarOSPresentFullWidthTouchBar(NSTouchBar *bar, NSString *trayIdentifier);

/// Dismisses a previously presented system modal NSTouchBar.
void BarOSDismissTouchBar(NSTouchBar *bar);

NS_ASSUME_NONNULL_END

#endif /* BAROS_DFR_BRIDGE_H */
