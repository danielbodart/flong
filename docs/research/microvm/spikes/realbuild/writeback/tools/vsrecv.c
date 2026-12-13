// vsrecv <port>: accept one vsock connection, copy it to stdout (guest side of tar-in).
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <sys/socket.h>
#include <linux/vm_sockets.h>
int main(int c, char **v) {
  int s = socket(AF_VSOCK, SOCK_STREAM, 0);
  struct sockaddr_vm a = { .svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_ANY, .svm_port = atoi(v[1]) };
  if (bind(s, (void *)&a, sizeof a) || listen(s, 1)) { perror("vsrecv"); return 1; }
  if (c > 2) { FILE *f = fopen(v[2], "w"); if (f) { fputs("ready\n", f); fclose(f); } }
  int x = accept(s, 0, 0); if (x < 0) { perror("accept"); return 1; }
  static char b[1 << 20]; ssize_t n;
  while ((n = read(x, b, sizeof b)) > 0) for (ssize_t o = 0; o < n;) { ssize_t k = write(1, b + o, n - o); if (k <= 0) return 1; o += k; }
  return 0;
}
