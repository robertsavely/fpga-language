`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Module Name: nonlin
// Description: Table lookup for the 5 nonlinear functions the model needs, all in Q16.16.
//              tanh and the two sigmoids share the tanh table, cos and sin share the cos table.
//              A new op and x can go in every clock and the answer comes out 2 clocks later.
//////////////////////////////////////////////////////////////////////////////////

module nonlin(
    input  logic               clk,
    input  logic [2:0]         op,   // which function: 0 = tanh, 1 = sigmoid, 2 = 2*sigmoid, 3 = cos, 4 = sin
    input  logic signed [31:0] x,    // input in Q16.16 (for cos and sin it is an angle in turns)

    output logic signed [31:0] y     // the answer for the op and x from 2 clocks ago
    );

    `include "rt5_constants.svh"     // the shared localparams like NL_TANH and TANH_SHIFT

    // values used to find the table index
    logic signed [31:0] t_in;        // what goes into the tanh table: x, or x/2 for the sigmoids
    logic signed [31:0] t_idx_wide;  // tanh index before clamping (can be < 0 or > 4095)
    logic        [11:0] tanh_addr;   // tanh index after clamping: 0 - 4095
    logic        [11:0] cos_addr;    // cos index: 0 - 4095 (wraps around by itself)

    // the table outputs, these come one clock after the address
    logic        [31:0] tanh_data;   // tanh.mem[tanh_addr]
    logic        [31:0] cos_data;    // cos.mem[cos_addr]
    logic        [2:0]  op_d;        // op delayed one clock so it lines up with the table outputs

    // Combinational: the table addresses
    always_comb begin
        // the tanh table is shared by three functions
        // sigmoid(x) = (1 + tanh(x/2)) / 2 and 2*sigmoid(x) = 1 + tanh(x/2)
        // so for the two sigmoids we look up tanh(x/2), >>> 1 divides by 2 and keeps the sign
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
