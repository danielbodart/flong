p='/tmp/claude-1000/s/399488573919/scratchpad/microvm/firecracker/init/init.c'; s=open(p).read()
a=s.index('  if (strcmp(mode, "snapl") == 0) {'); b=s.index('  if (strcmp(mode, "snap") == 0) {')
s=s[:a]+'''  if (strcmp(mode, "snapc") == 0) {
    // Signal readiness, block until restore resets the vsock link, then connect back (guest-initiated, no race
    // with the reset) to fetch the entrypoint. The exit status goes back on the same connection.
    struct sockaddr_vm a = { .svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_HOST, .svm_port = 1000 };
    int s = socket(AF_VSOCK, SOCK_STREAM, 0);
    if (connect(s, (struct sockaddr*)&a, sizeof a) == 0) { char c; write(s, "R", 1); read(s, &c, 1); close(s); }
    a.svm_port = 1001;
    for (int tries = 0; tries < 2000; tries++) {
      ctl = socket(AF_VSOCK, SOCK_STREAM, 0);
      if (connect(ctl, (struct sockaddr*)&a, sizeof a) == 0) break;
      close(ctl); ctl = -1; usleep(500);
    }
    int n = 0; while (ctl >= 0 && n < (int)sizeof cmdbuf - 1 && read(ctl, cmdbuf + n, 1) == 1 && cmdbuf[n] != '\\n') n++;
    cmdbuf[n] = 0; if (n) cmd = cmdbuf;
  }
'''+s[b:]
open(p,'w').write(s)
p='/tmp/claude-1000/s/399488573919/scratchpad/microvm/firecracker/launcher/fcrestore.c'; s=open(p).read()
s=s.replace('''  unlink(api); unlink(vs);
  pid_t pid = fork();''','''  unlink(api); unlink(vs);
  const char *cmd = getenv("FCCMD"); int lst = -1;
  char vsl[520]; snprintf(vsl, sizeof vsl, "%s_1001", vs);
  if (cmd) {  // the guest connects back to host port 1001; firecracker forwards that to <uds>_1001
    unlink(vsl);
    struct sockaddr_un v = { .sun_family = AF_UNIX }; strncpy(v.sun_path, vsl, sizeof v.sun_path - 1);
    lst = socket(AF_UNIX, SOCK_STREAM, 0); bind(lst, (struct sockaddr*)&v, sizeof v); listen(lst, 1);
  }
  pid_t pid = fork();''')
a=s.index('  const char *cmd = getenv("FCCMD");\n  if (cmd) {  // Firecracker host-initiated'); b=s.index('  int st; waitpid(pid, &st, 0);')
s=s[:a]+'''  if (cmd) {
    int c = accept(lst, 0, 0);
    char line[300]; int k = snprintf(line, sizeof line, "%s\\n", cmd); write(c, line, k);
    unsigned char rc; if (read(c, &rc, 1) == 1) guest_rc = rc;
    tstat = now(); close(c); close(lst); unlink(vsl);
  }
'''+s[b:]
open(p,'w').write(s)
