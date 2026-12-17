// matvec.sv
// called everytime matrix multiplication is needed
// receives one 4 bit weight at a time through w_data
// also receiving 32 bit vector element from VRAM (vram_data)


module matvec (
    input  logic               clk,
    input  logic               rst,
    input  logic               start,
    input  logic [18:0]        w_base, // w_base points to where to begin reading for corresponding matrix
    input  logic [10:0]        rows,   // how many rows to process before finishing matrix
    input  logic [10:0]        cols,   // how many columns to process before finishing matrix
    input  logic [11:0]        src,
    input  logic [11:0]        dst,
    input  logic signed [31:0] scale,
    output logic               done,
    output logic [18:0]        w_addr,
    input  logic signed [3:0]  w_data,
    output logic [11:0]        vram_raddr,
    input  logic signed [31:0] vram_rdata,
    output logic [11:0]        vram_waddr,
    output logic signed [31:0] vram_wdata,
    output logic               vram_we
);

    typedef enum logic [2:0] {IDLE, READ, MUL, LAST, LAST2, SCALE, WRITE} state_t;  // FSM - 6 states represented with 3 bits
    state_t state;

    logic [10:0]        i, j;        // row and column counters
    logic [18:0]        w_ptr;       // weight address: counts up by one per MAC
    logic signed [35:0] product;     // 4-bit weight * 32-bit value
    logic signed [3:0]  w_hold;
    logic signed [31:0] x_hold;
    logic signed [47:0] acc;
    logic signed [79:0] scaled;      // 48-bit acc * 32-bit scale

    logic last_row, last_col;
    assign last_row = (i == rows - 11'd1);
    assign last_col = (j == cols - 11'd1);

    // Addresses come straight from the counters, so the data is valid one state later.
    assign w_addr     = w_ptr;
    assign vram_raddr = src + 12'(j); // j and i was originall 11 bits 12'(j) makes it 12 since src is 12

    assign vram_waddr = dst + 12'(i);
    assign vram_wdata = scaled[47:16];
    assign vram_we    = (state == WRITE);
    assign done       = (state == WRITE) && last_row;

    always_ff @(posedge clk) begin
        if (rst) begin
            state   <= IDLE;
            i       <= '0;
            j       <= '0;
            w_ptr   <= '0;
            product <= '0;
            acc     <= '0;
            scaled  <= '0;
            w_hold  <= '0;
            x_hold  <= '0;
        end
        else begin
            case (state)
                IDLE: begin
                    if (start) begin
                        i       <= '0;
                        j       <= '0;
                        w_ptr   <= w_base;
                        product <= '0;
                        acc     <= '0;
                        w_hold  <= '0;
                        x_hold  <= '0;
                        state   <= READ;
                    end
                end

                READ: begin
                    acc     <= acc + product;    // product is 0 for the first column
                    product <= w_hold * x_hold;
                    state   <= MUL;
                end

                MUL: begin
                    w_hold  <= w_data;
                    x_hold  <= vram_rdata;
                    w_ptr   <= w_ptr + 19'd1;
                    if (last_col)
                        state <= LAST;
                    else begin
                        j     <= j + 11'd1;
                        state <= READ;
                    end
                end

                LAST: begin
                    acc     <= acc + product;
                    product <= w_hold * x_hold;
                    state   <= LAST2;
                end

                LAST2: begin
                    acc   <= acc + product;
                    state <= SCALE;
                end

                SCALE: begin
                    scaled <= acc * scale;
                    state  <= WRITE;
                end

                WRITE: begin
                    j       <= '0;
                    product <= '0;
                    acc     <= '0;
                    w_hold  <= '0;
                    x_hold  <= '0;
                    if (last_row)
                        state <= IDLE;
                    else begin
                        i     <= i + 11'd1;
                        state <= READ;
                    end
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule
