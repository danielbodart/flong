#include <fcntl.h>
#include <linux/kvm.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1e3+t.tv_nsec/1e6;}
static double cpu(void){struct rusage r;getrusage(RUSAGE_SELF,&r);return (r.ru_utime.tv_sec+r.ru_stime.tv_sec)*1e3+(r.ru_utime.tv_usec+r.ru_stime.tv_usec)/1e3;}
int main(void){
  int k=open("/dev/kvm",O_RDWR|O_CLOEXEC);
  for(int i=0;i<3;i++){
    int vm=ioctl(k,KVM_CREATE_VM,0);
    double t=now(),c=cpu(); close(vm);
    printf("plain close: wall=%.2fms cpu=%.2fms\n",now()-t,cpu()-c);
  }
  for(int i=0;i<3;i++){
    int vm=ioctl(k,KVM_CREATE_VM,0);
    pid_t p=fork();
    if(p==0){ usleep(200000); _exit(0); } /* child holds a ref to the VM fd */
    double t=now(); close(vm);
    printf("close while helper holds ref: wall=%.3fms\n",now()-t);
    waitpid(p,0,0);
  }
}
