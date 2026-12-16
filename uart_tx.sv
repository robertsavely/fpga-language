// uart_tx.sv
// End of pipeline, sending the byte to the PC over a single wire (8N1, 115200 baud).
//
// A frame is 10 bits, and each bit stays on the wire for CLKS_PER_BIT clocks:
//   start bit (0), data[0], data[1], ... data[7], stop bit (1)

module uart_tx #(parameter int CLKS_PER_BIT = 868) (
    input  logic       clk,
    input  logic       rst,
    input  logic       start,   // one-clock pulse: send 'data' now
    input  logic [7:0] data,    // only valid in the start cycle
    output logic       tx,      // the serial wire, high when idle
    output logic       busy,    // high while a frame is being sent
    output logic       done     // one-clock pulse when the frame is finished
);

    typedef enum logic {
        IDLE, SEND
    } state_t;

    state_t present_state, next_state;

    logic [9:0]  shift_reg;     // the frame; bit 0 is what is on the wire now
    logic [15:0] clk_count;     // clocks spent on the current bit: 0 to CLKS_PER_BIT-1
    logic [3:0]  bit_count;     // which bit of the frame is being sent: 0 to 9

    logic bit_end;              // last clock of the current bit
    logic frame_end;            // last clock of the stop bit

    assign bit_end   = (clk_count == CLKS_PER_BIT - 1);
    assign frame_end = bit_end && (bit_count == 4'd9);

    assign tx   = shift_reg[0];
    assign busy = (present_state == SEND);

    // Registers
    always_ff @(posedge clk) begin
        if (rst) begin
            present_state <= IDLE;
            shift_reg     <= '1;            // all ones, so the wire idles high
            clk_count     <= '0;
            bit_count     <= '0;
            done          <= 1'b0;
        end
        else begin
            present_state <= next_state;
            done          <= 1'b0;          // default: done is low unless set below

            case (present_state)
            
    // State is IDLE, shift_reg is all 1s so the wire tx rests at 1, nothing is being sent
    
                IDLE: begin
                    clk_count <= '0;
                    bit_count <= '0;
                    if (start) // connected to IDLE
                        shift_reg <= {1'b1, data, 1'b0};    // load the 10 bits 
                end

// SEND starts when 'start' arrives. Each time the count reaches 867 
// so bit_end = 1 we move on, next bit


                SEND: begin
                    if (bit_end) begin
                        clk_count <= '0;  //restart the timer
                        bit_count <= bit_count + 1'b1; // On the next bit
                        shift_reg <= {1'b1, shift_reg[9:1]};    // shift right by one
                    end
                    else
                        clk_count <= clk_count + 1'b1; // holding the bit going up by 1

// telling others we are done
                    if (frame_end)
                        done <= 1'b1;
                end

            endcase
        end
    end

    // Next state
    always_comb begin
        next_state = present_state;

        case (present_state)
            IDLE: if (start)     next_state = SEND; // Switch to sending
            SEND: if (frame_end) next_state = IDLE; // go back to waiting
        endcase
    end

endmodule
