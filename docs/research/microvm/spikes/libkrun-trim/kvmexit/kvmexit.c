// kvmexit: how long does process exit take after a KVM VM ran, with and without irqfd/ioeventfd?
// Usage: kvmexit <mode>   mode: plain | irqchip | irqfd | ioeventfd | all | thread-hlt | pit | pit-thread-hlt
// Child builds a VM (512 MiB anon), runs one OUT (port 0x10), writes a byte to a pipe, then _exit(0).
// Parent prints ms from that byte to waitpid() return.
#define _GNU_SOURCE
#include <fcntl.h>
#include <linux/kvm.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <pthread.h>
static int g_vcpu;
static void*vthr(void*a){(void)a; ioctl(g_vcpu,KVM_RUN,0); return 0;}
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1e3+t.tv_nsec/1e6;}
int main(int argc,char**argv){
  const char*m=argc>1?argv[1]:"plain"; int irqchip=strcmp(m,"plain")!=0;
  int irqfd=!strcmp(m,"irqfd")||!strcmp(m,"all"), ioev=!strcmp(m,"ioeventfd")||!strcmp(m,"all");
  int p[2]; pipe(p);
  pid_t c=fork();
  if(c==0){
    size_t sz=512<<20;
    int kvm=open("/dev/kvm",O_RDWR); int vm=ioctl(kvm,KVM_CREATE_VM,0);
    if(irqchip && ioctl(vm,KVM_CREATE_IRQCHIP,0)) perror("irqchip");
    if(strstr(m,"pit")){ struct kvm_pit_config pc={.flags=KVM_PIT_SPEAKER_DUMMY}; if(ioctl(vm,KVM_CREATE_PIT2,&pc)) perror("pit2"); }
    void*mem=mmap(0,sz,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS|MAP_NORESERVE,-1,0);
    ((unsigned char*)mem)[0x1000]=0xe6; ((unsigned char*)mem)[0x1001]=0x10; // out 0x10,al -> KVM_EXIT_IO
    struct kvm_userspace_memory_region r={.slot=0,.guest_phys_addr=0,.memory_size=sz,.userspace_addr=(unsigned long)mem};
    ioctl(vm,KVM_SET_USER_MEMORY_REGION,&r);
    if(irqfd){ struct kvm_irqfd f={.fd=eventfd(0,0),.gsi=5}; if(ioctl(vm,KVM_IRQFD,&f)) perror("irqfd"); }
    if(ioev){ struct kvm_ioeventfd e={.addr=0xd0000050,.len=4,.fd=eventfd(0,0)}; if(ioctl(vm,KVM_IOEVENTFD,&e)) perror("ioeventfd"); }
    int vcpu=ioctl(vm,KVM_CREATE_VCPU,0); int msz=ioctl(kvm,KVM_GET_VCPU_MMAP_SIZE,0);
    mmap(0,msz,PROT_READ|PROT_WRITE,MAP_SHARED,vcpu,0);
    struct kvm_sregs s; ioctl(vcpu,KVM_GET_SREGS,&s); s.cs.base=0; s.cs.selector=0; ioctl(vcpu,KVM_SET_SREGS,&s);
    struct kvm_regs g={0}; g.rip=0x1000; g.rflags=2; ioctl(vcpu,KVM_SET_REGS,&g);
    if(strstr(m,"thread-hlt")){
      // like libkrun: vCPU thread blocked in KVM_RUN (in-kernel HLT), another thread calls _exit
      ((unsigned char*)mem)[0x1000]=0xf4; g_vcpu=vcpu; pthread_t t; pthread_create(&t,0,vthr,0);
      usleep(2000); write(p[1],"x",1); _exit(0);
    }
    ioctl(vcpu,KVM_RUN,0);
    write(p[1],"x",1); _exit(0);
  }
  close(p[1]); char b; read(p[0],&b,1); double t0=now(); waitpid(c,0,0); double t1=now();
  printf("%s exit_after_status_ms=%.2f\n",m,t1-t0); return 0;
}
