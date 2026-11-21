#ifndef PRIVACY_DOCK_HIJACK_H
#define PRIVACY_DOCK_HIJACK_H

#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <sys/types.h>
#include <stdint.h>

int process_hijack_exec(pid_t pid, mach_port_t task,
                       mach_vm_address_t code, mach_vm_address_t spin_pc,
                       mach_vm_address_t stack_top, uint64_t x0);

#endif
