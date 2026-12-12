// kvmprobe: time KVM_CREATE_VM / memory region / vcpu / run-to-HLT / close(vm) on this host. No guest kernel.
#include <fcntl.h>
#include <linux/kvm.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <stdlib.h>
#include <unistd.h>
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1e3+t.tv_nsec/1e6;}
int main(int argc,char**argv){
  size_t mem = (argc>1? atoi(argv[1]):128) << 20; int touch = argc>2;
  double t0=now(); int kvm=open("/dev/kvm",O_RDWR|O_CLOEXEC);
  int vm=ioctl(kvm,KVM_CREATE_VM,0); double t1=now();
  unsigned char *m=mmap(0,mem,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS|MAP_NORESERVE,-1,0);
  m[0]=0xf4; /* hlt at 0 */
  if (touch) for (size_t i=4096;i<mem;i+=4096) m[i]=1;
  struct kvm_userspace_memory_region r={.slot=0,.guest_phys_addr=0,.memory_size=mem,.userspace_addr=(unsigned long)m};
  ioctl(vm,KVM_SET_USER_MEMORY_REGION,&r);
  int vcpu=ioctl(vm,KVM_CREATE_VCPU,0); double t2=now();
  int sz=ioctl(kvm,KVM_GET_VCPU_MMAP_SIZE,0); struct kvm_run*run=mmap(0,sz,PROT_READ|PROT_WRITE,MAP_SHARED,vcpu,0);
  struct kvm_sregs s; ioctl(vcpu,KVM_GET_SREGS,&s); s.cs.base=0; s.cs.selector=0; ioctl(vcpu,KVM_SET_SREGS,&s);
  struct kvm_regs g; memset(&g,0,sizeof g); g.rip=0; g.rflags=2; ioctl(vcpu,KVM_SET_REGS,&g);
  ioctl(vcpu,KVM_RUN,0); double t3=now(); int er=run->exit_reason;
  munmap(run,sz); close(vcpu); double t4=now(); close(vm); double t5=now(); munmap(m,mem); close(kvm); double t6=now();
  printf("create_vm=%.2f setup=%.2f run_to_exit(reason %d)=%.2f close_vcpu=%.2f close_vm=%.2f munmap=%.2f total=%.2f ms\n",
    t1-t0,t2-t1,er,t3-t2,t4-t3,t5-t4,t6-t5,t6-t0);
  return 0;
}
