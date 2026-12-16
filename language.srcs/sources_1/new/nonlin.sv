`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Module Name: nonlin
// Description: Table-lookup nonlinearities for the RT5 language model.
//
//   op       y = f(x)                      how
//   NL_TANH  tanh(x)                       tanh table
//   NL_SIG   sigmoid(x)                    (1 + tanh(x/2)) / 2   (same tanh table)
//   NL_2SIG  2*sigmoid(x)                  1 + tanh(x/2)         (same tanh table)
//   NL_COS   cos(x), x = angle in turns    cos table
//   NL_SIN   sin(x), x = angle in turns    cos table, a quarter turn earlier
//
// All numbers are Q16.16: a 32-bit signed integer that equals (real value * 65536).
//   1.0 = 32'h0001_0000,  0.5 = 32'h0000_8000,  -1.0 = 32'hFFFF_0000
//
// Timing (the contract): fully pipelined. A new (op, x) may be applied every clock,
// and y holds the answer for the (op, x) applied exactly 2 clocks earlier.
//
//      clock edge:     1                     2
//   x, op  ---->  [ROM registers data]  ---->  [we register y]  ----> y
//                 [we register op_d   ]
//
// Acceptance test: tb/nonlin_tb.sv  ->  "PASS: nonlin (2553 checks)"
//////////////////////////////////////////////////////////////////////////////////

module nonlin(
    input  logic               clk,
    input  logic [2:0]         op,   // which function to use:
                                     // 0 -> NL_TANH, 1 -> NL_SIG, 2 -> NL_2SIG, 3 -> NL_COS, 4 -> NL_SIN
    input  logic signed [31:0] x,    // input value in Q16.16 (for COS/SIN: an angle in turns)

    output logic signed [31:0] y     // f(op, x) for the op and x applied 2 clocks ago
    );

    // `include pastes the contents of another file right here, as if we had typed it.
    // rt5_constants.svh only holds localparams (like the ones in user_motion.sv),
    // so after this line we can use names like NL_TANH, NL_SIN and TANH_SHIFT.
    `include "rt5_constants.svh"

    // ------------------------------------------------------------------------
    // Signals
    // ------------------------------------------------------------------------
    // Stage 0 (combinational): work out which table entry we need.
    logic signed [31:0] t_in;        // the input to the tanh table: x, or x/2 for the sigmoids
    logic signed [31:0] t_idx_wide;  // tanh table index before clamping (can be < 0 or > 4095)
    logic        [11:0] tanh_addr;   // tanh table index after clamping: 0..4095
    logic        [11:0] cos_addr;    // cos table index: 0..4095 (wraps around by itself)

    // Stage 1: the table outputs, plus op delayed by one clock so it lines up with them.
    logic        [31:0] tanh_data;   // tanh.mem[tanh_addr], one clock after the address
    logic        [31:0] cos_data;    // cos.mem[cos_addr],   one clock after the address
    logic        [2:0]  op_d;        // the op that belongs to tanh_data / cos_data

    // ------------------------------------------------------------------------
    // Stage 0: table addresses (combinational)
    // ------------------------------------------------------------------------
    always_comb begin
        // 1) The tanh table is shared by three functions.
        //    sigmoid(x)   = (1 + tanh(x/2)) / 2
        //    2*sigmoid(x) =  1 + tanh(x/2)
        //    so for the two sigmoids we look up tanh(x/2).
        //    >>> 1 is an arithmetic shift (keeps the sign), as in user_motion.sv:
        //    it divides a signed number by 2.
        if (op == NL_TANH)
            t_in = x;
        else
            t_in = x >>> 1;

        // The shift here changes the precision of t_in
        // Before it had 1/65536 granularity but after shifting it over by 8 it has 1/256 granulaity, 
        // which is what we want given the granuality of our tanh table.
        t_idx_wide = (t_in >>> TANH_SHIFT) + 32'sd2048;

        // If it is overflowing the values stored in the tanh table
        // it means that the value is futher form 0 than +- 8
        // this means its value is clamped to +- 1
        if (t_idx_wide < 0)
            tanh_addr = 12'd0;
        else if (t_idx_wide > 32'sd4095)
            tanh_addr = 12'd4095;
        else
            tanh_addr = t_idx_wide[11:0];

        // when it is a sin or cos operation the x vlaue is the amount of turns
        // we can ignore the whole integers since the values are periodiclly symetric around full turns
        // we then look at the amount of bits we need ot index the 4096 values of the cos table
        // which are x[15:4] 
        // for sin we delay the turn by a quater cycle which is equvalent ot indexing
        // a value that is a quater of the way back in the table hence the subtraction.
        if (op == NL_SIN)
            cos_addr = x[15:4] - 12'd1024;
        else
            cos_addr = x[15:4];
    end

    // The tanh and cos tables
    
    // AI assistnace was used in the forming of the memory in storage and the formatting of the table
    // This was not a technique covered in class but we still made an attempt to understand its structure.
    // This instnatiates memeory moduels that create easy ports of access or ust simpl
    // portsof access to the areas in memory that are holding the tanh and cos tables
    
    // this bascially is an organized way of indexing values in memory at specific clock cycles
    
    rom #(
        .WIDTH     (32),
        .DEPTH     (TANH_DEPTH),       // 4096
        .ABITS     (12),
        .INIT_FILE ("tanh.mem")
    ) TANH_ROM (
        .clk  (clk),
        .addr (tanh_addr),
        .data (tanh_data)
    );

    rom #(
        .WIDTH     (32),
        .DEPTH     (COS_DEPTH),        // 4096
        .ABITS     (12),
        .INIT_FILE ("cos.mem")
    ) COS_ROM (
        .clk  (clk),
        .addr (cos_addr),
        .data (cos_data)
    );

    // Output on clock edge
    always_ff @(posedge clk) begin
        op_d <= op; // save op as op_d so that we dont get the new updated value of op
        
        // simple case statemenet that sets the value of y based on the data recievied fomr the index
        // based on which operation we want to apply
        unique case (op_d)
            NL_TANH: y <= $signed(tanh_data);                               // tanh(x)
            NL_SIG:  y <= (32'sd65536 + $signed(tanh_data)) >>> 1;          // (1 + tanh(x/2)) / 2
            NL_2SIG: y <=  32'sd65536 + $signed(tanh_data);                 //  1 + tanh(x/2)
            NL_COS:  y <= $signed(cos_data);                                // cos(x)
            NL_SIN:  y <= $signed(cos_data);                                // cos(x - 1/4 turn) = sin(x)
            default: y <= 32'sd0;                                           // unused op codes 5..7
        endcase
    end

endmodule
