`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Module Name: udiv
// Description: Unsigned integer division, one quotient bit per clock.
//////////////////////////////////////////////////////////////////////////////////

module udiv(
    input  logic        clk,
    input  logic        rst,
    input  logic        start,      // pulse for one clock to begin
    input  logic [32:0] dividend,   // number being divided
    input  logic [31:0] divisor,    // number we divide by

    output logic [32:0] quotient,
    output logic        done        // pulses high for one clock when quotient is ready
    );

    typedef enum logic {
        IDLE,   // waiting for start
        RUN     // working one quotient bit per clock
    } state_t;

    state_t state = IDLE;

    logic [32:0] num;        // copy of the dividend and we shift it left so the next bit is always num[32]
    logic [31:0] rem;        // the remainder so far
    logic [5:0]  bit_count;  // step tracking
    logic [32:0] trial;      // remainder with the next dividend bit appended to the end

    // this appens the next value of number, its top value to the value we are trialing
    assign trial = {rem, num[32]};

    always_ff @(posedge clk) begin
        if (rst) begin
            state <= IDLE;
            done  <= 1'b0;
        end
        else begin
            // and only the last RUN step below sets it to 1.
            done <= 1'b0;

            case (state)

                IDLE: begin
                    if (start) begin
                        num       <= dividend;
                        rem       <= 32'd0;
                        quotient  <= 33'd0;
                        bit_count <= 6'd0;
                        state     <= RUN;
                    end
                end

                RUN: begin
                    // One long-division step.
                    // {1'b0, divisor} makes the divisor 33 bits wide, the same as trial,
                    // so the >= compares two numbers of the same size (both unsigned).
                    if (trial >= {1'b0, divisor}) begin
                        rem      <= trial - {1'b0, divisor};    // this leaves the overlap if trial was muhc bigger than divisor we still want to deal wiht those values
                        quotient <= {quotient[31:0], 1'b1};     // shift in a 1 as our divisor fit in the value we were running under trial
                    end
                    else begin
                        rem      <= trial[31:0];                // this shifts the current trial values left by one and adds the numbers top value
                        quotient <= {quotient[31:0], 1'b0};     // shift in a 0 since it did not meet condition
                    end

                    // Move the next dividend bit up into num[32] for the next step.
                    num <= {num[31:0], 1'b0};

                    if (bit_count == 6'd32) begin
                        // That was step 33 of 33: the quotient is complete.
                        done  <= 1'b1;
                        state <= IDLE;
                    end
                    else
                        bit_count <= bit_count + 1'b1;
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule
