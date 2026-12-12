import sys
p = sys.argv[1]
s = open(p).read()
old = "\tfor (;;)\n\t\tuk_arch_spinwait();"
assert old in s
s = s.replace(old, "\tfor (;;)\n\t\t__asm__ __volatile__(\"cli; hlt\"); /* SPIKE PATCH */", 1)
open(p, "w").write(s); print("patched", p)
