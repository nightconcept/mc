// SPDX-License-Identifier: MIT OR Apache-2.0
// x86_64 System V __va_arg: locates the next variadic argument for tcc's va_arg macro.
//
// Follows the AMD64 psABI section 3.5.7 algorithm. tcc's va_arg(ap, T) calls
// __va_arg(ap, class, sizeof(T), _Alignof(T)) and loads a T from the
// returned address. The class is computed by the compiler for the whole
// argument: 0 = INTEGER (general registers), 1 = SSE (vector registers),
// 2 = MEMORY (always on the stack).

// psABI va_list element ("va_list Type Declaration"): 24 bytes, 8-aligned.
struct mc_sysv_va {
    unsigned int gp_offset;  // next general register slot in the save area, 0..48
    unsigned int fp_offset;  // next vector register slot, 48..176
    char *overflow_arg_area; // next stack-passed argument
    char *reg_save_area;     // 6 x 8 bytes of RDI..R9, then 8 x 16 bytes of XMM0..7
};

#define MC_GP_END 48u
#define MC_FP_END 176u

void abort(void);

void *__va_arg(__builtin_va_list ap, int arg_class, int size, int align)
{
    struct mc_sysv_va *va = (struct mc_sysv_va *)ap;
    unsigned int bytes = ((unsigned int)size + 7u) & ~7u;
    unsigned long al = ((unsigned long)align + 7u) & ~7ul;
    unsigned long addr;
    char *slot;

    switch (arg_class) {
    case 0:
        // One or two consecutive 8-byte slots, which are contiguous.
        if (va->gp_offset + bytes <= MC_GP_END) {
            slot = va->reg_save_area + va->gp_offset;
            va->gp_offset += bytes;
            return slot;
        }
        break;
    case 1:
        if (bytes <= 8) {
            if (va->fp_offset + 16u <= MC_FP_END) {
                slot = va->reg_save_area + va->fp_offset;
                va->fp_offset += 16u;
                return slot;
            }
        } else if (va->fp_offset + 32u <= MC_FP_END) {
            // Two eightbytes in the low halves of two 16-byte slots: put the
            // second next to the first (both slots are consumed, so the
            // first slot's upper half is free) and hand out the first slot.
            slot = va->reg_save_area + va->fp_offset;
            *(unsigned long long *)(slot + 8) = *(unsigned long long *)(slot + 16);
            va->fp_offset += 32u;
            return slot;
        }
        // An argument never straddles registers and stack (psABI): when the
        // vector registers run out it was passed entirely in memory.
        break;
    case 2:
        break;
    default:
        abort();
    }

    if (al < 8)
        al = 8;
    addr = ((unsigned long)va->overflow_arg_area + al - 1) & ~(al - 1);
    va->overflow_arg_area = (char *)addr + bytes;
    return (void *)addr;
}
