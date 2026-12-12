p='/tmp/claude-1000/s/399488573919/scratchpad/microvm/firecracker/launcher/fcrestore.c'; s=open(p).read()
s=s.replace('''int main(int argc, char **argv) {''','''static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
int main(int argc, char **argv) {
  double t0 = now(), tload = 0, tstat = 0; int guest_rc = -1;''')
s=s.replace('''  close(s);
  int st; waitpid(pid, &st, 0);''','''  close(s); tload = now();
  const char *cmd = getenv("FCCMD");
  if (cmd) {  // Firecracker host-initiated vsock: connect to the uds, "CONNECT <port>", then talk to the guest
    struct sockaddr_un v = { .sun_family = AF_UNIX }; strncpy(v.sun_path, vs, sizeof v.sun_path - 1);
    int c = socket(AF_UNIX, SOCK_STREAM, 0);
    if (connect(c, (struct sockaddr*)&v, sizeof v) == 0) {
      write(c, "CONNECT 52\\n", 11);
      char ch; while (read(c, &ch, 1) == 1 && ch != '\\n') {}
      char line[300]; int k = snprintf(line, sizeof line, "%s\\n", cmd); write(c, line, k);
      unsigned char rc; if (read(c, &rc, 1) == 1) guest_rc = rc;
      tstat = now(); close(c);
    } else fprintf(stderr, "vsock connect failed\\n");
  }
  int st; waitpid(pid, &st, 0);
  if (getenv("FCTIME")) fprintf(stderr, "load_done=%.2f guest_rc=%d status=%.2f vmm_exit=%.2f ms\\n", tload - t0, guest_rc, tstat ? tstat - t0 : 0, now() - t0);
  if (cmd && guest_rc != 0) return guest_rc < 0 ? 125 : guest_rc;''')
open(p,'w').write(s)
