#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <libproc.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach-o/dyld_images.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <ptrauth.h>

#include "dock_hijack.h"

#define PRIVACY_MAGIC 0x50524956414359ull
#define DEFAULT_SOCKET_PATH "/tmp/sekaipop_privacy.socket"

struct privacy_dp {
    uint64_t magic;
    uint64_t dlsym;
    uint64_t status;
    char socket_path[108];
};

extern unsigned char privacy_blob_image[];
extern unsigned int privacy_blob_image_len;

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

static pid_t find_target_pid(void) {
    pid_t pids[1024];
    int bytes = proc_listpids(PROC_ALL_PIDS, 0, pids, sizeof(pids));
    if (bytes <= 0) return 0;
    int count = bytes / sizeof(pid_t);

    for (int i = 0; i < count; i++) {
        if (pids[i] <= 0) continue;
        char path_buf[PROC_PIDPATHINFO_MAXSIZE];
        if (proc_pidpath(pids[i], path_buf, sizeof(path_buf)) > 0) {
            if (strstr(path_buf, "loginwindow.app/Contents/MacOS/loginwindow")) {
                return pids[i];
            }
        }
    }
    return 0;
}

static int map_blob_image(mach_port_t task,
                          mach_vm_address_t *entry_out,
                          mach_vm_address_t *spin_out)
{
    const struct mach_header_64 *mh = (const struct mach_header_64 *)privacy_blob_image;
    if (privacy_blob_image_len < sizeof(*mh) || mh->magic != MH_MAGIC_64 || mh->filetype != MH_EXECUTE) {
        fprintf(stderr, "privacy_blob_image: not a valid mach-o 64-bit executable\n");
        return 1;
    }

    const struct load_command *lc = (const struct load_command *)(mh + 1);
    const struct symtab_command *st = NULL;
    uint64_t min_vm = ~0ull, max_vm = 0;

    for (uint32_t i = 0; i < mh->ncmds;
         i++, lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize)) {
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *sg = (const struct segment_command_64 *)lc;
            if (!strcmp(sg->segname, "__PAGEZERO") || !strcmp(sg->segname, "__LINKEDIT") || !sg->vmsize)
                continue;
            if (sg->vmaddr < min_vm) min_vm = sg->vmaddr;
            if (sg->vmaddr + sg->vmsize > max_vm) max_vm = sg->vmaddr + sg->vmsize;
        } else if (lc->cmd == LC_SYMTAB) {
            st = (const struct symtab_command *)lc;
        }
    }
    if (!st || min_vm > max_vm) {
        fprintf(stderr, "privacy_blob_image: bad segments or symtab\n");
        return 1;
    }

    uint64_t entry = 0, spin = 0;
    const struct nlist_64 *syms = (const struct nlist_64 *)(privacy_blob_image + st->symoff);
    const char *strs = (const char *)(privacy_blob_image + st->stroff);
    for (uint32_t i = 0; i < st->nsyms; i++) {
        if ((syms[i].n_type & N_TYPE) != N_SECT || !syms[i].n_value) continue;
        const char *name = strs + syms[i].n_un.n_strx;
        if (!strcmp(name, "_blob_entry")) entry = syms[i].n_value;
        else if (!strcmp(name, "_blob_spin")) spin = syms[i].n_value;
    }
    if (!entry || !spin) {
        fprintf(stderr, "privacy_blob_image: entry/spin symbols missing\n");
        return 1;
    }

    uint64_t span = (max_vm - min_vm + 0xfff) & ~0xfffull;
    mach_vm_address_t remote = 0;
    if (mach_vm_allocate(task, &remote, span, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
        fprintf(stderr, "privacy_blob_image: remote allocation failed\n");
        return 1;
    }

    lc = (const struct load_command *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds;
         i++, lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize)) {
        if (lc->cmd != LC_SEGMENT_64) continue;
        const struct segment_command_64 *sg = (const struct segment_command_64 *)lc;
        if (!strcmp(sg->segname, "__PAGEZERO") || !strcmp(sg->segname, "__LINKEDIT") || !sg->vmsize)
            continue;
        mach_vm_address_t dst = remote + (sg->vmaddr - min_vm);
        if ((sg->filesize &&
             mach_vm_write(task, dst, (vm_address_t)(privacy_blob_image + sg->fileoff),
                           sg->filesize) != KERN_SUCCESS) ||
            vm_protect(task, dst, sg->vmsize, 0,
                       strcmp(sg->segname, "__TEXT") == 0
                           ? (VM_PROT_EXECUTE | VM_PROT_READ)
                           : (VM_PROT_READ | VM_PROT_WRITE)) != KERN_SUCCESS) {
            fprintf(stderr, "privacy_blob_image: map segment %s failed\n", sg->segname);
            mach_vm_deallocate(task, remote, span);
            return 1;
        }
    }

    *entry_out = remote + (entry - min_vm);
    *spin_out = remote + (spin - min_vm);
    return 0;
}

static int check_socket_alive(const char *path) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return 0;
    struct sockaddr_un un = { .sun_family = AF_UNIX };
    snprintf(un.sun_path, sizeof(un.sun_path), "%s", path);
    un.sun_len = (uint8_t)(2 + strlen(path) + 1);
    int ok = (connect(fd, (struct sockaddr *)&un, sizeof(un)) == 0);
    close(fd);
    return ok;
}

int main(int argc, char **argv) {
    const char *socket_path = DEFAULT_SOCKET_PATH;
    if (argc > 1) socket_path = argv[1];

    if (check_socket_alive(socket_path)) {
        printf("privacy-bridge: already active at %s\n", socket_path);
        return 0;
    }

    pid_t pid = find_target_pid();
    if (pid <= 0) {
        fprintf(stderr, "privacy-bridge: could not find loginwindow process\n");
        return 1;
    }
    printf("privacy-bridge: found loginwindow (pid %d)\n", pid);

    mach_port_t task = MACH_PORT_NULL;
    kern_return_t kr = task_for_pid(mach_task_self(), pid, &task);
    if (kr != KERN_SUCCESS || !task) {
        fprintf(stderr, "privacy-bridge: task_for_pid failed (need root / sip debug disabled): %d (%s)\n",
                kr, mach_error_string(kr));
        return 1;
    }

    struct privacy_dp dp = {0};
    dp.magic = PRIVACY_MAGIC;
    uint64_t remote_slide = get_shared_cache_slide(task);
    uint64_t local_slide = get_shared_cache_slide(mach_task_self());
    uint64_t local_dlsym = (uint64_t)ptrauth_strip(dlsym(RTLD_DEFAULT, "dlsym"), ptrauth_key_function_pointer);
    dp.dlsym = local_dlsym - local_slide + remote_slide;
    snprintf(dp.socket_path, sizeof(dp.socket_path), "%s", socket_path);

    mach_vm_address_t data = 0, stack = 0;
    vm_size_t stack_size = 64 * 1024;
    if (mach_vm_allocate(task, &data, sizeof(dp), VM_FLAGS_ANYWHERE) != KERN_SUCCESS ||
        mach_vm_allocate(task, &stack, stack_size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS ||
        mach_vm_write(task, data, (vm_address_t)&dp, sizeof(dp)) != KERN_SUCCESS) {
        fprintf(stderr, "privacy-bridge: remote allocation/write failed\n");
        return 1;
    }

    mach_vm_address_t entry = 0, spin = 0;
    if (map_blob_image(task, &entry, &spin) != 0) {
        return 1;
    }

    printf("privacy-bridge: injecting into systemstatusd...\n");
    int rc = process_hijack_exec(pid, task, entry, spin, stack + stack_size / 2, data);
    mach_vm_deallocate(task, stack, stack_size);
    if (rc == 0) {
        mach_vm_deallocate(task, data, sizeof(dp));
        printf("privacy-bridge: successfully injected! Listening at %s\n", socket_path);
    } else {
        fprintf(stderr, "privacy-bridge: injection failed (rc=%d)\n", rc);
    }

    return rc;
}
