// Measure raw KVM VM create/run/destroy cost. Usage: kvmprobe <mem_mb> <touch:0|1> <shared:0|1>
#define _GNU_SOURCE
#include <fcntl.h>
#include <linux/kvm.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <sched.h>
#include <signal.h>
static int helper(void*a){ (void)a; usleep(200000); return 0; }
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1e3+t.tv_nsec/1e6;}
int main(int argc,char**argv){
  size_t mb=argc>1?atoi(argv[1]):256; int touch=argc>2?atoi(argv[2]):0; int shared=argc>3?atoi(argv[3]):0;
  size_t sz=mb<<20; double t0=now();
  int kvm=open("/dev/kvm",O_RDWR|O_CLOEXEC); int vm=ioctl(kvm,KVM_CREATE_VM,0);
  double t1=now();
  void*mem;
  if(shared){int fd=memfd_create("g",0); ftruncate(fd,sz); mem=mmap(0,sz,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);}
  else {mem=mmap(0,sz,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS|MAP_NORESERVE,-1,0); madvise(mem,sz,MADV_HUGEPAGE);}
  // real-mode guest: hlt at 0x1000
  ((unsigned char*)mem)[0x1000]=0xf4;
  if(touch) memset(mem,1,sz);
  struct kvm_userspace_memory_region r={.slot=0,.guest_phys_addr=0,.memory_size=sz,.userspace_addr=(unsigned long)mem};
  ioctl(vm,KVM_SET_USER_MEMORY_REGION,&r);
  int vcpu=ioctl(vm,KVM_CREATE_VCPU,0); int msz=ioctl(kvm,KVM_GET_VCPU_MMAP_SIZE,0);
  struct kvm_run*run=mmap(0,msz,PROT_READ|PROT_WRITE,MAP_SHARED,vcpu,0);
  struct kvm_sregs s; ioctl(vcpu,KVM_GET_SREGS,&s); s.cs.base=0; s.cs.selector=0; ioctl(vcpu,KVM_SET_SREGS,&s);
  struct kvm_regs g={0}; g.rip=0x1000; g.rflags=2; ioctl(vcpu,KVM_SET_REGS,&g);
  double t2=now();
  ioctl(vcpu,KVM_RUN,0);
  double t3=now();
  if(getenv("CLONEVM_TEARDOWN")){ static char stk[1<<16]; clone(helper, stk+sizeof stk, CLONE_VM, 0); fprintf(stderr,"clonevm\n"); _exit(0);}
  if(getenv("ASYNC_TEARDOWN")){ if(fork()==0){ setsid(); close(vcpu); close(vm); _exit(0);} fprintf(stderr,"run=%.2f (async teardown in child)\n",t3-t2); _exit(0);}
  munmap(run,msz); close(vcpu); double t4=now(); close(vm); double t5=now(); munmap(mem,sz); double t6=now(); close(kvm);
  fprintf(stderr,"exit_reason=%d create_vm=%.2f setup=%.2f run=%.2f close_vcpu=%.2f close_vm=%.2f munmap=%.2f total=%.2f\n",run?0:0,t1-t0,t2-t1,t3-t2,t4-t3,t5-t4,t6-t5,t6-t0);
  return 0;
}
