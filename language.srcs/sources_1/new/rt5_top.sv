//////////////////////////////////////////////////////////////////////////////////
// Module Name: rt5_top
// Description: The top level for the Nexys A7. Connects the language model (rt5_core) to the PC over UART (115200 baud, 8N1).
//              Every byte we type is echoed back and fed to the model one at a time, then Enter makes the model write.
//              Typing anything while it writes stops it.
// Board controls:
//   btnC        reset
//   sw[1:0]     temperature: 00 = 0 (always the likeliest byte), 01 = 0.6, 10 = 0.8, 11 = 1.0
//   sw[2]       0 = write GEN_COUNT bytes per Enter, 1 = write until you type something
//////////////////////////////////////////////////////////////////////////////////

module rt5_top #(
    parameter int CLKS_PER_BIT = 868,      // 100 MHz / 115200 baud = 868 clocks for each UART bit
    parameter int GEN_COUNT    = 200       // bytes written cap per Enter when sw[2] = 0
) (
    input  logic        clk_100MHz,
    input  logic        btnC,              // reset
    input  logic [2:0]  sw,                // sw[1:0] picks the temperature, sw[2] picks how long it writes
    input  logic        uart_txd_in,       // from the PC  (pin C4) named from the PC's side, the PC transmits it
    output logic        uart_rxd_out       // to the PC    (pin D4) the PC receives it
);

    `include "rt5_constants.svh"

    logic clk;
    assign clk = clk_100MHz;

    // Reset: btnC passes through two flip-flops
    // btnC can change at any time and is not lined up with the clock so btn_meta might go metastable (stuck between 0 and 1)
    // it has a whole clock to settle before rst copies it, so rst is always a clean 0 or 1 for every module
    logic btn_meta, rst;

    always_ff @(posedge clk) begin
        btn_meta <= btnC;
        rst      <= btn_meta;    // rst gets the OLD btn_meta since we use <= so this is a 2 stage chain
    end

    // Temperature from the switches (Q16.16: 0.6 * 65536 = 39322)
    // this goes into the core for the sampler, 0 always picks the likeliest byte and bigger means more random
    logic signed [31:0] temp;

    always_comb begin
        case (sw[1:0])
            2'b00:   temp = 32'sd0;          // 0
            2'b01:   temp = 32'sd39322;      // 0.6
            2'b10:   temp = TEMP_0_8;        // 0.8 from rt5_constants.svh
            default: temp = 32'sd65536;      // 1.0
        endcase
    end

    // UART receiver and the FIFO behind it
    // the FIFO is the queue of bytes that came from the PC. The interface sends the whole prompt at once
    // so a byte arrives about every 87 us, but the core needs about 5 ms per byte so they wait here
    logic [7:0] rx_data;    // the byte uart_rx just received
    logic       rx_valid;   // pulses for one clock when rx_data is a new byte

    uart_rx #(.CLKS_PER_BIT(CLKS_PER_BIT)) RX (
        .clk   (clk),
        .rst   (rst),
        .rx    (uart_txd_in),
        .data  (rx_data),
        .valid (rx_valid)
    );

    // 256 slots of 8 bits, wr_ptr is where the next byte goes and rd_ptr is the oldest byte we have not taken yet
    // the pointers are 8 bits so 255 + 1 wraps back to 0 by itself, the FIFO works like a circle
    // if more than about 255 bytes pile up wr_ptr catches rd_ptr and the prompt gets scrambled,
    // the interface caps the prompt at 200 characters so we stay under that
    logic [7:0] fifo [0:255];
    logic [7:0] wr_ptr, rd_ptr;
    logic       fifo_empty;
    logic [7:0] fifo_head;                  // the oldest byte, the one the FSM takes next

    assign fifo_empty = (wr_ptr == rd_ptr); // both pointers on the same slot means nothing is waiting
    assign fifo_head  = fifo[rd_ptr];

    // write side of the FIFO, rd_ptr gets moved by the FSM in WAIT
    always_ff @(posedge clk) begin
        if (rst) begin
            wr_ptr <= '0;                   // only the pointer needs resetting since empty is decided by the pointers
        end else if (rx_valid) begin
            fifo[wr_ptr] <= rx_data;        // store the new byte in the next free slot
            wr_ptr       <= wr_ptr + 8'd1;
        end
    end

    // UART transmitter: sends the echo and the model's bytes back to the PC
    logic       tx_start, tx_busy, tx_done; // tx_start pulse sends tx_data, tx_busy is high while a byte is going out
    logic [7:0] tx_data;

    uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT)) TX (
        .clk   (clk),
        .rst   (rst),
        .start (tx_start),
        .data  (tx_data),
        .tx    (uart_rxd_out),
        .busy  (tx_busy),
        .done  (tx_done)
    );

    // The language model
    // core_start (FEED) runs cur through the whole model, this updates the memory and leaves 256 scores
    // core_sample (SAMPLE) only runs the sampler, it picks one byte from those scores using temp
    // core_done pulses when either one is finished and core_out is the byte the sampler picked
    logic       core_start, core_sample, core_done;
    logic [7:0] core_out;
    logic [7:0] cur;                        // the byte being echoed / fed right now

    rt5_core CORE (
        .clk      (clk),
        .rst      (rst),
        .start    (core_start),
        .sample   (core_sample),
        .byte_in  (cur),
        .temp     (temp),
        .done     (core_done),
        .byte_out (core_out)
    );

    // The control FSM
    // there are two loops that share ECHO -> FEED -> FEED_WAIT
    
    // catch up loop (before Enter): WAIT -> ECHO -> FEED -> FEED_WAIT -> WAIT
    //      the model reads what we typed one byte at a time, nothing it predicts is used yet
    
    // writing loop (after Enter): SAMPLE -> SAMP_WAIT -> ECHO -> FEED -> FEED_WAIT -> SAMPLE
    //      the byte the model picks gets sent to the PC and then fed back in as its next input
    // writing decides which loop FEED_WAIT goes back into
    
    // WAIT      take the next typed byte from the FIFO
    // ECHO      wait until uart_tx is free, send 'cur' (one clock: tx_start)
    // FEED      start the model on 'cur'                (one clock: core_start)
    // FEED_WAIT wait for the model's done
    // SAMPLE    ask the model for the next byte         (one clock: core_sample)
    // SAMP_WAIT wait for done, the chosen byte becomes 'cur', then ECHO it
    // END_CR, END_LF  send a new line after the writing stops
    typedef enum logic [2:0] {
        WAIT, ECHO, FEED, FEED_WAIT, SAMPLE, SAMP_WAIT, END_CR, END_LF
    } state_t;

    state_t state;

    logic        writing;                   // 1 while the model writes on its own, set when WAIT reads Enter
    logic [15:0] left;                      // bytes still to write (when sw[2] = 0)

    // the one-clock pulses
    // uart_tx and rt5_core want their start for exactly one clock. Each pulse is only high in one state
    // (ECHO, FEED, SAMPLE) and that state always leaves after one clock so the pulse lasts one clock
    // defaults go first so every output has a value in every state and no latch is made
    always_comb begin
        tx_start    = 1'b0;
        tx_data     = cur;
        core_start  = 1'b0;
        core_sample = 1'b0;
        case (state)
            ECHO:   tx_start    = !tx_busy;                             // only send when uart_tx is free
            END_CR: begin tx_start = !tx_busy; tx_data = 8'h0D; end     // carriage return
            END_LF: begin tx_start = !tx_busy; tx_data = 8'h0A; end     // line feed
            FEED:   core_start  = 1'b1;
            SAMPLE: core_sample = 1'b1;
            default: ;
        endcase
    end

    // The state machine
    always_ff @(posedge clk) begin
        if (rst) begin
            state       <= WAIT;
            rd_ptr      <= '0;
            cur         <= '0;
            writing     <= 1'b0;
            left        <= '0;
        end else begin
            case (state)
                WAIT: begin
                    if (!fifo_empty) begin
                        rd_ptr <= rd_ptr + 8'd1;                // take the byte out of the FIFO
                        if (fifo_head == 8'h0D) begin          // Enter: start writing
                            writing <= 1'b1;
                            left    <= GEN_COUNT;
                            state   <= SAMPLE;                  // the last prompt byte's scores are already in the core
                        end else if (fifo_head != 8'h0A) begin // a normal character
                            cur   <= fifo_head;
                            state <= ECHO;
                        end                                     // 0x0A (line feed) is skipped, the Stop button on the interface sends one
                    end
                end

                // send cur back to the PC so it shows up on the screen
                ECHO: begin
                    if (!tx_busy)                   // tx_start gets set to high
                        state <= FEED;
                end

                FEED: begin                         // core_start gets set to high
                    state <= FEED_WAIT;
                end

                // the core takes about 5 ms here, meanwhile the rest of the prompt can arrive in the FIFO
                FEED_WAIT: begin
                    if (core_done) begin
                        if (!writing) begin
                            state <= WAIT;                      // a prompt byte so go get the next one (catch up loop)
                        end else if (!fifo_empty) begin         // the user entered stop
                            writing <= 1'b0;
                            state   <= END_CR;
                        end else if (!sw[2] && left == 16'd1) begin  // wrote GEN_COUNT bytes at the end of the message
                            writing <= 1'b0;
                            state   <= END_CR;
                        end else begin
                            left  <= left - 16'd1;
                            state <= SAMPLE;                    // keep writing (writing loop)
                        end
                    end
                end

                SAMPLE: begin                       // core_sample is set to high
                    state <= SAMP_WAIT;
                end

                SAMP_WAIT: begin
                    if (core_done) begin
                        cur   <= core_out;          // send it then feed it back in
                        state <= ECHO;
                    end
                end

                END_CR: begin
                    if (!tx_busy)
                        state <= END_LF;
                end

                END_LF: begin
                    if (!tx_busy)
                        state <= WAIT;
                end

                default: state <= WAIT;
            endcase
        end
    end

endmodule
