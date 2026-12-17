`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Module Name: gate_unit
// Description: The gated rotating memory. For each of the H = 128 channels j it updates one complex number (re, im) and writes a readout.
//////////////////////////////////////////////////////////////////////////////////

module gate_unit(
    input  logic        clk,
    input  logic        rst,
    input  logic        start,        // pulse for one clock to begin
    input  logic [11:0] z_base,       // u = z_base + j, v = z_base + H + j
    input  logic [11:0] drive_base,   // d_re = drive_base + j, d_im = drive_base + H + j
    input  logic [11:0] mem_base,     // old memory from last run: re = mem_base + j, im = mem_base + H + j
    input  logic [11:0] out_base,     // where the readout goes
    input  logic [11:0] par_base,     // params.mem: decay[0] the other 6 params from ROM are H apart and come next
    output logic        done,         // pulses for one clock when all 128 channels are done

    // the five signals that allow us to read and write from the ram.
    output logic [11:0]        vram_raddr,
    input  logic signed [31:0] vram_rdata,
    output logic [11:0]        vram_waddr,
    output logic signed [31:0] vram_wdata,
    output logic               vram_we
    );

    `include "rt5_constants.svh"

    // COME BACK TO THIS States
    typedef enum logic [3:0] {
        IDLE,
        LOAD_READ,   // addresses for read k go out this decides with variables we are reading
        LOAD_SAVE,   // data for read k has arrived now we save it
        PREP1,
        PREP2,
        NL_SEND,     // nonlin input n goes in
        NL_WAIT,     // nonlin is working
        NL_SAVE,     // nonlin output n is ready time to save it
        MIX,         // r_cos, r_sin, one_minus_r we multiply and mix in the r
        PROD,
        UPDATE,      // re', im' the new values!
        WRITE        // 4 writes for the values we are savings and the values we will use
    } state_t;

    state_t state = IDLE;

    logic [7:0] j;    // the index of the values we are loading!
    logic [2:0] k;    // which values to load from RAM and ROM
    logic [2:0] n;    // which nonlin oepration to call
    logic [1:0] w;    // used to set which value we are writing to RAM

    // The 13 loaded values from RAM and ROM
    logic signed [31:0] u, v, d_re, d_im, re, im;                  // from the RAM
    logic signed [31:0] decay, gate, theta, tgain, ru1, ru2, rc;   // from params.mem

    // The 5 results coming out of the nonlin modules and what we build from them
    logic signed [31:0] r, t, cs, sn, q;
    logic signed [31:0] r_cos, r_sin, one_minus_r;                 // these are the values that mix in and multiply by r
    logic signed [31:0] new_re, new_im;                            // saved in UPDATE the new values of r that get passed through and saved

    logic signed [31:0] gate_u_h, tgain_v_h, ru1_u_h, ru2_v_h;
    logic signed [31:0] arg_r, arg_q;
    logic signed [31:0] rc_re_h, rs_im_h, rs_re_h, rc_im_h, omr_dre_h, omr_dim_h;

    // signlas that allow us to get the paramsfrom  ROM same way as in layernorm.sv
    logic [11:0] p_addr;
    logic [31:0] p_data;

    rom #(.WIDTH(32), .DEPTH(PARAM_DEPTH), .ABITS(12), .INIT_FILE("params.mem")) PARAMS (
        .clk  (clk),
        .addr (p_addr),
        .data (p_data)
    );

    // op and x are inputs and y comes back 2 clocks later this in done through a multiplexer depending on the nonlin transformation.
    logic [2:0]         nl_op;
    logic signed [31:0] nl_x;
    logic signed [31:0] nl_y;
    
    // the onlin module that will be used in the code
    nonlin NL (
        .clk (clk),
        .op  (nl_op),
        .x   (nl_x),
        .y   (nl_y)
    );

    // ------------------------------------------------------------------------
    // The multiplier
    // They are combinational, so each output is ready in the same clock as its inputs.
    // ------------------------------------------------------------------------
    
    // Multipliers the nonlin inputs
    logic signed [31:0] gate_u, tgain_v, ru1_u, ru2_v;
    q_mul M_GATE_U  (.a(gate),  .b(u), .y(gate_u));     // this will fed into a nl_sin operation after having added decay[j] to eventually get r!
    q_mul M_TGAIN_V (.a(tgain), .b(v), .y(tgain_v));    // this will fed into a nl_tan operation to get t
    q_mul M_RU1_U   (.a(ru1),   .b(u), .y(ru1_u));      // this will be used to obtain q
    q_mul M_RU2_V   (.a(ru2),   .b(v), .y(ru2_v));      // this will also be sued to obtain q

    // For MIX
    // due to the operation for new_re only have 2 our of the 3 factors being multipled by r we choose to "mix in" r at this step and multiply
    // parts of those two factors (we multiply r into the cos and sin)
    logic signed [31:0] r_cs, r_sn;
    q_mul M_R_CS (.a(r), .b(cs), .y(r_cs));
    q_mul M_R_SN (.a(r), .b(sn), .y(r_sn));

    // For UPDATE
    logic signed [31:0] rc_re, rs_im, rs_re, rc_im, omr_dre, omr_dim;
    q_mul M_RC_RE   (.a(r_cos),       .b(re),   .y(rc_re));     // first factor for new_re
    q_mul M_RS_IM   (.a(r_sin),       .b(im),   .y(rs_im));     // negative of second factor for new_re
    q_mul M_RS_RE   (.a(r_sin),       .b(re),   .y(rs_re));     // first factor for new_im
    q_mul M_RC_IM   (.a(r_cos),       .b(im),   .y(rc_im));     // second factor for new_im
    q_mul M_OMR_DRE (.a(one_minus_r), .b(d_re), .y(omr_dre));   // third factor for new_re
    q_mul M_OMR_DIM (.a(one_minus_r), .b(d_im), .y(omr_dim));   // third factor for new_im

    // For WRITE (the readout)
    logic signed [31:0] q_re, q_im;
    q_mul M_Q_RE (.a(q), .b(new_re), .y(q_re));         // multiples the decay into the new_re to pass to next phase
    q_mul M_Q_IM (.a(q), .b(new_im), .y(q_im));         // multiplies the decay into the new_im to pass to next phase

    // Combinational: read addresses and the nonlin input
    always_comb begin
        // RAM read address for load k
        case (k)
            3'd0:    vram_raddr = z_base + j;            // u
            3'd1:    vram_raddr = z_base + H + j;        // v
            3'd2:    vram_raddr = drive_base + j;        // d_re
            3'd3:    vram_raddr = drive_base + H + j;    // d_im
            3'd4:    vram_raddr = mem_base + j;          // re
            default: vram_raddr = mem_base + H + j;      // im
        endcase

        // Param address for load k: the 7 params are stored as 7 blocks of H = 128 words,
        // so param k of channel j is at par_base + k*128 + j.
        p_addr = par_base + k * H + j;

        // nonlin input for call n
        case (n)
            3'd0: begin nl_op = NL_SIG;  nl_x = arg_r;                   end   // r = sig(gate_u + decay)
            3'd1: begin nl_op = NL_TANH; nl_x = tgain_v_h;               end   // t
            3'd2: begin nl_op = NL_COS;  nl_x = theta + (t >>> 1);       end   // cos(ph)
            3'd3: begin nl_op = NL_SIN;  nl_x = theta + (t >>> 1);       end   // sin(ph)
            default: begin nl_op = NL_2SIG; nl_x = arg_q;                end   // q
        endcase
    end

    // The state machine
    always_ff @(posedge clk) begin
        if (rst) begin
            state   <= IDLE;
            done    <= 1'b0;
            vram_we <= 1'b0;
        end
        else begin
            done    <= 1'b0;     // one-clock pulses
            vram_we <= 1'b0;

            case (state)

                IDLE: begin
                    if (start) begin
                        j     <= 8'd0;
                        k     <= 3'd0;
                        state <= LOAD_READ;
                    end
                end

                // LOAD: 7 x (RAM word + param)
                LOAD_READ: state <= LOAD_SAVE;
                
                // Use to load data in parrallel from RAM and ROM using the k index in the combinational section to load the values
                LOAD_SAVE: begin
                    case (k)
                        3'd0: begin u    <= vram_rdata; decay <= $signed(p_data); end
                        3'd1: begin v    <= vram_rdata; gate  <= $signed(p_data); end
                        3'd2: begin d_re <= vram_rdata; theta <= $signed(p_data); end
                        3'd3: begin d_im <= vram_rdata; tgain <= $signed(p_data); end
                        3'd4: begin re   <= vram_rdata; ru1   <= $signed(p_data); end
                        3'd5: begin im   <= vram_rdata; ru2   <= $signed(p_data); end
                        default:                         rc    <= $signed(p_data);
                    endcase
                    if (k == 3'd6) begin
                        state <= PREP1;
                    end
                    else begin
                        k     <= k + 1'b1;
                        state <= LOAD_READ;
                    end
                end

                // NONLIN: does the 5 nonlinear transformations we need to complete in series
                PREP1: begin
                    gate_u_h  <= gate_u;
                    tgain_v_h <= tgain_v;
                    ru1_u_h   <= ru1_u;
                    ru2_v_h   <= ru2_v;
                    state     <= PREP2;
                end

                PREP2: begin
                    arg_r <= gate_u_h + decay;
                    arg_q <= ru1_u_h + ru2_v_h + rc;
                    n     <= 3'd0;
                    state <= NL_SEND;
                end

                NL_SEND: state <= NL_WAIT;     // clock edge 1 -> nonlin's ROM takes the address
                NL_WAIT: state <= NL_SAVE;     // clock edge 2 -> nonlin registers y
                
                NL_SAVE: begin
                    case (n)
                        3'd0:    r  <= nl_y;
                        3'd1:    t  <= nl_y;
                        3'd2:    cs <= nl_y;
                        3'd3:    sn <= nl_y;
                        default: q  <= nl_y;
                    endcase
                    if (n == 3'd4)
                        state <= MIX;
                    else begin
                        n     <= n + 1'b1;
                        state <= NL_SEND;
                    end
                end

                MIX: begin
                    r_cos       <= r_cs; // r*cs has already been done since cs has been set multiple cycles ago and that operation in combinational
                    r_sin       <= r_sn; // same thing for r*sc, r_sn is basically an intermediate value
                    one_minus_r <= 32'sd65536 - r;       // 1.0 - r
                    state       <= PROD;
                end

                PROD: begin
                    rc_re_h   <= rc_re;
                    rs_im_h   <= rs_im;
                    rs_re_h   <= rs_re;
                    rc_im_h   <= rc_im;
                    omr_dre_h <= omr_dre;
                    omr_dim_h <= omr_dim;
                    state     <= UPDATE;
                end
                
                // Compute the new values
                UPDATE: begin
                    new_re <= rc_re_h - rs_im_h + omr_dre_h; // this turns into simple addition since all the multiplications are factored in
                    new_im <= rs_re_h + rc_im_h + omr_dim_h;
                    w      <= 2'd0;
                    state  <= WRITE;
                end

                // ---------------- WRITE: 4 words ----------------
                WRITE: begin
                    vram_we <= 1'b1;
                    case (w)
                        2'd0: begin vram_waddr <= mem_base + j;     vram_wdata <= new_re; end   // writes the m we will save to memory, held in RAM
                        2'd1: begin vram_waddr <= mem_base + H + j; vram_wdata <= new_im; end
                        2'd2: begin vram_waddr <= out_base + j;     vram_wdata <= q_re;   end   // writes the m with the q factor that we will use in the next phase
                        default: begin vram_waddr <= out_base + H + j; vram_wdata <= q_im; end
                    endcase

                    if (w == 2'd3) begin
                        if (j == H - 1) begin
                            done  <= 1'b1;               // last write lands on this same edge
                            state <= IDLE;
                        end
                        else begin
                            j     <= j + 1'b1;
                            k     <= 3'd0;
                            state <= LOAD_READ;
                        end
                    end
                    else
                        w <= w + 1'b1;
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule
