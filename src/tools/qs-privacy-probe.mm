#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <mach/mach.h>
#import <mach/mach_vm.h>
#import <libproc.h>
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

int main() {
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
