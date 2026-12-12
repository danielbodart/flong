p='/tmp/claude-1000/s/399488573919/scratchpad/microvm/firecracker/init/init.c'; s=open(p).read()
s=s.replace('''  if (strcmp(mode, "snap") == 0) {''','''  const char *ws = getenv("FLWS");
  if (ws && ws[0] == '1') {   // writable workspace on a second virtio-blk drive (ext4)
    if (mount("/dev/vdb", "/workspace", "ext4", 0, 0) != 0 && getenv("FLDEBUG")) say("init: ws mount failed\\n");
  }
  char cmdbuf[256]; int ctl = -1;
  if (strcmp(mode, "snapl") == 0) {
    // Listen first: listen sockets survive restore. Then signal readiness and block until the restore resets the link.
    int l = socket(AF_VSOCK, SOCK_STREAM, 0);
    struct sockaddr_vm la = { .svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_ANY, .svm_port = 52 };
    bind(l, (struct sockaddr*)&la, sizeof la); listen(l, 1);
    int s = socket(AF_VSOCK, SOCK_STREAM, 0);
    struct sockaddr_vm a = { .svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_HOST, .svm_port = 1000 };
    if (connect(s, (struct sockaddr*)&a, sizeof a) == 0) { char c; write(s, "R", 1); read(s, &c, 1); close(s); }
    ctl = accept(l, 0, 0);    // host connects after restore and sends the entrypoint path
    int n = 0; while (n < (int)sizeof cmdbuf - 1 && read(ctl, cmdbuf + n, 1) == 1 && cmdbuf[n] != '\\n') n++;
    cmdbuf[n] = 0; if (n) cmd = cmdbuf;
  }
  if (strcmp(mode, "snap") == 0) {''',1)
s=s.replace('''  if (getenv("FLDEBUG")) say(WIFEXITED(st)''','''  if (ctl >= 0) { unsigned char rc = WIFEXITED(st) ? WEXITSTATUS(st) : 128; write(ctl, &rc, 1); close(ctl); }
  if (ws && ws[0] == '1') { sync(); umount("/workspace"); }
  if (getenv("FLDEBUG")) say(WIFEXITED(st)''',1)
open(p,'w').write(s)
