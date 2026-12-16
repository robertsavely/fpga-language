`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Module Name: isqrt
// Description: Unsigned integer square root, one result bit per clock.
//////////////////////////////////////////////////////////////////////////////////

module isqrt(
    input  logic        clk,
    input  logic        rst,
    input  logic        start,      // pulse for one clock to begin
    input  logic [63:0] radicand,   // number to take the square root of

    output logic [31:0] root,       // floor(sqrt(radicand))
    output logic        done        // pulses high for one clock when root is ready
    );

    typedef enum logic {
        IDLE,
        RUN
    } state_t;

    state_t state = IDLE;

    logic [63:0] rad;        // copy of the radicand which is shifted left 2 per step so the next pair is rad[63:62]
    logic [33:0] rem;        // remainder so far
    logic [4:0]  bit_count;  // which step we are on
    logic [35:0] trial;      // rem with the next two bits brought down -> rem << 2 + pair
    logic [35:0] test;       // root*4 + 1 test value

    // Plain wiring, like the trial signal in udiv.sv.
    // {2'b00, root, 2'b01}: two zeros on the left only pad it to 36 bits so both sides of >= are the same width.
    assign trial = {rem, rad[63:62]};
    assign test  = {2'b00, root, 2'b01};

    always_ff @(posedge clk) begin
        if (rst) begin
            state <= IDLE;
            done  <= 1'b0;
        end
        else begin
            done <= 1'b0;   // high for one clock only (set in the last RUN step)

            case (state)

                IDLE: begin
                    if (start) begin
                        rad       <= radicand;
                        rem       <= 34'd0;
                        root      <= 32'd0;
                        bit_count <= 5'd0;
                        state     <= RUN;
                    end
                end

                RUN: begin
                    // One square-root step.
                    if (trial >= test) begin
                        rem  <= trial - test;            
                        root <= {root[30:0], 1'b1};      // shift in a 1 if condition is met
                    end
                    else begin
                        rem  <= trial[33:0];             // here trial < test, so its top 2 bits are 0
                        root <= {root[30:0], 1'b0};      // shift in a 0
                    end

                    // Move the next pair of input bits into rad[63:62].
                    rad <= {rad[61:0], 2'b00};

                    if (bit_count == 5'd31) begin
                        // That was step 32 of 32: the root is complete.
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
