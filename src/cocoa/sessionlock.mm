#include "sessionlock.hpp"
#include "nswindow.hpp"

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <cstdlib>

namespace qs::cocoa {

SessionLock::SessionLock(QObject* parent): QObject(parent) {
	this->pollInitialState();

	auto* dnc = [NSDistributedNotificationCenter defaultCenter];

	id lockObs = [dnc addObserverForName:@"com.apple.screenIsLocked"
	                              object:nil
	                               queue:[NSOperationQueue mainQueue]
	                          usingBlock:^(NSNotification*) {
		                          if (!this->mIsLocked) {
			                          this->mIsLocked = true;
			                          emit this->isLockedChanged();
		                          }
		                          emit this->screenLocked();
		                          orderOverlayPanelsFront();
	                          }];
	this->mDistLockObserver = (void*)[lockObs retain];

	id unlockObs = [dnc addObserverForName:@"com.apple.screenIsUnlocked"
	                                object:nil
	                                 queue:[NSOperationQueue mainQueue]
	                            usingBlock:^(NSNotification*) {
		                            if (this->mIsLocked) {
			                            this->mIsLocked = false;
			                            emit this->isLockedChanged();
		                            }
		                            releaseLockActivation();
		                            emit this->screenUnlocked();
	                            }];
	this->mDistUnlockObserver = (void*)[unlockObs retain];

	auto* wsNc = [[NSWorkspace sharedWorkspace] notificationCenter];

	id scrSleepObs = [wsNc addObserverForName:NSWorkspaceScreensDidSleepNotification
	                                   object:nil
	                                    queue:[NSOperationQueue mainQueue]
	                               usingBlock:^(NSNotification*) {
		                               if (!this->mIsSleeping) {
			                               this->mIsSleeping = true;
			                               emit this->isSleepingChanged();
		                               }
		                               emit this->displaySleeping();
	                               }];
	this->mScreenSleepObserver = (void*)[scrSleepObs retain];

	id scrWakeObs = [wsNc addObserverForName:NSWorkspaceScreensDidWakeNotification
	                                  object:nil
	                                   queue:[NSOperationQueue mainQueue]
	                              usingBlock:^(NSNotification*) {
		                              if (this->mIsSleeping) {
			                              this->mIsSleeping = false;
			                              emit this->isSleepingChanged();
		                              }
		                              emit this->displayWoke();
	                              }];
	this->mScreenWakeObserver = (void*)[scrWakeObs retain];

	id sysSleepObs = [wsNc addObserverForName:NSWorkspaceWillSleepNotification
	                                   object:nil
	                                    queue:[NSOperationQueue mainQueue]
	                               usingBlock:^(NSNotification*) {
		                               emit this->systemWillSleep();
	                               }];
	this->mSysSleepObserver = (void*)[sysSleepObs retain];

	id sysWakeObs = [wsNc addObserverForName:NSWorkspaceDidWakeNotification
	                                  object:nil
	                                   queue:[NSOperationQueue mainQueue]
	                              usingBlock:^(NSNotification*) {
		                              emit this->systemDidWake();
	                              }];
	this->mSysWakeObserver = (void*)[sysWakeObs retain];
}

SessionLock::~SessionLock() {
	auto* dnc = [NSDistributedNotificationCenter defaultCenter];
	if (this->mDistLockObserver != nullptr) {
		[dnc removeObserver:(id)this->mDistLockObserver];
		[(id)this->mDistLockObserver release];
		this->mDistLockObserver = nullptr;
	}
	if (this->mDistUnlockObserver != nullptr) {
		[dnc removeObserver:(id)this->mDistUnlockObserver];
		[(id)this->mDistUnlockObserver release];
		this->mDistUnlockObserver = nullptr;
	}

	auto* wsNc = [[NSWorkspace sharedWorkspace] notificationCenter];
	if (this->mScreenSleepObserver != nullptr) {
		[wsNc removeObserver:(id)this->mScreenSleepObserver];
		[(id)this->mScreenSleepObserver release];
		this->mScreenSleepObserver = nullptr;
	}
	if (this->mScreenWakeObserver != nullptr) {
		[wsNc removeObserver:(id)this->mScreenWakeObserver];
		[(id)this->mScreenWakeObserver release];
		this->mScreenWakeObserver = nullptr;
	}
	if (this->mSysSleepObserver != nullptr) {
		[wsNc removeObserver:(id)this->mSysSleepObserver];
		[(id)this->mSysSleepObserver release];
		this->mSysSleepObserver = nullptr;
	}
	if (this->mSysWakeObserver != nullptr) {
		[wsNc removeObserver:(id)this->mSysWakeObserver];
		[(id)this->mSysWakeObserver release];
		this->mSysWakeObserver = nullptr;
	}
}

void SessionLock::pollInitialState() {
	CFDictionaryRef dict = CGSessionCopyCurrentDictionary();
	if (dict != nullptr) {
		auto* val = (CFBooleanRef)CFDictionaryGetValue(dict, CFSTR("CGSSessionScreenIsLocked"));
		if (val != nullptr && CFGetTypeID(val) == CFBooleanGetTypeID()) {
			this->mIsLocked = CFBooleanGetValue(val);
		}
		CFRelease(dict);
	}
}

void SessionLock::lock() {
	void* handle = dlopen(
	    "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login",
	    RTLD_LAZY
	);
	if (handle != nullptr) {
		auto* fn = reinterpret_cast<void (*)(void)>(dlsym(handle, "SACLockScreenImmediate"));
		if (fn != nullptr) {
			fn();
		}
		dlclose(handle);
	}
}

void SessionLock::sleepDisplay() {
	std::system("pmset displaysleepnow >/dev/null 2>&1");
}

void SessionLock::suspend() {
	std::system("pmset sleepnow >/dev/null 2>&1");
}

} // namespace qs::cocoa
