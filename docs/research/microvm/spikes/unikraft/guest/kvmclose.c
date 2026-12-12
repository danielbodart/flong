#include <fcntl.h>
#include <linux/kvm.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1e3+t.tv_nsec/1e6;}
int main(int argc,char**argv){
  int vcpu = argc>1;
  for(int i=0;i<5;i++){
    double t0=now();
    int k=open("/dev/kvm",O_RDWR|O_CLOEXEC);
    int vm=ioctl(k,KVM_CREATE_VM,0);
    int c=-1; void*mem=0;
    if(vcpu){
      mem=mmap(0,64<<20,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS|MAP_NORESERVE,-1,0);
      struct kvm_userspace_memory_region r={.slot=0,.guest_phys_addr=0,.memory_size=64<<20,.userspace_addr=(unsigned long)mem};
      ioctl(vm,KVM_SET_USER_MEMORY_REGION,&r);
      ioctl(vm,KVM_CREATE_IRQCHIP,0);
      c=ioctl(vm,KVM_CREATE_VCPU,0);
    }
    double t1=now();
    if(c>=0) close(c);
    close(vm);
    double t2=now();
    close(k);
    printf("create=%.2fms close_vm=%.2fms\n",t1-t0,t2-t1);
  }
}
