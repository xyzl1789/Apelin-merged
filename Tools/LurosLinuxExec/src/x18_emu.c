#include "x18_emu.h"
#include "net_epoll.h"
#include "trap.h"
#include "vfs.h"

#include <pthread.h>
#include <stdio.h>
#include <string.h>

#define X18_HASH_CAP 65536u

typedef struct {
    uintptr_t pc;   /* 0 = empty, ~(uintptr_t)0 = tombstone */
    uint32_t  insn;
} X18Slot;

static X18Slot g_x18_table[X18_HASH_CAP];
static pthread_mutex_t g_x18_lock = PTHREAD_MUTEX_INITIALIZER;

static inline uint32_t x18_hash_pc(uintptr_t pc) {
    uint64_t x = (uint64_t)(pc >> 2);
    x ^= x >> 33;
    x *= 0xff51afd7ed558ccdULL;
    x ^= x >> 33;
    return (uint32_t)(x & (X18_HASH_CAP - 1u));
}

void x18_emu_record(uintptr_t pc, uint32_t orig_insn) {
    pthread_mutex_lock(&g_x18_lock);
    uint32_t idx = x18_hash_pc(pc);
    X18Slot *first_tomb = NULL;
    for (uint32_t step = 0; step < X18_HASH_CAP; step++) {
        uint32_t slot = (idx + step) & (X18_HASH_CAP - 1u);
        uintptr_t k = g_x18_table[slot].pc;
        if (k == pc) {
            g_x18_table[slot].insn = orig_insn;
            pthread_mutex_unlock(&g_x18_lock);
            return;
        }
        if (k == ~(uintptr_t)0 && !first_tomb) {
            first_tomb = &g_x18_table[slot];
        }
        if (k == 0) {
            X18Slot *dst = first_tomb ? first_tomb : &g_x18_table[slot];
            dst->pc = pc;
            dst->insn = orig_insn;
            pthread_mutex_unlock(&g_x18_lock);
            return;
        }
    }
    if (first_tomb) {
        first_tomb->pc = pc;
        first_tomb->insn = orig_insn;
    }
    pthread_mutex_unlock(&g_x18_lock);
}

bool x18_emu_lookup(uintptr_t pc, uint32_t *orig_out) {
    pthread_mutex_lock(&g_x18_lock);
    uint32_t idx = x18_hash_pc(pc);
    for (uint32_t step = 0; step < X18_HASH_CAP; step++) {
        uint32_t slot = (idx + step) & (X18_HASH_CAP - 1u);
        uintptr_t k = g_x18_table[slot].pc;
        if (k == 0) break;
        if (k == pc) {
            if (orig_out) *orig_out = g_x18_table[slot].insn;
            pthread_mutex_unlock(&g_x18_lock);
            return true;
        }
    }
    pthread_mutex_unlock(&g_x18_lock);
    return false;
}

void x18_emu_clear_range(uintptr_t start, uintptr_t end) {
    if (start >= end) return;
    pthread_mutex_lock(&g_x18_lock);
    for (uint32_t i = 0; i < X18_HASH_CAP; i++) {
        uintptr_t k = g_x18_table[i].pc;
        if (k != 0 && k != ~(uintptr_t)0 && k >= start && k < end) {
            g_x18_table[i].pc = ~(uintptr_t)0;
            g_x18_table[i].insn = 0;
        }
    }
    pthread_mutex_unlock(&g_x18_lock);
}

static inline int64_t sign_extend(uint64_t val, int bits) {
    uint64_t m = 1ULL << (bits - 1);
    val &= ((1ULL << bits) - 1ULL);
    return (int64_t)((val ^ m) - m);
}

static inline uint64_t reg_read(_STRUCT_ARM_THREAD_STATE64 *ss, uint64_t guest_x18, uint32_t reg, bool sp_is_31) {
    if (reg == 18) return guest_x18;
    if (reg == 31) return sp_is_31 ? ss->__sp : 0ULL;
    if (reg == 29) return ss->__fp;
    if (reg == 30) return ss->__lr;
    return ss->__x[reg];
}

static inline void reg_write(_STRUCT_ARM_THREAD_STATE64 *ss, uint64_t *guest_x18, uint32_t reg, uint64_t val, bool sp_is_31) {
    if (reg == 18) { *guest_x18 = val; return; }
    if (reg == 31) { if (sp_is_31) ss->__sp = val; return; }
    if (reg == 29) { ss->__fp = val; return; }
    if (reg == 30) { ss->__lr = val; return; }
    ss->__x[reg] = val;
}

static bool cond_holds(uint32_t cpsr, uint32_t cond) {
    bool N = (cpsr >> 31) & 1u;
    bool Z = (cpsr >> 30) & 1u;
    bool C = (cpsr >> 29) & 1u;
    bool V = (cpsr >> 28) & 1u;
    bool res = false;
    switch (cond >> 1) {
    case 0: res = Z; break;           /* EQ/NE */
    case 1: res = C; break;           /* CS/CC */
    case 2: res = N; break;           /* MI/PL */
    case 3: res = V; break;           /* VS/VC */
    case 4: res = (C && !Z); break;   /* HI/LS */
    case 5: res = (N == V); break;    /* GE/LT */
    case 6: res = (N == V && !Z); break; /* GT/LE */
    case 7: res = true; break;        /* AL/NV */
    }
    if ((cond & 1u) && cond != 15) res = !res;
    return res;
}

static void set_nzcv(_STRUCT_ARM_THREAD_STATE64 *ss, uint64_t res, bool N, bool Z, bool C, bool V) {
    (void)res;
    uint32_t flags = ((uint32_t)N << 31) | ((uint32_t)Z << 30) | ((uint32_t)C << 29) | ((uint32_t)V << 28);
    ss->__cpsr = (ss->__cpsr & 0x0FFFFFFFu) | flags;
}

static uint64_t add_with_carry(uint64_t x, uint64_t y, uint32_t carry_in, bool sf, bool *N, bool *Z, bool *C, bool *V) {
    int bits = sf ? 64 : 32;
    if (!sf) {
        x = (uint32_t)x;
        y = (uint32_t)y;
    }
    __uint128_t ux = x;
    __uint128_t uy = y;
    __uint128_t usum = ux + uy + carry_in;
    uint64_t res = sf ? (uint64_t)usum : (uint64_t)(uint32_t)usum;
    *N = (res >> (bits - 1)) & 1u;
    *Z = (res == 0);
    *C = ((usum >> bits) & 1u) != 0;
    uint64_t sign_x = (x >> (bits - 1)) & 1u;
    uint64_t sign_y = (y >> (bits - 1)) & 1u;
    uint64_t sign_r = (res >> (bits - 1)) & 1u;
    *V = (sign_x == sign_y) && (sign_r != sign_x);
    return res;
}

static bool decode_bit_masks(uint32_t immN, uint32_t imms, uint32_t immr, int regsize, bool immediate,
                             uint64_t *wmask_out, uint64_t *tmask_out) {
    uint32_t not_imms = (~imms) & 0x3Fu;
    uint32_t comb = (immN << 6) | not_imms;
    int len = -1;
    for (int b = 6; b >= 1; b--) {
        if (comb & (1u << b)) { len = b; break; }
    }
    if (len < 1) return false;
    int esize = 1 << len;
    if (esize > regsize) return false;
    uint32_t levels = (uint32_t)(esize - 1);
    if (immediate && (imms & levels) == levels) return false;

    uint32_t S = imms & levels;
    uint32_t R = immr & levels;
    uint32_t diff = (S - R) & levels;
    int d = (int)(diff & ((1u << len) - 1u));

    uint64_t mask_bits = (esize == 64) ? ~0ULL : ((1ULL << esize) - 1ULL);
    uint64_t welem = (S + 1 == 64) ? ~0ULL : ((1ULL << (S + 1)) - 1ULL);
    uint64_t telem = (d + 1 == 64) ? ~0ULL : ((1ULL << (d + 1)) - 1ULL);

    uint64_t wmask_e = (R == 0) ? welem : (((welem >> R) | (welem << (esize - (int)R))) & mask_bits);

    uint64_t wmask = 0;
    uint64_t tmask = 0;
    for (int shift = 0; shift < regsize; shift += esize) {
        wmask |= (wmask_e << shift);
        tmask |= (telem << shift);
    }
    if (regsize == 32) {
        wmask &= 0xFFFFFFFFULL;
        tmask &= 0xFFFFFFFFULL;
    }
    *wmask_out = wmask;
    *tmask_out = tmask;
    return true;
}

static uint64_t ror_bits(uint64_t val, uint32_t shift, int bits) {
    uint64_t mask = (bits == 64) ? ~0ULL : 0xFFFFFFFFULL;
    val &= mask;
    shift %= (uint32_t)bits;
    if (shift == 0) return val;
    return ((val >> shift) | (val << (bits - (int)shift))) & mask;
}

static uint64_t apply_shift64(uint64_t val, uint32_t shift_type, uint32_t amount, bool sf) {
    int bits = sf ? 64 : 32;
    uint64_t mask = sf ? ~0ULL : 0xFFFFFFFFULL;
    val &= mask;
    if (amount >= (uint32_t)bits) {
        if (shift_type == 2 /* ASR */) {
            return (val >> (bits - 1)) & 1u ? mask : 0ULL;
        }
        return (shift_type == 3) ? ror_bits(val, amount, bits) : 0ULL;
    }
    switch (shift_type) {
    case 0: return (val << amount) & mask; /* LSL */
    case 1: return (val >> amount) & mask; /* LSR */
    case 2: { /* ASR */
        int64_t sval = sf ? (int64_t)val : (int64_t)(int32_t)val;
        return (uint64_t)(sval >> amount) & mask;
    }
    case 3: return ror_bits(val, amount, bits); /* ROR */
    default: return val;
    }
}

static uint64_t apply_extend64(uint64_t val, uint32_t option, uint32_t shift) {
    uint64_t ext = 0;
    switch (option & 7u) {
    case 0: ext = (uint8_t)val; break;                     /* UXTB */
    case 1: ext = (uint16_t)val; break;                    /* UXTH */
    case 2: ext = (uint32_t)val; break;                    /* UXTW */
    case 3: ext = val; break;                              /* UXTX */
    case 4: ext = (uint64_t)(int64_t)(int8_t)val; break;   /* SXTB */
    case 5: ext = (uint64_t)(int64_t)(int16_t)val; break;  /* SXTH */
    case 6: ext = (uint64_t)(int64_t)(int32_t)val; break;  /* SXTW */
    case 7: ext = val; break;                              /* SXTX */
    }
    return ext << (shift & 7u);
}

static bool mem_read(uintptr_t addr, int bytes, uint64_t *out_lo, uint64_t *out_hi) {
    uintptr_t p = luros_untag_ptr((uint64_t)addr);
    if (bytes <= 8) {
        uint64_t tmp = 0;
        memcpy(&tmp, (const void *)p, (size_t)bytes);
        *out_lo = tmp;
        if (out_hi) *out_hi = 0;
        return true;
    }
    if (bytes == 16) {
        uint64_t pair[2] = {0, 0};
        memcpy(pair, (const void *)p, 16);
        *out_lo = pair[0];
        if (out_hi) *out_hi = pair[1];
        return true;
    }
    return false;
}

static bool mem_write(uintptr_t addr, int bytes, uint64_t lo, uint64_t hi) {
    uintptr_t p = luros_untag_ptr((uint64_t)addr);
    if (bytes <= 8) {
        memcpy((void *)p, &lo, (size_t)bytes);
        return true;
    }
    if (bytes == 16) {
        uint64_t pair[2] = {lo, hi};
        memcpy((void *)p, pair, 16);
        return true;
    }
    return false;
}

bool x18_insn_uses_gpr18(uint32_t insn) {
    uint32_t rd = insn & 0x1Fu;
    uint32_t rn = (insn >> 5) & 0x1Fu;
    uint32_t rm = (insn >> 16) & 0x1Fu;
    uint32_t ra = (insn >> 10) & 0x1Fu;

    /* ADR / ADRP */
    if ((insn & 0x1F000000u) == 0x10000000u) {
        return rd == 18;
    }
    /* ADD / ADDS / SUB / SUBS (imm) */
    if ((insn & 0x1F800000u) == 0x11000000u) {
        return rn == 18 || rd == 18;
    }
    /* Logical (imm) */
    if ((insn & 0x1F800000u) == 0x12000000u) {
        return rn == 18 || rd == 18;
    }
    /* Move wide (MOVN / MOVZ / MOVK) */
    if ((insn & 0x1F800000u) == 0x12800000u) {
        uint32_t opc = (insn >> 29) & 3u;
        return opc != 1 && rd == 18;
    }
    /* Bitfield (SBFM / BFM / UBFM) */
    if ((insn & 0x1F800000u) == 0x13000000u) {
        uint32_t opc = (insn >> 29) & 3u;
        return opc != 3 && (rd == 18 || rn == 18);
    }
    /* Extract (EXTR) */
    if ((insn & 0x7FA00000u) == 0x13800000u && (((insn >> 31) ^ (insn >> 22)) & 1u) == 0) {
        return rd == 18 || rn == 18 || rm == 18;
    }
    /* CBZ / CBNZ / TBZ / TBNZ */
    if ((insn & 0x7C000000u) == 0x34000000u) {
        return rd == 18;
    }
    /* BR / BLR / RET */
    if ((insn & 0xFF9FFC1Fu) == 0xD61F0000u) {
        return rn == 18;
    }
    /* Load literal (GPR only) */
    if ((insn & 0x3F000000u) == 0x18000000u) {
        return rd == 18;
    }
    /* Exclusive / Ordered (LDXR / STXR / LDAR / STLR) */
    if ((insn & 0x3F000000u) == 0x08000000u) {
        bool v = ((insn >> 26) & 1u) != 0;
        if (v) return false;
        bool is_ar = ((insn >> 23) & 1u) != 0;
        bool is_excl = ((insn >> 21) & 1u) == 0 && !is_ar;
        bool is_store = ((insn >> 22) & 1u) == 0;
        if (rn == 18 || rd == 18) return true;
        if ((is_excl || !is_ar) && is_store && rm == 18) return true;
        return false;
    }
    /* Load/Store pair (LDP / STP / LDNP / STNP / LDPSW) */
    if ((insn & 0x3A000000u) == 0x28000000u) {
        bool v = ((insn >> 26) & 1u) != 0;
        if (rn == 18) return true;
        if (!v && (rd == 18 || ra == 18)) return true;
        return false;
    }
    /* Load/Store single (unscaled / post / pre / reg-offset / unsigned-imm) */
    if ((insn & 0x3A000000u) == 0x38000000u) {
        bool v = ((insn >> 26) & 1u) != 0;
        if (rn == 18) return true;
        if (!v && rd == 18) return true;
        bool is_unscaled_area = ((insn >> 24) & 1u) == 0;
        bool bit21 = ((insn >> 21) & 1u) != 0;
        uint32_t low2 = (insn >> 10) & 3u;
        if (is_unscaled_area && bit21 && low2 == 2 && rm == 18) return true;
        return false;
    }
    /* Logical (shifted reg) */
    if ((insn & 0x1F000000u) == 0x0A000000u) {
        return rd == 18 || rn == 18 || rm == 18;
    }
    /* Add/Sub (shifted reg) */
    if ((insn & 0x1F200000u) == 0x0B000000u) {
        return rd == 18 || rn == 18 || rm == 18;
    }
    /* Add/Sub (extended reg) */
    if ((insn & 0x1FE00000u) == 0x0B200000u) {
        return rd == 18 || rn == 18 || rm == 18;
    }
    /* ADC / SBC */
    if ((insn & 0x1FE0FC00u) == 0x1A000000u) {
        return rd == 18 || rn == 18 || rm == 18;
    }
    /* CCMP / CCMN */
    if ((insn & 0x1FE00010u) == 0x1A400000u && ((insn >> 10) & 1u) == 0) {
        bool imm = ((insn >> 11) & 1u) != 0;
        return rn == 18 || (!imm && rm == 18);
    }
    /* CSEL / CSINC / CSINV / CSNEG */
    if ((insn & 0x1FE00000u) == 0x1A800000u) {
        return rd == 18 || rn == 18 || rm == 18;
    }
    /* Data processing 2-src (UDIV/SDIV/LSLV/LSRV/ASRV/RORV) */
    if ((insn & 0x5FE00000u) == 0x1AC00000u) {
        return rd == 18 || rn == 18 || rm == 18;
    }
    /* Data processing 1-src (RBIT/REV/CLZ/CLS) */
    if ((insn & 0x5FFFF000u) == 0x5AC00000u) {
        return rd == 18 || rn == 18;
    }
    /* Data processing 3-src (MADD/MSUB/SMADDL/UMADDL/...) */
    if ((insn & 0x1F000000u) == 0x1B000000u) {
        return rd == 18 || rn == 18 || rm == 18 || ra == 18;
    }
    /* FP <-> GPR (FMOV / SCVTF / UCVTF / FCVTZS / FCVTZU) */
    if ((insn & 0x5F20FC00u) == 0x1E200000u) {
        uint32_t rmode = (insn >> 19) & 3u;
        uint32_t opcode = (insn >> 16) & 7u;
        if (rmode == 0 && (opcode == 2 || opcode == 3 || opcode == 6)) return rn == 18;
        if ((rmode == 0 && opcode == 7) || (rmode == 3 && (opcode == 0 || opcode == 1))) return rd == 18;
    }
    return false;
}

bool x18_emu_step(ucontext_t *uc, uint64_t *guest_x18, uint32_t insn) {
    _STRUCT_ARM_THREAD_STATE64 *ss = &uc->uc_mcontext->__ss;
    _STRUCT_ARM_NEON_STATE64 *ns = &uc->uc_mcontext->__ns;
    uint64_t pc = (uint64_t)ss->__pc;
    uint64_t next_pc = pc + 4;

    uint32_t rd = insn & 0x1Fu;
    uint32_t rn = (insn >> 5) & 0x1Fu;
    uint32_t rm = (insn >> 16) & 0x1Fu;
    uint32_t ra = (insn >> 10) & 0x1Fu;

    /* 1. ADR / ADRP */
    if ((insn & 0x1F000000u) == 0x10000000u) {
        bool is_adrp = ((insn >> 31) & 1u) != 0;
        uint64_t immlo = (insn >> 29) & 3u;
        uint64_t immhi = (insn >> 5) & 0x7FFFFu;
        int64_t imm = sign_extend((immhi << 2) | immlo, 21);
        uint64_t base = is_adrp ? (pc & ~0xFFFULL) : pc;
        int64_t off = is_adrp ? (imm << 12) : imm;
        reg_write(ss, guest_x18, rd, (uint64_t)((int64_t)base + off), false);
        ss->__pc = next_pc;
        return true;
    }

    /* 2. ADD / ADDS / SUB / SUBS (imm) */
    if ((insn & 0x1F800000u) == 0x11000000u) {
        bool sf = ((insn >> 31) & 1u) != 0;
        bool sub = ((insn >> 30) & 1u) != 0;
        bool setflags = ((insn >> 29) & 1u) != 0;
        uint32_t sh = (insn >> 22) & 1u;
        uint64_t imm12 = (insn >> 10) & 0xFFFu;
        uint64_t imm = sh ? (imm12 << 12) : imm12;
        uint64_t op1 = reg_read(ss, *guest_x18, rn, true);
        uint64_t op2 = sub ? ~imm : imm;
        bool N, Z, C, V;
        uint64_t res = add_with_carry(op1, op2, sub ? 1u : 0u, sf, &N, &Z, &C, &V);
        if (setflags) set_nzcv(ss, res, N, Z, C, V);
        reg_write(ss, guest_x18, rd, res, !setflags);
        ss->__pc = next_pc;
        return true;
    }

    /* 3. Logical (imm) */
    if ((insn & 0x1F800000u) == 0x12000000u) {
        bool sf = ((insn >> 31) & 1u) != 0;
        uint32_t opc = (insn >> 29) & 3u;
        uint32_t immN = (insn >> 22) & 1u;
        uint32_t immr = (insn >> 16) & 0x3Fu;
        uint32_t imms = (insn >> 10) & 0x3Fu;
        uint64_t wmask = 0, tmask = 0;
        if (!decode_bit_masks(immN, imms, immr, sf ? 64 : 32, true, &wmask, &tmask)) return false;
        uint64_t op1 = reg_read(ss, *guest_x18, rn, false);
        if (!sf) op1 &= 0xFFFFFFFFULL;
        uint64_t res = 0;
        switch (opc) {
        case 0: res = op1 & wmask; break;
        case 1: res = op1 | wmask; break;
        case 2: res = op1 ^ wmask; break;
        case 3:
            res = op1 & wmask;
            set_nzcv(ss, res, ((res >> (sf ? 63 : 31)) & 1u) != 0, res == 0, false, false);
            break;
        }
        reg_write(ss, guest_x18, rd, sf ? res : (uint32_t)res, opc != 3);
        ss->__pc = next_pc;
        return true;
    }

    /* 4. MOVN / MOVZ / MOVK */
    if ((insn & 0x1F800000u) == 0x12800000u) {
        bool sf = ((insn >> 31) & 1u) != 0;
        uint32_t opc = (insn >> 29) & 3u;
        uint32_t hw = (insn >> 21) & 3u;
        uint64_t imm16 = (insn >> 5) & 0xFFFFu;
        uint32_t shift = hw * 16u;
        uint64_t mask = sf ? ~0ULL : 0xFFFFFFFFULL;
        uint64_t res = 0;
        if (opc == 0) {
            res = (~(imm16 << shift)) & mask;
        } else if (opc == 2) {
            res = (imm16 << shift) & mask;
        } else if (opc == 3) {
            uint64_t prev = reg_read(ss, *guest_x18, rd, false) & mask;
            res = (prev & ~(0xFFFFULL << shift)) | ((imm16 << shift) & mask);
        } else {
            return false;
        }
        reg_write(ss, guest_x18, rd, res, false);
        ss->__pc = next_pc;
        return true;
    }

    /* 5. Bitfield (SBFM / BFM / UBFM) */
    if ((insn & 0x1F800000u) == 0x13000000u) {
        bool sf = ((insn >> 31) & 1u) != 0;
        uint32_t opc = (insn >> 29) & 3u;
        uint32_t immN = (insn >> 22) & 1u;
        uint32_t immr = (insn >> 16) & 0x3Fu;
        uint32_t imms = (insn >> 10) & 0x3Fu;
        int datasize = sf ? 64 : 32;
        uint64_t wmask = 0, tmask = 0;
        if (!decode_bit_masks(immN, imms, immr, datasize, false, &wmask, &tmask)) return false;

        uint64_t src = reg_read(ss, *guest_x18, rn, false);
        uint64_t bot = ror_bits(src, immr, datasize) & wmask;
        uint64_t dst = (opc == 1) ? reg_read(ss, *guest_x18, rd, false) : 0ULL;
        if (!sf) dst &= 0xFFFFFFFFULL;

        uint64_t top = 0;
        if (opc == 0) {
            /* SBFM: replicate sign bit at imms */
            uint64_t sbit = (src >> (imms & (uint32_t)(datasize - 1))) & 1u;
            top = sbit ? (sf ? ~0ULL : 0xFFFFFFFFULL) : 0ULL;
        } else if (opc == 1) {
            /* BFM: retain upper bits from dst */
            uint64_t rsrc = ror_bits(src, immr, datasize);
            bot = (dst & ~wmask) | (rsrc & wmask);
            top = dst;
        } else if (opc == 2) {
            top = 0ULL;
        } else {
            return false;
        }
        uint64_t res = (top & ~tmask) | (bot & tmask);
        if (!sf) res &= 0xFFFFFFFFULL;
        reg_write(ss, guest_x18, rd, res, false);
        ss->__pc = next_pc;
        return true;
    }

    /* 6. EXTR */
    if ((insn & 0x7FA00000u) == 0x13800000u && (((insn >> 31) ^ (insn >> 22)) & 1u) == 0) {
        bool sf = ((insn >> 31) & 1u) != 0;
        uint32_t imms = (insn >> 10) & 0x3Fu;
        uint64_t v_n = reg_read(ss, *guest_x18, rn, false);
        uint64_t v_m = reg_read(ss, *guest_x18, rm, false);
        uint64_t res = 0;
        if (sf) {
            res = (imms == 0) ? v_m : ((v_n << (64 - imms)) | (v_m >> imms));
        } else {
            uint32_t n32 = (uint32_t)v_n, m32 = (uint32_t)v_m;
            uint32_t r32 = (imms == 0) ? m32 : ((n32 << (32 - imms)) | (m32 >> imms));
            res = r32;
        }
        reg_write(ss, guest_x18, rd, res, false);
        ss->__pc = next_pc;
        return true;
    }

    /* 7a. CBZ / CBNZ */
    if ((insn & 0x7E000000u) == 0x34000000u) {
        bool sf = ((insn >> 31) & 1u) != 0;
        bool is_nz = ((insn >> 24) & 1u) != 0;
        int64_t off = sign_extend((insn >> 5) & 0x7FFFFu, 19) * 4;
        uint64_t v = reg_read(ss, *guest_x18, rd, false);
        if (!sf) v &= 0xFFFFFFFFULL;
        bool take = is_nz ? (v != 0) : (v == 0);
        ss->__pc = take ? (uint64_t)((int64_t)pc + off) : next_pc;
        return true;
    }

    /* 7b. TBZ / TBNZ */
    if ((insn & 0x7E000000u) == 0x36000000u) {
        bool is_nz = ((insn >> 24) & 1u) != 0;
        uint32_t bitpos = (((insn >> 31) & 1u) << 5) | ((insn >> 19) & 0x1Fu);
        int64_t off = sign_extend((insn >> 5) & 0x3FFFu, 14) * 4;
        uint64_t v = reg_read(ss, *guest_x18, rd, false);
        bool bit = ((v >> bitpos) & 1u) != 0;
        bool take = is_nz ? bit : !bit;
        ss->__pc = take ? (uint64_t)((int64_t)pc + off) : next_pc;
        return true;
    }

    /* 7c. BR / BLR / RET */
    if ((insn & 0xFF9FFC1Fu) == 0xD61F0000u) {
        uint32_t op = (insn >> 21) & 3u;
        uint64_t target = reg_read(ss, *guest_x18, rn, false);
        if (op == 1) ss->__lr = next_pc;
        ss->__pc = target;
        return true;
    }

    /* 8a. Load literal (GPR) */
    if ((insn & 0x3F000000u) == 0x18000000u) {
        uint32_t opc = (insn >> 30) & 3u;
        int64_t off = sign_extend((insn >> 5) & 0x7FFFFu, 19) * 4;
        uintptr_t addr = (uintptr_t)((int64_t)pc + off);
        int bytes = (opc == 0) ? 4 : 8;
        if (opc == 2) bytes = 4; /* LDRSW */
        uint64_t lo = 0;
        mem_read(addr, bytes, &lo, NULL);
        if (opc == 2) lo = (uint64_t)(int64_t)(int32_t)lo;
        reg_write(ss, guest_x18, rd, lo, false);
        ss->__pc = next_pc;
        return true;
    }

    /* 8b. Exclusive / Load-Acquire / Store-Release */
    if ((insn & 0x3F000000u) == 0x08000000u) {
        uint32_t size = (insn >> 30) & 3u;
        bool is_ar = ((insn >> 23) & 1u) != 0;
        bool is_load = ((insn >> 22) & 1u) != 0;
        bool is_excl = ((insn >> 21) & 1u) == 0 && !is_ar;
        int bytes = 1 << size;
        uintptr_t addr = (uintptr_t)reg_read(ss, *guest_x18, rn, true);
        if (is_load) {
            __sync_synchronize();
            uint64_t lo = 0;
            mem_read(addr, bytes, &lo, NULL);
            reg_write(ss, guest_x18, rd, lo, false);
        } else {
            uint64_t val = reg_read(ss, *guest_x18, rd, false);
            mem_write(addr, bytes, val, 0);
            __sync_synchronize();
            if (is_excl || !is_ar) {
                reg_write(ss, guest_x18, rm, 0ULL, false); /* success status = 0 */
            }
        }
        ss->__pc = next_pc;
        return true;
    }

    /* 8c. LDP / STP / LDNP / STNP / LDPSW */
    if ((insn & 0x3A000000u) == 0x28000000u) {
        uint32_t opc = (insn >> 30) & 3u;
        bool v = ((insn >> 26) & 1u) != 0;
        uint32_t idx_type = (insn >> 23) & 3u; /* 0=no-alloc, 1=post, 2=offset, 3=pre */
        bool is_load = ((insn >> 22) & 1u) != 0;
        int scale = v ? (2 + (int)opc) : (2 + (int)(opc >> 1));
        int bytes = 1 << scale;
        int64_t imm7 = sign_extend((insn >> 15) & 0x7Fu, 7);
        int64_t offset = imm7 << scale;
        uint64_t base = reg_read(ss, *guest_x18, rn, true);
        uintptr_t addr = (idx_type == 1) ? (uintptr_t)base : (uintptr_t)((int64_t)base + offset);

        if (!v) {
            bool is_ldpsw = is_load && (opc == 1);
            if (is_load) {
                uint64_t v1 = 0, v2 = 0;
                mem_read(addr, bytes, &v1, NULL);
                mem_read(addr + (uintptr_t)bytes, bytes, &v2, NULL);
                if (is_ldpsw) {
                    v1 = (uint64_t)(int64_t)(int32_t)v1;
                    v2 = (uint64_t)(int64_t)(int32_t)v2;
                }
                reg_write(ss, guest_x18, rd, v1, false);
                reg_write(ss, guest_x18, ra, v2, false);
            } else {
                uint64_t v1 = reg_read(ss, *guest_x18, rd, false);
                uint64_t v2 = reg_read(ss, *guest_x18, ra, false);
                mem_write(addr, bytes, v1, 0);
                mem_write(addr + (uintptr_t)bytes, bytes, v2, 0);
            }
        } else {
            if (is_load) {
                uint64_t lo1 = 0, hi1 = 0, lo2 = 0, hi2 = 0;
                mem_read(addr, bytes, &lo1, &hi1);
                mem_read(addr + (uintptr_t)bytes, bytes, &lo2, &hi2);
                ns->__v[rd] = ((__uint128_t)hi1 << 64) | lo1;
                ns->__v[ra] = ((__uint128_t)hi2 << 64) | lo2;
            } else {
                __uint128_t q1 = ns->__v[rd], q2 = ns->__v[ra];
                mem_write(addr, bytes, (uint64_t)q1, (uint64_t)(q1 >> 64));
                mem_write(addr + (uintptr_t)bytes, bytes, (uint64_t)q2, (uint64_t)(q2 >> 64));
            }
        }
        if (idx_type == 1 || idx_type == 3) {
            reg_write(ss, guest_x18, rn, (uint64_t)((int64_t)base + offset), true);
        }
        ss->__pc = next_pc;
        return true;
    }

    /* 8d. Single Load / Store */
    if ((insn & 0x3A000000u) == 0x38000000u) {
        uint32_t size = (insn >> 30) & 3u;
        bool v = ((insn >> 26) & 1u) != 0;
        uint32_t opc = (insn >> 22) & 3u;
        int scale = v ? (((opc >> 1) << 2) | (int)size) : (int)size;
        int bytes = 1 << scale;

        bool is_unsigned_imm = ((insn >> 24) & 1u) != 0;
        bool is_reg_offset = !is_unsigned_imm && (((insn >> 21) & 1u) != 0) && (((insn >> 10) & 3u) == 2);
        uint32_t wb_mode = (!is_unsigned_imm && !is_reg_offset) ? ((insn >> 10) & 3u) : 0; /* 0=unscaled, 1=post, 3=pre */

        uint64_t base = reg_read(ss, *guest_x18, rn, true);
        int64_t offset = 0;
        if (is_unsigned_imm) {
            uint64_t imm12 = (insn >> 10) & 0xFFFu;
            offset = (int64_t)(imm12 << scale);
        } else if (is_reg_offset) {
            uint32_t opt = (insn >> 13) & 7u;
            bool S_sh = ((insn >> 12) & 1u) != 0;
            uint64_t idx = reg_read(ss, *guest_x18, rm, false);
            offset = (int64_t)apply_extend64(idx, opt, S_sh ? (uint32_t)scale : 0u);
        } else {
            offset = sign_extend((insn >> 12) & 0x1FFu, 9);
        }

        uintptr_t addr = (wb_mode == 1) ? (uintptr_t)base : (uintptr_t)((int64_t)base + offset);

        if (!v) {
            bool is_store = (opc == 0);
            if (is_store) {
                uint64_t val = reg_read(ss, *guest_x18, rd, false);
                mem_write(addr, bytes, val, 0);
            } else {
                uint64_t val = 0;
                mem_read(addr, bytes, &val, NULL);
                if (opc == 2 || opc == 3) {
                    /* Signed load: opc=2 extends to 64-bit, opc=3 extends to 32-bit zero-extended */
                    int bits = bytes * 8;
                    int64_t sval = sign_extend(val, bits);
                    val = (opc == 2) ? (uint64_t)sval : (uint64_t)(uint32_t)sval;
                }
                reg_write(ss, guest_x18, rd, val, false);
            }
        } else {
            bool is_store = ((opc & 1u) == 0);
            if (is_store) {
                __uint128_t qv = ns->__v[rd];
                mem_write(addr, bytes, (uint64_t)qv, (uint64_t)(qv >> 64));
            } else {
                uint64_t lo = 0, hi = 0;
                mem_read(addr, bytes, &lo, &hi);
                ns->__v[rd] = ((__uint128_t)hi << 64) | lo;
            }
        }

        if (wb_mode == 1 || wb_mode == 3) {
            reg_write(ss, guest_x18, rn, (uint64_t)((int64_t)base + offset), true);
        }
        ss->__pc = next_pc;
        return true;
    }

    /* 9a. Logical (shifted register) */
    if ((insn & 0x1F000000u) == 0x0A000000u) {
        bool sf = ((insn >> 31) & 1u) != 0;
        uint32_t opc = (insn >> 29) & 3u;
        uint32_t shift_type = (insn >> 22) & 3u;
        bool N_inv = ((insn >> 21) & 1u) != 0;
        uint32_t imm6 = (insn >> 10) & 0x3Fu;
        uint64_t mask = sf ? ~0ULL : 0xFFFFFFFFULL;
        uint64_t op1 = reg_read(ss, *guest_x18, rn, false) & mask;
        uint64_t op2 = apply_shift64(reg_read(ss, *guest_x18, rm, false), shift_type, imm6, sf);
        if (N_inv) op2 = (~op2) & mask;
        uint64_t res = 0;
        switch (opc) {
        case 0: res = op1 & op2; break;
        case 1: res = op1 | op2; break;
        case 2: res = op1 ^ op2; break;
        case 3:
            res = op1 & op2;
            set_nzcv(ss, res, ((res >> (sf ? 63 : 31)) & 1u) != 0, res == 0, false, false);
            break;
        }
        reg_write(ss, guest_x18, rd, res & mask, false);
        ss->__pc = next_pc;
        return true;
    }

    /* 9b. Add/Sub (shifted register) */
    if ((insn & 0x1F200000u) == 0x0B000000u) {
        bool sf = ((insn >> 31) & 1u) != 0;
        bool sub = ((insn >> 30) & 1u) != 0;
        bool setflags = ((insn >> 29) & 1u) != 0;
        uint32_t shift_type = (insn >> 22) & 3u;
        uint32_t imm6 = (insn >> 10) & 0x3Fu;
        uint64_t op1 = reg_read(ss, *guest_x18, rn, false);
        uint64_t op2 = apply_shift64(reg_read(ss, *guest_x18, rm, false), shift_type, imm6, sf);
        if (sub) op2 = ~op2;
        bool N, Z, C, V;
        uint64_t res = add_with_carry(op1, op2, sub ? 1u : 0u, sf, &N, &Z, &C, &V);
        if (setflags) set_nzcv(ss, res, N, Z, C, V);
        reg_write(ss, guest_x18, rd, res, false);
        ss->__pc = next_pc;
        return true;
    }

    /* 9c. Add/Sub (extended register) */
    if ((insn & 0x1FE00000u) == 0x0B200000u) {
        bool sf = ((insn >> 31) & 1u) != 0;
        bool sub = ((insn >> 30) & 1u) != 0;
        bool setflags = ((insn >> 29) & 1u) != 0;
        uint32_t opt = (insn >> 13) & 7u;
        uint32_t imm3 = (insn >> 10) & 7u;
        uint64_t op1 = reg_read(ss, *guest_x18, rn, true);
        uint64_t op2 = apply_extend64(reg_read(ss, *guest_x18, rm, false), opt, imm3);
        if (sub) op2 = ~op2;
        bool N, Z, C, V;
        uint64_t res = add_with_carry(op1, op2, sub ? 1u : 0u, sf, &N, &Z, &C, &V);
        if (setflags) set_nzcv(ss, res, N, Z, C, V);
        reg_write(ss, guest_x18, rd, res, !setflags);
        ss->__pc = next_pc;
        return true;
    }

    /* 9d. ADC / ADCS / SBC / SBCS */
    if ((insn & 0x1FE0FC00u) == 0x1A000000u) {
        bool sf = ((insn >> 31) & 1u) != 0;
        bool sub = ((insn >> 30) & 1u) != 0;
        bool setflags = ((insn >> 29) & 1u) != 0;
        uint32_t carry_in = (ss->__cpsr >> 29) & 1u;
        uint64_t op1 = reg_read(ss, *guest_x18, rn, false);
        uint64_t op2 = reg_read(ss, *guest_x18, rm, false);
        if (sub) op2 = ~op2;
        bool N, Z, C, V;
        uint64_t res = add_with_carry(op1, op2, carry_in, sf, &N, &Z, &C, &V);
        if (setflags) set_nzcv(ss, res, N, Z, C, V);
        reg_write(ss, guest_x18, rd, res, false);
        ss->__pc = next_pc;
        return true;
    }

    /* 9e. CCMP / CCMN */
    if ((insn & 0x1FE00010u) == 0x1A400000u && ((insn >> 10) & 1u) == 0) {
        bool sf = ((insn >> 31) & 1u) != 0;
        bool sub = ((insn >> 30) & 1u) != 0;
        bool imm_mode = ((insn >> 11) & 1u) != 0;
        uint32_t cond = (insn >> 12) & 0xFu;
        uint32_t nzcv = insn & 0xFu;
        if (cond_holds(ss->__cpsr, cond)) {
            uint64_t op1 = reg_read(ss, *guest_x18, rn, false);
            uint64_t op2 = imm_mode ? (uint64_t)rm : reg_read(ss, *guest_x18, rm, false);
            if (sub) op2 = ~op2;
            bool N, Z, C, V;
            uint64_t res = add_with_carry(op1, op2, sub ? 1u : 0u, sf, &N, &Z, &C, &V);
            set_nzcv(ss, res, N, Z, C, V);
        } else {
            ss->__cpsr = (ss->__cpsr & 0x0FFFFFFFu) | (nzcv << 28);
        }
        ss->__pc = next_pc;
        return true;
    }

    /* 9f. CSEL / CSINC / CSINV / CSNEG */
    if ((insn & 0x1FE00000u) == 0x1A800000u) {
        bool sf = ((insn >> 31) & 1u) != 0;
        bool op = ((insn >> 30) & 1u) != 0;
        bool op2 = ((insn >> 10) & 1u) != 0;
        uint32_t cond = (insn >> 12) & 0xFu;
        uint64_t mask = sf ? ~0ULL : 0xFFFFFFFFULL;
        uint64_t res = 0;
        if (cond_holds(ss->__cpsr, cond)) {
            res = reg_read(ss, *guest_x18, rn, false) & mask;
        } else {
            uint64_t v = reg_read(ss, *guest_x18, rm, false) & mask;
            if (op) v = (~v) & mask;
            if (op2) v = (v + 1ULL) & mask;
            res = v;
        }
        reg_write(ss, guest_x18, rd, res, false);
        ss->__pc = next_pc;
        return true;
    }

    /* 9g. Data processing 2-src (UDIV/SDIV/LSLV/LSRV/ASRV/RORV) */
    if ((insn & 0x5FE00000u) == 0x1AC00000u) {
        bool sf = ((insn >> 31) & 1u) != 0;
        uint32_t opcode = (insn >> 10) & 0x3Fu;
        uint64_t mask = sf ? ~0ULL : 0xFFFFFFFFULL;
        uint64_t v_n = reg_read(ss, *guest_x18, rn, false) & mask;
        uint64_t v_m = reg_read(ss, *guest_x18, rm, false) & mask;
        uint32_t sh = (uint32_t)(v_m & (sf ? 63u : 31u));
        uint64_t res = 0;
        switch (opcode) {
        case 2: /* UDIV */
            res = (v_m == 0) ? 0ULL : (v_n / v_m);
            break;
        case 3: { /* SDIV */
            if (v_m == 0) res = 0ULL;
            else if (sf) {
                int64_t a = (int64_t)v_n, b = (int64_t)v_m;
                res = (a == INT64_MIN && b == -1) ? (uint64_t)a : (uint64_t)(a / b);
            } else {
                int32_t a = (int32_t)v_n, b = (int32_t)v_m;
                res = (a == INT32_MIN && b == -1) ? (uint32_t)a : (uint32_t)(a / b);
            }
            break;
        }
        case 8:  res = apply_shift64(v_n, 0, sh, sf); break;
        case 9:  res = apply_shift64(v_n, 1, sh, sf); break;
        case 10: res = apply_shift64(v_n, 2, sh, sf); break;
        case 11: res = apply_shift64(v_n, 3, sh, sf); break;
        default: return false;
        }
        reg_write(ss, guest_x18, rd, res & mask, false);
        ss->__pc = next_pc;
        return true;
    }

    /* 9h. Data processing 1-src (RBIT/REV16/REV32/REV/CLZ/CLS) */
    if ((insn & 0x5FFFF000u) == 0x5AC00000u) {
        bool sf = ((insn >> 31) & 1u) != 0;
        uint32_t opcode = (insn >> 10) & 0x3Fu;
        uint64_t mask = sf ? ~0ULL : 0xFFFFFFFFULL;
        uint64_t v = reg_read(ss, *guest_x18, rn, false) & mask;
        uint64_t res = 0;
        int bits = sf ? 64 : 32;
        switch (opcode) {
        case 0: /* RBIT */
            for (int b = 0; b < bits; b++) {
                if ((v >> b) & 1ULL) res |= (1ULL << (bits - 1 - b));
            }
            break;
        case 1: /* REV16 */
            for (int b = 0; b < bits; b += 16) {
                uint64_t h = (v >> b) & 0xFFFFULL;
                res |= (((h >> 8) | ((h & 0xFFULL) << 8)) << b);
            }
            break;
        case 2: /* REV32 */
            if (sf) {
                uint64_t lo = __builtin_bswap32((uint32_t)v);
                uint64_t hi = __builtin_bswap32((uint32_t)(v >> 32));
                res = (hi << 32) | lo;
            } else {
                res = __builtin_bswap32((uint32_t)v);
            }
            break;
        case 3: /* REV64 */
            res = sf ? __builtin_bswap64(v) : __builtin_bswap32((uint32_t)v);
            break;
        case 4: /* CLZ */
            res = (v == 0) ? (uint64_t)bits : (uint64_t)(sf ? __builtin_clzll(v) : __builtin_clz((uint32_t)v));
            break;
        default:
            return false;
        }
        reg_write(ss, guest_x18, rd, res & mask, false);
        ss->__pc = next_pc;
        return true;
    }

    /* 9i. Data processing 3-src (MADD/MSUB/SMADDL/SMSUBL/SMULH/UMADDL/UMSUBL/UMULH) */
    if ((insn & 0x1F000000u) == 0x1B000000u) {
        bool sf = ((insn >> 31) & 1u) != 0;
        uint32_t op31 = (insn >> 21) & 7u;
        bool o0 = ((insn >> 15) & 1u) != 0;
        uint64_t v_n = reg_read(ss, *guest_x18, rn, false);
        uint64_t v_m = reg_read(ss, *guest_x18, rm, false);
        uint64_t v_a = reg_read(ss, *guest_x18, ra, false);
        uint64_t res = 0;
        if (op31 == 0) {
            uint64_t prod = sf ? (v_n * v_m) : ((uint64_t)(uint32_t)v_n * (uint32_t)v_m);
            res = o0 ? (v_a - prod) : (v_a + prod);
            if (!sf) res &= 0xFFFFFFFFULL;
        } else if (op31 == 1) { /* SMADDL/SMSUBL */
            int64_t prod = (int64_t)(int32_t)v_n * (int64_t)(int32_t)v_m;
            res = (uint64_t)(o0 ? ((int64_t)v_a - prod) : ((int64_t)v_a + prod));
        } else if (op31 == 5) { /* UMADDL/UMSUBL */
            uint64_t prod = (uint64_t)(uint32_t)v_n * (uint64_t)(uint32_t)v_m;
            res = o0 ? (v_a - prod) : (v_a + prod);
        } else if (op31 == 2) { /* SMULH */
            __int128 prod = (__int128)(int64_t)v_n * (__int128)(int64_t)v_m;
            res = (uint64_t)(prod >> 64);
        } else if (op31 == 6) { /* UMULH */
            __uint128_t prod = (__uint128_t)v_n * (__uint128_t)v_m;
            res = (uint64_t)(prod >> 64);
        } else {
            return false;
        }
        reg_write(ss, guest_x18, rd, res, false);
        ss->__pc = next_pc;
        return true;
    }

    /* 10. FP <-> GPR (FMOV / SCVTF / UCVTF / FCVTZS / FCVTZU) */
    if ((insn & 0x5F20FC00u) == 0x1E200000u) {
        bool sf = ((insn >> 31) & 1u) != 0;
        uint32_t ftype = (insn >> 22) & 3u;
        uint32_t rmode = (insn >> 19) & 3u;
        uint32_t opcode = (insn >> 16) & 7u;
        if (rmode == 0 && opcode == 6) {
            /* FMOV Fd, Xn/Wn */
            uint64_t v = reg_read(ss, *guest_x18, rn, false);
            ns->__v[rd] = sf ? (__uint128_t)v : (__uint128_t)(uint32_t)v;
            ss->__pc = next_pc;
            return true;
        }
        if (rmode == 0 && opcode == 7) {
            /* FMOV Xd/Wd, Fn */
            uint64_t v = (uint64_t)ns->__v[rn];
            reg_write(ss, guest_x18, rd, sf ? v : (uint32_t)v, false);
            ss->__pc = next_pc;
            return true;
        }
        if (rmode == 0 && (opcode == 2 || opcode == 3)) {
            /* SCVTF / UCVTF */
            uint64_t iv = reg_read(ss, *guest_x18, rn, false);
            bool is_unsigned = (opcode == 3);
            double dv = 0.0;
            if (sf) dv = is_unsigned ? (double)iv : (double)(int64_t)iv;
            else dv = is_unsigned ? (double)(uint32_t)iv : (double)(int32_t)iv;
            if (ftype == 0) {
                float fv = (float)dv;
                uint32_t u32 = 0;
                memcpy(&u32, &fv, 4);
                ns->__v[rd] = u32;
            } else {
                uint64_t u64 = 0;
                memcpy(&u64, &dv, 8);
                ns->__v[rd] = u64;
            }
            ss->__pc = next_pc;
            return true;
        }
        if (rmode == 3 && (opcode == 0 || opcode == 1)) {
            /* FCVTZS / FCVTZU */
            uint64_t bits_in = (uint64_t)ns->__v[rn];
            double dv = 0.0;
            if (ftype == 0) {
                float fv = 0.0f;
                uint32_t u32 = (uint32_t)bits_in;
                memcpy(&fv, &u32, 4);
                dv = (double)fv;
            } else {
                memcpy(&dv, &bits_in, 8);
            }
            uint64_t outv = 0;
            if (opcode == 0) {
                outv = sf ? (uint64_t)(int64_t)dv : (uint64_t)(uint32_t)(int32_t)dv;
            } else {
                outv = sf ? (uint64_t)dv : (uint64_t)(uint32_t)dv;
            }
            reg_write(ss, guest_x18, rd, outv, false);
            ss->__pc = next_pc;
            return true;
        }
    }

    return false;
}
