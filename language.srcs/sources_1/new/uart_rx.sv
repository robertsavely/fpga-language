// uart_rx.sv
// Receives one byte from the PC over a single wire (8N1, 115200 baud).
//
// The PC does not share our clock, so we time everything from the falling edge of the
// start bit: wait half a bit to reach its middle, then step one full bit at a time.
// Every sample is then taken in the middle of a bit, where the wire is stable.

module uart_rx #(parameter int CLKS_PER_BIT = 868) (
    input  logic       clk,
    input  logic       rst,
    input  logic       rx,      // the serial wire, comes from outside the FPGA (data coming in)
    output logic [7:0] data,    // the received byte (finished character)
    output logic       valid    // one-clock pulse: 'data' holds a new byte (when new letter is ready)
);

    typedef enum logic [1:0] {
        IDLE, START, DATA, STOP
    } state_t;

    state_t present_state, next_state;

    // Two flip-flops in a row make the outside signal safe to use (a synchroniser).
    logic rx_meta;              // first flip-flop: may be unstable, never use it directly
    logic rx_sync;              // second flip-flop: safe to use
    logic rx_prev;              // rx_sync one clock ago, used to find the falling edge

    logic [15:0] clk_count;     // clocks since the last sample
    logic [2:0]  bit_count;     // which data bit is next: 0 to 7
    logic [7:0]  shift_reg;     // collects the data bits

    logic falling_edge;
    logic half_bit_end;
    logic bit_end;

    assign falling_edge = rx_prev && !rx_sync;  // noticing the letters coming in
    assign half_bit_end = (clk_count == CLKS_PER_BIT/2 - 1);
    assign bit_end      = (clk_count == CLKS_PER_BIT - 1);

    // Synchroniser
    always_ff @(posedge clk) begin
        if (rst) begin
            rx_meta <= 1'b1;    // 1 = idle line
            rx_sync <= 1'b1;
            rx_prev <= 1'b1;
        end
        else begin
            rx_meta <= rx;           //straight from outside 
            rx_sync <= rx_meta;      //safe to use (fixing problem by using two flip-flops)
            rx_prev <= rx_sync;      // what rx_sync was one clock ago
        end
    end

    // Registers
    always_ff @(posedge clk) begin
        if (rst) begin
            present_state <= IDLE;
            clk_count     <= '0;
            bit_count     <= '0;
            shift_reg     <= '0;
            data          <= '0;
            valid         <= 1'b0;
        end
        else begin
            present_state <= next_state;
            valid         <= 1'b0;              // default: valid is low unless set below
            clk_count     <= clk_count + 1'b1;  // default: keep counting

            case (present_state)

                IDLE: begin
                    clk_count <= '0;
                    bit_count <= '0;
                end

                START: begin                // solving other problem of finding the middle
                    if (half_bit_end)
                        clk_count <= '0;        // now in the middle of the start bit 
                end

                DATA: begin         // Every 868 clocks, takes one bit that enters through the left, then shifts reg to the right
                    if (bit_end) begin
                        clk_count <= '0;
                        bit_count <= bit_count + 1'b1;
                        shift_reg <= {rx_sync, shift_reg[7:1]};     // data[0] arrives first
                    end
                end

                STOP: begin
                    if (bit_end && rx_sync) begin   // a good frame ends with a 1
                        data  <= shift_reg;
                        valid <= 1'b1;         //if the wire is 1 then it will go through
                    end
                end

            endcase
        end
    end

    // Next state
    always_comb begin
        next_state = present_state;

        case (present_state)

            IDLE:
                if (falling_edge) next_state = START;

            START:
                if (half_bit_end) begin
                    if (rx_sync) next_state = IDLE;     // wire is high again: only a glitch
                    else         next_state = DATA;
                end

            DATA:
                if (bit_end && bit_count == 3'd7) next_state = STOP;  // Stops after the 8th bit

            STOP:
                if (bit_end) next_state = IDLE; // Always return to IDLE after a letter

        endcase
    end

endmodule
