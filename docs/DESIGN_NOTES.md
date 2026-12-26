# Design Notes: Half-Precision FPU from first principles

These notes rebuild the whole design step by step, from the number format to the hardware, with worked binary examples. Every example below is also a test vector in `sim/vectors.hex`.

---

## 1. The binary16 format

```
 15  14       10  9                 0
+---+-----------+--------------------+
| s |  exponent |      fraction      |
+---+-----------+--------------------+
  1      5 bits        10 bits
```

- **Bias = 15.** The stored exponent `E` means 2^(E−15). A bias lets negative exponents be stored as unsigned numbers, so comparing two positive floats is the same as comparing them as integers.
- **Hidden bit.** A normal number is `1.f`. The leading 1 is not stored, which gives 11 bits of precision from a 10-bit field.

| E | f | Meaning | Value |
|---|---|---------|-------|
| 0 | 0 | zero | ±0 |
| 0 | ≠0 | subnormal | ±0.f × 2⁻¹⁴ |
| 1…30 | any | normal | ±1.f × 2^(E−15) |
| 31 | 0 | infinity | ±∞ |
| 31 | ≠0 | NaN | f[9]=1 quiet, f[9]=0 signaling |

Worked decodes:

| Hex | s | E | f | Value |
|-----|---|---|---|-------|
| `3C00` | 0 | 15 | 0 | 1.0 × 2⁰ = **1.0** |
| `C248` | 1 | 16 | `10 0100 1000` | −1.5703125 × 2¹ = **−3.140625** |
| `7BFF` | 0 | 30 | all ones | 1.9990234375 × 2¹⁵ = **65504** (largest finite) |
| `0400` | 0 | 1 | 0 | 2⁻¹⁴ ≈ 6.1e−5 (smallest normal) |
| `0001` | 0 | 0 | 1 | 2⁻¹⁰ × 2⁻¹⁴ = 2⁻²⁴ ≈ 6e−8 (smallest subnormal) |

**Why subnormals use 2⁻¹⁴ and not 2⁻¹⁵.** Exponent 0 and exponent 1 share the same scale; only the hidden bit changes (0 instead of 1). This makes the spacing between numbers continuous across the boundary ("gradual underflow"). In the RTL, `fp16_classify` therefore reports `exp_eff = 1` and `sig = {0, f}` for subnormals, and the rest of the datapath treats both kinds of number the same way.

---

## 2. Why rounding needs guard, round and sticky bits

The exact sum or product usually has more than 11 significant bits. IEEE 754 requires the result to be the exact answer **rounded once**. The default mode is *round to nearest, ties to even* (RNE):

- below half an ULP → round down
- above half an ULP → round up
- exactly half → choose the neighbour whose last bit is 0

To decide this you don't need all the discarded bits, only three facts:

| Bit | Meaning |
|-----|---------|
| **G** (guard) | first bit below the LSB: are we at or above half? |
| **R** (round) | second bit below the LSB (needed when normalization shifts left by 1) |
| **S** (sticky) | OR of every bit further down: is anything nonzero below? |

Decision (in `fp16_round_pack`): `round_up = G & (S | LSB)`.

**Example: 2048 + 3** (`6800 + 4200`). At 2048 the ULP is 2, so 2051 lies exactly between 2050 and 2052.

```
2048 = 1.0000000000 × 2^11
   3 = 1.1000000000 × 2^1   → shift right by 10 to align:
       0.0000000001|1 0 0     (G=1, R=0, S=0)
sum  = 1.0000000001|1 0 0     LSB=1, G=1, S=0 → tie, LSB odd → round up
     = 1.0000000010 × 2^11 = 2052    (result 6802, inexact)
```

---

## 3. Adder / subtractor (`fp16_addsub.v`)

Subtraction is addition with b's sign flipped: `a − b = a + (−b)`. One adder serves both opcodes.

**Step 1 – specials first.** Any NaN → quiet NaN (`7E00`), with *invalid* if it was a signaling NaN. `+∞ + −∞` → NaN, *invalid*. One infinity → that infinity.

**Step 2 – swap.** Make X the operand with the larger magnitude (compare bits [14:0] as integers). Now X − Y can never go negative, and the result's sign is X's sign.

**Step 3 – align.** Shift Y's significand right by `expX − expY` (0–29). The vector is 41 bits wide, so nothing falls off the end and the sticky bit is exact. Keep `{sig, G, R, S}` = 14 bits.

**Step 4 – add or subtract** the 14-bit values into 15 bits (bit 14 = carry-out).

**Step 5 – normalize.**
- carry-out set → shift right by 1, exponent + 1
- leading zeros (after subtraction) → shift left by the leading-zero count, but **never let the exponent go below 1**. If it would, shift less and the result is a subnormal.

**Step 6 – round and pack.**

**Example: 1.5 + 2.75** (`3E00 + 4180`)

```
X = 2.75 = 1.0110000000 × 2^1      (swap: 2.75 is larger)
Y = 1.5  = 1.1000000000 × 2^0  → shift 1 → 0.1100000000|0
sum      = 10.0010000000            carry-out
normalize: 1.0001000000 × 2^2 = 4.25   → 4440 (exact)
```

**Massive cancellation.** When the exponents differ by 0 or 1, subtraction can cancel many leading bits (`1.0 − 0.99951 = 2⁻¹¹`). In that case the shift was at most 1, so G holds the only shifted-out bit and the result is **exact**: no rounding is needed even after a large left shift. When the exponents differ by 2 or more, the result loses at most 1 leading bit, so G, R and S are always enough.

**Signed zero.** An exact zero sum is +0, except `(−0) + (−0) = −0`. So `x − x = +0`.

---

## 4. Multiplier (`fp16_mul.v`)

**Step 1 – specials.** NaN as in the adder. `∞ × 0` → NaN, *invalid*. `∞ × finite` → ∞. `0 × finite` → 0. The sign is always `sa XOR sb`.

**Step 2 – multiply** the 11-bit significands: the 22-bit product is exact.

**Step 3 – find the leading 1** (bit position `p`). For normal inputs `p` is 20 or 21. With a subnormal input the product can have many leading zeros.

**Step 4 – exponent.** With the leading 1 at bit `p`, the biased result exponent is `E = p + ea + eb − 35`. The RTL keeps everything unsigned: `e_sum = p + ea + eb`, and the result is tiny exactly when `e_sum < 36`.

**Step 5 – normalize or denormalize.** Shift the leading 1 to the top. If tiny, shift right by `36 − e_sum` more and use exponent 1 → subnormal result. A 62-bit vector keeps the sticky bit exact.

**Step 6 – round and pack.**

**Example: 2 × 3** (`4000 × 4200`)

```
sig_a = 1.0000000000 (1024), ea = 16
sig_b = 1.1000000000 (1536), eb = 16
prod  = 1536 × 1024 = 1.1 × 2^20  → p = 20
E     = 20 + 16 + 16 − 35 = 17  → 1.1 × 2^2 = 6   (result 4600)
```

**Example: subnormal × normal**, 2⁻²⁴ × 1024 (`0001 × 6400`)

```
sig_a = 0.0000000001 (1), ea = 1 (subnormal)
sig_b = 1.0000000000 (1024), eb = 25
prod  = 1024 → leading 1 at p = 10   (10 leading zeros to remove)
E     = 10 + 1 + 25 − 35 = 1   → 1.0 × 2^-14   (result 0400)
```

The original design only looked at product bits 21 and 20, so it got this case wrong.

---

## 5. Round and pack (`fp16_round_pack.v`)

1. `round_up = G & (S | LSB)`; add it to the 11-bit significand.
2. If rounding carries out (`1.11…1 + 1 = 10.00…0`), shift right by 1 and add 1 to the exponent.
3. If the exponent reaches 31 → **overflow**: result ±∞ (RNE always overflows to infinity).
4. If the hidden bit is 1 → normal; else → subnormal (exponent field 0). A subnormal that rounds up to `1.000…` becomes the smallest normal automatically.

---

## 6. Exception flags

| Flag | Raised when |
|------|-------------|
| invalid (NV) | signaling-NaN input, `∞ − ∞`, `∞ × 0`, reserved opcode |
| div_by_zero (DZ) | reserved for the divider (always 0 now) |
| overflow (OF) | rounded result too large (> 65504) → ±∞ |
| underflow (UF) | result below 2⁻¹⁴ before rounding **and** inexact |
| inexact (NX) | the result is not exactly the true value (G or S was 1, or overflow) |

Quiet NaN inputs propagate silently: they don't raise *invalid*.

---

## 7. How it was verified

- **Two golden models** (`model/fp16_ref.py`): exact rational arithmetic with a hand-written RNE routine, and float64 arithmetic with numpy's correctly-rounded float16 conversion. Float64 holds every binary16 sum and product exactly, so this reference rounds only once.
- **Exhaustive check.** Binary16 has only 2¹⁶ values, so every pair (2³² ≈ 4.3 billion) can be tested. A bit-exact Python mirror of the RTL (`model/rtl_mirror.py`) was compared with the reference for all pairs of add, sub and mul: 0 mismatches in results and flags. (Single precision would need 2⁶⁴ pairs, which is why FP32 units rely on random and directed testing plus formal methods.)
- **RTL testbench** (`tb/tb_fpu.v`): 120,114 vectors, self-checking, comparing result, flags, class and valid timing.

---

## 8. Design questions and answers

**Why three extra bits, not one?** G decides "below half or not", S separates "exactly half" from "above half". R is needed because subtraction can shift the result left by one place, which moves R into the guard position.

**Why is a subnormal result of add/sub always exact?** Both operands are multiples of 2⁻²⁴ (the smallest subnormal), so their sum is too. Any sum below 2⁻¹⁴ is therefore representable exactly, and add/sub never raises underflow.

**Why is `x − x` +0?** IEEE 754 says an exact zero sum is +0 in every rounding mode except round-toward-negative.

**What is the critical path?** In the multiplier: the 11×11 multiply, leading-one detection, the normalizing shifter, then the rounding increment. To raise the clock frequency, put a pipeline register after the multiply (and, in the adder, after alignment).

**Signaling vs quiet NaN?** A quiet NaN passes silently through operations. A signaling NaN raises *invalid* when it is used. The output is always a quiet NaN.

**Why does the multiplier need a 62-bit shift vector?** A tiny product can need a right shift of up to 34 places. 22 product bits plus 40 zero bits means no bit is lost, so the sticky bit is exact.
