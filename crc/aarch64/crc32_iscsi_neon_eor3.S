#include "aarch64_label.h"

	.arch	armv8.2-a+crypto+crc+sha3

// Switch between the two 8-lane NEON compute schedules:
//   CRC32C_NEON_PMULL_EOR_FUSION = 1 : 4+4 batched PMULL2+EOR / PMULL+EOR fusion
//   CRC32C_NEON_PMULL_EOR_FUSION = 0 : compact per-lane PMULL2 -> PMULL -> EOR3
#ifndef CRC32C_NEON_PMULL_EOR_FUSION
#define CRC32C_NEON_PMULL_EOR_FUSION 1
#endif

// Allow overriding the exported symbol name so both variants can be linked
// into the same benchmark binary (e.g. -DCRC32C_NEON_FUNC_NAME=...).
#ifndef CRC32C_NEON_FUNC_NAME
#define CRC32C_NEON_FUNC_NAME crc32_iscsi_neon_eor3
#endif

#define CRC32C_CDECL_EXPAND(name)	cdecl(name)
#define CRC32C_FUNC_SYM			CRC32C_CDECL_EXPAND(CRC32C_NEON_FUNC_NAME)

// Combine an earlier lane with a later lane using the fold constants in v0.
// Note: requires \from != \to (true for all callers in Lneon_eor3_fold_eight).
#if CRC32C_NEON_PMULL_EOR_FUSION
.macro crc32c_fold_into from:req, to:req
	pmull2	v16.1q, \from\().2d, v0.2d
	eor	v16.16b, v16.16b, \to\().16b
	pmull	\to\().1q, \from\().1d, v0.1d
	eor	\to\().16b, \to\().16b, v16.16b
.endm
#else
.macro crc32c_fold_into from:req, to:req
	pmull2	v16.1q, \from\().2d, v0.2d
	pmull	\from\().1q, \from\().1d, v0.1d
	eor3	\to\().16b, \from\().16b, v16.16b, \to\().16b
.endm
#endif

	.text
	.p2align 4
	.global	CRC32C_FUNC_SYM
#ifndef __APPLE__
	.type	CRC32C_FUNC_SYM, %function
#endif
// uint32_t CRC32C_NEON_FUNC_NAME(const unsigned char *buf, int len, uint32_t crc)
CRC32C_FUNC_SYM:
	.cfi_startproc
	cmp	w1, #128
	b.lt	Lneon_eor3_short

	// Start with eight 16-byte lanes and inject the initial CRC into lane 0.
	ldr	q1, [x0]
	ldr	q2, [x0, #16]
	ldr	q4, [x0, #32]
	ldr	q3, [x0, #48]
	ldr	q19, [x0, #64]
	ldr	q18, [x0, #80]
	ldr	q17, [x0, #96]
	ldr	q7, [x0, #112]
	fmov	s16, w2
	eor	v1.16b, v1.16b, v16.16b
	add	x0, x0, #128
	sub	w1, w1, #128

#ifdef __APPLE__
	adrp	x3, Lneon_eor3_constants@PAGE
	add	x3, x3, Lneon_eor3_constants@PAGEOFF
#else
	adrp	x3, Lneon_eor3_constants
	add	x3, x3, :lo12:Lneon_eor3_constants
#endif

	cmp	w1, #128
	b.lo	Lneon_eor3_fold_eight
	ldr	q0, [x3]	// Fold one lane forward by 128 bytes.

	.p2align 3
Lneon_eor3_loop:
	// Preserve the baseline prefetch order and offsets verbatim.
	prfm	PLDL1STRM, [x0, #896]
	prfm	PLDL2STRM, [x0, #2288]
	prfm	PLDL1STRM, [x0, #784]
	prfm	PLDL2STRM, [x0, #2176]
	prfm	PLDL1STRM, [x0, #848]
	prfm	PLDL2STRM, [x0, #2240]
	prfm	PLDL1STRM, [x0, #832]
	prfm	PLDL2STRM, [x0, #2224]

	// Preserve the baseline 8x16-byte loads verbatim.
	ldr	q20, [x0]
	ldr	q21, [x0, #16]
	ldr	q22, [x0, #32]
	ldr	q23, [x0, #48]
	ldr	q24, [x0, #64]
	ldr	q25, [x0, #80]
	ldr	q26, [x0, #96]
	ldr	q27, [x0, #112]

#if CRC32C_NEON_PMULL_EOR_FUSION
	// Fused schedule (Apple Silicon PMULL/PMULL2 + EOR: "A, B, C ; A, A, D").
	// Batched 4+4 lanes to maximize 4-wide SIMD ILP and hide intra-lane RAW
	// latency without spilling callee-saved v8.

	// Group 1 (lanes 0..3): 4x fused (pmull2 + eor)
	pmull2	v16.1q, v1.2d, v0.2d
	eor	v16.16b, v16.16b, v20.16b
	pmull2	v6.1q, v2.2d, v0.2d
	eor	v6.16b, v6.16b, v21.16b
	pmull2	v5.1q, v4.2d, v0.2d
	eor	v5.16b, v5.16b, v22.16b
	pmull2	v28.1q, v3.2d, v0.2d
	eor	v28.16b, v28.16b, v23.16b

	// Group 1 (lanes 0..3): 4x fused (pmull + eor)
	pmull	v1.1q, v1.1d, v0.1d
	eor	v1.16b, v1.16b, v16.16b
	pmull	v2.1q, v2.1d, v0.1d
	eor	v2.16b, v2.16b, v6.16b
	pmull	v4.1q, v4.1d, v0.1d
	eor	v4.16b, v4.16b, v5.16b
	pmull	v3.1q, v3.1d, v0.1d
	eor	v3.16b, v3.16b, v28.16b

	// Group 2 (lanes 4..7): 4x fused (pmull2 + eor)
	pmull2	v29.1q, v19.2d, v0.2d
	eor	v29.16b, v29.16b, v24.16b
	pmull2	v30.1q, v18.2d, v0.2d
	eor	v30.16b, v30.16b, v25.16b
	pmull2	v31.1q, v17.2d, v0.2d
	eor	v31.16b, v31.16b, v26.16b
	pmull2	v16.1q, v7.2d, v0.2d
	eor	v16.16b, v16.16b, v27.16b

	// Group 2 (lanes 4..7): 4x fused (pmull + eor)
	pmull	v19.1q, v19.1d, v0.1d
	eor	v19.16b, v19.16b, v29.16b
	pmull	v18.1q, v18.1d, v0.1d
	eor	v18.16b, v18.16b, v30.16b
	pmull	v17.1q, v17.1d, v0.1d
	eor	v17.16b, v17.16b, v31.16b
	pmull	v7.1q, v7.1d, v0.1d
	eor	v7.16b, v7.16b, v16.16b
#else
	// Unfused EOR3 optimized schedule (compact per-lane PMULL2 -> PMULL -> EOR3,
	// modeled after SVE2 g1). Keeps live ranges short and avoids spilling v8.
	pmull2	v16.1q, v1.2d, v0.2d
	pmull	v1.1q, v1.1d, v0.1d
	eor3	v1.16b, v1.16b, v16.16b, v20.16b

	pmull2	v6.1q, v2.2d, v0.2d
	pmull	v2.1q, v2.1d, v0.1d
	eor3	v2.16b, v2.16b, v6.16b, v21.16b

	pmull2	v5.1q, v4.2d, v0.2d
	pmull	v4.1q, v4.1d, v0.1d
	eor3	v4.16b, v4.16b, v5.16b, v22.16b

	pmull2	v28.1q, v3.2d, v0.2d
	pmull	v3.1q, v3.1d, v0.1d
	eor3	v3.16b, v3.16b, v28.16b, v23.16b

	pmull2	v29.1q, v19.2d, v0.2d
	pmull	v19.1q, v19.1d, v0.1d
	eor3	v19.16b, v19.16b, v29.16b, v24.16b

	pmull2	v30.1q, v18.2d, v0.2d
	pmull	v18.1q, v18.1d, v0.1d
	eor3	v18.16b, v18.16b, v30.16b, v25.16b

	pmull2	v31.1q, v17.2d, v0.2d
	pmull	v17.1q, v17.1d, v0.1d
	eor3	v17.16b, v17.16b, v31.16b, v26.16b

	pmull2	v16.1q, v7.2d, v0.2d
	pmull	v7.1q, v7.1d, v0.1d
	eor3	v7.16b, v7.16b, v16.16b, v27.16b
#endif

	add	x0, x0, #128
	sub	w1, w1, #128
	cmp	w1, #128
	b.hs	Lneon_eor3_loop

Lneon_eor3_fold_eight:
	// Fold eight lanes into four, then two, then one.
	ldr	q0, [x3, #16]	// 64-byte distance.
	crc32c_fold_into v1, v19
	crc32c_fold_into v2, v18
	crc32c_fold_into v4, v17
	crc32c_fold_into v3, v7

	ldr	q0, [x3, #32]	// 32-byte distance.
	crc32c_fold_into v19, v17
	crc32c_fold_into v18, v7

	ldr	q0, [x3, #48]	// 16-byte distance.
	crc32c_fold_into v17, v7

	// Reduce the last 128 bits into a raw CRC32C state.
	mov	d17, v0.d[1]
	mov	d16, v7.d[1]
	pmull	v7.1q, v7.1d, v17.1d
	eor	v16.16b, v16.16b, v7.16b
	mov	s7, v16.s[0]
	ext	v16.16b, v16.16b, v16.16b, #4
	ldr	d17, [x3, #64]
	pmull	v7.1q, v7.1d, v17.1d
	eor	v16.16b, v16.16b, v7.16b

	// Barrett reduction with the reflected Castagnoli polynomial.
	ldp	d17, d0, [x3, #72]
	mov	s7, v16.s[0]
	pmull	v7.1q, v7.1d, v17.1d
	mov	s7, v7.s[0]
	pmull	v7.1q, v7.1d, v0.1d
	eor	v16.8b, v16.8b, v7.8b
	umov	w2, v16.s[1]
	cbnz	w1, Lneon_eor3_tail

Lneon_eor3_return_crc:
	mov	w0, w2
	ret

Lneon_eor3_short:
	cmp	w1, #0
	b.le	Lneon_eor3_return_crc
	uxtw	x1, w1
Lneon_eor3_tail:
	b	cdecl(crc32_iscsi_crc_ext)
	.cfi_endproc
#ifndef __APPLE__
	.size	CRC32C_FUNC_SYM, .-CRC32C_FUNC_SYM
#endif

ASM_DEF_RODATA
	.p2align 4
Lneon_eor3_constants:
	// The pairs list the low-half constant first.
	.quad	0x6992cea2, 0x0d3b6092	// 128 B, SVE2 p4.2
	.quad	0x740eef02, 0x9e4addf8	//  64 B, SVE2 p3.1
	.quad	0x3da6d0cb, 0xba4fc28e	//  32 B, SVE2 p2.0
	.quad	0xf20c0dfe, 0x493c7d27	//  16 B, SVE2 .LC0
	.quad	0xdd45aab8		// 128-to-64-bit reduction
	.quad	0xdea713f1, 0x105ec76f1	// Barrett constants

#ifndef __APPLE__
	.section .note.GNU-stack,"",@progbits
#endif
