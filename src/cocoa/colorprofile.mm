#include "colorprofile.hpp"

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <ColorSync/ColorSync.h>
#include <dlfcn.h>
#include <qset.h>
#include <qtimer.h>
#include <vector>

namespace qs::cocoa {

ColorProfile::ColorProfile(QObject* parent): QObject(parent) {
	this->mSupported = true;

	this->mCoreDisplay = dlopen(
	    "/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay",
	    RTLD_LAZY
	);
	if (this->mCoreDisplay != nullptr) {
		this->mGetPresetCount = reinterpret_cast<uint32_t (*)(CGDirectDisplayID)>(
		    dlsym(this->mCoreDisplay, "CoreDisplay_Display_GetPresetCount")
		);
		this->mGetActivePresetIndex = reinterpret_cast<uint32_t (*)(CGDirectDisplayID)>(
		    dlsym(this->mCoreDisplay, "CoreDisplay_Display_GetActivePresetIndex")
		);
		this->mSetActivePresetIndex = reinterpret_cast<bool (*)(CGDirectDisplayID, uint32_t)>(
		    dlsym(this->mCoreDisplay, "CoreDisplay_Display_SetActivePresetIndex")
		);
		this->mCopyPreset = reinterpret_cast<CFDictionaryRef (*)(CGDirectDisplayID, uint32_t)>(
		    dlsym(this->mCoreDisplay, "CoreDisplay_Display_CopyPreset")
		);
		this->mGetFactoryDefaultPresetIndex = reinterpret_cast<uint32_t (*)(CGDirectDisplayID)>(
		    dlsym(this->mCoreDisplay, "CoreDisplay_Display_GetFactoryDefaultPresetIndex")
		);
		this->mUpdateDisplayProfiles = reinterpret_cast<void (*)(void)>(
		    dlsym(this->mCoreDisplay, "CoreDisplay_UpdateDisplayProfiles")
		);
	}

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
	timer->setInterval(2000);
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
	if (this->mCoreDisplay != nullptr) {
		dlclose(this->mCoreDisplay);
		this->mCoreDisplay = nullptr;
	}
}

void ColorProfile::poll() {
	if (!this->mSupported) return;

	@autoreleasepool {
		const auto mainId = CGMainDisplayID();
		QString newActive;
		QString newUrl;
		bool newWide = false;
		bool newHasPresets = false;
		int newActivePresetIdx = -1;

		// 1. Check for hardware CoreDisplay reference mode presets (Apple Silicon / Liquid Retina XDR / Pro Display)
		if (this->mGetPresetCount != nullptr && this->mGetActivePresetIndex != nullptr && this->mCopyPreset != nullptr) {
			const auto pCount = this->mGetPresetCount(mainId);
			if (pCount > 0) {
				newHasPresets = true;
				const auto actIdx = this->mGetActivePresetIndex(mainId);
				newActivePresetIdx = static_cast<int>(actIdx);
				auto* presetDict = this->mCopyPreset(mainId, actIdx);
				if (presetDict != nullptr) {
					NSDictionary* d = (__bridge NSDictionary*)presetDict;
					NSString* name = d[@"PresetName"];
					if (name != nil) newActive = QString::fromNSString(name);
					NSNumber* bt2020 = d[@"PresetBT2020Capable"];
					NSNumber* cSpace = d[@"PresetColorSpace"];
					newWide = (bt2020 != nil && [bt2020 boolValue]) || (cSpace != nil && [cSpace intValue] == 0);
					CFRelease(presetDict);
				}
			}
		}

		// 2. Fall back to ColorSync profile if no preset was active or present
		if (newActive.isEmpty()) {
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
		}

		if (newActive != this->mActiveProfile || newUrl != this->mActiveProfileUrl || newWide != this->mIsWideGamut ||
		    newHasPresets != this->mHasPresets || newActivePresetIdx != this->mActivePresetIndex) {
			this->mActiveProfile = newActive;
			this->mActiveProfileUrl = newUrl;
			this->mIsWideGamut = newWide;
			this->mHasPresets = newHasPresets;
			this->mActivePresetIndex = newActivePresetIdx;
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
			bool dispHasPresets = false;
			int dispPresetIdx = -1;

			if (this->mGetPresetCount != nullptr && this->mGetActivePresetIndex != nullptr && this->mCopyPreset != nullptr) {
				const auto dPresetCount = this->mGetPresetCount(dId);
				if (dPresetCount > 0) {
					dispHasPresets = true;
					const auto dActIdx = this->mGetActivePresetIndex(dId);
					dispPresetIdx = static_cast<int>(dActIdx);
					auto* pDict = this->mCopyPreset(dId, dActIdx);
					if (pDict != nullptr) {
						NSDictionary* d = (__bridge NSDictionary*)pDict;
						NSString* pName = d[@"PresetName"];
						if (pName != nil) curProf = QString::fromNSString(pName);
						NSNumber* bt2020 = d[@"PresetBT2020Capable"];
						NSNumber* cSpace = d[@"PresetColorSpace"];
						isWide = (bt2020 != nil && [bt2020 boolValue]) || (cSpace != nil && [cSpace intValue] == 0);
						CFRelease(pDict);
					}
				}
			}

			if (curProf.isEmpty()) {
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
			}

			QVariantMap map;
			map.insert(QStringLiteral("id"), static_cast<qint64>(dId));
			map.insert(QStringLiteral("name"), dispName);
			map.insert(QStringLiteral("isMain"), CGDisplayIsMain(dId) != 0);
			map.insert(QStringLiteral("currentProfile"), curProf);
			map.insert(QStringLiteral("url"), curUrl);
			map.insert(QStringLiteral("isWideGamut"), isWide);
			map.insert(QStringLiteral("hasPresets"), dispHasPresets);
			map.insert(QStringLiteral("presetIndex"), dispPresetIdx);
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
		const auto mainId = CGMainDisplayID();

		// 1. If display supports hardware CoreDisplay presets, list them
		if (this->mGetPresetCount != nullptr && this->mCopyPreset != nullptr) {
			const auto pCount = this->mGetPresetCount(mainId);
			const auto defIdx = this->mGetFactoryDefaultPresetIndex != nullptr ? this->mGetFactoryDefaultPresetIndex(mainId) : 0;
			for (uint32_t i = 0; i < pCount; i++) {
				auto* pDict = this->mCopyPreset(mainId, i);
				if (pDict == nullptr) continue;
				NSDictionary* d = (__bridge NSDictionary*)pDict;
				NSNumber* valid = d[@"PresetValid"];
				if (valid != nil && [valid boolValue]) {
					NSString* name = d[@"PresetName"];
					NSString* desc = d[@"PresetDescription"];
					NSNumber* bt2020 = d[@"PresetBT2020Capable"];
					NSNumber* cSpace = d[@"PresetColorSpace"];
					bool wide = (bt2020 != nil && [bt2020 boolValue]) || (cSpace != nil && [cSpace intValue] == 0);

					if (name != nil) {
						QString qName = QString::fromNSString(name);
						QVariantMap entry;
						entry.insert(QStringLiteral("name"), qName);
						entry.insert(QStringLiteral("description"), desc != nil ? QString::fromNSString(desc) : QString());
						entry.insert(QStringLiteral("isWideGamut"), wide);
						entry.insert(QStringLiteral("isFactory"), (i == defIdx));
						entry.insert(QStringLiteral("isPreset"), true);
						entry.insert(QStringLiteral("presetIndex"), static_cast<int>(i));
						list.append(entry);
						seen.insert(qName);
					}
				}
				CFRelease(pDict);
			}
		}

		// 2. Discover factory display profile from main display via ColorSync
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
							if (!seen.contains(name)) {
								QString urlStr = url != nil ? QString::fromNSString(url.absoluteString) : QString();
								QVariantMap entry;
								entry.insert(QStringLiteral("name"), name);
								entry.insert(QStringLiteral("url"), urlStr);
								entry.insert(QStringLiteral("isWideGamut"), true);
								entry.insert(QStringLiteral("isFactory"), true);
								entry.insert(QStringLiteral("isPreset"), false);
								entry.insert(QStringLiteral("presetIndex"), -1);
								list.append(entry);
								seen.insert(name);
							}
						}
					}
				}
				CFRelease(devInfo);
			}
			CFRelease(uuid);
		}

		// 3. Iterate installed system and user display/RGB ColorSync profiles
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
				    entry.insert(QStringLiteral("isPreset"), false);
				    entry.insert(QStringLiteral("presetIndex"), -1);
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

bool ColorProfile::setPreset(int index, quint32 displayId) {
	if (this->mSetActivePresetIndex == nullptr || index < 0) return false;
	const auto targetId = displayId != 0 ? displayId : CGMainDisplayID();
	bool ok = this->mSetActivePresetIndex(targetId, static_cast<uint32_t>(index));
	if (this->mUpdateDisplayProfiles != nullptr) {
		this->mUpdateDisplayProfiles();
	}
	if (ok) this->poll();
	return ok;
}

bool ColorProfile::resetProfile(quint32 displayId) {
	if (!this->mSupported) return false;
	const auto targetId = displayId != 0 ? displayId : CGMainDisplayID();

	// 1. If display has presets, reset to default factory preset index
	if (this->mGetPresetCount != nullptr && this->mGetPresetCount(targetId) > 0) {
		const auto defIdx = this->mGetFactoryDefaultPresetIndex != nullptr ? this->mGetFactoryDefaultPresetIndex(targetId) : 0;
		this->setPreset(static_cast<int>(defIdx), targetId);
	}

	// 2. Clear any custom ColorSync profile override
	auto* uuid = CGDisplayCreateUUIDFromDisplayID(targetId);
	if (uuid != nullptr) {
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
		ColorSyncDeviceSetCustomProfiles(kColorSyncDisplayDeviceClass, uuid, dict);
		CFRelease(dict);
		CFRelease(uuid);
	}

	if (this->mUpdateDisplayProfiles != nullptr) {
		this->mUpdateDisplayProfiles();
	}

	this->poll();
	return true;
}

bool ColorProfile::setProfile(const QString& nameOrUrl, quint32 displayId) {
	if (!this->mSupported) return false;

	if (nameOrUrl.isEmpty() || nameOrUrl.compare(QStringLiteral("default"), Qt::CaseInsensitive) == 0 ||
	    nameOrUrl.compare(QStringLiteral("factory"), Qt::CaseInsensitive) == 0 ||
	    nameOrUrl.compare(QStringLiteral("reset"), Qt::CaseInsensitive) == 0) {
		return this->resetProfile(displayId);
	}

	const auto targetId = displayId != 0 ? displayId : CGMainDisplayID();

	// 1. If display supports presets, try matching preset names / aliases / indices
	if (this->mGetPresetCount != nullptr && this->mGetPresetCount(targetId) > 0) {
		const auto pCount = this->mGetPresetCount(targetId);

		bool isNum = false;
		int numVal = nameOrUrl.toInt(&isNum);
		if (isNum && numVal >= 0 && static_cast<uint32_t>(numVal) < pCount) {
			return this->setPreset(numVal, targetId);
		}

		int matchedPresetIdx = -1;
		QString lower = nameOrUrl.toLower().trimmed();

		for (uint32_t i = 0; i < pCount; i++) {
			auto* pDict = this->mCopyPreset(targetId, i);
			if (pDict == nullptr) continue;
			NSDictionary* d = (__bridge NSDictionary*)pDict;
			NSNumber* valid = d[@"PresetValid"];
			if (valid != nil && [valid boolValue]) {
				NSString* pName = d[@"PresetName"];
				if (pName != nil) {
					QString qName = QString::fromNSString(pName).toLower();
					if (qName == lower || qName.startsWith(lower)) {
						matchedPresetIdx = static_cast<int>(i);
						CFRelease(pDict);
						break;
					}

					// Keyword aliases
					if ((lower == QStringLiteral("srgb") || lower.contains(QStringLiteral("srgb"))) && qName.contains(QStringLiteral("srgb"))) {
						matchedPresetIdx = static_cast<int>(i);
						CFRelease(pDict);
						break;
					}
					if ((lower == QStringLiteral("print") || lower == QStringLiteral("d50") || lower == QStringLiteral("warm")) && qName.contains(QStringLiteral("d50"))) {
						matchedPresetIdx = static_cast<int>(i);
						CFRelease(pDict);
						break;
					}
					if ((lower == QStringLiteral("photo") || lower == QStringLiteral("photography")) && qName.contains(QStringLiteral("photography"))) {
						matchedPresetIdx = static_cast<int>(i);
						CFRelease(pDict);
						break;
					}
					if ((lower == QStringLiteral("cinema") || lower == QStringLiteral("dci")) && qName.contains(QStringLiteral("p3-dci"))) {
						matchedPresetIdx = static_cast<int>(i);
						CFRelease(pDict);
						break;
					}
					if ((lower == QStringLiteral("bt709") || lower == QStringLiteral("rec709") || lower == QStringLiteral("hdtv") || lower.contains(QStringLiteral("709"))) && qName.contains(QStringLiteral("bt.709"))) {
						matchedPresetIdx = static_cast<int>(i);
						CFRelease(pDict);
						break;
					}
				}
			}
			CFRelease(pDict);
		}

		if (matchedPresetIdx >= 0) {
			return this->setPreset(matchedPresetIdx, targetId);
		}
	}

	// 2. Match against ColorSync profile URL or installed profiles
	QString urlToUse;
	if (nameOrUrl.startsWith(QStringLiteral("file://")) || nameOrUrl.startsWith(QStringLiteral("/"))) {
		urlToUse = nameOrUrl;
	} else {
		for (const auto& item : this->mAvailableProfiles) {
			const auto map = item.toMap();
			const auto pName = map.value(QStringLiteral("name")).toString();
			if (pName.compare(nameOrUrl, Qt::CaseInsensitive) == 0 || pName.toLower().contains(nameOrUrl.toLower())) {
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

	if (this->mUpdateDisplayProfiles != nullptr) {
		this->mUpdateDisplayProfiles();
	}

	if (ok) this->poll();
	return ok;
}

void ColorProfile::refresh() {
	this->scanProfiles();
	this->poll();
}

} // namespace qs::cocoa
