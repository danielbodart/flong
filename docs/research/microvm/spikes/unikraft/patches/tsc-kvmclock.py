import sys
p = sys.argv[1]
s = open(p).read()
marker = "\t/* SPIKE PATCH: try CPUID 0x15"
assert marker in s, "apply tsc-cpuid15 first"
add = '''\t/* SPIKE PATCH 2: KVM pvclock (kvmclock). Firecracker exposes it. */
\tif (!tsc_freq) {
\t\t__u32 a, b, c, d;
\t\tuk_arch_x86_64_cpuid(0x40000000, 0, &a, &b, &c, &d);
\t\t/* "KVMKVMKVM" */
\t\tif (b == 0x4b4d564b && a >= 0x40000001) {
\t\t\tuk_arch_x86_64_cpuid(0x40000001, 0, &a, &b, &c, &d);
\t\t\tif (a & (1 << 3)) { /* KVM_FEATURE_CLOCKSOURCE2 */
\t\t\t\tstatic volatile struct {
\t\t\t\t\t__u32 version, pad0;
\t\t\t\t\t__u64 tsc_timestamp, system_time;
\t\t\t\t\t__u32 tsc_to_system_mul;
\t\t\t\t\t__s8 tsc_shift;
\t\t\t\t\t__u8 flags, pad[2];
\t\t\t\t} __attribute__((aligned(64))) pvti;
\t\t\t\t__u64 pa = (__u64)(unsigned long)&pvti;
\t\t\t\t__u32 lo = (__u32)(pa | 1), hi = (__u32)(pa >> 32);
\t\t\t\t__asm__ __volatile__("wrmsr" :: "c"(0x4b564d01), "a"(lo), "d"(hi));
\t\t\t\tif (pvti.tsc_to_system_mul) {
\t\t\t\t\t__u64 f = (1000000000ULL << 32) / pvti.tsc_to_system_mul;
\t\t\t\t\tif (pvti.tsc_shift < 0) f <<= -pvti.tsc_shift;
\t\t\t\t\telse f >>= pvti.tsc_shift;
\t\t\t\t\ttsc_base = uk_arch_x86_64_rdtsc();
\t\t\t\t\ttsc_freq = f;
\t\t\t\t}
\t\t\t\t/* disable again */
\t\t\t\t__asm__ __volatile__("wrmsr" :: "c"(0x4b564d01), "a"(0), "d"(0));
\t\t\t}
\t\t}
\t}
'''
s = s.replace(marker, add + marker, 1)
open(p, "w").write(s)
print("patched", p)
