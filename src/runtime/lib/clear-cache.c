// SPDX-License-Identifier: MIT OR Apache-2.0
// Linux arm64 __clear_cache(begin, end): makes freshly written code in [begin, end) executable.
//
// AArch64 instruction fetch is not coherent with data writes. tcc's builtin
// __arm64_clear_cache expands to the architectural sequence (clean data
// cache lines to the point of unification, invalidate instruction cache
// lines, barriers) for the range.

void __clear_cache(void *begin, void *end)
{
    if ((char *)begin < (char *)end)
        __arm64_clear_cache(begin, end);
}
