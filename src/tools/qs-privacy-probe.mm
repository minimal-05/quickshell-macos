#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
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
        pid_t status_pid = find_systemstatusd_pid();
        if (!status_pid) {
            std::cout << "{\"mic\":[],\"camera\":[],\"screen\":[],\"audio\":[]}" << std::endl;
            return 0;
        }

        mach_port_t task = MACH_PORT_NULL;
        kern_return_t kr = task_for_pid(mach_task_self(), status_pid, &task);
        if (kr != KERN_SUCCESS || task == MACH_PORT_NULL) {
            // Not running as root / no tfp
            std::cout << "{\"mic\":[],\"camera\":[],\"screen\":[],\"audio\":[]}" << std::endl;
            return 0;
        }

        mach_vm_address_t scan_addr = 0;
        mach_vm_size_t scan_size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj;

        uid_t targetUid = getuid();
        std::set<pid_t> active_pids;

        while (mach_vm_region(task, &scan_addr, &scan_size, VM_REGION_BASIC_INFO_64,
                              (vm_region_info_t)&info, &count, &obj) == KERN_SUCCESS) {
            if ((info.protection & VM_PROT_READ) && (info.protection & VM_PROT_WRITE) && scan_size < 5*1024*1024) {
                vm_offset_t data = 0;
                mach_msg_type_number_t data_cnt = 0;
                if (mach_vm_read(task, scan_addr, scan_size, &data, &data_cnt) == KERN_SUCCESS) {
                    const auto *u32 = reinterpret_cast<const uint32_t *>(data);
                    size_t n = data_cnt / 4;
                    for (size_t i = 0; i < n - 8; i++) {
                        // Audit token matching user's UID (AUID, EUID, EGID, RUID, RGID, PID)
                        if (u32[i] == targetUid && u32[i+1] == targetUid && u32[i+2] == 20 && u32[i+3] == targetUid && u32[i+4] == 20) {
                            pid_t p = (pid_t)u32[i+5];
                            if (p > 0 && p < 100000 && p != getpid() && p != status_pid) {
                                active_pids.insert(p);
                            }
                        }
                    }
                    vm_deallocate(mach_task_self(), data, data_cnt);
                }
            }
            scan_addr += scan_size;
        }
        mach_port_deallocate(mach_task_self(), task);

        std::vector<std::string> mic_names;
        std::vector<std::string> cam_names;
        std::vector<std::string> screen_names;
        std::vector<std::string> audio_names;

        for (pid_t p : active_pids) {
            char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
            char name[256] = {0};
            proc_pidpath(p, path, sizeof(path));
            proc_name(p, name, sizeof(name));

            if (strstr(path, "ContinuityCaptureAgent")) continue;

            if (strstr(path, "replayd") || strstr(path, "screencapture")) {
                screen_names.push_back("Screen Recording");
                continue;
            }

            // Determine if camera app
            if (strstr(path, "FaceTime") || strstr(path, "Photo Booth")) {
                cam_names.push_back(name[0] ? name : "Camera");
                continue;
            }

            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:p];
            if (app && app.localizedName) {
                mic_names.push_back([app.localizedName UTF8String]);
            } else if (name[0]) {
                mic_names.push_back(name);
            }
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
