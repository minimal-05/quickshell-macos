#include "mediakeys.hpp"

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/hidsystem/ev_keymap.h>

#include <qcoreapplication.h>
#include <qlogging.h>
#include <qmetaobject.h>

namespace qs::cocoa {

namespace {

MediaKeys* sInstance = nullptr;

CGEventRef eventTapCallback(
    CGEventTapProxy /*proxy*/,
    CGEventType type,
    CGEventRef event,
    void* /*refcon*/
) {
	if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
		if (sInstance != nullptr && sInstance->handleMediaKey(0, 0, false)) {
			// handled or dummy
		}
		if (sInstance != nullptr) {
			sInstance->startTap();
		}
		return event;
	}

	if (type == static_cast<CGEventType>(NX_SYSDEFINED)) {
		NSEvent* nsEvent = [NSEvent eventWithCGEvent:event];
		if (nsEvent != nil && [nsEvent subtype] == NX_SUBTYPE_AUX_CONTROL_BUTTONS) {
			const int data1 = [nsEvent data1];
			const int keyCode = (data1 & 0xFFFF0000) >> 16;
			const int keyFlags = (data1 & 0x0000FFFF);
			const int keyState = (keyFlags & 0xFF00) >> 8; // 0x0A down, 0x0B up
			const bool repeat = (keyFlags & 0x1) != 0;

			if (sInstance != nullptr && sInstance->handleMediaKey(keyCode, keyState, repeat)) {
				// Event swallowed: prevents macOS from showing native HUD/bezel
				return nullptr;
			}
		}
	}

	return event;
}

} // namespace

MediaKeys::MediaKeys(QObject* parent): QObject(parent) {
	sInstance = this;
	if (this->mEnabled) {
		this->startTap();
	}
}

MediaKeys::~MediaKeys() {
	this->stopTap();
	if (sInstance == this) {
		sInstance = nullptr;
	}
}

bool MediaKeys::trusted() const {
	return AXIsProcessTrusted();
}

void MediaKeys::setEnabled(bool enabled) {
	if (this->mEnabled == enabled) return;
	this->mEnabled = enabled;
	if (enabled) {
		this->startTap();
	} else {
		this->stopTap();
	}
	emit this->enabledChanged();
}

void MediaKeys::setInterceptVolume(bool intercept) {
	if (this->mInterceptVolume == intercept) return;
	this->mInterceptVolume = intercept;
	emit this->interceptVolumeChanged();
}

void MediaKeys::setInterceptBrightness(bool intercept) {
	if (this->mInterceptBrightness == intercept) return;
	this->mInterceptBrightness = intercept;
	emit this->interceptBrightnessChanged();
}

void MediaKeys::setInterceptMedia(bool intercept) {
	if (this->mInterceptMedia == intercept) return;
	this->mInterceptMedia = intercept;
	emit this->interceptMediaChanged();
}

void MediaKeys::startTap() {
	if (this->mTapMachPort != nullptr) {
		CGEventTapEnable(static_cast<CFMachPortRef>(this->mTapMachPort), true);
		return;
	}
	if (!this->trusted()) return;

	const CGEventMask mask = CGEventMaskBit(NX_SYSDEFINED);
	auto tap = CGEventTapCreate(
	    kCGSessionEventTap,
	    kCGHeadInsertEventTap,
	    kCGEventTapOptionDefault,
	    mask,
	    eventTapCallback,
	    this
	);
	if (tap == nullptr) return;

	auto source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
	CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
	CGEventTapEnable(tap, true);

	this->mTapMachPort = tap;
	this->mRunLoopSource = source;
}

void MediaKeys::stopTap() {
	if (this->mTapMachPort != nullptr) {
		auto tap = static_cast<CFMachPortRef>(this->mTapMachPort);
		CGEventTapEnable(tap, false);
		if (this->mRunLoopSource != nullptr) {
			auto source = static_cast<CFRunLoopSourceRef>(this->mRunLoopSource);
			CFRunLoopRemoveSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
			CFRelease(source);
			this->mRunLoopSource = nullptr;
		}
		CFRelease(tap);
		this->mTapMachPort = nullptr;
	}
}

bool MediaKeys::handleMediaKey(int keyCode, int keyState, bool /*repeat*/) {
	if (!this->mEnabled) return false;

	bool intercepted = false;
	switch (keyCode) {
	case NX_KEYTYPE_SOUND_UP:
	case NX_KEYTYPE_SOUND_DOWN:
	case NX_KEYTYPE_MUTE:
		intercepted = this->mInterceptVolume;
		break;
	case NX_KEYTYPE_BRIGHTNESS_UP:
	case NX_KEYTYPE_BRIGHTNESS_DOWN:
		intercepted = this->mInterceptBrightness;
		break;
	case NX_KEYTYPE_PLAY:
	case NX_KEYTYPE_NEXT:
	case NX_KEYTYPE_PREVIOUS:
	case NX_KEYTYPE_FAST:
	case NX_KEYTYPE_REWIND:
		intercepted = this->mInterceptMedia;
		break;
	default:
		break;
	}

	if (!intercepted) return false;

	// Only fire actions on Key Down (0x0A); Key Up (0x0B) is swallowed to silence native HUD.
	if (keyState == 0x0A) {
		switch (keyCode) {
		case NX_KEYTYPE_SOUND_UP: emit this->volumeUp(); break;
		case NX_KEYTYPE_SOUND_DOWN: emit this->volumeDown(); break;
		case NX_KEYTYPE_MUTE: emit this->mute(); break;
		case NX_KEYTYPE_BRIGHTNESS_UP: emit this->brightnessUp(); break;
		case NX_KEYTYPE_BRIGHTNESS_DOWN: emit this->brightnessDown(); break;
		case NX_KEYTYPE_PLAY: emit this->playPause(); break;
		case NX_KEYTYPE_NEXT:
		case NX_KEYTYPE_FAST: emit this->nextTrack(); break;
		case NX_KEYTYPE_PREVIOUS:
		case NX_KEYTYPE_REWIND: emit this->previousTrack(); break;
		default: break;
		}
	}

	return true;
}

} // namespace qs::cocoa
