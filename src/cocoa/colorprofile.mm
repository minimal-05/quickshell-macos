#include "colorprofile.hpp"

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <ColorSync/ColorSync.h>
#include <qtimer.h>
#include <vector>

namespace qs::cocoa {

ColorProfile::ColorProfile(QObject* parent): QObject(parent) {
	this->mSupported = true;

	this->scanProfiles();
	this->poll();

	// Observe screen color space changes from AppKit
	id observer = [[NSNotificationCenter defaultCenter]
	    addObserverForName:NSScreenColorSpaceDidChangeNotification
	                object:nil
	                 queue:[NSOperationQueue mainQueue]
	            usingBlock:^(NSNotification* /*note*/) {
		            this->poll();
	            }];
	this->mObserver = (void*)[observer retain];

	// Background poll timer as fallback for external changes (e.g. System Settings)
	auto* timer = new QTimer(this);
	timer->setInterval(2500);
	connect(timer, &QTimer::timeout, this, &ColorProfile::poll);
	timer->start();
}

ColorProfile::~ColorProfile() {
	if (this->mObserver != nullptr) {
		id observer = (id)this->mObserver;
		[[NSNotificationCenter defaultCenter] removeObserver:observer];
		[observer release];
		this->mObserver = nullptr;
	}
}

void ColorProfile::poll() {
	if (!this->mSupported) return;

	@autoreleasepool {
		const auto mainId = CGMainDisplayID();
		QString newActive;
		QString newUrl;
		bool newWide = false;

		auto* prof = ColorSyncProfileCreateWithDisplayID(mainId);
		if (prof != nullptr) {
			auto* desc = ColorSyncProfileCopyDescriptionString(prof);
			if (desc != nullptr) {
				newActive = QString::fromCFString(desc);
				CFRelease(desc);
			}
			auto* u = ColorSyncProfileGetURL(prof, nullptr);
			if (u != nullptr) {
				auto* uStr = CFURLGetString(u);
				if (uStr != nullptr) newUrl = QString::fromCFString(uStr);
			}
			newWide = ColorSyncProfileIsWideGamut(prof);
			CFRelease(prof);
		}

		if (newActive != this->mActiveProfile || newUrl != this->mActiveProfileUrl || newWide != this->mIsWideGamut) {
			this->mActiveProfile = newActive;
			this->mActiveProfileUrl = newUrl;
			this->mIsWideGamut = newWide;
			emit this->profileChanged();
		}

		uint32_t count = 0;
		CGGetActiveDisplayList(0, nullptr, &count);
		std::vector<CGDirectDisplayID> displayIds(count);
		CGGetActiveDisplayList(count, displayIds.data(), &count);

		QVariantList newDisplays;
		for (auto dId : displayIds) {
			auto* dispUuid = CGDisplayCreateUUIDFromDisplayID(dId);
			QString uuidString;
			QString dispName = QStringLiteral("Display");
			if (dispUuid != nullptr) {
				auto* uStr = CFUUIDCreateString(kCFAllocatorDefault, dispUuid);
				if (uStr != nullptr) {
					uuidString = QString::fromCFString(uStr);
					CFRelease(uStr);
				}
				auto* devInfo = ColorSyncDeviceCopyDeviceInfo(kColorSyncDisplayDeviceClass, dispUuid);
				if (devInfo != nullptr) {
					auto* devDesc = static_cast<CFStringRef>(CFDictionaryGetValue(devInfo, kColorSyncDeviceDescription));
					if (devDesc != nullptr) dispName = QString::fromCFString(devDesc);
					CFRelease(devInfo);
				}
				CFRelease(dispUuid);
			}

			QString curProf;
			QString curUrl;
			bool isWide = false;
			auto* dProf = ColorSyncProfileCreateWithDisplayID(dId);
			if (dProf != nullptr) {
				auto* dDesc = ColorSyncProfileCopyDescriptionString(dProf);
				if (dDesc != nullptr) {
					curProf = QString::fromCFString(dDesc);
					CFRelease(dDesc);
				}
				auto* dUrl = ColorSyncProfileGetURL(dProf, nullptr);
				if (dUrl != nullptr) {
					auto* dUrlStr = CFURLGetString(dUrl);
					if (dUrlStr != nullptr) curUrl = QString::fromCFString(dUrlStr);
				}
				isWide = ColorSyncProfileIsWideGamut(dProf);
				CFRelease(dProf);
			}

			QVariantMap map;
			map.insert(QStringLiteral("id"), static_cast<qint64>(dId));
			map.insert(QStringLiteral("name"), dispName);
			map.insert(QStringLiteral("isMain"), CGDisplayIsMain(dId) != 0);
			map.insert(QStringLiteral("currentProfile"), curProf);
			map.insert(QStringLiteral("url"), curUrl);
			map.insert(QStringLiteral("isWideGamut"), isWide);
			map.insert(QStringLiteral("uuid"), uuidString);
			newDisplays.append(map);
		}

		if (newDisplays != this->mDisplays) {
			this->mDisplays = newDisplays;
			emit this->displaysChanged();
		}
	}
}

void ColorProfile::scanProfiles() {
	if (!this->mSupported) return;

	@autoreleasepool {
		QVariantList list;
		QSet<QString> seen;

		// 1. Always discover factory display profile from main display
		const auto mainId = CGMainDisplayID();
		auto* uuid = CGDisplayCreateUUIDFromDisplayID(mainId);
		if (uuid != nullptr) {
			auto* devInfo = ColorSyncDeviceCopyDeviceInfo(kColorSyncDisplayDeviceClass, uuid);
			if (devInfo != nullptr) {
				NSDictionary* info = (__bridge NSDictionary*)devInfo;
				NSDictionary* factory = info[(__bridge NSString*)kColorSyncFactoryProfiles];
				id defId = info[(__bridge NSString*)kColorSyncDeviceDefaultProfileID];
				if (factory != nil && defId != nil) {
					NSDictionary* defProf = factory[defId];
					if (defProf != nil) {
						NSString* desc = defProf[(__bridge NSString*)kColorSyncDeviceModeDescription];
						NSURL* url = defProf[(__bridge NSString*)kColorSyncDeviceProfileURL];
						if (desc != nil) {
							QString name = QString::fromNSString(desc);
							QString urlStr = url != nil ? QString::fromNSString(url.absoluteString) : QString();
							QVariantMap entry;
							entry.insert(QStringLiteral("name"), name);
							entry.insert(QStringLiteral("url"), urlStr);
							entry.insert(QStringLiteral("isWideGamut"), true);
							entry.insert(QStringLiteral("isFactory"), true);
							list.append(entry);
							seen.insert(name);
						}
					}
				}
				CFRelease(devInfo);
			}
			CFRelease(uuid);
		}

		// 2. Iterate installed system and user display/RGB profiles
		std::pair<QVariantList*, QSet<QString>*> pair(&list, &seen);
		ColorSyncIterateInstalledProfiles(
		    [](CFDictionaryRef dict, void* userInfo) -> bool {
			    if (dict == nullptr) return true;
			    auto* p = static_cast<std::pair<QVariantList*, QSet<QString>*>*>(userInfo);
			    auto* outList = p->first;
			    auto* seenNames = p->second;

			    auto* pClass = static_cast<CFStringRef>(CFDictionaryGetValue(dict, kColorSyncProfileClass));
			    auto* pSpace = static_cast<CFStringRef>(CFDictionaryGetValue(dict, kColorSyncProfileColorSpace));
			    auto* desc = static_cast<CFStringRef>(CFDictionaryGetValue(dict, kColorSyncProfileDescription));
			    auto* url = static_cast<CFURLRef>(CFDictionaryGetValue(dict, kColorSyncProfileURL));

			    if (desc == nullptr || url == nullptr) return true;

			    bool isDisplayOrRGB = false;
			    if (pClass != nullptr && CFStringCompare(pClass, CFSTR("mntr"), 0) == kCFCompareEqualTo) isDisplayOrRGB = true;
			    if (pSpace != nullptr && CFStringCompare(pSpace, CFSTR("RGB "), 0) == kCFCompareEqualTo) isDisplayOrRGB = true;

			    if (isDisplayOrRGB) {
				    QString name = QString::fromCFString(desc);
				    if (seenNames->contains(name)) return true;

				    auto* uStr = CFURLGetString(url);
				    QString urlStr = uStr != nullptr ? QString::fromCFString(uStr) : QString();

				    bool wide = false;
				    auto* pRef = ColorSyncProfileCreateWithURL(url, nullptr);
				    if (pRef != nullptr) {
					    wide = ColorSyncProfileIsWideGamut(pRef);
					    CFRelease(pRef);
				    }

				    QVariantMap entry;
				    entry.insert(QStringLiteral("name"), name);
				    entry.insert(QStringLiteral("url"), urlStr);
				    entry.insert(QStringLiteral("isWideGamut"), wide);
				    entry.insert(QStringLiteral("isFactory"), false);
				    outList->append(entry);
				    seenNames->insert(name);
			    }
			    return true;
		    },
		    nullptr,
		    &pair,
		    nullptr
		);

		this->mAvailableProfiles = list;
	}
}

bool ColorProfile::resetProfile(quint32 displayId) {
	if (!this->mSupported) return false;
	const auto targetId = displayId != 0 ? displayId : CGMainDisplayID();
	auto* uuid = CGDisplayCreateUUIDFromDisplayID(targetId);
	if (uuid == nullptr) return false;

	const void* keys[] = { kColorSyncDeviceDefaultProfileID };
	const void* values[] = { kCFNull };
	auto* dict = CFDictionaryCreate(
	    kCFAllocatorDefault,
	    keys,
	    values,
	    1,
	    &kCFTypeDictionaryKeyCallBacks,
	    &kCFTypeDictionaryValueCallBacks
	);
	bool ok = ColorSyncDeviceSetCustomProfiles(kColorSyncDisplayDeviceClass, uuid, dict);
	CFRelease(dict);
	CFRelease(uuid);

	if (ok) this->poll();
	return ok;
}

bool ColorProfile::setProfile(const QString& nameOrUrl, quint32 displayId) {
	if (!this->mSupported) return false;

	if (nameOrUrl.isEmpty() || nameOrUrl.compare(QStringLiteral("default"), Qt::CaseInsensitive) == 0 ||
	    nameOrUrl.compare(QStringLiteral("factory"), Qt::CaseInsensitive) == 0) {
		return this->resetProfile(displayId);
	}

	QString urlToUse;
	if (nameOrUrl.startsWith(QStringLiteral("file://")) || nameOrUrl.startsWith(QStringLiteral("/"))) {
		urlToUse = nameOrUrl;
	} else {
		for (const auto& item : this->mAvailableProfiles) {
			const auto map = item.toMap();
			if (map.value(QStringLiteral("name")).toString().compare(nameOrUrl, Qt::CaseInsensitive) == 0) {
				urlToUse = map.value(QStringLiteral("url")).toString();
				break;
			}
		}
	}

	if (urlToUse.isEmpty()) return false;

	CFURLRef urlRef = nullptr;
	auto* cfStr = CFStringCreateWithCString(kCFAllocatorDefault, urlToUse.toUtf8().constData(), kCFStringEncodingUTF8);
	if (urlToUse.startsWith(QStringLiteral("file://"))) {
		urlRef = CFURLCreateWithString(kCFAllocatorDefault, cfStr, nullptr);
	} else {
		urlRef = CFURLCreateWithFileSystemPath(kCFAllocatorDefault, cfStr, kCFURLPOSIXPathStyle, false);
	}
	CFRelease(cfStr);

	if (urlRef == nullptr) return false;

	const auto targetId = displayId != 0 ? displayId : CGMainDisplayID();
	auto* uuid = CGDisplayCreateUUIDFromDisplayID(targetId);
	if (uuid == nullptr) {
		CFRelease(urlRef);
		return false;
	}

	const void* keys[] = { kColorSyncDeviceDefaultProfileID };
	const void* values[] = { urlRef };
	auto* dict = CFDictionaryCreate(
	    kCFAllocatorDefault,
	    keys,
	    values,
	    1,
	    &kCFTypeDictionaryKeyCallBacks,
	    &kCFTypeDictionaryValueCallBacks
	);
	bool ok = ColorSyncDeviceSetCustomProfiles(kColorSyncDisplayDeviceClass, uuid, dict);
	CFRelease(dict);
	CFRelease(urlRef);
	CFRelease(uuid);

	if (ok) this->poll();
	return ok;
}

void ColorProfile::refresh() {
	this->scanProfiles();
	this->poll();
}

} // namespace qs::cocoa
