// Picks the next byte from the 256 logits.
//   if temp is 0 , then greedy sampling
//   if temp is not 0, then assign score = logit + noise; where the greater the temp, the greater range of random noise
//   the reasson of gumbel distribution is for controlled randomness where higher original logits still have a higher probability of winning
module sampler (
    input  logic               clk,
    input  logic               rst,
    input  logic               start,
    input  logic [11:0]        logits_base, // starting memory address where the 256 logits are stored in VRAM
    input  logic signed [31:0] temp,        // controls how much randomness is introduced
    output logic [7:0]         byte_out,
    output logic               done,
    output logic [11:0]        vram_raddr,
    input  logic signed [31:0] vram_rdata,
    output logic [11:0]        vram_waddr,
    output logic signed [31:0] vram_wdata,
    output logic               vram_we
);

    `include "rt5_constants.svh"

    typedef enum logic [2:0] {
        IDLE,
        READ,       // address logit k; step the generator
        LOOKUP,     // logit k arrives; the new s addresses the Gumbel ROM
        GET_G,      // the Gumbel value arrives
        MUL,        // register temp * gumbel
        COMPARE,    // score = logit + noise; keep it if it is the best so far
        FINISH      // byte_out is final: pulse done
    } state_t;
    state_t state;

    logic [7:0]         k;
    logic [31:0]        s, s1, s2, s_next;      // xorshift32 state and its three steps
    logic [31:0]        gumbel_data;
    logic signed [31:0] logit, gumbel, scaled_noise, noise;
    logic signed [31:0] score, best;

    // one xorshift32 step
    always_comb begin
        s1     = s  ^ (s  << 13);
        s2     = s1 ^ (s1 >> 17);
        s_next = s2 ^ (s2 << 5);
    end

    rom #(
        .WIDTH     (32),
        .DEPTH     (GUMBEL_DEPTH),
        .ABITS     (GUMBEL_BITS),
        .INIT_FILE ("gumbel.mem")
    ) GROM (
        .clk  (clk),
        .addr (s[31:22]),
        .data (gumbel_data)
    );

    q_mul NOISE_MUL (
        .a (temp),
        .b (gumbel),
        .y (scaled_noise)
    );

    assign score      = logit + noise;
    assign vram_raddr = logits_base + 12'(k);
    assign done       = (state == FINISH);

    // the sampler never writes the VRAM
    assign vram_waddr = '0;
    assign vram_wdata = '0;
    assign vram_we    = 1'b0;

    always_ff @(posedge clk) begin
        if (rst) begin
            state    <= IDLE;
            s        <= RNG_SEED;
            k        <= '0;
            logit    <= '0;
            gumbel   <= '0;
            noise    <= '0;
            best     <= '0;
            byte_out <= '0;
        end
        else begin
            case (state)
                IDLE: begin
                    if (start) begin
                        k     <= '0;
                        state <= READ;
                    end
                end

                READ: begin
                    if (temp != 0)
                        s <= s_next;
                    state <= LOOKUP;
                end

                LOOKUP: begin
                    logit <= vram_rdata;
                    state <= GET_G;
                end

                GET_G: begin
                    gumbel <= gumbel_data;
                    state  <= MUL;
                end

                MUL: begin
                    noise <= scaled_noise;
                    state <= COMPARE;
                end

                COMPARE: begin
                    if (k == 0 || score > best) begin
                        best     <= score;
                        byte_out <= k;
                    end
                    if (k == 8'd255)
                        state <= FINISH;
                    else begin
                        k     <= k + 8'd1;
                        state <= READ;
                    end
                end

                FINISH: state <= IDLE;

                default: state <= IDLE;
            endcase
        end
    end

endmodule
