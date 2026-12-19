`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Module Name: q_mul
// Description: Q16.16 fixed-point multiply.   y = (a * b) >>> 16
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
