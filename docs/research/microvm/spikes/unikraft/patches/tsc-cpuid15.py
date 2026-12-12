import sys
p = sys.argv[1]
s = open(p).read()
marker = "\tif (!tsc_freq) {\n\t\tuk_pr_info(\"Calibrating TSC clock against i8254 timer\\n\");"
assert marker in s, "marker not found"
add = '''\t/* SPIKE PATCH: try CPUID 0x15 (TSC/crystal ratio) then 0x16 (base MHz)
\t * before falling back to the 100 ms i8254 calibration. */
\tif (!tsc_freq) {
\t\t__u32 a, b, c, d;
\t\tuk_arch_x86_64_cpuid(0, 0, &a, &b, &c, &d);
\t\tif (a >= 0x15) {
\t\t\tuk_arch_x86_64_cpuid(0x15, 0, &a, &b, &c, &d);
\t\t\tif (a && b && c) {
\t\t\t\ttsc_base = uk_arch_x86_64_rdtsc();
\t\t\t\ttsc_freq = (__u64)c * b / a;
\t\t\t}
\t\t}
\t}
\tif (!tsc_freq) {
\t\t__u32 a, b, c, d;
\t\tuk_arch_x86_64_cpuid(0, 0, &a, &b, &c, &d);
\t\tif (a >= 0x16) {
\t\t\tuk_arch_x86_64_cpuid(0x16, 0, &a, &b, &c, &d);
\t\t\tif (a) {
\t\t\t\ttsc_base = uk_arch_x86_64_rdtsc();
\t\t\t\ttsc_freq = (__u64)(a & 0xffff) * 1000000ULL;
\t\t\t}
\t\t}
\t}
'''
s = s.replace(marker, add + marker, 1)
open(p, "w").write(s)
print("patched", p)
