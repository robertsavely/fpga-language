// rt5_top.sv
// The top level for the Nexys A7: connects the language model (rt5_core) to the PC.
//
// What it does, seen from the PC's serial terminal (115200 baud, 8N1):
//   * every character you type is echoed back and fed to the model, one at a time
//   * Enter (0x0D) makes the model write: it picks a byte, sends it to the PC, feeds it back
//     into itself, and repeats
//   * typing anything while it writes stops it; what you typed continues the conversation
//
// Board controls:
//   btnC        reset
//   sw[1:0]     temperature: 00 = 0 (always the likeliest byte), 01 = 0.6, 10 = 0.8, 11 = 1.0
//   sw[2]       0 = write GEN_COUNT bytes per Enter, 1 = write until you type something
//
// --- New compared with the class labs ---
// 1. A FIFO (first in, first out queue). The model needs about 500,000 clocks (5 ms) per byte,
//    but at 115200 baud a pasted line delivers a new byte every 868*10 = 8,680 clocks.
//    Without a queue, most of a pasted prompt would be lost. The queue is an array of 256 bytes
//    with a write pointer and a read pointer:
//        uart_rx gives a byte  -> store it at fifo[wr_ptr], wr_ptr + 1
//        the FSM wants a byte  -> take fifo[rd_ptr],      rd_ptr + 1
//        empty                 <-> wr_ptr == rd_ptr
//    The pointers are 8 bits, so 255 + 1 wraps to 0 by itself: the same free wrap-around
//    as the angle index in nonlin's cos table. (If 256 bytes ever pile up, the oldest get
//    overwritten; nobody types that much in 5 ms.)
// 2. One-clock pulses driven from always_comb. uart_tx, rt5_core's start and its sample all
//    want a pulse for exactly one clock. Each pulse is high during exactly one state
//    (ECHO, FEED, SAMPLE), and that state always leaves after one clock, so the pulse
//    lasts one clock. It also means the other module and our FSM move at the SAME clock
//    edge, so the next state already sees uart_tx busy (no off-by-one race).

module rt5_top #(
    parameter int CLKS_PER_BIT = 868,      // 100 MHz / 115200 baud
    parameter int GEN_COUNT    = 200       // bytes written per Enter when sw[2] = 0
) (
    input  logic        clk_100MHz,
    input  logic        btnC,              // reset
    input  logic [2:0]  sw,
    input  logic        uart_txd_in,       // from the PC  (pin C4)
    output logic        uart_rxd_out       // to the PC    (pin D4)
);

    `include "rt5_constants.svh"

    logic clk;
    assign clk = clk_100MHz;

    //------------------------------------------------------------------
    // Reset: btnC passes through two flip-flops (same synchroniser idea as uart_rx)
    //------------------------------------------------------------------
    logic btn_meta, rst;

    always_ff @(posedge clk) begin
        btn_meta <= btnC;
        rst      <= btn_meta;
    end

    //------------------------------------------------------------------
    // Temperature from the switches (Q16.16: 0.6 * 65536 = 39322)
    //------------------------------------------------------------------
    logic signed [31:0] temp;

    always_comb begin
        case (sw[1:0])
            2'b00:   temp = 32'sd0;
            2'b01:   temp = 32'sd39322;
            2'b10:   temp = TEMP_0_8;
            default: temp = 32'sd65536;
        endcase
    end

    //------------------------------------------------------------------
    // UART receiver and the FIFO behind it
    //------------------------------------------------------------------
    logic [7:0] rx_data;
    logic       rx_valid;

    uart_rx #(.CLKS_PER_BIT(CLKS_PER_BIT)) RX (
        .clk   (clk),
        .rst   (rst),
        .rx    (uart_txd_in),
        .data  (rx_data),
        .valid (rx_valid)
    );

    logic [7:0] fifo [0:255];
    logic [7:0] wr_ptr, rd_ptr;
    logic       fifo_empty;
    logic [7:0] fifo_head;                  // the oldest byte, the one the FSM takes next

    assign fifo_empty = (wr_ptr == rd_ptr);
    assign fifo_head  = fifo[rd_ptr];

    always_ff @(posedge clk) begin
        if (rst) begin
            wr_ptr <= '0;
        end else if (rx_valid) begin
            fifo[wr_ptr] <= rx_data;
            wr_ptr       <= wr_ptr + 8'd1;
        end
    end

    //------------------------------------------------------------------
    // UART transmitter
    //------------------------------------------------------------------
    logic       tx_start, tx_busy, tx_done;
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

    //------------------------------------------------------------------
    // The language model
    //------------------------------------------------------------------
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

    //------------------------------------------------------------------
    // The control FSM
    //------------------------------------------------------------------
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

    logic        writing;                   // 1 while the model writes on its own
    logic [15:0] left;                      // bytes still to write (when sw[2] = 0)

    // the one-clock pulses (see note 2 at the top)
    always_comb begin
        tx_start    = 1'b0;
        tx_data     = cur;
        core_start  = 1'b0;
        core_sample = 1'b0;
        case (state)
            ECHO:   tx_start    = !tx_busy;
            END_CR: begin tx_start = !tx_busy; tx_data = 8'h0D; end
            END_LF: begin tx_start = !tx_busy; tx_data = 8'h0A; end
            FEED:   core_start  = 1'b1;
            SAMPLE: core_sample = 1'b1;
            default: ;
        endcase
    end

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
                        rd_ptr <= rd_ptr + 8'd1;
                        if (fifo_head == 8'h0D) begin          // Enter: start writing
                            writing <= 1'b1;
                            left    <= GEN_COUNT;
                            state   <= SAMPLE;
                        end else if (fifo_head != 8'h0A) begin // a normal character
                            cur   <= fifo_head;
                            state <= ECHO;
                        end                                     // 0x0A (line feed) is skipped
                    end
                end

                ECHO: begin
                    if (!tx_busy)                   // tx_start is high in this clock
                        state <= FEED;
                end

                FEED: begin                         // core_start is high in this clock
                    state <= FEED_WAIT;
                end

                FEED_WAIT: begin
                    if (core_done) begin
                        if (!writing) begin
                            state <= WAIT;
                        end else if (!fifo_empty) begin         // the user typed: stop
                            writing <= 1'b0;
                            state   <= END_CR;
                        end else if (!sw[2] && left == 16'd1) begin  // wrote GEN_COUNT bytes
                            writing <= 1'b0;
                            state   <= END_CR;
                        end else begin
                            left  <= left - 16'd1;
                            state <= SAMPLE;
                        end
                    end
                end

                SAMPLE: begin                       // core_sample is high in this clock
                    state <= SAMP_WAIT;
                end

                SAMP_WAIT: begin
                    if (core_done) begin
                        cur   <= core_out;          // send it, then feed it back in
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
