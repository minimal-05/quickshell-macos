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
    mach_vm_read_overwrite(task, remote_target_fn, sizeof(current_insns), (mach_vm_address_t)current_insns, &read_size);

    uint32_t orig_insns[2] = { 0xd503237f, 0xd106c3ff };
    uint32_t patch_insns[2] = { 0xd2800000, 0xd65f03c0 };

    bool is_currently_suppressed = (current_insns[0] == patch_insns[0]);

    if (check_only) {
        std::cout << (is_currently_suppressed ? "suppressed" : "native") << std::endl;
        mach_port_deallocate(mach_task_self(), task);
        return 0;
    }

    if (suppress == is_currently_suppressed) {
        mach_port_deallocate(mach_task_self(), task);
        return 0;
    }

    mach_vm_address_t page = remote_target_fn & ~0x3fffull;
    mach_vm_protect(task, page, 0x4000, 0, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);

    if (suppress) {
        mach_vm_write(task, remote_target_fn, (vm_offset_t)patch_insns, sizeof(patch_insns));
    } else {
        mach_vm_write(task, remote_target_fn, (vm_offset_t)orig_insns, sizeof(orig_insns));
    }

    mach_vm_protect(task, page, 0x4000, 0, VM_PROT_READ | VM_PROT_EXECUTE);
    mach_port_deallocate(mach_task_self(), task);
    return 0;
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

static pid_t extract_pid_from_attribution(mach_port_t task, uint64_t attribution_obj) {
    if (!attribution_obj) return 0;
    // An attribution object is around 64-128 bytes and contains pointers to activityAttribution, etc.
    // Read up to 256 bytes and look for an audit_token_t (pattern of uid: auid=502, euid=502, etc.)
    uint32_t buf[64];
    mach_vm_size_t outsz = 0;
    if (mach_vm_read_overwrite(task, attribution_obj, sizeof(buf), (mach_vm_address_t)buf, &outsz) != KERN_SUCCESS) return 0;

    for (size_t i = 0; i < 56; i++) {
        if (buf[i] == 502 && buf[i+1] == 502 && buf[i+2] == 20 && buf[i+3] == 502 && buf[i+4] == 20) {
            pid_t p = (pid_t)buf[i+5];
            if (p > 0 && p < 100000) return p;
        }
    }

    // Try reading referenced pointers
    for (size_t i = 0; i < 8; i++) {
        uint64_t ref = read_ptr(task, attribution_obj + i * 8);
        if (ref > 0x100000000 && ref < 0x2000000000) {
            if (mach_vm_read_overwrite(task, ref, sizeof(buf), (mach_vm_address_t)buf, &outsz) == KERN_SUCCESS) {
                for (size_t j = 0; j < 56; j++) {
                    if (buf[j] == 502 && buf[j+1] == 502 && buf[j+2] == 20 && buf[j+3] == 502 && buf[j+4] == 20) {
                        pid_t p = (pid_t)buf[j+5];
                        if (p > 0 && p < 100000) return p;
                    }
                }
            }
        }
    }
    return 0;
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
        bool mic_hardware_active = isAnyMicRunning();
        bool cam_hardware_active = isAnyCameraRunning();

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

            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:p];
            if (app && app.localizedName) {
                return [app.localizedName UTF8String];
            } else if (name[0]) {
                return std::string(name);
            }
            return "";
        };

        // 1. Process Microphones
        if (mic_hardware_active) {
            std::set<pid_t> mic_pids;
            if (domain7_data && task != MACH_PORT_NULL) {
                uint64_t micList = read_ptr(task, domain7_data + 8);
                uint64_t micArr = read_ptr(task, micList + 8);
                uint64_t micCount = (read_ptr(task, micArr + 24) >> 32);
                if (micCount == 0) micCount = read_ptr(task, micArr + 8);
                if (micCount > 0 && micCount < 32) {
                    uint64_t elems = read_ptr(task, micArr + 16);
                    for (uint64_t i = 0; i < micCount; i++) {
                        uint64_t obj = read_ptr(task, elems + i * 8);
                        pid_t p = extract_pid_from_attribution(task, obj);
                        if (p > 0) mic_pids.insert(p);
                    }
                }
            }

            if (mic_pids.empty()) {
                // CoreAudio fallback
                FILE *fp = popen("lsof -F p /System/Library/Components/CoreAudio.component/Contents/MacOS/CoreAudio 2>/dev/null", "r");
                if (fp) {
                    char line[64];
                    while (fgets(line, sizeof(line), fp)) {
                        if (line[0] == 'p') {
                            pid_t p = atoi(line + 1);
                            std::string appName = resolvePid(p);
                            if (!appName.empty() && appName != "Telegram") {
                                mic_pids.insert(p);
                            }
                        }
                    }
                    pclose(fp);
                }
            }

            for (pid_t p : mic_pids) {
                std::string n = resolvePid(p);
                if (!n.empty() && std::find(mic_names.begin(), mic_names.end(), n) == mic_names.end()) {
                    mic_names.push_back(n);
                }
            }
            if (mic_names.empty()) mic_names.push_back("Microphone");
        }

        // 2. Process Cameras
        if (cam_hardware_active) {
            std::set<pid_t> cam_pids;
            if (domain7_data && task != MACH_PORT_NULL) {
                uint64_t camList = read_ptr(task, domain7_data + 32);
                uint64_t camArr = read_ptr(task, camList + 8);
                uint64_t camCount = (read_ptr(task, camArr + 24) >> 32);
                if (camCount == 0) camCount = read_ptr(task, camArr + 8);
                if (camCount > 0 && camCount < 32) {
                    uint64_t elems = read_ptr(task, camArr + 16);
                    for (uint64_t i = 0; i < camCount; i++) {
                        uint64_t obj = read_ptr(task, elems + i * 8);
                        pid_t p = extract_pid_from_attribution(task, obj);
                        if (p > 0) cam_pids.insert(p);
                    }
                }
            }

            for (pid_t p : cam_pids) {
                std::string n = resolvePid(p);
                if (!n.empty() && std::find(cam_names.begin(), cam_names.end(), n) == cam_names.end()) {
                    cam_names.push_back(n);
                }
            }

            if (cam_names.empty()) {
                // Check running camera apps
                for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
                    NSString *bid = [app bundleIdentifier];
                    if ([bid isEqualToString:@"com.apple.FaceTime"] ||
                        [bid isEqualToString:@"com.apple.PhotoBooth"] ||
                        [bid isEqualToString:@"us.zoom.xos"]) {
                        if (!app.isHidden) cam_names.push_back([app.localizedName UTF8String]);
                    }
                }
                if (cam_names.empty()) cam_names.push_back("Camera");
            }
        }

        // 3. Process Screen Capture
        if (domain7_data && task != MACH_PORT_NULL) {
            uint64_t scList = read_ptr(task, domain7_data + 40);
            uint64_t scArr = read_ptr(task, scList + 8);
            uint64_t scCount = (read_ptr(task, scArr + 24) >> 32);
            if (scCount == 0) scCount = read_ptr(task, scArr + 8);
            if (scCount > 0 && scCount < 32) {
                uint64_t elems = read_ptr(task, scArr + 16);
                for (uint64_t i = 0; i < scCount; i++) {
                    uint64_t obj = read_ptr(task, elems + i * 8);
                    pid_t p = extract_pid_from_attribution(task, obj);
                    std::string n = resolvePid(p);
                    if (!n.empty() && std::find(screen_names.begin(), screen_names.end(), n) == screen_names.end()) {
                        screen_names.push_back(n);
                    }
                }
                if (screen_names.empty()) screen_names.push_back("Screen Recording");
            }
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
