// Hold a core-scheduling cookie so the kernel keeps the core-sched static key enabled.
#include <stdio.h>
#include <sys/prctl.h>
#include <unistd.h>
int main(void) {
  if (prctl(62 /*PR_SCHED_CORE*/, 1 /*CREATE*/, 0, 0 /*PIDTYPE_PID*/, 0) != 0) { perror("prctl"); return 1; }
  fprintf(stderr, "holding core-sched cookie\n");
  pause();
}
