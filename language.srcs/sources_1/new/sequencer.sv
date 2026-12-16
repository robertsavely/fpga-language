// sequencer.sv
//
//   start  -> steps 0 to 19 (the forward pass on byte_in), then one done pulse
//   sample -> step 20 only (the sampler), then one done pulse
//
// Using an FSM between IDLE ISSUE WAIT, it does steps from 0 to 19 each time to get the output then 20 when it is ready to write
// For each letter, the sequencer goes through steps 0 to 19, and when it is time to write
// step 20 picks the output letter

module sequencer (
    input  logic clk, input logic rst,
    // process the character (byte_in) or pick the next letter (sample)
    input  logic start, input logic [7:0] byte_in,   // run the forward pass on byte_in
    input  logic sample,                              // run the sampler only
    output logic done,                                // one pulse when the command finishes
    output logic [2:0] sel,                           // which unit owns the buses
    // matvec
    output logic mv_start, output logic [18:0] mv_w_base, output logic [10:0] mv_rows, output logic [10:0] mv_cols,
    output logic [11:0] mv_src, output logic [11:0] mv_dst, output logic signed [31:0] mv_scale, input logic mv_done,
    // layernorm
    output logic ln_start, output logic [11:0] ln_src, output logic [11:0] ln_dst,
    output logic [11:0] ln_gamma, output logic [11:0] ln_beta, input logic ln_done,
    // gate_unit
    output logic gu_start, output logic [11:0] gu_z, output logic [11:0] gu_drive,
    output logic [11:0] gu_mem, output logic [11:0] gu_out, output logic [11:0] gu_par, input logic gu_done,
    // vec_alu
    output logic va_start, output logic [1:0] va_op, output logic [11:0] va_a, output logic [11:0] va_b,
    output logic [11:0] va_dst, output logic [10:0] va_len, output logic [18:0] va_w_base,
    output logic signed [31:0] va_mult, input logic va_done,
    // sampler
    output logic sp_start, output logic [11:0] sp_logits, input logic sp_done
);

    `include "rt5_constants.svh"

    localparam logic [4:0] LAST_FORWARD_STEP = 5'd19;
    localparam logic [4:0] SAMPLE_STEP       = 5'd20;

    typedef enum logic [1:0] {
        IDLE, ISSUE, WAIT
    } state_t;

    state_t present_state, next_state; // Remembers IDLE, ISSUE or WAIT

    logic [4:0] step;           // which case we are on between 0 to 20
    logic [7:0] byte_reg;       // byte_in, captured on start, saving a copy of the letter
    logic [2:0] unit;           // which unit the current step uses (a SEL_ code)
    logic       unit_done;      // done from that unit
    logic       last_step;      // the current step is the last one of the command

    assign last_step = (step == LAST_FORWARD_STEP) || (step == SAMPLE_STEP);

    //------------------------------------------------------------------
    // Registers
    //------------------------------------------------------------------
    always_ff @(posedge clk) begin
        if (rst) begin
            present_state <= IDLE;
            step          <= '0;
            byte_reg      <= '0;
            done          <= 1'b0;
        end
        else begin
            present_state <= next_state;
            done          <= 1'b0;              // default: done is low unless set below

            if (present_state == IDLE) begin
                if (start) begin
                    byte_reg <= byte_in;        // byte_in is only valid in this cycle
                    step     <= '0;
                end
                else if (sample)
                    step <= SAMPLE_STEP;
            end
            else if (present_state == WAIT && unit_done) begin
                if (last_step)
                    done <= 1'b1;           // ALL finished
                else
                    step <= step + 1'b1;    // GO to the next instruction 
            end
        end
    end

    //------------------------------------------------------------------
    // Next state
    //------------------------------------------------------------------
    always_comb begin
        next_state = present_state;

        case (present_state)

            IDLE:
                if (start || sample) next_state = ISSUE;

            ISSUE:                              // the start pulse lasts exactly this one clock
                next_state = WAIT;

            WAIT:
                if (unit_done) begin
                    if (last_step) next_state = IDLE;
                    else           next_state = ISSUE;
                end

            default:
                next_state = IDLE;

        endcase
    end

    //------------------------------------------------------------------
    // Start pulses, bus owner, and which done to listen to (Basically choosing which unit to talk to)
    //------------------------------------------------------------------
    assign mv_start = (present_state == ISSUE) && (unit == SEL_MV);
    assign ln_start = (present_state == ISSUE) && (unit == SEL_LN);
    assign gu_start = (present_state == ISSUE) && (unit == SEL_GU);
    assign va_start = (present_state == ISSUE) && (unit == SEL_VA);
    assign sp_start = (present_state == ISSUE) && (unit == SEL_SP);

    assign sel = (present_state == IDLE) ? SEL_NONE : unit;

    always_comb begin
        case (unit)
            SEL_MV:  unit_done = mv_done;
            SEL_LN:  unit_done = ln_done;
            SEL_GU:  unit_done = gu_done;
            SEL_VA:  unit_done = va_done;
            SEL_SP:  unit_done = sp_done;
            default: unit_done = 1'b0;
        endcase
    end

    //------------------------------------------------------------------
    // The schedule: one case per row of CONTRACT.md section 5 
    // Basically the list of steps for each step done for every single one.
    //------------------------------------------------------------------
    always_comb begin
        // Defaults: anything a step does not use is 0 (this also avoids latches)
        unit = SEL_NONE;
        mv_w_base = '0; mv_rows = '0; mv_cols = '0; mv_src = '0; mv_dst = '0; mv_scale = '0;
        ln_src = '0; ln_dst = '0; ln_gamma = '0; ln_beta = '0;
        gu_z = '0; gu_drive = '0; gu_mem = '0; gu_out = '0; gu_par = '0;
        va_op = OP_EMBED; va_a = '0; va_b = '0; va_dst = '0; va_len = '0; va_w_base = '0; va_mult = '0;
        sp_logits = '0;

        case (step)

            // x = row 'byte' of E.  {byte_reg, 8'b0} is byte * 256, the start of that row.
            5'd0: begin
                unit = SEL_VA; va_op = OP_EMBED; va_dst = S_X; va_len = N;
                va_w_base = W_E_BASE + {byte_reg, 8'b0}; va_mult = E_SCALE;
            end

            // c = row 'byte' of CODE
            5'd1: begin
                unit = SEL_VA; va_op = OP_EMBED; va_dst = S_C; va_len = N;
                va_w_base = W_CODE_BASE + {byte_reg, 8'b0}; va_mult = CODE_MULT;
            end

            // z1 = LN_a(x)
            5'd2: begin
                unit = SEL_LN; ln_src = S_X; ln_dst = S_Z1;
                ln_gamma = P_A_NORM_W_BASE; ln_beta = P_A_NORM_B_BASE;
            end

            // layer A memory: s
            5'd3: begin
                unit = SEL_GU; gu_z = S_Z1; gu_drive = S_C; gu_mem = S_MA; gu_out = S_S;
                gu_par = P_A_DECAY_BASE;
            end

            // p = V * s
            5'd4: begin
                unit = SEL_MV; mv_w_base = W_V_BASE; mv_rows = RK; mv_cols = N;
                mv_src = S_S; mv_dst = S_P; mv_scale = V_SCALE;
            end

            // h = A * p
            5'd5: begin
                unit = SEL_MV; mv_w_base = W_A_BASE; mv_rows = N; mv_cols = RK;
                mv_src = S_P; mv_dst = S_H; mv_scale = A_SCALE;
            end

            // h = x + h
            5'd6: begin
                unit = SEL_VA; va_op = OP_ADD; va_a = S_X; va_b = S_H; va_dst = S_H; va_len = N;
            end

            // z = LN_b(h)
            5'd7: begin
                unit = SEL_LN; ln_src = S_H; ln_dst = S_Z;
                ln_gamma = P_B_NORM_W_BASE; ln_beta = P_B_NORM_B_BASE;
            end

            // w = V * z1
            5'd8: begin
                unit = SEL_MV; mv_w_base = W_V_BASE; mv_rows = RK; mv_cols = N;
                mv_src = S_Z1; mv_dst = S_W; mv_scale = V_SCALE;
            end

            // w = p + p * tanh(w)
            5'd9: begin
                unit = SEL_VA; va_op = OP_MOD; va_a = S_P; va_b = S_W; va_dst = S_W; va_len = RK;
            end

            // pre = D * w
            5'd10: begin
                unit = SEL_MV; mv_w_base = W_D_BASE; mv_rows = N; mv_cols = RK;
                mv_src = S_W; mv_dst = S_PRE; mv_scale = D_SCALE;
            end

            // pre = x + pre
            5'd11: begin
                unit = SEL_VA; va_op = OP_ADD; va_a = S_X; va_b = S_PRE; va_dst = S_PRE; va_len = N;
            end

            // pre = LN_d(pre)
            5'd12: begin
                unit = SEL_LN; ln_src = S_PRE; ln_dst = S_PRE;
                ln_gamma = P_NORMD_W_BASE; ln_beta = P_NORMD_B_BASE;
            end

            // pre = tanh(pre), the drive of layer B
            5'd13: begin
                unit = SEL_VA; va_op = OP_TANH; va_a = S_PRE; va_dst = S_PRE; va_len = N;
            end

            // layer B memory: y
            5'd14: begin
                unit = SEL_GU; gu_z = S_Z; gu_drive = S_PRE; gu_mem = S_MB; gu_out = S_Y;
                gu_par = P_B_DECAY_BASE;
            end

            // ry = R * y
            5'd15: begin
                unit = SEL_MV; mv_w_base = W_R_BASE; mv_rows = LK; mv_cols = N;
                mv_src = S_Y; mv_dst = S_RY; mv_scale = R_SCALE;
            end

            // f = L * ry
            5'd16: begin
                unit = SEL_MV; mv_w_base = W_L_BASE; mv_rows = N; mv_cols = LK;
                mv_src = S_RY; mv_dst = S_F; mv_scale = L_SCALE;
            end

            // f = h + f
            5'd17: begin
                unit = SEL_VA; va_op = OP_ADD; va_a = S_H; va_b = S_F; va_dst = S_F; va_len = N;
            end

            // f = LN_f(f)
            5'd18: begin
                unit = SEL_LN; ln_src = S_F; ln_dst = S_F;
                ln_gamma = P_NORMF_W_BASE; ln_beta = P_NORMF_B_BASE;
            end

            // logits = E * f: one score for each of the 256 possible next bytes
            5'd19: begin
                unit = SEL_MV; mv_w_base = W_E_BASE; mv_rows = VOCAB; mv_cols = N;
                mv_src = S_F; mv_dst = S_LOGITS; mv_scale = E_SCALE;
            end

            // the 'sample' command: pick the next byte from the scores
            SAMPLE_STEP: begin
                unit = SEL_SP; sp_logits = S_LOGITS;
            end

            default: unit = SEL_NONE;

        endcase
    end

endmodule
