// vram.sv
// SHARED MODULE (given to everyone, do not change the ports or the name 'mem').
//
// The vector scratch RAM: every vector and the recurrent memories live here.
// Simple dual-port: one read port and one write port, usable in the same clock.
//   read : rdata is valid ONE clock after raddr is applied
//   write: when we = 1, mem[waddr] <= wdata at the clock edge
// All words start at zero (the recurrent memories must start at zero).
// Testbenches read and preload the array directly as <instance>.mem[address].

module vram #(
    parameter int DEPTH = 3840,
    parameter int ABITS = 12
) (
    input  logic                    clk,
    input  logic [ABITS-1:0]        raddr,
    output logic signed [31:0]      rdata,
    input  logic [ABITS-1:0]        waddr,
    input  logic signed [31:0]      wdata,
    input  logic                    we
);

    logic signed [31:0] mem [0:DEPTH-1];

    initial begin
        for (int i = 0; i < DEPTH; i++)
            mem[i] = 32'sd0;
    end

    always_ff @(posedge clk) begin
        if (we)
            mem[waddr] <= wdata;
        rdata <= mem[raddr];
    end

endmodule
