// SPDX-License-Identifier: MIT OR Apache-2.0
// GCC bit builtins (__builtin_ffs/clz/ctz/clrsb/popcount/parity and their l/ll forms) as library functions.
//
// tcc declares these as ordinary external functions, so every use is a call
// into this file. Semantics follow the GCC manual ("Other Built-in
// Functions"). clz and ctz of 0 are undefined in GCC; here they return the
// bit width instead of trapping. Everything is computed on 64-bit values;
// the narrower forms widen their argument and adjust the result.

typedef unsigned long long mc_u64;

// Number of set bits (SWAR: sum bit pairs, nibbles, then bytes).
static int mc_popcount64(mc_u64 v)
{
    v = v - ((v >> 1) & 0x5555555555555555ull);
    v = (v & 0x3333333333333333ull) + ((v >> 2) & 0x3333333333333333ull);
    v = (v + (v >> 4)) & 0x0f0f0f0f0f0f0f0full;
    return (int)((v * 0x0101010101010101ull) >> 56);
}

// Leading zeros of a 64-bit value by binary search; 64 for zero.
static int mc_clz64(mc_u64 v)
{
    int n = 0;
    if (v == 0)
        return 64;
    if (!(v >> 32)) { n += 32; v <<= 32; }
    if (!(v >> 48)) { n += 16; v <<= 16; }
    if (!(v >> 56)) { n += 8; v <<= 8; }
    if (!(v >> 60)) { n += 4; v <<= 4; }
    if (!(v >> 62)) { n += 2; v <<= 2; }
    if (!(v >> 63)) { n += 1; }
    return n;
}

// Trailing zeros: the lowest set bit isolated, minus one, is a mask of them.
static int mc_ctz64(mc_u64 v)
{
    if (v == 0)
        return 64;
    return mc_popcount64((v & (0 - v)) - 1);
}

// Copies of the sign bit after it, in a value of `bits` bits whose two's
// complement pattern is in the low bits of v.
static int mc_clrsb_bits(mc_u64 v, int bits)
{
    mc_u64 sign = (v >> (bits - 1)) & 1;
    mc_u64 mask = bits == 64 ? ~0ull : ((1ull << bits) - 1);
    // Flip so the leading copies of the sign become zeros, then count them.
    if (sign)
        v = ~v;
    v &= mask;
    return mc_clz64(v) - (64 - bits) - 1;
}

static int mc_ffs64(mc_u64 v)
{
    return v ? mc_ctz64(v) + 1 : 0;
}

#define MC_LONG_BITS ((int)(sizeof(long) * 8))

int __builtin_ffs(int x) { return mc_ffs64((unsigned int)x); }
int __builtin_ffsl(long x) { return mc_ffs64((unsigned long)x); }
int __builtin_ffsll(long long x) { return mc_ffs64((mc_u64)x); }

int __builtin_clz(unsigned int x) { return x ? mc_clz64(x) - 32 : 32; }
int __builtin_clzl(unsigned long x) { return x ? mc_clz64(x) - (64 - MC_LONG_BITS) : MC_LONG_BITS; }
int __builtin_clzll(unsigned long long x) { return mc_clz64(x); }

int __builtin_ctz(unsigned int x) { return x ? mc_ctz64(x) : 32; }
int __builtin_ctzl(unsigned long x) { return x ? mc_ctz64(x) : MC_LONG_BITS; }
int __builtin_ctzll(unsigned long long x) { return mc_ctz64(x); }

int __builtin_clrsb(int x) { return mc_clrsb_bits((unsigned int)x, 32); }
int __builtin_clrsbl(long x) { return mc_clrsb_bits((unsigned long)x, MC_LONG_BITS); }
int __builtin_clrsbll(long long x) { return mc_clrsb_bits((mc_u64)x, 64); }

int __builtin_popcount(unsigned int x) { return mc_popcount64(x); }
int __builtin_popcountl(unsigned long x) { return mc_popcount64(x); }
int __builtin_popcountll(unsigned long long x) { return mc_popcount64(x); }

int __builtin_parity(unsigned int x) { return mc_popcount64(x) & 1; }
int __builtin_parityl(unsigned long x) { return mc_popcount64(x) & 1; }
int __builtin_parityll(unsigned long long x) { return mc_popcount64(x) & 1; }
