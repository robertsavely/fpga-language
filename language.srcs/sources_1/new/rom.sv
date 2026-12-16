// rom.sv
// SHARED MODULE (given to everyone, do not change the ports).
//
// Synchronous-read ROM, initialised from a hex file with $readmemh.
// data is valid ONE clock after addr is applied (standard block-RAM behaviour).
// Vivado infers block RAM from this template.
//
// Instances used in the design:
//   weights.mem : WIDTH 4,  DEPTH WEIGHT_DEPTH, ABITS WA_BITS   (signed 4-bit weights)
//   params.mem  : WIDTH 32, DEPTH PARAM_DEPTH,  ABITS PA_BITS
//   tanh.mem    : WIDTH 32, DEPTH TANH_DEPTH,   ABITS 12
//   cos.mem     : WIDTH 32, DEPTH COS_DEPTH,    ABITS 12
//   gumbel.mem  : WIDTH 32, DEPTH GUMBEL_DEPTH, ABITS 10

module rom #(
    parameter int WIDTH     = 32,
    parameter int DEPTH     = 1024,
    parameter int ABITS     = 10,
    parameter     INIT_FILE = "tanh.mem"
) (
    input  logic             clk,
    input  logic [ABITS-1:0] addr,
    output logic [WIDTH-1:0] data
);

    logic [WIDTH-1:0] mem [0:DEPTH-1];

    initial begin
        $readmemh(INIT_FILE, mem);
    end

    always_ff @(posedge clk) begin
        data <= mem[addr];
    end

endmodule
