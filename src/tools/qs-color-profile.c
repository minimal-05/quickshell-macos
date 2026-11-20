// cc: -std=c11 -O2 -framework ApplicationServices -framework ColorSync -framework CoreGraphics -framework Foundation
#include <ApplicationServices/ApplicationServices.h>
#include <ColorSync/ColorSync.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

typedef uint32_t (*GetPresetCount_t)(CGDirectDisplayID);
typedef uint32_t (*GetActivePresetIndex_t)(CGDirectDisplayID);
typedef bool (*SetActivePresetIndex_t)(CGDirectDisplayID, uint32_t);
typedef CFDictionaryRef (*CopyPreset_t)(CGDirectDisplayID, uint32_t);
typedef uint32_t (*GetFactoryDefaultPresetIndex_t)(CGDirectDisplayID);
typedef void (*UpdateDisplayProfiles_t)(void);

struct FindCtx {
	const char* target;
	CFURLRef foundURL;
};

static bool findCallback(CFDictionaryRef dict, void* userInfo) {
	if (!dict) return true;
	struct FindCtx* ctx = (struct FindCtx*)userInfo;
	CFStringRef desc = (CFStringRef)CFDictionaryGetValue(dict, kColorSyncProfileDescription);
	CFURLRef url = (CFURLRef)CFDictionaryGetValue(dict, kColorSyncProfileURL);
	if (!desc || !url) return true;

	char buf[256];
	if (CFStringGetCString(desc, buf, sizeof(buf), kCFStringEncodingUTF8)) {
		if (strcasecmp(buf, ctx->target) == 0 || strcasestr(buf, ctx->target) != NULL) {
			ctx->foundURL = (CFURLRef)CFRetain(url);
			return false;
		}
	}
	return true;
}

static bool listCallback(CFDictionaryRef dict, void* userInfo) {
	(void)userInfo;
	if (!dict) return true;
	CFStringRef pClass = (CFStringRef)CFDictionaryGetValue(dict, kColorSyncProfileClass);
	CFStringRef pSpace = (CFStringRef)CFDictionaryGetValue(dict, kColorSyncProfileColorSpace);
	CFStringRef desc = (CFStringRef)CFDictionaryGetValue(dict, kColorSyncProfileDescription);
	CFURLRef url = (CFURLRef)CFDictionaryGetValue(dict, kColorSyncProfileURL);
	if (!desc || !url) return true;

	bool isDisplayOrRGB = false;
	if (pClass && CFStringCompare(pClass, CFSTR("mntr"), 0) == kCFCompareEqualTo) isDisplayOrRGB = true;
	if (pSpace && CFStringCompare(pSpace, CFSTR("RGB "), 0) == kCFCompareEqualTo) isDisplayOrRGB = true;

	if (isDisplayOrRGB) {
		char buf[256];
		if (CFStringGetCString(desc, buf, sizeof(buf), kCFStringEncodingUTF8)) {
			bool wide = false;
			ColorSyncProfileRef prof = ColorSyncProfileCreateWithURL(url, NULL);
			if (prof) {
				wide = ColorSyncProfileIsWideGamut(prof);
				CFRelease(prof);
			}
			printf("%s%s\n", buf, wide ? " [Wide Gamut]" : "");
		}
	}
	return true;
}

int main(int argc, char** argv) {
	const char* cmd = argc > 1 ? argv[1] : "get";
	uint32_t mainId = CGMainDisplayID();

	void* cdHandle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY);
	GetPresetCount_t getPresetCount = cdHandle ? (GetPresetCount_t)dlsym(cdHandle, "CoreDisplay_Display_GetPresetCount") : NULL;
	GetActivePresetIndex_t getActivePreset = cdHandle ? (GetActivePresetIndex_t)dlsym(cdHandle, "CoreDisplay_Display_GetActivePresetIndex") : NULL;
	SetActivePresetIndex_t setActivePreset = cdHandle ? (SetActivePresetIndex_t)dlsym(cdHandle, "CoreDisplay_Display_SetActivePresetIndex") : NULL;
	CopyPreset_t copyPreset = cdHandle ? (CopyPreset_t)dlsym(cdHandle, "CoreDisplay_Display_CopyPreset") : NULL;
	GetFactoryDefaultPresetIndex_t getDefaultPreset = cdHandle ? (GetFactoryDefaultPresetIndex_t)dlsym(cdHandle, "CoreDisplay_Display_GetFactoryDefaultPresetIndex") : NULL;
	UpdateDisplayProfiles_t updateProfiles = cdHandle ? (UpdateDisplayProfiles_t)dlsym(cdHandle, "CoreDisplay_UpdateDisplayProfiles") : NULL;

	uint32_t presetCount = getPresetCount ? getPresetCount(mainId) : 0;

	if (strcmp(cmd, "get") == 0) {
		if (presetCount > 0 && getActivePreset && copyPreset) {
			uint32_t act = getActivePreset(mainId);
			CFDictionaryRef pDict = copyPreset(mainId, act);
			if (pDict) {
				CFStringRef name = (CFStringRef)CFDictionaryGetValue(pDict, CFSTR("PresetName"));
				if (name) {
					char buf[256];
					CFStringGetCString(name, buf, sizeof(buf), kCFStringEncodingUTF8);
					printf("%s\n", buf);
					CFRelease(pDict);
					if (cdHandle) dlclose(cdHandle);
					return 0;
				}
				CFRelease(pDict);
			}
		}

		ColorSyncProfileRef prof = ColorSyncProfileCreateWithDisplayID(mainId);
		if (prof) {
			CFStringRef desc = ColorSyncProfileCopyDescriptionString(prof);
			if (desc) {
				char buf[256];
				CFStringGetCString(desc, buf, sizeof(buf), kCFStringEncodingUTF8);
				printf("%s\n", buf);
				CFRelease(desc);
			}
			CFRelease(prof);
		} else {
			printf("Unknown\n");
		}
	} else if (strcmp(cmd, "list") == 0) {
		if (presetCount > 0 && copyPreset && getActivePreset) {
			uint32_t act = getActivePreset(mainId);
			for (uint32_t i = 0; i < presetCount; i++) {
				CFDictionaryRef pDict = copyPreset(mainId, i);
				if (!pDict) continue;
				CFBooleanRef valid = (CFBooleanRef)CFDictionaryGetValue(pDict, CFSTR("PresetValid"));
				if (valid && CFBooleanGetValue(valid)) {
					CFStringRef name = (CFStringRef)CFDictionaryGetValue(pDict, CFSTR("PresetName"));
					if (name) {
						char buf[256];
						CFStringGetCString(name, buf, sizeof(buf), kCFStringEncodingUTF8);
						CFBooleanRef bt2020 = (CFBooleanRef)CFDictionaryGetValue(pDict, CFSTR("PresetBT2020Capable"));
						bool wide = (bt2020 && CFBooleanGetValue(bt2020));
						printf("%s%s%s\n", buf, wide ? " [Wide Gamut]" : "", (i == act) ? " *ACTIVE*" : "");
					}
				}
				CFRelease(pDict);
			}
		} else {
			ColorSyncIterateInstalledProfiles(listCallback, NULL, NULL, NULL);
		}
	} else if (strcmp(cmd, "reset") == 0) {
		if (presetCount > 0 && setActivePreset) {
			uint32_t defIdx = getDefaultPreset ? getDefaultPreset(mainId) : 0;
			setActivePreset(mainId, defIdx);
		}

		CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(mainId);
		if (uuid) {
			const void* keys[] = { kColorSyncDeviceDefaultProfileID };
			const void* values[] = { kCFNull };
			CFDictionaryRef dict = CFDictionaryCreate(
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
		if (updateProfiles) updateProfiles();
	} else if (strcmp(cmd, "set") == 0) {
		if (argc < 3) {
			fprintf(stderr, "Usage: qs-color-profile set <name|path|index>\n");
			if (cdHandle) dlclose(cdHandle);
			return 2;
		}
		const char* target = argv[2];

		if (strcasecmp(target, "default") == 0 || strcasecmp(target, "factory") == 0 || strcasecmp(target, "reset") == 0) {
			if (presetCount > 0 && setActivePreset) {
				uint32_t defIdx = getDefaultPreset ? getDefaultPreset(mainId) : 0;
				setActivePreset(mainId, defIdx);
			}
			CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(mainId);
			if (uuid) {
				const void* keys[] = { kColorSyncDeviceDefaultProfileID };
				const void* values[] = { kCFNull };
				CFDictionaryRef dict = CFDictionaryCreate(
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
			if (updateProfiles) updateProfiles();
			if (cdHandle) dlclose(cdHandle);
			return 0;
		}

		if (presetCount > 0 && setActivePreset && copyPreset) {
			char* endptr = NULL;
			long val = strtol(target, &endptr, 10);
			if (*target != '\0' && *endptr == '\0' && val >= 0 && (uint32_t)val < presetCount) {
				setActivePreset(mainId, (uint32_t)val);
				if (updateProfiles) updateProfiles();
				if (cdHandle) dlclose(cdHandle);
				return 0;
			}

			int matchIdx = -1;
			for (uint32_t i = 0; i < presetCount; i++) {
				CFDictionaryRef pDict = copyPreset(mainId, i);
				if (!pDict) continue;
				CFBooleanRef valid = (CFBooleanRef)CFDictionaryGetValue(pDict, CFSTR("PresetValid"));
				if (valid && CFBooleanGetValue(valid)) {
					CFStringRef name = (CFStringRef)CFDictionaryGetValue(pDict, CFSTR("PresetName"));
					if (name) {
						char buf[256];
						CFStringGetCString(name, buf, sizeof(buf), kCFStringEncodingUTF8);
						if (strcasecmp(buf, target) == 0 || strcasestr(buf, target) != NULL) {
							matchIdx = (int)i;
						} else if ((strcasecmp(target, "srgb") == 0 || strcasestr(target, "srgb") != NULL) && strcasestr(buf, "srgb") != NULL) {
							matchIdx = (int)i;
						} else if ((strcasecmp(target, "print") == 0 || strcasecmp(target, "d50") == 0 || strcasecmp(target, "warm") == 0) && strcasestr(buf, "d50") != NULL) {
							matchIdx = (int)i;
						} else if ((strcasecmp(target, "photo") == 0 || strcasecmp(target, "photography") == 0) && strcasestr(buf, "photography") != NULL) {
							matchIdx = (int)i;
						} else if ((strcasecmp(target, "cinema") == 0 || strcasecmp(target, "dci") == 0) && strcasestr(buf, "p3-dci") != NULL) {
							matchIdx = (int)i;
						} else if ((strcasecmp(target, "bt709") == 0 || strcasestr(target, "709") != NULL) && strcasestr(buf, "bt.709") != NULL) {
							matchIdx = (int)i;
						}
					}
				}
				CFRelease(pDict);
				if (matchIdx >= 0) break;
			}

			if (matchIdx >= 0) {
				setActivePreset(mainId, (uint32_t)matchIdx);
				if (updateProfiles) updateProfiles();
				if (cdHandle) dlclose(cdHandle);
				return 0;
			}
		}

		CFURLRef targetURL = NULL;
		if (strncmp(target, "file://", 7) == 0) {
			CFStringRef s = CFStringCreateWithCString(kCFAllocatorDefault, target, kCFStringEncodingUTF8);
			targetURL = CFURLCreateWithString(kCFAllocatorDefault, s, NULL);
			CFRelease(s);
		} else if (target[0] == '/') {
			CFStringRef s = CFStringCreateWithCString(kCFAllocatorDefault, target, kCFStringEncodingUTF8);
			targetURL = CFURLCreateWithFileSystemPath(kCFAllocatorDefault, s, kCFURLPOSIXPathStyle, false);
			CFRelease(s);
		} else {
			struct FindCtx ctx = { target, NULL };
			ColorSyncIterateInstalledProfiles(findCallback, NULL, &ctx, NULL);
			targetURL = ctx.foundURL;
		}

		CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(mainId);
		if (!targetURL || !uuid) {
			fprintf(stderr, "Profile not found: %s\n", target);
			if (uuid) CFRelease(uuid);
			if (targetURL) CFRelease(targetURL);
			if (cdHandle) dlclose(cdHandle);
			return 1;
		}

		const void* keys[] = { kColorSyncDeviceDefaultProfileID };
		const void* values[] = { targetURL };
		CFDictionaryRef dict = CFDictionaryCreate(
		    kCFAllocatorDefault,
		    keys,
		    values,
		    1,
		    &kCFTypeDictionaryKeyCallBacks,
		    &kCFTypeDictionaryValueCallBacks
		);
		bool ok = ColorSyncDeviceSetCustomProfiles(kColorSyncDisplayDeviceClass, uuid, dict);
		CFRelease(dict);
		CFRelease(targetURL);
		CFRelease(uuid);
		if (updateProfiles) updateProfiles();
		if (cdHandle) dlclose(cdHandle);
		return ok ? 0 : 1;
	} else if (strcmp(cmd, "displays") == 0) {
		uint32_t count = 0;
		CGGetActiveDisplayList(0, NULL, &count);
		CGDirectDisplayID displays[count];
		CGGetActiveDisplayList(count, displays, &count);

		for (uint32_t i = 0; i < count; i++) {
			CGDirectDisplayID d = displays[i];
			CFUUIDRef dUuid = CGDisplayCreateUUIDFromDisplayID(d);
			char name[256] = "Display";
			if (dUuid) {
				CFDictionaryRef devInfo = ColorSyncDeviceCopyDeviceInfo(kColorSyncDisplayDeviceClass, dUuid);
				if (devInfo) {
					CFStringRef desc = (CFStringRef)CFDictionaryGetValue(devInfo, kColorSyncDeviceDescription);
					if (desc) CFStringGetCString(desc, name, sizeof(name), kCFStringEncodingUTF8);
					CFRelease(devInfo);
				}
				CFRelease(dUuid);
			}

			char profName[256] = "Unknown";
			bool wide = false;
			uint32_t dPresetCount = getPresetCount ? getPresetCount(d) : 0;
			if (dPresetCount > 0 && getActivePreset && copyPreset) {
				uint32_t act = getActivePreset(d);
				CFDictionaryRef pDict = copyPreset(d, act);
				if (pDict) {
					CFStringRef pName = (CFStringRef)CFDictionaryGetValue(pDict, CFSTR("PresetName"));
					if (pName) CFStringGetCString(pName, profName, sizeof(profName), kCFStringEncodingUTF8);
					CFBooleanRef bt2020 = (CFBooleanRef)CFDictionaryGetValue(pDict, CFSTR("PresetBT2020Capable"));
					wide = (bt2020 && CFBooleanGetValue(bt2020));
					CFRelease(pDict);
				}
			} else {
				ColorSyncProfileRef prof = ColorSyncProfileCreateWithDisplayID(d);
				if (prof) {
					CFStringRef pDesc = ColorSyncProfileCopyDescriptionString(prof);
					if (pDesc) {
						CFStringGetCString(pDesc, profName, sizeof(profName), kCFStringEncodingUTF8);
						CFRelease(pDesc);
					}
					wide = ColorSyncProfileIsWideGamut(prof);
					CFRelease(prof);
				}
			}
			printf("Display %u: %s%s -> %s%s\n", d, name, CGDisplayIsMain(d) ? " (Main)" : "", profName, wide ? " [Wide Gamut]" : "");
		}
	} else {
		fprintf(stderr, "usage: qs-color-profile get|list|displays|set <name|path|index>|reset\n");
		if (cdHandle) dlclose(cdHandle);
		return 2;
	}

	if (cdHandle) dlclose(cdHandle);
	return 0;
}
