// Four operations
//   OP_EMBED : converts character to numerical representation for nn to process
    // retrives 4 bit embedding weight from ROM, multiplies by scaling multiplier
    // then stores resulting 32 bit value in VRAM
//   OP_ADD   : add two vectors together
//   OP_TANH  : nonlinear activation allowing nn to learn  complicated relationships between inputs
    // applies hyperbolic tangent function to every element
//   OP_MOD   : allows one vector to control the strength of another vector, deciding which information should have more or less influence
    // takes vector B and applies tanh and multiplies with result A
    // then adds the original A back to the result

// The VRAM has one read port, so a[j] and b[j] are read one after the other.
// Both are read before dst[j] is written, so dst may equal a_base or b_base.
// Needs nonlin.sv (Robert): tanh, latency exactly 2 clocks.

module vec_alu (
    input  logic               clk,
    input  logic               rst,
    input  logic               start,
    input  logic [1:0]         op,
    input  logic [11:0]        a_base,
    input  logic [11:0]        b_base,
    input  logic [11:0]        dst,
    input  logic [10:0]        len,
    input  logic [18:0]        w_base,
    input  logic signed [31:0] mult,
    output logic               done,
    output logic [18:0]        w_addr,
    input  logic signed [3:0]  w_data,
    output logic [11:0]        vram_raddr,
    input  logic signed [31:0] vram_rdata,
    output logic [11:0]        vram_waddr,
    output logic signed [31:0] vram_wdata,
    output logic               vram_we
);

    `include "rt5_constants.svh"

    typedef enum logic [2:0] {
        IDLE,
        READ_A,     // address a[j] and the weight
        READ_B,     // a[j] and the weight arrive; address b[j]
        GET_B,      // b[j] arrives
        NL_WAIT1,   // TANH, MOD only: x is applied to nonlin
        NL_WAIT2,   //                 second clock of nonlin
        MUL,        //                 tanh is ready: register it and a * tanh
        WRITE
    } state_t;
    state_t state;

    logic [10:0]        j;
    logic signed [31:0] a_val, b_val;
    logic signed [3:0]  w_val;
    logic signed [31:0] nl_x, nl_y;         // nonlin input and output
    logic signed [31:0] a_times_tanh;
    logic signed [31:0] tanh_val, mod_val;  // registered tanh and mul(a, tanh)

    logic last;
    assign last = (j == len - 11'd1);

    // MOD takes the tanh of b, TANH takes the tanh of a
    assign nl_x = (op == OP_MOD) ? b_val : a_val;

    nonlin NL (
        .clk (clk),
        .op  (NL_TANH),
        .x   (nl_x),
        .y   (nl_y)
    );

    q_mul MOD_MUL (
        .a (a_val),
        .b (nl_y),
        .y (a_times_tanh)
    );

    assign w_addr     = w_base + 19'(j);
    assign vram_raddr = (state == READ_B) ? b_base + 12'(j) : a_base + 12'(j);

    assign vram_waddr = dst + 12'(j);
    assign vram_we    = (state == WRITE);
    assign done       = (state == WRITE) && last;

    always_comb begin
        case (op)
            OP_EMBED: vram_wdata = w_val * mult;
            OP_ADD:   vram_wdata = a_val + b_val;
            OP_TANH:  vram_wdata = tanh_val;
            default:  vram_wdata = a_val + mod_val;     // OP_MOD
        endcase
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            state    <= IDLE;
            j        <= '0;
            a_val    <= '0;
            b_val    <= '0;
            w_val    <= '0;
            tanh_val <= '0;
            mod_val  <= '0;
        end
        else begin
            case (state)
                IDLE: begin
                    if (start) begin
                        j     <= '0;
                        state <= READ_A;
                    end
                end

                READ_A: state <= READ_B;

                READ_B: begin
                    a_val <= vram_rdata;
                    w_val <= w_data;
                    state <= GET_B;
                end

                GET_B: begin
                    b_val <= vram_rdata;
                    if (op == OP_TANH || op == OP_MOD)
                        state <= NL_WAIT1;
                    else
                        state <= WRITE;
                end

                NL_WAIT1: state <= NL_WAIT2;

                NL_WAIT2: state <= MUL;

                MUL: begin
                    tanh_val <= nl_y;
                    mod_val  <= a_times_tanh;
                    state    <= WRITE;
                end

                WRITE: begin
                    if (last)
                        state <= IDLE;
                    else begin
                        j     <= j + 11'd1;
                        state <= READ_A;
                    end
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule
