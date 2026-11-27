#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <CoreAudio/CoreAudio.h>
#import <AVFoundation/AVFoundation.h>
#import <mach/mach.h>
#import <mach/mach_vm.h>
#import <mach-o/dyld_images.h>
#import <libproc.h>
#import <dlfcn.h>
#import <ptrauth.h>
#include <sys/ptrace.h>
#include <sys/wait.h>
#include <sys/proc.h>
#include <signal.h>
#include <unistd.h>
#include <set>
#include <vector>
#include <string>
#include <iostream>

static pid_t find_systemstatusd_pid() {
    pid_t pids[1024];
    int bytes = proc_listpids(PROC_ALL_PIDS, 0, pids, sizeof(pids));
    if (bytes <= 0) return 0;
    int count = bytes / (int)sizeof(pid_t);
    for (int i = 0; i < count; i++) {
        if (pids[i] <= 0 || pids[i] == getpid()) continue;
        char path_buf[PROC_PIDPATHINFO_MAXSIZE];
        if (proc_pidpath(pids[i], path_buf, sizeof(path_buf)) > 0) {
            if (strstr(path_buf, "systemstatusd")) return pids[i];
        }
    }
    return 0;
}

static pid_t find_windowserver_pid() {
    pid_t pids[1024];
    int bytes = proc_listpids(PROC_ALL_PIDS, 0, pids, sizeof(pids));
    if (bytes <= 0) return 0;
    int count = bytes / (int)sizeof(pid_t);
    for (int i = 0; i < count; i++) {
        if (pids[i] <= 0 || pids[i] == getpid()) continue;
        char path_buf[PROC_PIDPATHINFO_MAXSIZE];
        if (proc_pidpath(pids[i], path_buf, sizeof(path_buf)) > 0) {
            if (strstr(path_buf, "WindowServer")) return pids[i];
        }
    }
    return 0;
}

static uint64_t get_shared_cache_slide(mach_port_t task) {
    struct task_dyld_info dyld_info;
    mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
    if (task_info(task, TASK_DYLD_INFO, (task_info_t)&dyld_info, &count) != KERN_SUCCESS) return 0;

    struct dyld_all_image_infos infos;
    mach_vm_size_t read_size = 0;
    if (mach_vm_read_overwrite(task, dyld_info.all_image_info_addr,
                               sizeof(infos), (mach_vm_address_t)&infos, &read_size) != KERN_SUCCESS) return 0;
    return infos.sharedCacheSlide;
}

static uint64_t read_ptr(mach_port_t task, uint64_t addr) {
    uint64_t val = 0;
    mach_vm_size_t outsz = 0;
    if (mach_vm_read_overwrite(task, addr, 8, (mach_vm_address_t)&val, &outsz) == KERN_SUCCESS) {
        return val;
    }
    return 0;
}

extern "C" int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
#ifndef CS_OPS_STATUS
#define CS_OPS_STATUS 0
#endif
#ifndef CS_DEBUGGED
#define CS_DEBUGGED 0x10000000
#endif

static bool ensure_cs_debugged(pid_t pid) {
    uint32_t cs_flags = 0;
    if (csops(pid, CS_OPS_STATUS, &cs_flags, sizeof(cs_flags)) == 0 && (cs_flags & CS_DEBUGGED)) {
        return true;
    }

    #pragma clang diagnostic push
    #pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (ptrace(PT_ATTACH, pid, 0, 0) == 0) {
        int status = 0;
        waitpid(pid, &status, 0);
        ptrace(PT_DETACH, pid, (caddr_t)1, 0);
        for (int i = 0; i < 20; i++) {
            usleep(5000);
            struct proc_bsdinfo bsd;
            if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, sizeof(bsd)) != sizeof(bsd) || bsd.pbi_status != SSTOP) {
                break;
            }
            kill(pid, SIGCONT);
        }
    }
    #pragma clang diagnostic pop

    cs_flags = 0;
    return csops(pid, CS_OPS_STATUS, &cs_flags, sizeof(cs_flags)) == 0 && (cs_flags & CS_DEBUGGED);
}

static int handle_native_dot(bool suppress, bool check_only) {
    pid_t pid = find_windowserver_pid();
    if (!pid) return 1;

    mach_port_t task = MACH_PORT_NULL;
    if (task_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS || !task) return 1;

    void *sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW);
    if (!sl) { mach_port_deallocate(mach_task_self(), task); return 1; }

    uint64_t local_slide = get_shared_cache_slide(mach_task_self());
    uint64_t remote_slide = get_shared_cache_slide(task);

    void *local_sls = dlsym(sl, "SLSAllowPrivacyIndicatorSuppression");
    if (!local_sls) { mach_port_deallocate(mach_task_self(), task); return 1; }

    uint64_t local_sls_clean = (uint64_t)ptrauth_strip(local_sls, ptrauth_key_function_pointer);
    uint64_t remote_sls = local_sls_clean - local_slide + remote_slide;
    uint64_t remote_target_fn = remote_sls - 3485440;

    mach_vm_size_t read_size = 0;
    uint32_t current_insns[2] = {0};
    if (mach_vm_read_overwrite(task, remote_target_fn, sizeof(current_insns), (mach_vm_address_t)current_insns, &read_size) != KERN_SUCCESS ||
        read_size != sizeof(current_insns)) {
        mach_port_deallocate(mach_task_self(), task);
        return 1;
    }

    uint32_t orig_insns[2] = { 0xd503237f, 0xd106c3ff };
    uint32_t patch_insns[2] = { 0xd2800000, 0xd65f03c0 };

    bool is_orig = (current_insns[0] == orig_insns[0] && current_insns[1] == orig_insns[1]);
    bool is_currently_suppressed = (current_insns[0] == patch_insns[0] && current_insns[1] == patch_insns[1]);

    if (check_only) {
        std::cout << (is_currently_suppressed ? "suppressed" : "native") << std::endl;
        mach_port_deallocate(mach_task_self(), task);
        return 0;
    }

    if (!is_orig && !is_currently_suppressed) {
        mach_port_deallocate(mach_task_self(), task);
        return 1;
    }

    if (suppress == is_currently_suppressed) {
        mach_port_deallocate(mach_task_self(), task);
        return 0;
    }

    if (!ensure_cs_debugged(pid)) {
        mach_port_deallocate(mach_task_self(), task);
        return 1;
    }

    mach_vm_address_t page = remote_target_fn & ~0x3fffull;
    if (mach_vm_protect(task, page, 0x4000, 0, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS) {
        mach_port_deallocate(mach_task_self(), task);
        return 1;
    }

    const uint32_t *insns = suppress ? patch_insns : orig_insns;
    kern_return_t wkr = mach_vm_write(task, remote_target_fn, (vm_offset_t)insns, sizeof(patch_insns));
    mach_vm_protect(task, page, 0x4000, 0, VM_PROT_READ | VM_PROT_EXECUTE);

    vm_machine_attribute_val_t flush = MATTR_VAL_ICACHE_FLUSH;
    mach_vm_machine_attribute(task, remote_target_fn, sizeof(patch_insns), MATTR_CACHE, &flush);

    mach_port_deallocate(mach_task_self(), task);
    return wkr == KERN_SUCCESS ? 0 : 1;
}

static pid_t get_exact_attribution_pid(mach_port_t task, uint64_t item) {
    if (!item || item < 0x100000000) return 0;
    uint64_t act = read_ptr(task, item + 16);
    if (!act || act < 0x100000000) return 0;

    uint64_t ent = read_ptr(task, act + 24);
    if (!ent || ent < 0x100000000) return 0;

    uint64_t exec = read_ptr(task, ent + 16);
    if (!exec || exec < 0x100000000) return 0;

    uint64_t token_obj = read_ptr(task, exec + 48);
    if (!token_obj || token_obj < 0x100000000) return 0;

    uint32_t token[8];
    mach_vm_size_t outsz = 0;
    if (mach_vm_read_overwrite(task, token_obj + 8, sizeof(token), (mach_vm_address_t)token, &outsz) == KERN_SUCCESS) {
        pid_t p = (pid_t)token[5];
        if (p > 0 && p < 100000) return p;
    }
    return 0;
}

static std::vector<pid_t> parse_stlist_data(mach_port_t task, uint64_t list_addr) {
    std::vector<pid_t> pids;
    if (!list_addr || list_addr < 0x100000000) return pids;

    uint64_t objects_arr = read_ptr(task, list_addr + 8);
    if (!objects_arr || objects_arr < 0x100000000) return pids;

    uint64_t buffer = read_ptr(task, objects_arr + 16);
    if (!buffer || buffer < 0x100000000) return pids;

    uint32_t count = (uint32_t)read_ptr(task, objects_arr + 32);
    if (count > 32) count = 32;

    for (uint32_t i = 0; i < count; i++) {
        uint64_t item = read_ptr(task, buffer + i * 8);
        if (!item || item < 0x100000000) break;
        pid_t p = get_exact_attribution_pid(task, item);
        if (p > 0) pids.push_back(p);
    }
    return pids;
}

static bool isOwnTapDevice(AudioDeviceID dev) {
    CFStringRef uid = nullptr;
    UInt32 uidSize = sizeof(uid);
    AudioObjectPropertyAddress uidAddr = {
        .mSelector = kAudioDevicePropertyDeviceUID,
        .mScope = kAudioObjectPropertyScopeGlobal,
        .mElement = kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(dev, &uidAddr, 0, NULL, &uidSize, &uid) != noErr || uid == nullptr) {
        return false;
    }
    bool own = CFStringHasPrefix(uid, CFSTR("org.quickshell."));
    CFRelease(uid);
    return own;
}

static bool isAnyMicRunning() {
    AudioObjectPropertyAddress devsAddr = {
        .mSelector = kAudioHardwarePropertyDevices,
        .mScope = kAudioObjectPropertyScopeGlobal,
        .mElement = kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &devsAddr, 0, NULL, &size) != noErr || size == 0) return false;

    int count = size / sizeof(AudioDeviceID);
    std::vector<AudioDeviceID> allDevs(count);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &devsAddr, 0, NULL, &size, allDevs.data()) != noErr) return false;

    for (AudioDeviceID dev : allDevs) {
        if (isOwnTapDevice(dev)) continue;

        AudioObjectPropertyAddress streamAddr = {
            .mSelector = kAudioDevicePropertyStreams,
            .mScope = kAudioObjectPropertyScopeInput,
            .mElement = kAudioObjectPropertyElementMain
        };
        UInt32 streamSize = 0;
        AudioObjectGetPropertyDataSize(dev, &streamAddr, 0, NULL, &streamSize);
        if (streamSize == 0) continue;

        UInt32 isRunning = 0;
        UInt32 runSize = sizeof(isRunning);
        AudioObjectPropertyAddress runAddr = {
            .mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere,
            .mScope = kAudioObjectPropertyScopeGlobal,
            .mElement = kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyData(dev, &runAddr, 0, NULL, &runSize, &isRunning) == noErr && isRunning != 0) {
            return true;
        }
    }
    return false;
}

static std::vector<pid_t> resolveMicPidsViaCoreAudio() {
    std::vector<pid_t> pids;
    AudioObjectPropertyAddress procsAddr = {
        .mSelector = kAudioHardwarePropertyProcessObjectList,
        .mScope = kAudioObjectPropertyScopeGlobal,
        .mElement = kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &procsAddr, 0, NULL, &size) != noErr || size == 0) {
        return pids;
    }

    std::vector<AudioObjectID> procs(size / sizeof(AudioObjectID));
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &procsAddr, 0, NULL, &size, procs.data()) != noErr) {
        return pids;
    }

    for (AudioObjectID procObj : procs) {
        UInt32 isRunningInput = 0;
        UInt32 runSize = sizeof(isRunningInput);
        AudioObjectPropertyAddress runAddr = {
            .mSelector = kAudioProcessPropertyIsRunningInput,
            .mScope = kAudioObjectPropertyScopeGlobal,
            .mElement = kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyData(procObj, &runAddr, 0, NULL, &runSize, &isRunningInput) != noErr || isRunningInput == 0) {
            continue;
        }

        // Exclude processes only tapping output audio (no real physical/virtual input device in ScopeInput)
        AudioObjectPropertyAddress devsAddr = {
            .mSelector = kAudioProcessPropertyDevices,
            .mScope = kAudioObjectPropertyScopeInput,
            .mElement = kAudioObjectPropertyElementMain
        };
        UInt32 devsSize = 0;
        if (AudioObjectGetPropertyDataSize(procObj, &devsAddr, 0, NULL, &devsSize) != noErr || devsSize == 0) {
            continue;
        }
        std::vector<AudioDeviceID> devs(devsSize / sizeof(AudioDeviceID));
        if (AudioObjectGetPropertyData(procObj, &devsAddr, 0, NULL, &devsSize, devs.data()) != noErr) {
            continue;
        }
        bool hasNonTapInputDevice = false;
        for (AudioDeviceID dev : devs) {
            if (!isOwnTapDevice(dev)) {
                hasNonTapInputDevice = true;
                break;
            }
        }
        if (!hasNonTapInputDevice) continue;

        pid_t p = 0;
        UInt32 pidSize = sizeof(p);
        AudioObjectPropertyAddress pidAddr = {
            .mSelector = kAudioProcessPropertyPID,
            .mScope = kAudioObjectPropertyScopeGlobal,
            .mElement = kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyData(procObj, &pidAddr, 0, NULL, &pidSize, &p) == noErr && p > 0) {
            pids.push_back(p);
        }
    }
    return pids;
}

static bool isAnyCameraRunning() {
    AVCaptureDeviceDiscoverySession *session = [AVCaptureDeviceDiscoverySession
        discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeExternal]
                              mediaType:AVMediaTypeVideo
                               position:AVCaptureDevicePositionUnspecified];
    for (AVCaptureDevice *d in session.devices) {
        if ([d isInUseByAnotherApplication]) return true;
    }
    return false;
}

int main(int argc, char **argv) {
    if (argc > 1) {
        if (strcmp(argv[1], "--suppress-native") == 0) {
            return handle_native_dot(true, false);
        } else if (strcmp(argv[1], "--restore-native") == 0) {
            return handle_native_dot(false, false);
        } else if (strcmp(argv[1], "--status-native") == 0) {
            return handle_native_dot(false, true);
        }
    }

    @autoreleasepool {
        std::vector<std::string> mic_names;
        std::vector<std::string> cam_names;
        std::vector<std::string> screen_names;
        std::vector<std::string> audio_names;

        pid_t status_pid = find_systemstatusd_pid();
        mach_port_t task = MACH_PORT_NULL;
        if (status_pid > 0) {
            task_for_pid(mach_task_self(), status_pid, &task);
        }

        uint64_t domain7_data = 0;

        if (task != MACH_PORT_NULL) {
            mach_vm_address_t addr = 0;
            mach_vm_size_t size = 0;
            vm_region_basic_info_data_64_t info;
            mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
            mach_port_t obj;
            mach_vm_region(task, &addr, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &obj);

            uint64_t tm = read_ptr(task, addr + 0x8318);
            uint64_t server = read_ptr(task, tm + 8);
            uint64_t changeLog = read_ptr(task, server + 40);
            uint64_t recordsByKey = read_ptr(task, changeLog + 16);

            uint64_t dict_buffer = read_ptr(task, recordsByKey + 8);
            for (int i = 0; i < 4; i++) {
                uint64_t val = read_ptr(task, dict_buffer + (i * 8));
                if (val > 0x100000000 && val < 0x200000000) {
                    uint64_t entries_dict = read_ptr(task, val + 24);
                    if (entries_dict > 0x100000000 && entries_dict < 0x200000000) {
                        uint64_t entries_buf = read_ptr(task, entries_dict + 8);
                        for (int k = 0; k < 4; k++) {
                            uint64_t key = read_ptr(task, entries_buf + (k * 8));
                            if ((key & 0xF) == 0xA || (key & 0xF) == 0x2 || key == 7) {
                                uint64_t candidate = read_ptr(task, entries_buf + 16 + (k * 8));
                                if (candidate > 0x100000000) {
                                    domain7_data = candidate;
                                    break;
                                }
                            }
                        }
                    }
                }
                if (domain7_data) break;
            }
        }

        auto resolvePid = [](pid_t p) -> std::string {
            if (p <= 0 || p == getpid()) return "";
            char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
            char name[256] = {0};
            proc_pidpath(p, path, sizeof(path));
            proc_name(p, name, sizeof(name));

            if (strstr(path, "quickshell") || strstr(path, "Quickshell")) return "";
            if (strstr(path, "ContinuityCaptureAgent")) return "";
            if (strstr(path, "com.apple.WebKit.GPU")) return "Safari";

            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:p];
            if (app && app.localizedName) {
                return [app.localizedName UTF8String];
            } else if (name[0]) {
                return std::string(name);
            }
            return "";
        };

        if (domain7_data && task != MACH_PORT_NULL) {
            // 1. Microphone attributions from systemstatusd domain 7
            std::vector<pid_t> mic_pids = parse_stlist_data(task, read_ptr(task, domain7_data + 8));
            for (pid_t p : mic_pids) {
                std::string n = resolvePid(p);
                if (!n.empty() && std::find(mic_names.begin(), mic_names.end(), n) == mic_names.end()) {
                    mic_names.push_back(n);
                }
            }

            // 2. Camera attributions from systemstatusd domain 7
            std::vector<pid_t> cam_pids = parse_stlist_data(task, read_ptr(task, domain7_data + 32));
            for (pid_t p : cam_pids) {
                std::string n = resolvePid(p);
                if (!n.empty() && std::find(cam_names.begin(), cam_names.end(), n) == cam_names.end()) {
                    cam_names.push_back(n);
                }
            }

            // 3. Screen capture attributions from systemstatusd domain 7
            std::vector<pid_t> sc_pids = parse_stlist_data(task, read_ptr(task, domain7_data + 40));
            for (pid_t p : sc_pids) {
                std::string n = resolvePid(p);
                if (!n.empty() && std::find(screen_names.begin(), screen_names.end(), n) == screen_names.end()) {
                    screen_names.push_back(n);
                }
            }
        }

        // Camera fallback: if hardware camera is active or a known camera app is running and frontmost
        if (cam_names.empty() && isAnyCameraRunning()) {
            for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
                NSString *bid = [app bundleIdentifier];
                if ([bid isEqualToString:@"com.apple.PhotoBooth"] ||
                    [bid isEqualToString:@"com.apple.FaceTime"] ||
                    [bid isEqualToString:@"us.zoom.xos"]) {
                    if (!app.isHidden) {
                        cam_names.push_back([app.localizedName UTF8String]);
                    }
                }
            }
            if (cam_names.empty()) cam_names.push_back("Camera");
        }

        // Hardware audio fallback if systemstatusd didn't have attribution yet
        if (mic_names.empty() && isAnyMicRunning()) {
            for (pid_t p : resolveMicPidsViaCoreAudio()) {
                std::string appName = resolvePid(p);
                if (!appName.empty() &&
                    std::find(mic_names.begin(), mic_names.end(), appName) == mic_names.end()) {
                    mic_names.push_back(appName);
                }
            }
            if (mic_names.empty()) mic_names.push_back("Microphone");
        }

        if (task != MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self(), task);
        }

        auto printList = [](const std::vector<std::string> &list) {
            std::cout << "[";
            for (size_t i = 0; i < list.size(); i++) {
                if (i > 0) std::cout << ",";
                std::cout << "\"" << list[i] << "\"";
            }
            std::cout << "]";
        };

        std::cout << "{\"mic\":";
        printList(mic_names);
        std::cout << ",\"camera\":";
        printList(cam_names);
        std::cout << ",\"screen\":";
        printList(screen_names);
        std::cout << ",\"audio\":";
        printList(audio_names);
        std::cout << "}" << std::endl;
    }
    return 0;
}
