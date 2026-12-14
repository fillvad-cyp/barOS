#ifndef BAROS_DFR_BRIDGE_H
#define BAROS_DFR_BRIDGE_H

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

/// Returns YES if the current Mac has physical Touch Bar (DFR) hardware,
/// DFRFoundation can be loaded, and NSTouchBar modal selectors are available.
/// Safe to call on non-Touch-Bar Macs (returns NO without crashing).
BOOL BarOSHasDFRHardware(void);

/// Returns the exact logical point size of the full-width Touch Bar surface (placement = 1),
/// e.g. 1004x30 pt on MacBook Pro 16" (2019), 13" (2020), M1/M2 (with physical Esc),
/// or 1085x30 pt on 2016–2019 13"/15" models without a physical Esc key.
CGSize BarOSGetTouchBarPlacementSize(void);

/// Hides the system modal close ("X") button when BarOS's full-width Touch Bar is frontmost.
void BarOSDisableCloseBox(void);

/// Presents the given NSTouchBar as a full-width system modal Touch Bar (placement = 1),
/// falling back to the standard system modal selector if needed.
BOOL BarOSPresentFullWidthTouchBar(NSTouchBar *bar, NSString *trayIdentifier);

/// Dismisses a previously presented system modal NSTouchBar.
void BarOSDismissTouchBar(NSTouchBar *bar);

NS_ASSUME_NONNULL_END

#endif /* BAROS_DFR_BRIDGE_H */
