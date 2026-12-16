// hex_display.sv
// Shows a 32-bit value as 8 hex digits on the Nexys A7 seven-segment display.
// Digit 0 (value[3:0]) is the rightmost one.

// Same decoder and pin order as the class leddec.sv / hexcount.xdc:
// seg[6] = segment A ... seg[0] = segment G, everything active low.

module hex_display (
    input  logic        clk,      // 100 MHz
    input  logic [31:0] value,    // shown as 8 hex digits
    output logic [7:0]  anode,    // active low
    output logic [6:0]  seg       // active low
);

    // Free-running counter. Each digit is lit for 2^17 clocks = 1.3 ms,
    // so the whole display refreshes about 95 times per second.
    logic [19:0] cnt = '0;
    logic [2:0]  dig;
    logic [3:0]  digit;

    always_ff @(posedge clk)
        cnt <= cnt + 20'd1;

    assign dig   = cnt[19:17];
    assign digit = value[4*dig +: 4];         // the 4 bits of the active digit

    assign anode = ~(8'b0000_0001 << dig);    // only the active digit is 0

    always_comb begin
        case (digit)
            4'h0:    seg = 7'b0000001;
            4'h1:    seg = 7'b1001111;
            4'h2:    seg = 7'b0010010;
            4'h3:    seg = 7'b0000110;
            4'h4:    seg = 7'b1001100;
            4'h5:    seg = 7'b0100100;
            4'h6:    seg = 7'b0100000;
            4'h7:    seg = 7'b0001111;
            4'h8:    seg = 7'b0000000;
            4'h9:    seg = 7'b0000100;
            4'hA:    seg = 7'b0001000;
            4'hB:    seg = 7'b1100000;
            4'hC:    seg = 7'b0110001;
            4'hD:    seg = 7'b1000010;
            4'hE:    seg = 7'b0110000;
            4'hF:    seg = 7'b0111000;
            default: seg = 7'b1111111;
        endcase
    end

endmodule
