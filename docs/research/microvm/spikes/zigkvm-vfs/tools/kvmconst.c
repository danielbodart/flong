#include <linux/kvm.h>
#include <stdio.h>
#include <stddef.h>
#define P(x) printf("%-28s 0x%lx\n", #x, (unsigned long)(x))
int main(void){
P(KVM_GET_API_VERSION);P(KVM_CREATE_VM);P(KVM_GET_VCPU_MMAP_SIZE);P(KVM_GET_SUPPORTED_CPUID);
P(KVM_CREATE_VCPU);P(KVM_SET_USER_MEMORY_REGION);P(KVM_SET_TSS_ADDR);P(KVM_SET_IDENTITY_MAP_ADDR);
P(KVM_CREATE_IRQCHIP);P(KVM_CREATE_PIT2);P(KVM_RUN);P(KVM_GET_REGS);P(KVM_SET_REGS);P(KVM_GET_SREGS);
P(KVM_SET_SREGS);P(KVM_SET_CPUID2);P(KVM_ENABLE_CAP);P(KVM_SET_MSRS);P(KVM_CAP_SPLIT_IRQCHIP);P(KVM_IRQFD);P(KVM_IOEVENTFD);
P(sizeof(struct kvm_run));P(offsetof(struct kvm_run,exit_reason));P(offsetof(struct kvm_run,io));P(offsetof(struct kvm_run,mmio));
P(sizeof(struct kvm_sregs));P(sizeof(struct kvm_regs));P(sizeof(struct kvm_segment));P(sizeof(struct kvm_cpuid_entry2));
P(sizeof(struct kvm_enable_cap));P(sizeof(struct kvm_pit_config));P(offsetof(struct kvm_sregs,cr0));
P(KVM_EXIT_IO);P(KVM_EXIT_HLT);P(KVM_EXIT_MMIO);P(KVM_EXIT_SHUTDOWN);P(KVM_EXIT_FAIL_ENTRY);P(KVM_EXIT_INTERNAL_ERROR);P(KVM_EXIT_SYSTEM_EVENT);
}
