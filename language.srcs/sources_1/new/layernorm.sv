`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Module Name: layernorm
// Description: LayerNorm over the N = 256 words of one VRAM slot.
//////////////////////////////////////////////////////////////////////////////////

module layernorm(
    input  logic        clk,
    input  logic        rst,
    input  logic        start,        // pulse for one clock to begin
    input  logic [11:0] src,          // VRAM address of x[0]
    input  logic [11:0] dst,          // VRAM address to write out[0] (may equal src)
    input  logic [11:0] gamma_base,   // params.mem address of gamma[0]
    input  logic [11:0] beta_base,    // params.mem address of beta[0]
    output logic        done,         // pulses for one clock when finished

    // the five VRAM signals (same in every unit)
    output logic [11:0]        vram_raddr,   // read address
    input  logic signed [31:0] vram_rdata,   // data at vram_raddr, one clock later
    output logic [11:0]        vram_waddr,   // write address
    output logic signed [31:0] vram_wdata,   // write data
    output logic               vram_we       // 1 = write vram_wdata to vram_waddr at this clock edge
    );

    `include "rt5_constants.svh"

    // States: one enum
    typedef enum logic [4:0] {
        IDLE,
        P1_READ,     // pass 1: address x[j]
        P1_ADD,      //         sum += x[j]
        MEAN,        //         mean = sum / 256
        P2_READ,     // pass 2: address x[j]
        P2_DIFF,
        P2_SQ,
        P2_ADD,      //         var_acc += (x[j] - mean)^2
        VAR,         //         var = var_acc / 256 + 1
        SQRT_START,  // start isqrt
        SQRT_WAIT,   // wait for isqrt done, then start udiv
        DIV_WAIT,    // wait for udiv done
        P3_READ,     // pass 3: address x[j] and gamma[j]
        P3_GAMMA,    //         x[j] and gamma[j] arrive, save both and address beta[j]
        P3_NORM,
        P3_SCALE,
        P3_WRITE     //         beta[j] arrives then write out[j]
    } state_t;

    state_t state = IDLE;

    // Registers
    logic [8:0]         j;          // element counter 0 - 255 (9 bits so j + 1 never wraps early)
    logic signed [47:0] sum;        // pass 1 total. 256 words of 32 bits need up to 40 bits, 48 is very safe
    logic signed [31:0] mean;
    logic signed [47:0] var_acc;    // pass 2 total
    logic [47:0]        var_q;      // var in Q16.16
    logic signed [31:0] diff_hold;
    logic signed [63:0] sq_hold;
    logic signed [31:0] gamma_hold; // gamma[j] saved in P3_GAMMA, used in P3_WRITE
    logic signed [31:0] normed_hold;
    logic signed [31:0] scaled_hold;

    // values used to access ROM
    logic [11:0] p_addr;
    logic [31:0] p_data;            // result params.mem[p_addr]that comes one clock later
    
    // memory access for p_data which is as gamma[j] and beta[j] since addresses are reconfigurable
    rom #(.WIDTH(32), .DEPTH(PARAM_DEPTH), .ABITS(12), .INIT_FILE("params.mem")) PARAMS (
        .clk  (clk),
        .addr (p_addr),
        .data (p_data)
    );

    // vlaues used to interact with our isqrt and udiv modules
    // there is the signal value which is used in the FSM to start the operations
    // there is the done signals which tells the FSM to move on
    // and there is the stf and inv_q which hold the results
    logic        sq_start, sq_done;
    logic [31:0] std;               // isqrt result
    logic        dv_start, dv_done;
    logic [32:0] inv_q;             // udiv result

    isqrt SQ (
        .clk      (clk),
        .rst      (rst),
        .start    (sq_start),
        .radicand ({var_q, 16'b0}),   // var << 16: 48 bits + 16 zeros = 64 bits
        .root     (std),
        .done     (sq_done)
    );

    udiv DV (
        .clk      (clk),
        .rst      (rst),
        .start    (dv_start),
        .dividend (33'h1_0000_0000),  // 2^32
        .divisor  (std),              // isqrt's output
        .quotient (inv_q),
        .done     (dv_done)
    );
    
    // signals used for the combinational math which end up being used in the FSM states
    logic signed [63:0] sq;         // pass 2: (x[j] - mean)^2, full 64-bit product
    logic signed [31:0] inv_std;    // inv_std as a signed number so the multiply below is signed
    logic signed [31:0] normed;     // outputs from the mul1 -> mul(diff3, inv_std)
    logic signed [31:0] scaled;     // outputs from the mul2 -> mul(normed, gamma[j])

    // Pass 3's two multiplies use the q_mul module
    // Both are combinational meaning the scaled value is ready in the same clock as x_hold and gamma_hold
    q_mul MUL1 (
        .a (diff_hold),
        .b (inv_std),
        .y (normed)
    );

    q_mul MUL2 (
        .a (normed_hold),
        .b (gamma_hold),
        .y (scaled)
    );

    always_comb begin
        // VRAM read address is an output and is indexing the word j in the memory
        // P1_READ, P2_READ and P3_READ rely on this and a clock cycle is used for these read states
        // so that the value can be updated
        vram_raddr = src + j;

        // this is where the address indexing the value for p_data is set
        // this is gamma[j] in P3_READ, beta[j] in P3_GAMMA
        if (state == P3_GAMMA || state == P3_NORM || state == P3_SCALE)
            p_addr = beta_base + j;
        else
            p_addr = gamma_base + j;

        // used in P2_ADD where vram_rdata = x[j]
        // this is just used to find the variance in the next state
        sq = diff_hold * diff_hold;

        // used in P3_WRITE these are the inputs to the two q_mul copies.
        // these are used combinational logic in the multipliers as inputs.
        inv_std = $signed(inv_q[31:0]);
    end

    // The state machine
    always_ff @(posedge clk) begin
        if (rst) begin
            state    <= IDLE;
            done     <= 1'b0;
            vram_we  <= 1'b0;
            sq_start <= 1'b0;
            dv_start <= 1'b0;
        end
        else begin
            // One-clock pulses: cleared every clock, set only where needed below.
            done     <= 1'b0;
            vram_we  <= 1'b0;
            sq_start <= 1'b0;
            dv_start <= 1'b0;

            case (state)

                IDLE: begin
                    if (start) begin
                        j       <= 9'd0;
                        sum     <= 48'sd0;
                        var_acc <= 48'sd0;
                        state   <= P1_READ;
                    end
                end

                // pass 1: sum
                P1_READ: state <= P1_ADD;           // address src + j is going out (always_comb) snipe x[j+1]

                P1_ADD: begin
                    sum <= sum + vram_rdata;         // vram_rdata = x[j] and j increments on every clock cycle
                    if (j == N - 1)
                        state <= MEAN;
                    else begin
                        j     <= j + 1'b1;
                        state <= P1_READ;
                    end
                end

                MEAN: begin
                    mean  <= sum >>> 8; // there are 256 values being added into the sum so a right shift by 8 avergaes them
                    j     <= 9'd0; // reset j to 0 to restart indexing for VAR additions
                    state <= P2_READ;
                end

                // pass 2: variance
                P2_READ: state <= P2_DIFF;

                P2_DIFF: begin
                    diff_hold <= vram_rdata - mean;
                    state     <= P2_SQ;
                end

                P2_SQ: begin
                    sq_hold <= sq;
                    state   <= P2_ADD;
                end

                P2_ADD: begin
                    // sq has 32 fraction bits (Q16.16 times Q16.16); >>> 16 brings it back to Q16.16
                    var_acc <= var_acc + (sq_hold >>> 16);
                    if (j == N - 1)
                        state <= VAR;
                    else begin
                        j     <= j + 1'b1;
                        state <= P2_READ;
                    end
                end

                VAR: begin
                    // taking bits [47:8] is equivalent to a right shift by 8
                    var_q <= var_acc[47:8] + 48'd1;
                    state <= SQRT_START;
                end

                // std and 1/std
                SQRT_START: begin
                    sq_start <= 1'b1;               // signal isqrt to read radicand as {var_q, 16'b0} now
                    state    <= SQRT_WAIT;
                end

                SQRT_WAIT: begin
                    if (sq_done) begin
                        dv_start <= 1'b1;           // std is ready signal udiv computes 2^32 / std
                        state    <= DIV_WAIT;
                    end
                end

                DIV_WAIT: begin
                    if (dv_done) begin
                        j     <= 9'd0;
                        state <= P3_READ;
                    end
                end

                // pass 3: normalise, scale, shift
                P3_READ: state <= P3_GAMMA;         // addresses src + j and gamma_base + j go out

                P3_GAMMA: begin
                    diff_hold  <= vram_rdata - mean; // x[j]
                    gamma_hold <= $signed(p_data);   // gamma[j]
                    state      <= P3_NORM;           // meanwhile always_comb sends beta_base + j
                end

                P3_NORM: begin
                    normed_hold <= normed;
                    state       <= P3_SCALE;
                end

                P3_SCALE: begin
                    scaled_hold <= scaled;
                    state       <= P3_WRITE;
                end

                P3_WRITE: begin
                    // p_data is now beta[j] given the if statement at line 135
                    vram_waddr <= dst + j;
                    vram_wdata <= scaled_hold + $signed(p_data);
                    vram_we    <= 1'b1;
                    if (j == N - 1) begin
                        done  <= 1'b1;              // the last write lands on this same clock edge
                        state <= IDLE;
                    end
                    else begin
                        j     <= j + 1'b1;
                        state <= P3_READ;
                    end
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule