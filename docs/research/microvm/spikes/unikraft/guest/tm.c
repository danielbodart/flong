/* tm: run argv[1..] (absolute path) with stdio on /dev/null.
 * Print "<elapsed_us> <exit_code>" using CLOCK_MONOTONIC, fork to reap.
 * Hang guard: SIGKILL the child after 30 s. */
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
static pid_t child;
static void onalarm(int s){ (void)s; if(child>0) kill(child,SIGKILL); }
static long long now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1000000000LL+t.tv_nsec;}
int main(int argc,char**argv){
  if(argc<2) return 2;
  int null=open("/dev/null",O_RDWR);
  struct sigaction sa={0}; sa.sa_handler=onalarm; sigaction(SIGALRM,&sa,0);
  long long s=now();
  child=fork();
  if(child==0){dup2(null,0);dup2(null,1);dup2(null,2);execv(argv[1],argv+1);_exit(127);}
  alarm(30);
  int st; while(waitpid(child,&st,0)<0){}
  long long e=now();
  int rc=WIFEXITED(st)?WEXITSTATUS(st):128+WTERMSIG(st);
  printf("%lld %d\n",(e-s)/1000,rc);
  return 0;
}
