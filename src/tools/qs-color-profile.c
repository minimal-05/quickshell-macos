// cc: -std=c11 -O2 -framework ApplicationServices -framework ColorSync -framework CoreGraphics -framework Foundation
#include <ApplicationServices/ApplicationServices.h>
#include <ColorSync/ColorSync.h>
#include <stdio.h>
#include <string.h>
#include <strings.h>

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
		if (strcasecmp(buf, ctx->target) == 0) {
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
	CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(mainId);

	if (strcmp(cmd, "get") == 0) {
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
		ColorSyncIterateInstalledProfiles(listCallback, NULL, NULL, NULL);
	} else if (strcmp(cmd, "reset") == 0) {
		if (!uuid) return 1;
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
		bool ok = ColorSyncDeviceSetCustomProfiles(kColorSyncDisplayDeviceClass, uuid, dict);
		CFRelease(dict);
		if (uuid) CFRelease(uuid);
		return ok ? 0 : 1;
	} else if (strcmp(cmd, "set") == 0) {
		if (argc < 3) {
			fprintf(stderr, "Usage: qs-color-profile set <name|path>\n");
			if (uuid) CFRelease(uuid);
			return 2;
		}
		const char* target = argv[2];
		if (strcasecmp(target, "default") == 0 || strcasecmp(target, "factory") == 0) {
			if (!uuid) return 1;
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
			bool ok = ColorSyncDeviceSetCustomProfiles(kColorSyncDisplayDeviceClass, uuid, dict);
			CFRelease(dict);
			if (uuid) CFRelease(uuid);
			return ok ? 0 : 1;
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

		if (!targetURL || !uuid) {
			fprintf(stderr, "Profile not found: %s\n", target);
			if (uuid) CFRelease(uuid);
			if (targetURL) CFRelease(targetURL);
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
		if (uuid) CFRelease(uuid);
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
			printf("Display %u: %s%s -> %s%s\n", d, name, CGDisplayIsMain(d) ? " (Main)" : "", profName, wide ? " [Wide Gamut]" : "");
		}
	} else {
		fprintf(stderr, "usage: qs-color-profile get|list|displays|set <name|path>|reset\n");
		if (uuid) CFRelease(uuid);
		return 2;
	}

	if (uuid) CFRelease(uuid);
	return 0;
}
