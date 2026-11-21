#include "nswindow.hpp"

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <dlfcn.h>

#include <sys/sysctl.h>

#include <cstring>
#include <vector>

#include <qcoreapplication.h>
#include <qelapsedtimer.h>
#include <qevent.h>
#include <qhash.h>
#include <qlogging.h>
#include <qpoint.h>
#include <qregion.h>
#include <qscreen.h>
#include <qtypes.h>
#include <qwindow.h>
#include <qwindowdefs.h>

namespace qs::cocoa {

namespace {

struct PanelConfig {
	PanelLayer layer = PanelLayer::Top;
	bool focusable = false;
	/// See setPanelInputEnabled.
	bool acceptsInput = true;
};

QHash<WId, PanelConfig>& panelConfigs() {
	static QHash<WId, PanelConfig> configs;
	return configs;
}

/// How long a cooperative activation request is given to land before the
/// deprecated one is used instead. Activation is asynchronous, and a granted
/// request lands within a frame; a refused one never does (measured: still
/// not frontmost 1.5s later), so this is the whole cost of trying it first.
constexpr auto ACTIVATION_GRACE_NS = int64_t(50) * NSEC_PER_MSEC;

/// The application that was frontmost when a focusable panel took focus, so it
/// can be handed back on close. Stored as a pid to avoid holding a strong
/// reference to another process's NSRunningApplication.
pid_t previousFrontmostPid = 0;

/// Set while a panel has asked for activation and not yet given it back, so an
/// activation that arrives without one can be told apart from a requested one.
bool activationRequested = false;

/// Whoever was frontmost when this process was loaded, before Qt had a chance
/// to activate it. Read from a static initialiser: by the time any of our
/// code runs on purpose, Qt's cocoa plugin has already made the process a
/// regular application and LaunchServices has already brought it to front.
pid_t frontmostAtLaunch = 0;

__attribute__((constructor)) void recordFrontmostAtLaunch() {
	auto* app = NSWorkspace.sharedWorkspace.frontmostApplication;
	if (app != nil && app.processIdentifier != getpid()) frontmostAtLaunch = app.processIdentifier;
}

/// Whether panels are currently held inert because a screen capture owns the
/// screen. See syncCaptureInertness.
bool captureInert = false;

/// Sticky: a hidden panel releases its native window (see
/// CocoaPanelWindow::releaseHiddenGraphics), so the registry can be empty
/// between shows without the process having stopped being a shell.
bool shellProcess = false;

void logActivation(const char* what, pid_t pid, NSWindow* window) {
	qInfo("cocoa: activation %s pid=%d frontmost=%d active=%d visible=%d canKey=%d key=%d", what,
	      (int) pid, (int) NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier,
	      (int) NSApp.isActive, (int) window.isVisible, (int) window.canBecomeKeyWindow,
	      (int) window.isKeyWindow);
}

/// Hand activation to @p pid. On macOS 14 an application activates only when
/// the active one yields to it, which is what the yield does; the request that
/// follows is then honoured rather than deferred. Returns false if the app is
/// gone.
bool handActivationTo(pid_t pid) {
	auto* app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
	if (app == nil || app.terminated) return false;

	if (@available(macOS 14.0, *)) {
		[NSApp yieldActivationToApplication:app];
	}

	return [app activateWithOptions:0];
}

/// Activation that arrived while no panel had asked for it.
///
/// Qt's cocoa plugin turns a command-line-launched process into a regular
/// application as it starts, and LaunchServices then brings it to front --
/// so a shell took the keyboard away from whatever the user was typing into
/// the moment it launched, before the first panel existed and switched the
/// policy back to accessory. The activation lands after that switch, which is
/// why it is caught here rather than in becomeShellProcess. Only the first
/// one: later unrequested activations are the user clicking into a focusable
/// panel, which is exactly what activation is for.
void releaseStartupActivation() {
	static auto handled = false;
	if (handled || activationRequested) return;
	handled = true;

	auto pid = frontmostAtLaunch;
	if (pid != 0 && handActivationTo(pid)) {
		logActivation("released at startup", pid, NSApp.keyWindow);
	} else {
		[NSApp deactivate];
		logActivation("released at startup (deactivate)", pid, NSApp.keyWindow);
	}
}

NSView* viewFor(WId view) { return view == 0 ? nil : reinterpret_cast<NSView*>(view); }

NSWindow* windowFor(WId view) { return [viewFor(view) window]; }

CGWindowLevel levelFor(PanelLayer layer) {
	switch (layer) {
	case PanelLayer::Desktop: return CGWindowLevelForKey(kCGDesktopWindowLevelKey);
	case PanelLayer::Bottom: return CGWindowLevelForKey(kCGDesktopIconWindowLevelKey);
	case PanelLayer::Top: return 26; // Above MenuBarAgent (25) on macOS 27 so it renders and receives clicks on top of the menu bar
	case PanelLayer::Overlay: return CGShieldingWindowLevel() + 1;
	}

	return 26;
}

static NSRect unconstrainedFrameRect(id, SEL, NSRect frameRect, NSScreen*) {
	return frameRect;
}

static IMP originalCanBecomeKeyWindow = nullptr;

static BOOL panelCanBecomeKeyWindow(id self, SEL _cmd) {
	auto* window = static_cast<NSWindow*>(self);
	for (auto it = panelConfigs().begin(); it != panelConfigs().end(); ++it) {
		if (windowFor(it.key()) == window) {
			return it->focusable ? YES : NO;
		}
	}
	if (originalCanBecomeKeyWindow != nullptr) {
		return reinterpret_cast<BOOL (*)(id, SEL)>(originalCanBecomeKeyWindow)(self, _cmd);
	}
	return YES;
}

static void ensureKeyWindowSwizzle() {
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		Method m = class_getInstanceMethod([NSWindow class], @selector(canBecomeKeyWindow));
		if (m) {
			originalCanBecomeKeyWindow = method_getImplementation(m);
			method_setImplementation(m, (IMP)panelCanBecomeKeyWindow);
		}
	});
}

static void ensureUnconstrainedFrame() {
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		Method m = class_getInstanceMethod([NSWindow class], @selector(constrainFrameRect:toScreen:));
		if (m) {
			method_setImplementation(m, (IMP)unconstrainedFrameRect);
		}
	});
}

typedef int CGSConnectionID;
typedef uint64_t CGSSpaceID;

static CGSConnectionID (*p_SLSMainConnectionID)(void) = nullptr;
static CGSSpaceID (*p_SLSSpaceCreate)(CGSConnectionID, int, int) = nullptr;
static void (*p_SLSSpaceSetAbsoluteLevel)(CGSConnectionID, CGSSpaceID, int) = nullptr;
static void (*p_SLSShowSpaces)(CGSConnectionID, CFArrayRef) = nullptr;
static void (*p_CGSAddWindowsToSpaces)(CGSConnectionID, CFArrayRef, CFArrayRef) = nullptr;
static void (*p_CGSRemoveWindowsFromSpaces)(CGSConnectionID, CFArrayRef, CFArrayRef) = nullptr;

static CGSSpaceID sOverlaySpace = 0;

static void ensureSkyLightSpaceFunctions() {
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		void* handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
		if (handle != nullptr) {
			p_SLSMainConnectionID = reinterpret_cast<CGSConnectionID (*)(void)>(dlsym(handle, "SLSMainConnectionID"));
			p_SLSSpaceCreate = reinterpret_cast<CGSSpaceID (*)(CGSConnectionID, int, int)>(dlsym(handle, "SLSSpaceCreate"));
			p_SLSSpaceSetAbsoluteLevel = reinterpret_cast<void (*)(CGSConnectionID, CGSSpaceID, int)>(dlsym(handle, "SLSSpaceSetAbsoluteLevel"));
			p_SLSShowSpaces = reinterpret_cast<void (*)(CGSConnectionID, CFArrayRef)>(dlsym(handle, "SLSShowSpaces"));
			p_CGSAddWindowsToSpaces = reinterpret_cast<void (*)(CGSConnectionID, CFArrayRef, CFArrayRef)>(dlsym(handle, "CGSAddWindowsToSpaces"));
			p_CGSRemoveWindowsFromSpaces = reinterpret_cast<void (*)(CGSConnectionID, CFArrayRef, CFArrayRef)>(dlsym(handle, "CGSRemoveWindowsFromSpaces"));
		}
	});
}

static CGSSpaceID getOrCreateOverlaySpace() {
	ensureSkyLightSpaceFunctions();
	if (sOverlaySpace != 0) return sOverlaySpace;
	if (p_SLSMainConnectionID == nullptr || p_SLSSpaceCreate == nullptr || p_SLSSpaceSetAbsoluteLevel == nullptr || p_SLSShowSpaces == nullptr) {
		return 0;
	}

	auto cid = p_SLSMainConnectionID();
	sOverlaySpace = p_SLSSpaceCreate(cid, 1, 0);
	p_SLSSpaceSetAbsoluteLevel(cid, sOverlaySpace, 400);

	NSArray* spaces = @[@(sOverlaySpace)];
	p_SLSShowSpaces(cid, (__bridge CFArrayRef)spaces);
	return sOverlaySpace;
}

void addWindowToOverlaySpace(uint32_t wid) {
	if (wid == 0) return;
	ensureSkyLightSpaceFunctions();
	auto sid = getOrCreateOverlaySpace();
	if (sid == 0 || p_CGSAddWindowsToSpaces == nullptr || p_SLSMainConnectionID == nullptr) return;

	auto cid = p_SLSMainConnectionID();
	NSArray* windows = @[@(wid)];
	NSArray* spaces = @[@(sid)];
	p_CGSAddWindowsToSpaces(cid, (__bridge CFArrayRef)windows, (__bridge CFArrayRef)spaces);
}

void removeWindowFromOverlaySpace(uint32_t wid) {
	if (wid == 0 || sOverlaySpace == 0) return;
	ensureSkyLightSpaceFunctions();
	if (p_CGSRemoveWindowsFromSpaces == nullptr || p_SLSMainConnectionID == nullptr) return;

	auto cid = p_SLSMainConnectionID();
	NSArray* windows = @[@(wid)];
	NSArray* spaces = @[@(sOverlaySpace)];
	p_CGSRemoveWindowsFromSpaces(cid, (__bridge CFArrayRef)windows, (__bridge CFArrayRef)spaces);
}

void applyConfig(WId view, const PanelConfig& config) {
	auto* window = windowFor(view);
	if (window == nil) return;

	// The costly writes below are skipped when they would change nothing. This
	// runs for every panel on every application activation change, and opening
	// the overlay activates the shell and closing it deactivates it -- so the
	// common case is a dozen panels reconfigured to exactly what they already
	// were. Reading a property is free; assigning level reorders the window
	// server's list and assigning styleMask rebuilds the window's frame view.
	auto level = levelFor(config.layer);
	if (window.level != level) window.level = level;

	// Sticky across spaces, unmoved by Mission Control, skipped by cmd-tab, and
	// allowed over other applications' full screen spaces.
	auto behavior = NSWindowCollectionBehaviorCanJoinAllSpaces
	              | NSWindowCollectionBehaviorStationary
	              | NSWindowCollectionBehaviorIgnoresCycle
	              | NSWindowCollectionBehaviorFullScreenAuxiliary;
	if (window.collectionBehavior != behavior) window.collectionBehavior = behavior;

	window.opaque = NO;
	window.backgroundColor = NSColor.clearColor;
	window.hasShadow = NO;
	window.movableByWindowBackground = NO;
	if (config.layer == PanelLayer::Overlay) {
		window.canBecomeVisibleWithoutLogin = YES;
		window.level = CGShieldingWindowLevel() + 1;
		addWindowToOverlaySpace((uint32_t)window.windowNumber);
		[window orderFrontRegardless];
	}

	// Hover must not depend on being the active application. A shell process is
	// an accessory and never activates, and AppKit only delivers mouse-moved
	// events to a window whose application is active -- so without this, a bar's
	// hover popups open only while something else keeps handing focus to the
	// panel. Under a focus-follows-mouse window manager that is exactly what
	// happens, and because a non-activating panel cannot hold focus, the focus is
	// immediately returned and the hover is lost: the popup opens and closes
	// several times a second for as long as the pointer rests on the module.
	// Taking moved events directly makes hover independent of focus entirely.
	window.acceptsMouseMovedEvents = YES;

	// Nothing below reaches a panel while a screenshot is being composed. The
	// tracking area installed further down is NSTrackingActiveAlways, so real
	// pointer movement is delivered to it whatever is in front of the panel --
	// taking the window out of AppKit's hit-testing is what actually stops it.
	// The same switch is the panel's input mask (setPanelInputEnabled).
	auto ignores = captureInert || !config.acceptsInput;
	if (window.ignoresMouseEvents != ignores) window.ignoresMouseEvents = ignores;

	// acceptsMouseMovedEvents alone is not enough. Qt installs its own tracking
	// area with NSTrackingActiveInActiveApp, so hover only works once something
	// has made this process the active application -- which is why the bar had to
	// be clicked before its dropdowns would open on hover. A shell is an accessory
	// and never becomes active on its own, so it needs a tracking area that is
	// live regardless. The owner is Qt's own content view, so its existing
	// mouseEntered/mouseExited/mouseMoved handlers do the work and Qt sees exactly
	// the events it would see on any other platform.
	if (auto* view = window.contentView; view != nil) {
		auto alreadyInstalled = NO;
		for (NSTrackingArea* existing in view.trackingAreas) {
			if (existing.userInfo[@"quickshell"] != nil) {
				alreadyInstalled = YES;
				break;
			}
		}

		if (!alreadyInstalled) {
			auto options = NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved
			             | NSTrackingActiveAlways | NSTrackingInVisibleRect;

			auto* area = [[NSTrackingArea alloc] initWithRect:NSZeroRect
			                                          options:options
			                                            owner:view
			                                         userInfo:@{@"quickshell": @YES}];
			[view addTrackingArea:area];
		}
	}

	if ([window isKindOfClass:[NSPanel class]]) {
		auto* panel = static_cast<NSPanel*>(window);

		if (config.layer == PanelLayer::Overlay) {
			panel.styleMask &= ~NSWindowStyleMaskNonactivatingPanel;
			panel.becomesKeyOnlyIfNeeded = NO;
		} else {
			panel.styleMask |= NSWindowStyleMaskNonactivatingPanel;
			panel.becomesKeyOnlyIfNeeded = !config.focusable;
		}
		panel.hidesOnDeactivate = NO;
	}

	// A panel that asked for no keyboard focus must be incapable of holding it,
	// not merely reluctant. AppKit returns NO from canBecomeKeyWindow for a
	// borderless window, and that is the only part of this AX-visible to a window
	// manager: under focus-follows-mouse, yabai focuses whatever sits under the
	// pointer, and a bar spanning the top edge is crossed constantly. Focusing it
	// leaves the user's focus nowhere -- a shell panel is not a place focus can
	// live -- so the next application does not autofocus until it is clicked.
	// becomesKeyOnlyIfNeeded does not cover this: it governs clicks, not a
	// programmatic focus request. Panels that do want keys (the overview's search
	// field, the sidebars) set keyboardFocus and are left alone.
	if (!config.focusable && window.styleMask != NSWindowStyleMaskBorderless) {
		window.styleMask = NSWindowStyleMaskBorderless;
	}
}

} // namespace

namespace {

/// end-4's Hyprland curves, verbatim from hyprland/general.lua. Hyprland beziers
/// carry the two control points of a cubic from (0,0) to (1,1), which is exactly
/// what CAMediaTimingFunction takes.
CAMediaTimingFunction* emphasizedDecelCurve() {
	return [CAMediaTimingFunction functionWithControlPoints:0.05f:0.7f:0.1f:1.0f];
}

CAMediaTimingFunction* menuAccelCurve() {
	return [CAMediaTimingFunction functionWithControlPoints:0.52f:0.03f:0.72f:0.08f];
}

CAMediaTimingFunction* menuDecelCurve() {
	return [CAMediaTimingFunction functionWithControlPoints:0.1f:1.0f:0.0f:1.0f];
}

CAMediaTimingFunction* stallCurve() {
	return [CAMediaTimingFunction functionWithControlPoints:1.0f:-0.1f:0.7f:0.85f];
}

/// Build a transform that scales a layer about its centre, whatever its
/// anchorPoint happens to be -- AppKit and Qt do not agree on that default.
CATransform3D popinTransform(CALayer* layer, double scale) {
	auto bounds = layer.bounds;
	auto anchor = layer.anchorPoint;

	auto dx = bounds.size.width * (0.5 - anchor.x);
	auto dy = bounds.size.height * (0.5 - anchor.y);

	auto transform = CATransform3DMakeTranslation(dx * (1 - scale), dy * (1 - scale), 0);
	return CATransform3DScale(transform, scale, scale, 1);
}

// Hyprland animation speeds are in deciseconds. These are end-4's, unmodified.
constexpr auto LAYERS_IN_S = 0.27;      // layersIn      speed 2.7
constexpr auto LAYERS_OUT_S = 0.24;     // layersOut     speed 2.4
constexpr auto FADE_IN_S = 0.05;        // fadeLayersIn  speed 0.5
constexpr auto FADE_OUT_S = 0.27;       // fadeLayersOut speed 2.7
constexpr auto POPIN_IN_SCALE = 0.93;   // popin 93%
constexpr auto POPIN_OUT_SCALE = 0.94;  // popin 94%

} // namespace

void animatePanel(WId view, bool opening) {
	auto* window = windowFor(view);
	if (window == nil) return;

	auto* contentView = window.contentView;
	if (contentView == nil) return;

	contentView.wantsLayer = YES;
	auto* layer = contentView.layer;
	if (layer == nil) return;

	// The scale is applied to the rendered layer, NOT to the window frame.
	// Resizing the window makes Qt Quick re-lay-out the contents on every tick --
	// mid-animation a sidebar's rows visibly collapse from labelled tiles to bare
	// icons and back, which is nothing like the compositor scaling a finished
	// surface, and the repeated relayout is what makes a content-heavy popup like
	// the resource readout hitch. Hyprland's popin transforms the surface as a
	// texture, so the layout never changes; this does the same.
	auto from = popinTransform(layer, opening ? POPIN_IN_SCALE : 1.0);
	auto to = popinTransform(layer, opening ? 1.0 : POPIN_OUT_SCALE);

	auto* scale = [CABasicAnimation animationWithKeyPath:@"transform"];
	scale.fromValue = [NSValue valueWithCATransform3D:from];
	scale.toValue = [NSValue valueWithCATransform3D:to];
	scale.duration = opening ? LAYERS_IN_S : LAYERS_OUT_S;
	scale.timingFunction = opening ? emphasizedDecelCurve() : menuAccelCurve();
	scale.removedOnCompletion = NO;
	scale.fillMode = kCAFillModeForwards;

	layer.transform = to;
	[layer addAnimation:scale forKey:@"quickshell.popin"];

	// The fade is a separate animation upstream with its own curve and its own
	// length -- fadeLayersIn is over in 50ms while the popin is still growing for
	// another 220ms, and on the way out the fade outlasts the shrink. Folding
	// them into one would average that away.
	// ponytail: no fade on open. Measured: a panel was left at alpha 0.00 while
	// correctly placed, sized, levelled and visible=1 -- the bar simply gone from
	// a healthy, error-free process. Zeroing alpha first means every path where
	// the fade does not run strands the panel invisible, and settlePanel only
	// rescues it if the timer still has a cycle to run. fadeLayersIn is 50ms and
	// was measured at 1-3 frames, so being opaque immediately loses nothing
	// anyone can see. The close fade is safe: the window is hidden at the end of
	// it and settlePanel resets alpha before it is shown again.
	if (opening) {
		window.alphaValue = 1.0;
	} else {
		[NSAnimationContext runAnimationGroup:^(NSAnimationContext* context) {
		  context.duration = FADE_OUT_S;
		  context.timingFunction = stallCurve();
		  window.animator.alphaValue = 0.0;
		}
		    completionHandler:nil];
	}
}

void settlePanel(WId view) {
	auto* window = windowFor(view);
	if (window == nil) return;

	// Drop the popin transform, or the panel is left permanently scaled: the
	// animation is added with fillMode forwards so it holds its final value.
	auto* layer = window.contentView.layer;
	if (layer != nil) {
		[layer removeAnimationForKey:@"quickshell.popin"];
		layer.transform = CATransform3DIdentity;
	}

	[NSAnimationContext runAnimationGroup:^(NSAnimationContext* context) {
	  context.duration = 0;
	  window.animator.alphaValue = 1.0;
	}
	    completionHandler:nil];

	window.alphaValue = 1.0;
}

namespace {

/// Re-apply native state to every registered window.
void reapplyPanels() {
	auto& configs = panelConfigs();
	for (auto it = configs.cbegin(); it != configs.cend(); ++it) {
		applyConfig(it.key(), it.value());
	}
}

/// Run without a dock icon or application menu bar.
void setAccessoryActivationPolicy() {
	[NSApplication.sharedApplication setActivationPolicy:NSApplicationActivationPolicyAccessory];
}

/// Unbind cmd-Q from the Quit item Qt installs by default.
///
/// A shell is not an app you quit by reflex. Qt's cocoa plugin always builds an
/// application menu whose Quit item is wired to cmd-Q, so a stray cmd-Q aimed at
/// whatever happened to hold key status could tear the whole shell down. Quit
/// stays available through the CLI and IPC.
void stripQuitKeyEquivalent() {
	// Qt builds its application menu lazily, so do this after the current turn
	// of the run loop rather than racing it.
	dispatch_async(dispatch_get_main_queue(), ^{
	  auto* mainMenu = NSApplication.sharedApplication.mainMenu;
	  if (mainMenu == nil || mainMenu.numberOfItems == 0) return;

	  // The application menu is always the first item's submenu.
	  auto* appMenu = [mainMenu itemAtIndex:0].submenu;
	  if (appMenu == nil) return;

	  for (NSMenuItem* item in appMenu.itemArray) {
		  if ([item.keyEquivalent isEqualToString:@"q"]) {
			  item.keyEquivalent = @"";
			  item.keyEquivalentModifierMask = 0;
		  }
	  }
	});
}

} // namespace

namespace {

// Qt's cocoa plugin re-derives window level and collection behavior whenever
// the application's active state changes, clobbering anything set here.
// Re-apply on both transitions and on a display change. AppKit posts all
// three on the main thread, so a nil queue runs the blocks right there, the
// way a selector observer did. The tokens live as long as the process.
void ensureObserver() {
	static auto installed = false;
	if (installed) return;
	installed = true;

	auto* center = NSNotificationCenter.defaultCenter;
	auto reapply = ^(NSNotification*) { reapplyPanels(); };

	[center addObserverForName:NSApplicationDidBecomeActiveNotification
	                    object:nil
	                     queue:nil
	                usingBlock:^(NSNotification*) {
	                  releaseStartupActivation();
	                  reapplyPanels();
	                }];
	[center addObserverForName:NSApplicationDidResignActiveNotification object:nil queue:nil usingBlock:reapply];
	[center addObserverForName:NSApplicationDidChangeScreenParametersNotification
	                    object:nil
	                     queue:nil
	                usingBlock:reapply];
}

} // namespace

void registerPanel(WId view, PanelLayer layer, bool focusable) {
	if (view == 0) return;

	becomeShellProcess();

	auto config = PanelConfig {.layer = layer, .focusable = focusable};

	// Re-registration (a flag change, a new level) must not flip the input
	// switch back on under a pointer that is outside the mask.
	if (auto existing = panelConfigs().find(view); existing != panelConfigs().end()) {
		config.acceptsInput = existing->acceptsInput;
	}

	panelConfigs().insert(view, config);
	applyConfig(view, config);
}

void orderOverlayPanelsFront() {
	for (auto it = panelConfigs().begin(); it != panelConfigs().end(); ++it) {
		if (it->layer == PanelLayer::Overlay) {
			auto* window = windowFor(it.key());
			if (window != nil) {
				window.canBecomeVisibleWithoutLogin = YES;
				window.level = CGShieldingWindowLevel() + 1;
				addWindowToOverlaySpace((uint32_t)window.windowNumber);
				[window orderFrontRegardless];
			}
		}
	}
}

void releaseLockActivation() {
	while (DisableSecureEventInput() == noErr) {}

	for (auto it = panelConfigs().begin(); it != panelConfigs().end(); ++it) {
		if (it->layer == PanelLayer::Overlay) {
			auto* window = windowFor(it.key());
			if (window != nil) {
				removeWindowFromOverlaySpace((uint32_t)window.windowNumber);
			}
		}
	}

	activationRequested = false;
	auto pid = previousFrontmostPid;
	previousFrontmostPid = 0;
	if (pid != 0 && handActivationTo(pid)) {
		logActivation("returned after lock", pid, NSApp.keyWindow);
	} else {
		[NSApp deactivate];
	}
}

void setNativeWindowGeometry(WId view, int x, int y, int w, int h) {
	auto* window = windowFor(view);
	if (window == nil) return;

	auto primaryHeight = NSScreen.screens.firstObject.frame.size.height;
	auto cocoaY = primaryHeight - y - h;
	NSRect frame = NSMakeRect(x, cocoaY, w, h);

	if (!NSEqualRects(window.frame, frame)) {
		[window setFrame:frame display:YES];
	}
}

void setPanelInputEnabled(WId view, bool enabled) {
	auto config = panelConfigs().find(view);
	if (config == panelConfigs().end() || config->acceptsInput == enabled) return;

	config->acceptsInput = enabled;

	auto* window = windowFor(view);
	if (window == nil) return;

	auto ignores = captureInert || !enabled;
	if (window.ignoresMouseEvents != ignores) window.ignoresMouseEvents = ignores;
}

bool processOwnsPanels() { return shellProcess; }

void becomeShellProcess() {
	// A process that owns panels is a shell: no Dock icon, no menu bar, never
	// the active application. A process that owns none is an ordinary window
	// (settings, the welcome screen) and must stay a regular app, or the user
	// has no menu bar to quit it from and their cmd-Q lands on the shell.
	if (shellProcess) return;
	shellProcess = true;

	ensureUnconstrainedFrame();
	setAccessoryActivationPolicy();
	stripQuitKeyEquivalent();
	ensureObserver();

	// The activation Qt took at startup may already have landed; otherwise the
	// observer catches it as it does.
	if (NSApp.isActive) releaseStartupActivation();
}

void applyUndecoratedChrome(WId view) {
	auto* window = windowFor(view);
	if (window == nil) return;

	window.titlebarAppearsTransparent = YES;
	window.titleVisibility = NSWindowTitleHidden;
	window.styleMask |= NSWindowStyleMaskFullSizeContentView;

	// NOT movableByWindowBackground. AppKit decides on mouse-down, before Qt
	// ever sees the event, that a drag in the "background" moves the window --
	// and it considers Qt's content view background. That silently ate every
	// drag gesture inside the window: dragging a file out of the file manager
	// moved the window instead of starting a drag, and the window wandered off
	// on any stray click-drag. Moving a window is the window manager's job here
	// (yabai, with a modifier held), which is also what a user expects when they
	// are not holding that modifier.
	window.movableByWindowBackground = NO;

	// Put it back on screen if it is not. This window has no titlebar and is
	// deliberately not movable by its background, so there is nothing to drag it
	// by: one that comes up outside the visible frame -- a remembered position
	// from a display that is gone, a size that no longer fits -- stays there for
	// good, which is exactly how the settings window ended up unreachable. Only
	// the origin moves, and only when it is actually out of bounds.
	if (auto* screen = window.screen ?: NSScreen.mainScreen; screen != nil) {
		auto visible = screen.visibleFrame;
		auto frame = window.frame;

		// fmin before fmax, so a window wider or taller than the screen lands at
		// the top left corner rather than being pushed off the other edge.
		auto x = fmax(NSMinX(visible), fmin(frame.origin.x, NSMaxX(visible) - frame.size.width));
		auto y = fmax(NSMinY(visible), fmin(frame.origin.y, NSMaxY(visible) - frame.size.height));

		if (x != frame.origin.x || y != frame.origin.y) {
			[window setFrameOrigin:NSMakePoint(x, y)];
		}
	}

	for (NSNumber* button in @[
		     @(NSWindowCloseButton),
		     @(NSWindowMiniaturizeButton),
		     @(NSWindowZoomButton)
	     ])
	{
		[window standardWindowButton:static_cast<NSWindowButton>(button.unsignedIntegerValue)]
		    .hidden = YES;
	}
}

void applyPopupChrome(WId view) {
	auto* window = windowFor(view);
	if (window == nil) return;

	window.opaque = NO;
	window.backgroundColor = NSColor.clearColor;
	window.hasShadow = NO;

	auto behavior = NSWindowCollectionBehaviorCanJoinAllSpaces
	              | NSWindowCollectionBehaviorStationary
	              | NSWindowCollectionBehaviorIgnoresCycle
	              | NSWindowCollectionBehaviorFullScreenAuxiliary;
	if (window.collectionBehavior != behavior) window.collectionBehavior = behavior;

	// Qt backs a popup with a QNSPanel but leaves out the one bit that lets a
	// panel take a click without its application activating first. A shell is an
	// accessory that never activates, so a press on a dock window preview went
	// nowhere at all -- hover worked, because the pointer poller feeds Qt moves
	// directly, but clicking did nothing. registerPanel() sets the same bit on
	// panels, which is why their buttons have always been clickable.
	if ([window isKindOfClass:[NSPanel class]]) {
		auto* panel = static_cast<NSPanel*>(window);
		panel.styleMask |= NSWindowStyleMaskNonactivatingPanel;

		// An NSPanel hides itself when its application deactivates. This one's
		// application is never active in the first place.
		panel.hidesOnDeactivate = NO;
	}

	window.acceptsMouseMovedEvents = YES;
	if (!window.isVisible) {
		[window orderFrontRegardless];
	}
}

void focusPanel(WId view) {
	auto* window = windowFor(view);
	if (window == nil) return;
	ensureKeyWindowSwizzle();
	if (![window canBecomeKeyWindow]) {
		logActivation("refused", 0, window);
		return;
	}

	auto it = panelConfigs().find(view);
	if (it != panelConfigs().end() && it->layer == PanelLayer::Overlay) {
		[NSApp activateIgnoringOtherApps:YES];
		[window makeKeyAndOrderFront:nil];
	}

	// Only the first panel to take focus records who had it: while the shell is
	// already active, the frontmost application is the shell itself, and a
	// second panel opening over the first must not overwrite the app the user
	// actually came from.
	auto* frontmost = NSWorkspace.sharedWorkspace.frontmostApplication;
	auto foreign = frontmost != nil && frontmost.processIdentifier != getpid();
	if (foreign && previousFrontmostPid == 0) {
		previousFrontmostPid = frontmost.processIdentifier;
	}

	activationRequested = true;

	if (foreign || !NSApp.isActive) {
		// macOS 14 cooperative activation first: -activate is granted when the
		// system agrees the user meant it, and costs nothing when it is not.
		//
		// ponytail: it is not granted here. The user's hotkey reaches the shell as
		// an IPC call from skhd, which is no user event as far as AppKit is
		// concerned, so the process holds no activation right and the frontmost
		// app has not yielded one -- measured: the panel was still not frontmost
		// 1.5s later. The deprecated call still takes activation outright on
		// macOS 14 and 15 and is the only public way for a hotkey-driven
		// accessory to do so, so it stays as the fallback, applied only when the
		// cooperative request has visibly not landed. Ceiling: macOS dropping the
		// deprecated path. Upgrade: an activation right handed over by whatever
		// delivers the hotkey, once there is a public API for that.
		if (@available(macOS 14.0, *)) {
			[NSApp activate];
		}

		dispatch_after(
		    dispatch_time(DISPATCH_TIME_NOW, ACTIVATION_GRACE_NS),
		    dispatch_get_main_queue(),
		    ^{
		      if (NSApp.isActive || !activationRequested) return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
		      [NSApp activateIgnoringOtherApps:YES];
#pragma clang diagnostic pop
		      logActivation("taken (fallback)", previousFrontmostPid, window);
		    }
		);
	}

	// Takes effect when the activation lands: an inactive application's key
	// window is restored as it becomes active.
	[window makeKeyWindow];
	logActivation("taken", previousFrontmostPid, window);
}

void unfocusPanel() {
	activationRequested = false;
	DisableSecureEventInput();

	auto pid = previousFrontmostPid;
	if (pid == 0) return;
	previousFrontmostPid = 0;

	// Nothing to give back if the user has already gone elsewhere: a click in
	// another application activated it and deactivated the shell before the
	// panel was told to close. Re-activating the app recorded at open would
	// snatch the keyboard away from the one the user just chose.
	if (!NSApp.isActive) return;

	// Give the keyboard back, or closing the launcher leaves the user typing
	// into a shell with nothing focused.
	auto accepted = handActivationTo(pid);
	logActivation(accepted ? "returned" : "return refused", pid, NSApp.keyWindow);
}

void unregisterPanel(WId view) {
	auto* window = windowFor(view);
	if (window != nil) {
		removeWindowFromOverlaySpace((uint32_t)window.windowNumber);
	}
	panelConfigs().remove(view);
}

bool feedPointer(QWindow* window, QPoint raw, bool& inside, QPoint& last, const QRegion* mask, bool occluded) {
	auto pointer = raw;
	if (auto* screen = window->screen()) {
		auto rect = screen->geometry();
		if (rect.adjusted(-1, -1, 1, 1).contains(pointer)) {
			pointer.setX(qBound(rect.left(), pointer.x(), rect.right()));
			pointer.setY(qBound(rect.top(), pointer.y(), rect.bottom()));
		}
	}

	auto geometry = window->geometry();
	auto local = pointer - geometry.topLeft();
	auto hit = !occluded && geometry.contains(pointer) && (mask == nullptr || mask->contains(local));
	auto left = inside && !hit;
	inside = hit;

	if (left) {
		// Forget where the pointer was, or coming back to the exact pixel it left
		// from matches the unchanged-position check and posts no move -- leaving
		// Qt with a Leave and nothing to undo it.
		last = QPoint(-1, -1);
		QCoreApplication::postEvent(window, new QEvent(QEvent::Leave));
		return false;
	}

	// Real moves, when they do arrive, carry the same coordinates, so the two
	// paths agree rather than fighting.
	if (!hit || pointer == last) return hit;
	last = pointer;

	QCoreApplication::postEvent(
	    window,
	    new QMouseEvent(
	        QEvent::MouseMove,
	        QPointF(local),
	        QPointF(pointer),
	        Qt::NoButton,
	        Qt::NoButton,
	        Qt::NoModifier
	    )
	);

	return true;
}

bool isDesktopOccludedAt(QPoint pointer) {
	static QPoint lastPoint(-1, -1);
	static bool lastResult = false;
	static auto age = QElapsedTimer();

	if (age.isValid() && age.elapsed() < 50 && pointer == lastPoint) {
		return lastResult;
	}

	lastPoint = pointer;
	age.start();

	auto pt = CGPointMake(pointer.x(), pointer.y());
	auto list = static_cast<CFArrayRef>(CGWindowListCopyWindowInfo(
	    kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
	    kCGNullWindowID
	));
	if (list == nullptr) {
		lastResult = false;
		return false;
	}

	bool occluded = false;
	auto count = CFArrayGetCount(list);
	auto myPid = getpid();

	for (CFIndex i = 0; i < count; i++) {
		auto info = static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(list, i));

		auto pidNum = static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowOwnerPID));
		pid_t pid = 0;
		if (pidNum != nullptr) CFNumberGetValue(pidNum, kCFNumberIntType, &pid);
		if (pid == myPid) continue;

		auto alphaNum = static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowAlpha));
		double alpha = 1.0;
		if (alphaNum != nullptr) CFNumberGetValue(alphaNum, kCFNumberDoubleType, &alpha);
		if (alpha <= 0.01) continue;

		auto layerNum = static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowLayer));
		int layer = 0;
		if (layerNum != nullptr) CFNumberGetValue(layerNum, kCFNumberIntType, &layer);
		if (layer < -50) continue;

		auto boundsDict = static_cast<CFDictionaryRef>(CFDictionaryGetValue(info, kCGWindowBounds));
		CGRect bounds = CGRectZero;
		if (boundsDict != nullptr) CGRectMakeWithDictionaryRepresentation(boundsDict, &bounds);
		if (bounds.size.width <= 2 || bounds.size.height <= 2) continue;

		if (CGRectContainsPoint(bounds, pt)) {
			occluded = true;
			break;
		}
	}

	CFRelease(list);
	lastResult = occluded;
	return occluded;
}

bool anyMouseButtonHeld() {
	// System-wide button state, whichever application the press went to.
	return NSEvent.pressedMouseButtons != 0;
}

void setRegularActivationPolicy() {
	[NSApplication.sharedApplication setActivationPolicy:NSApplicationActivationPolicyRegular];
}


namespace {

/// Two pollers ask this twenty times a second each, and the answer cannot change
/// faster than a person can hit a hotkey.
constexpr auto CAPTURE_CACHE_MS = 250;

/// True if @p pid was started to wait on the user rather than to take a shot and
/// exit.
///
/// Read from the argument vector, not from how long the process has been alive.
/// The shell takes non-interactive shots of its own -- `screencapture -x -o
/// -l<id>` per window for the dock's previews -- and blanking hover during one
/// would kill the preview that hover just opened. Measured here, a window shot
/// takes 130ms and a full screen one 240ms, so no lifetime threshold separates
/// the two cases with any margin. The flags do, exactly.
bool captureWaitsOnUser(pid_t pid) {
	int mib[] = {CTL_KERN, KERN_PROCARGS2, pid};

	auto size = size_t(0);
	if (sysctl(mib, 3, nullptr, &size, nullptr, 0) != 0) return false;

	auto buf = std::vector<char>(size);
	if (sysctl(mib, 3, buf.data(), &size, nullptr, 0) != 0) return false;
	if (size < sizeof(int)) return false;

	// The block is argc, then the executable path, then NUL padding, then argc
	// NUL-terminated arguments.
	auto argc = 0;
	memcpy(&argc, buf.data(), sizeof(argc));

	auto* arg = buf.data() + sizeof(argc);
	const auto* end = buf.data() + size;

	while (arg < end && *arg != '\0') arg++;
	while (arg < end && *arg == '\0') arg++;

	for (auto i = 0; i < argc && arg < end; i++) {
		auto* next = arg;
		while (next < end && *next != '\0') next++;
		if (next >= end) break;

		// screencapture bundles its flags: the screenshot hotkeys run `-pdi` and
		// `-pdiU`, while every shot the shell takes for itself is some combination
		// of -x, -o, -t, -R and -l, with no i in any of them.
		if (*arg == '-' && strchr(arg, 'i') != nullptr) return true;

		arg = next + 1;
	}

	return false;
}

bool anyInteractiveCapture() {
	int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};

	auto size = size_t(0);
	if (sysctl(mib, 4, nullptr, &size, nullptr, 0) != 0) return false;

	// Processes can start between sizing the table and reading it, so ask for
	// room to spare rather than failing the whole poll with ENOMEM.
	size += size / 8;
	auto buf = std::vector<char>(size);
	if (sysctl(mib, 4, buf.data(), &size, nullptr, 0) != 0) return false;

	auto* procs = reinterpret_cast<kinfo_proc*>(buf.data());
	for (auto i = size_t(0); i < size / sizeof(kinfo_proc); i++) {
		auto& proc = procs[i].kp_proc;

		// Exactly equal, not a prefix. The screenshot hotkey starts screencaptureui
		// alongside screencapture, and that agent outlives the capture: cancelling
		// cmd-shift-4 with escape leaves it running long after the crosshair is gone.
		// A prefix match would go on seeing it and leave the whole shell unhoverable
		// for as long as it lingers.
		if (strcmp(proc.p_comm, "screencapture") != 0) continue;

		if (captureWaitsOnUser(proc.p_pid)) return true;
	}

	return false;
}

} // namespace

bool syncCaptureInertness() {
	auto capturing = interactiveScreenCaptureActive();
	if (capturing == captureInert) return capturing;

	captureInert = capturing;
	reapplyPanels();

	return capturing;
}

bool interactiveScreenCaptureActive() {
	static auto cached = false;
	static auto age = QElapsedTimer();

	if (age.isValid() && age.elapsed() < CAPTURE_CACHE_MS) return cached;

	cached = anyInteractiveCapture();
	age.start();

	return cached;
}


} // namespace qs::cocoa
