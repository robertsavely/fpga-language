// rt5_core.sv
// This file allows for nearly all of the wiring, between the sequencer, ROM and RAM. 
// Using MATVEC, LAYERNORM, GATE, VECTOR ALU, SAMPLER

module rt5_core (
    input  logic clk, input logic rst,
    // processing character (start, byte_in), picking the letter (sample)
    input  logic start, input logic sample, input logic [7:0] byte_in, 
    // How random the choice is (temp)
    input  logic signed [31:0] temp,
    // finished (done), letter that was picked (byte_out)
    output logic done, output logic [7:0] byte_out
);

    `include "rt5_constants.svh"

    logic [2:0] sel;            // which unit owns the RAM and the weight ROM right now

    //------------------------------------------------------------------
    // Wires between the sequencer and each unit
    //------------------------------------------------------------------
    // matvec
    logic               mv_start, mv_done;
    logic [18:0]        mv_w_base;
    logic [10:0]        mv_rows, mv_cols;
    logic [11:0]        mv_src, mv_dst;
    logic signed [31:0] mv_scale;
    // layernorm
    logic               ln_start, ln_done;
    logic [11:0]        ln_src, ln_dst, ln_gamma, ln_beta;
    // gate_unit
    logic               gu_start, gu_done;
    logic [11:0]        gu_z, gu_drive, gu_mem, gu_out, gu_par;
    // vec_alu
    logic               va_start, va_done;
    logic [1:0]         va_op;
    logic [11:0]        va_a, va_b, va_dst;
    logic [10:0]        va_len;
    logic [18:0]        va_w_base;
    logic signed [31:0] va_mult;
    // sampler
    logic               sp_start, sp_done;
    logic [11:0]        sp_logits;

    //------------------------------------------------------------------
    // Each unit's own RAM request wires (the multiplexer below picks one set)
    //------------------------------------------------------------------
    logic [11:0]        mv_raddr, ln_raddr, gu_raddr, va_raddr, sp_raddr;
    logic [11:0]        mv_waddr, ln_waddr, gu_waddr, va_waddr, sp_waddr;
    logic signed [31:0] mv_wdata, ln_wdata, gu_wdata, va_wdata, sp_wdata;
    logic               mv_we,    ln_we,    gu_we,    va_we,    sp_we;

    // The shared vector RAM
    logic [11:0]        vram_raddr, vram_waddr;
    logic signed [31:0] vram_rdata, vram_wdata;
    logic               vram_we;

    // The shared weight ROM (only matvec and vec_alu read it)
    logic [18:0]        mv_w_addr, va_w_addr, w_addr;
    logic signed [3:0]  w_data;

    //------------------------------------------------------------------
    // Multiplexer: connect the selected unit to the RAM
    //------------------------------------------------------------------
    always_comb begin
        // Defaults, used when sel is SEL_NONE: never write
        vram_raddr = '0;
        vram_waddr = '0;
        vram_wdata = '0;
        vram_we    = 1'b0;
        
// choosing which to wire to the RAM based off the turn that it is (Who uses the RAM)
        case (sel)
            SEL_MV: begin
                vram_raddr = mv_raddr; vram_waddr = mv_waddr; vram_wdata = mv_wdata; vram_we = mv_we;
            end
            SEL_LN: begin
                vram_raddr = ln_raddr; vram_waddr = ln_waddr; vram_wdata = ln_wdata; vram_we = ln_we;
            end
            SEL_GU: begin
                vram_raddr = gu_raddr; vram_waddr = gu_waddr; vram_wdata = gu_wdata; vram_we = gu_we;
            end
            SEL_VA: begin
                vram_raddr = va_raddr; vram_waddr = va_waddr; vram_wdata = va_wdata; vram_we = va_we;
            end
            SEL_SP: begin
                vram_raddr = sp_raddr; vram_waddr = sp_waddr; vram_wdata = sp_wdata; vram_we = sp_we;
            end
            default: ;          // keep the defaults
        endcase
    end

    // Weight ROM address: vec_alu when it is running, otherwise matvec
    assign w_addr = (sel == SEL_VA) ? va_w_addr : mv_w_addr;


    //------------------------------------------------------------------
    // Below is where all the placement and connections go
    // Shared memories
    //------------------------------------------------------------------
    rom #(.WIDTH(4), .DEPTH(WEIGHT_DEPTH), .ABITS(WA_BITS), .INIT_FILE("weights.mem")) WEIGHTS (
        .clk  (clk),
        .addr (w_addr),
        .data (w_data)
    );

    // core_tb looks inside this instance as DUT.VR.mem, so it must be named VR
    vram #(.DEPTH(VRAM_DEPTH), .ABITS(VA_BITS)) VR (
        .clk   (clk),
        .raddr (vram_raddr),
        .rdata (vram_rdata),
        .waddr (vram_waddr),
        .wdata (vram_wdata),
        .we    (vram_we)
    );

    //------------------------------------------------------------------
    // The conductor. Every wire above has the same name as its port, so .* connects them all.
    //------------------------------------------------------------------
    sequencer SEQ (.*);

    //------------------------------------------------------------------
    // The five compute units
    //------------------------------------------------------------------
    matvec MV (
        .clk        (clk),
        .rst        (rst),
        .start      (mv_start),
        .w_base     (mv_w_base),
        .rows       (mv_rows),
        .cols       (mv_cols),
        .src        (mv_src),
        .dst        (mv_dst),
        .scale      (mv_scale),
        .done       (mv_done),
        .w_addr     (mv_w_addr),
        .w_data     (w_data),
        .vram_raddr (mv_raddr),
        .vram_rdata (vram_rdata),
        .vram_waddr (mv_waddr),
        .vram_wdata (mv_wdata),
        .vram_we    (mv_we)
    );

    layernorm LN (
        .clk         (clk),
        .rst         (rst),
        .start       (ln_start),
        .src         (ln_src),
        .dst         (ln_dst),
        .gamma_base  (ln_gamma),
        .beta_base   (ln_beta),
        .done        (ln_done),
        .vram_raddr  (ln_raddr),
        .vram_rdata  (vram_rdata),
        .vram_waddr  (ln_waddr),
        .vram_wdata  (ln_wdata),
        .vram_we     (ln_we),
        .dbg_mean    (),        // debug outputs, only used by layernorm_tb
        .dbg_var     (),
        .dbg_std     (),
        .dbg_inv_std ()
    );

    gate_unit GU (
        .clk        (clk),
        .rst        (rst),
        .start      (gu_start),
        .z_base     (gu_z),
        .drive_base (gu_drive),
        .mem_base   (gu_mem),
        .out_base   (gu_out),
        .par_base   (gu_par),
        .done       (gu_done),
        .vram_raddr (gu_raddr),
        .vram_rdata (vram_rdata),
        .vram_waddr (gu_waddr),
        .vram_wdata (gu_wdata),
        .vram_we    (gu_we)
    );

    vec_alu VA (
        .clk        (clk),
        .rst        (rst),
        .start      (va_start),
        .op         (va_op),
        .a_base     (va_a),
        .b_base     (va_b),
        .dst        (va_dst),
        .len        (va_len),
        .w_base     (va_w_base),
        .mult       (va_mult),
        .done       (va_done),
        .w_addr     (va_w_addr),
        .w_data     (w_data),
        .vram_raddr (va_raddr),
        .vram_rdata (vram_rdata),
        .vram_waddr (va_waddr),
        .vram_wdata (va_wdata),
        .vram_we    (va_we)
    );

    sampler SP (
        .clk         (clk),
        .rst         (rst),
        .start       (sp_start),
        .logits_base (sp_logits),
        .temp        (temp),
        .byte_out    (byte_out),
        .done        (sp_done),
        .vram_raddr  (sp_raddr),
        .vram_rdata  (vram_rdata),
        .vram_waddr  (sp_waddr),
        .vram_wdata  (sp_wdata),
        .vram_we     (sp_we)
    );

endmodule
