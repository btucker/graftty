#ifdef __APPLE__
#import <TargetConditionals.h>
#endif
#if TARGET_OS_OSX
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import "GrafttyTestWindows.h"

// Transparent, not off screen: AppKit pulls titled windows back onto the
// display and reports the rest as occluded.
__attribute__((constructor)) static void GrafttyHideTestWindows(void) {
    if (getenv("GRAFTTY_SHOW_TEST_WINDOWS") || getenv("GRAFTTY_TEST_SCREENSHOT_DIR")) return;

    Method setAlpha = class_getInstanceMethod(NSWindow.class, @selector(setAlphaValue:));
    void (*originalSetAlpha)(id, SEL, CGFloat) = (void *)method_getImplementation(setAlpha);
    method_setImplementation(setAlpha, imp_implementationWithBlock(^(NSWindow *window, CGFloat alpha) {
        originalSetAlpha(window, @selector(setAlphaValue:), 0);
    }));

    SEL initializer = @selector(initWithContentRect:styleMask:backing:defer:);
    Method init = class_getInstanceMethod(NSWindow.class, initializer);
    id (*originalInit)(id, SEL, NSRect, NSWindowStyleMask, NSBackingStoreType, BOOL) = (void *)method_getImplementation(init);
    method_setImplementation(init, imp_implementationWithBlock(
        ^id(id allocated, NSRect rect, NSWindowStyleMask style, NSBackingStoreType backing, BOOL defer) {
            NSWindow *window = originalInit(allocated, initializer, rect, style, backing, defer);
            window.alphaValue = 0;
            window.ignoresMouseEvents = YES;
            return window;
        }));
}
#endif
