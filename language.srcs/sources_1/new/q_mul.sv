`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Module Name: q_mul
// Description: Q16.16 fixed-point multiply.   y = (a * b) >>> 16
//
// Why the shift:
//   A real value v is stored as the integer v * 65536 (= v * 2^16).
//   Multiplying two stored integers gives
//       (a * 2^16) * (b * 2^16) = (a * b) * 2^32
//   which has one 2^16 too many. Shifting right by 16 removes it, leaving
//       (a * b) * 2^16          = a*b in Q16.16 again.
//
// In bits: the 64-bit product has 32 fraction bits. We keep bits [47:16]:
//       bit 63 ...... 48 | 47 .......... 16 | 15 ...... 0
//        (too big, drop) |  the Q16.16 answer | (too small, drop)
//   Taking [47:16] is the same as ">>> 16, then keep the low 32 bits".
//   Dropping the low 16 bits rounds DOWN (toward minus infinity), the same as Python's >>.
//
// Example: 1.5 * 2.0
//   a = 1.5 = 98304,  b = 2.0 = 131072
//   a * b   = 12,884,901,888 = 0x0000_0003_0000_0000
//   [47:16] = 0x0003_0000 = 196608 = 3.0          correct
//
// Combinational: y changes as soon as a or b changes (no clock).
// Vivado builds the 32 x 32 multiply out of DSP slices.
//////////////////////////////////////////////////////////////////////////////////

module q_mul(
    input  logic signed [31:0] a,   // Q16.16
    input  logic signed [31:0] b,   // Q16.16
    output logic signed [31:0] y    // a * b in Q16.16
    );

    logic signed [63:0] product;    // full product: 32 bits * 32 bits needs 64 bits

    always_comb begin
        // Both a and b are signed and product is 64 bits, so the multiply is a full
        // signed 64-bit multiply (negative numbers work).
        product = a * b;
        y       = product[47:16];
    end

endmodule
