// Serial-in, VGA-out colour terminal: 80 x 60 cells, 8x8 font, 640x480@60.
// This file connects the memories; the work is done in:
//   uart_rx.v    serial receiver
//   vt_core.v    escape-sequence interpreter, writes the text memory
//   vga_text.v   turns text memory into pixels
//
// Memory use
//   text     3 x SPRAM   48-bit cells, address {screen, line[5:0], column[6:0]}
//   font    12 x EBR     768 glyphs x 8 rows
//   keys     3 x EBR     character -> glyph search table
//   wide     1 x EBR     double-width character ranges
//   palette  1 x EBR     256 colours -> RGB444
//   scratch  2 x EBR     line maps (two copies), sequence parameters, tab stops
//   fifo     1 x EBR     512-byte receive buffer
//
// Cell layout
//   [11:0] foreground  [23:12] background  (RGB444)
//   [33:24] glyph      [34] braille (glyph[7:0] is then the dot pattern)
//   [35] underline  [36] strikethrough  [37] italic  [38] blink
//   [39] foreground is a default colour   [40] background is (see vt_core.v)   [47:41] free
//
// Each text line on screen is found through a line map, so scrolling any
// region only rearranges map entries and never copies text.
`default_nettype none
module serial_terminal #(
    parameter DIAG           = 0           // 1: test pattern over the picture
) (
    input  wire       clk,                 // half the pixel rate
    input  wire       rst,
    input  wire       uart_rx,
    input  wire [10:0] baud_div,           // clocks per serial bit
    input  wire [47:0] theme,              // RGB444: {dim text, background, bold, text}
    output wire [11:0] rgb0, rgb1,          // two pixels per clock, left one first
    output wire       vga_hs,
    output wire       vga_vs,
    output wire [31:0] status              // for the self-check build
);
    // ------------------------------------------------------- receiver and FIFO
    wire [7:0] rx_data;
    wire       rx_valid, pop;
    wire       ce;                         // vt_core and its memories step when high: 3 clocks in 4
    uart_rx u_rx (
        .clk(clk), .div(baud_div), .rst(rst), .rx(uart_rx), .data(rx_data), .valid(rx_valid));

    reg  [7:0] fifo [0:511];
    reg  [7:0] fifo_q;
    reg  [8:0] wp = 0, rp = 0;
    wire       empty = (wp == rp);
    wire       full  = (wp + 9'd1 == rp);
    always @(posedge clk) begin
        if (rx_valid && !full) begin fifo[wp] <= rx_data; wp <= wp + 1'b1; end
        if (pop && ce) begin fifo_q <= fifo[rp]; rp <= rp + 1'b1; end
        if (rst) begin wp <= 0; rp <= 0; end
    end

    // ------------------------------------------------------------- text memory
    // One port: the display has 1 clock in 4, the terminal core the other 3.
    wire [12:0] disp_cell;                 // {line, column}
    wire        screen;                    // 1 = alternate screen
    wire        m_we, m_rd, mem_on, cell_rd, font_rd, map_rd;
    wire        step = ce && (mem_on);
    wire [12:0] m_addr;
    wire [47:0] m_wdata, cell_q;
    wire [13:0] t_addr = {screen, ce ? m_addr : disp_cell};
    genvar i;
    generate for (i = 0; i < 3; i = i + 1) begin : text
        SB_SPRAM256KA ram (
            .CLOCK(clk), .ADDRESS(t_addr), .DATAIN(m_wdata[16*i +: 16]),
            .MASKWREN(4'b1111), .WREN(m_we & ce), .CHIPSELECT(ce ? (m_we | m_rd) : (cell_rd)),
            .STANDBY(1'b0), .SLEEP(1'b0), .POWEROFF(1'b1),   // POWEROFF is active low
            .DATAOUT(cell_q[16*i +: 16]));
    end endgenerate

    // The core uses its result on its next step. If the display's clock comes in
    // between, the result is kept in m_hold.
    reg  [47:0] m_hold;
    reg         ce_q = 0;
    wire [47:0] m_q = ce_q ? cell_q : m_hold;
    always @(posedge clk) begin
        ce_q <= ce;
        if (ce_q) m_hold <= cell_q;
    end

    // ------------------------------------------------------------- scratch RAM
    // A second copy of the line maps gives the display its own read port.
    reg  [5:0]  map [0:127];
    reg  [5:0]  map_q;
    reg  [15:0] scratch [0:255];
    reg  [15:0] s_q;
    wire        s_we;
    wire [5:0]  map_row;
    wire [7:0]  s_raddr, s_waddr;
    wire [15:0] s_wdata;
    integer k;
    initial begin
        $readmemh("rtl/mem/scratch.hex", scratch);
        for (k = 0; k < 128; k = k + 1) map[k] = k[5:0];
    end
    always @(posedge clk) begin
        if (map_rd) map_q <= map[{screen, map_row}];
        if (step) s_q <= scratch[s_raddr];
        if (ce) begin
            if (s_we) scratch[s_waddr] <= s_wdata;
            if (s_we && !s_waddr[7]) map[s_waddr[6:0]] <= s_wdata[5:0];
        end
    end

    // ----------------------------------------------------------- lookup tables
    reg  [15:0] keys [0:767];
    reg  [15:0] wide [0:255];
    reg  [11:0] palette [0:255];
    reg  [7:0]  font [0:6143];
    reg  [15:0] key_q, wide_q;
    reg  [11:0] pal_q;
    reg  [7:0]  font_q;
    wire [9:0]  key_addr;
    wire [7:0]  wide_addr, pal_addr;
    wire [12:0] font_addr;
    initial begin
        $readmemh("rtl/mem/glyph_keys.hex", keys);
        $readmemh("rtl/mem/wide.hex", wide);
        $readmemh("rtl/mem/palette.hex", palette);
        $readmemh("rtl/mem/glyph_font.hex", font);
    end
    always @(posedge clk) begin
        if (step) begin
            key_q  <= keys[key_addr];
            wide_q <= wide[wide_addr];
            pal_q  <= palette[pal_addr];
        end
        if (font_rd) font_q <= font[font_addr];
    end

    // ------------------------------------------------------------------- logic
    reg [15:0] nrx = 0;
    always @(posedge clk) if (rx_valid) nrx <= nrx + 1'b1;
    assign status = {nrx, 2'b00, cur_row, 1'b0, cur_col};
    wire [5:0] cur_row;
    wire [6:0] cur_col;
    wire       cur_on, invert;
    wire [2:0] cur_style;

    vt_core core (
        .clk(clk), .rst(rst), .ce(ce),
        .rx_empty(empty), .rx_data(fifo_q), .rx_pop(pop),
        .screen(screen), .mem_on(mem_on), .m_rd(m_rd),
        .m_we(m_we), .m_addr(m_addr), .m_wdata(m_wdata), .m_q(m_q),
        .s_raddr(s_raddr), .s_q(s_q),
        .s_we(s_we), .s_waddr(s_waddr), .s_wdata(s_wdata),
        .key_addr(key_addr), .key_q(key_q), .wide_addr(wide_addr), .wide_q(wide_q),
        .pal_addr(pal_addr), .pal_q(pal_q),
        .cur_row(cur_row), .cur_col(cur_col), .cur_on(cur_on), .cur_style(cur_style),
        .invert(invert));

    vga_text #(.DIAG(DIAG)) video (
        .clk(clk),
        .core_ce(ce), .cell_addr(disp_cell), .cell_rd(cell_rd), .font_rd(font_rd), .map_rd(map_rd), .cell_q(cell_q),
        .map_row(map_row), .map_q(map_q),
        .font_addr(font_addr), .font_q(font_q),
        .cur_row(cur_row), .cur_col(cur_col), .cur_on(cur_on), .cur_style(cur_style),
        .cur_wake(pop), .invert(invert), .theme(theme),
        .rgb0(rgb0), .rgb1(rgb1), .vga_hs(vga_hs), .vga_vs(vga_vs));
endmodule
`default_nettype wire
