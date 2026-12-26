// 640x480 timing and character rendering, two pixels per clock.
`default_nettype none
module vga_text #(
    parameter DIAG = 0                     // 1: add a white border and colour bars
) (
    input  wire        clk,
    output wire        core_ce,            // terminal core's turn
    output wire [12:0] cell_addr,
    output wire        cell_rd, font_rd, map_rd,   // memory actually needed this clock
    input  wire [47:0] cell_q,
    output wire [5:0]  map_row,
    input  wire [5:0]  map_q,
    output wire [12:0] font_addr,
    input  wire [7:0]  font_q,
    input  wire [5:0]  cur_row,
    input  wire [6:0]  cur_col,
    input  wire        cur_on,
    input  wire [2:0]  cur_style,          // as DECSCUSR, 0..6
    input  wire        cur_wake,           // restart cursor blink in the "on" phase
    input  wire        invert,
    input  wire [47:0] theme,              // RGB444: {dim text, background, bold, text}
    output reg  [11:0] rgb0, rgb1,         // left and right pixel of the pair
    output reg         vga_hs, vga_vs
);
    // (640 + 16 + 96 + 48) / 2 = 400 clocks,  480 + 10 + 2 + 33 = 525 lines
    localparam LAT = 5;                    // clocks from cell fetch to pins, output registers included

    reg [8:0] hc = 0;
    reg [9:0] vc = 0;
    reg [4:0] blink = 0, cblink = 0;
    wire      hlast = (hc == 399);
    wire      vlast = (vc == 524);
    wire [9:0] vnext = vlast ? 10'd0 : vc + 1'b1;

    always @(posedge clk)
        begin                              // never reset: sync keeps running whatever happens
            hc <= hlast ? 9'd0 : hc + 1'b1;
            if (hlast) begin
                vc <= vnext;
                if (vlast) begin blink <= blink + 1'b1; cblink <= cblink + 1'b1; end
            end
            if (cur_wake) cblink <= 0;
            if (hc == 328 + LAT - 1) vga_hs <= 1'b0;
            if (hc == 376 + LAT - 1) vga_hs <= 1'b1;
            vga_vs <= ~(vc == 490 || vc == 491);
        end

    // Look up which memory line holds the next scan line's text
    // (map_row is stable from the start of the line; sample near its end)
    reg [5:0] line = 0;
    assign map_row = vnext[8:3];
    always @(posedge clk) if (hc == 394) line <= map_q;

    // hc[1:0]:  0 address text memory   1 address font   2 load shifter
    wire       visible = (hc[8:2] < 80) && (vc < 480);
    assign core_ce   = (hc[1:0] != 0);
    assign cell_addr = {line, hc[8:2]};
    assign cell_rd   = (hc[1:0] == 0) && visible;
    assign font_rd   = (hc[1:0] == 1) && visible;
    assign map_rd    = (hc == 392);
    assign font_addr = {cell_q[33:24], vc[2:0]};

    reg [40:0] c;                          // the cell, while its font row is read
    always @(posedge clk) if (hc[1:0] == 1) c <= cell_q[40:0];

    // Braille: 2 x 4 dots, each 2 x 2 pixels
    wire dl = (vc[2:1] == 0) ? c[24] : (vc[2:1] == 1) ? c[25] : (vc[2:1] == 2) ? c[26] : c[30];
    wire dr = (vc[2:1] == 0) ? c[27] : (vc[2:1] == 1) ? c[28] : (vc[2:1] == 2) ? c[29] : c[31];

    wire       at_cur = cur_on && (cur_style[0] == 0 && cur_style != 0 || !cblink[4])
                        && vc[8:3] == cur_row && hc[8:2] == cur_col;
    reg [7:0] bits;
    always @* begin
        bits = c[34] ? {1'b0, dl, dl, 2'b00, dr, dr, 1'b0} : font_q;
        if (c[37] && !vc[2]) bits = {1'b0, bits[7:1]};              // italic
        if (c[38] && blink[4]) bits = 8'h00;                        // blink
        if (c[35] && vc[2:0] == 7) bits = 8'hFF;                    // underline
        if (c[36] && vc[2:0] == 3) bits = 8'hFF;                    // strikethrough
        if (at_cur) case (cur_style)
            3, 4:    if (vc[2:1] == 3) bits = ~bits;                // underline cursor
            5, 6:    bits[7:6] = ~bits[7:6];                        // bar cursor
            default: bits = ~bits;                                  // block cursor
        endcase
    end

    // Default colours are looked up here, so a new theme recolours the whole screen
    function [11:0] colour(input sym, input [11:0] v, input [47:0] th);
        colour = !sym ? v : v[2] ? th[47:36] : v[1] ? th[35:24] : v[0] ? th[23:12] : th[11:0];
    endfunction

    reg [7:0]  shift = 0;
    reg [11:0] fg, bg;
    reg        de = 0;
    always @(posedge clk) begin
        if (hc[1:0] == 2) begin
            shift <= bits; de <= visible;
            fg <= colour(c[39], c[11:0], theme); bg <= colour(c[40], c[23:12], theme);
        end else shift <= {shift[5:0], 2'b00};
        rgb0 <= !de ? 12'h000 : (shift[7] ^ invert) ? fg : bg;
        rgb1 <= !de ? 12'h000 : (shift[6] ^ invert) ? fg : bg;
        if (DIAG && vc < 480 && hc >= 3 && hc < 323) begin
            if (vc[8:5] == 14) begin
                rgb0 <= {{4{hc[6]}}, {4{hc[5]}}, {4{hc[4]}}};
                rgb1 <= {{4{hc[6]}}, {4{hc[5]}}, {4{hc[4]}}};
            end
            if (vc < 2 || vc >= 478 || hc == 3 || hc == 322) begin rgb0 <= 12'hFFF; rgb1 <= 12'hFFF; end
        end
    end
endmodule
`default_nettype wire
