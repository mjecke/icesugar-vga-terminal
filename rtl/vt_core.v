// xterm-style escape-sequence interpreter.
//
// One state machine takes a byte from the FIFO, works out what it means, and
// carries out any memory work before taking the next byte.
//
// It runs on every second clock ('ce'), which gives its logic two clock periods
// to settle. The memories it uses are enabled by the same signal, so within this
// file one step behaves exactly like one clock.
`default_nettype none
module vt_core (
    input  wire        clk, rst,
    input  wire        ce,                 // high every second clock; memories use it too
    input  wire        rx_empty,
    input  wire [7:0]  rx_data,            // valid the clock after rx_pop
    output wire        rx_pop,
    output reg         screen,
    output wire        mem_on,             // lookup tables and scratch RAM needed this step
    output wire        m_rd,               // text memory read needed this step
    // text memory, address {line, column}
    output reg         m_we,
    output reg  [12:0] m_addr,
    output reg  [47:0] m_wdata,
    input  wire [47:0] m_q,
    // scratch RAM
    output reg  [7:0]  s_raddr,
    input  wire [15:0] s_q,
    output reg         s_we,
    output reg  [7:0]  s_waddr,
    output reg  [15:0] s_wdata,
    // lookup tables
    output wire [9:0]  key_addr,
    input  wire [15:0] key_q,
    output wire [7:0]  wide_addr,
    input  wire [15:0] wide_q,
    output wire [7:0]  pal_addr,
    input  wire [11:0] pal_q,
    // to the display
    output wire [5:0]  cur_row,
    output wire [6:0]  cur_col,
    output wire        cur_on,
    output reg  [2:0]  cur_style,
    output reg         invert
);
    localparam COLS = 80, ROWS = 60;
    initial s_we = 1'b0;                   // no stray write before reset takes hold
    localparam [9:0] G_UNKNOWN = 765, G_WIDE_L = 766, G_WIDE_R = 767;

    // -------------------------------------------------------- terminal state
    reg [5:0]  row, rt, rb;                // cursor row; scroll region top, bottom
    reg [6:0]  col;
    reg        wrapn;                      // cursor is past column 79, wrap pending
    reg        autowrap, insert, origin, lnm, show;
    reg        bold, dim, inv, hid, ital, under, strike, blnk;
    reg [1:0]  fg_t, bg_t;                 // colour type: 0 default, 1 palette, 2 RGB
    reg [11:0] fg_v, bg_v;
    reg        g0, g1, gl;                 // DEC line drawing in G0/G1; G1 active
    wire       dec_gfx = gl ? g1 : g0;

    // DECSC / DECRC, one slot per screen
    localparam SVW = 6 + 7 + 1 + 8 + 4 + 24 + 3 + 1;
    reg  [SVW-1:0] saved0, saved1;
    wire [SVW-1:0] save_word = {row, col, wrapn, bold, dim, inv, hid, ital, under, strike, blnk,
                                fg_t, bg_t, fg_v, bg_v, g0, g1, gl, origin};

    assign cur_row = row;
    assign cur_col = col;
    assign cur_on  = show;

    // ------------------------------------------- colours, resolved after SGR
    // 13 bits: bit 12 = 0, an RGB444 colour; bit 12 = 1, a default colour that the
    // display looks up in the current theme: 0 text, 1 bold, 2 background, 4 dim text
    localparam [12:0] D_FG = 13'h1000, D_BOLD = 13'h1001, D_BG = 13'h1002, D_DIM = 13'h1004;
    reg  [12:0] rfg, rbg;
    reg         pal_sel;
    assign pal_addr = pal_sel ? bg_v[7:0]
                              : {fg_v[7:4], fg_v[3] | (bold && fg_v[7:3] == 0), fg_v[2:0]};
    wire [11:0] fg_full  = (fg_t == 1) ? pal_q : fg_v;
    wire [12:0] w_bg     = inv ? rfg : rbg;
    wire [12:0] w_fg     = hid ? w_bg : inv ? rbg : rfg;
    wire [47:0] blank    = {7'd0, rbg[12], 1'b1, 15'd0, rbg[11:0], D_FG[11:0]};

    // ---------------------------------------------------------- state machine
    localparam [5:0]
        IDLE = 0,  DECODE = 1,  LOOK0 = 2,  LOOK1 = 3,  LOOK2 = 4,  LOOKEND = 5,
        PUT = 6,   PUT_MAP = 7, PUT_GOT = 8, PUT_W1 = 9, PUT_W2 = 10,
        LINEFEED = 11,
        ROT = 12,  ROT_T = 13,  ROT_NEXT = 14, TAB_CHK = 15, ROT_WR = 16, ROT_END = 17,
        CLR = 18,  CLR_GOT = 19, CLR_WR = 20,
        SHF = 21,  SHF_GOT = 22, SHF_RD = 23, SHF_LAT = 24, SHF_WR = 25,
        TAB = 26,  TAB_GOT = 27, TAB_CLR = 28,
        CSI_N = 29, CSI_X = 30,
        SGR_RD = 31, SGR_X = 32, COL0 = 33, COL1 = 34, COL2 = 35, COL3 = 36,
        MODE_RD = 37, MODE_X = 38, RESET = 39,
        CSI_W = 40, PRE = 41, LOOKP = 42;
    reg [5:0] st, ret;                     // ret: where a scroll or clear returns to

    localparam [2:0] P_TEXT = 0, P_ESC = 1, P_CSI = 2, P_STR = 3, P_SKIP = 4, P_G0 = 5, P_G1 = 6;
    reg [2:0]  ps;                         // parser state

    // UTF-8 and glyph lookup
    reg [20:0] cp;
    reg [1:0]  u_left;
    reg [9:0]  pos, step;
    reg [7:0]  wpos;
    reg        found;
    wire [9:0] try_k = pos | step;
    wire [7:0] try_w = wpos | step[7:0];
    assign key_addr  = try_k;
    assign wide_addr = try_w;
    reg [15:0] key;
    reg        far;                        // beyond the searchable range
    reg        zerow, is_brl, far_wide;    // facts about cp, registered in LOOKP
    always @(posedge clk) if (ce) begin
        // zero-width characters and C1 controls
        zerow <= cp < 21'hA0 || cp[20:4] >= 17'h0030 && cp[20:4] <= 17'h0036 ||
                 cp[20:4] == 17'h0200 && cp[3:0] >= 4'hB || cp[20:4] == 17'h0202 && cp[3:0] >= 4'hA && cp[3:0] != 4'hF ||
                 cp[20:4] == 17'h0206 && cp[3:0] <= 4 || cp[20:4] >= 17'h020D && cp[20:4] <= 17'h020F ||
                 cp[20:4] == 17'h0FE0 || cp == 21'hFEFF || cp[20:17] == 4'h7;
        is_brl   <= (cp[20:8] == 13'h028);
        far_wide <= (cp[20:8] == 13'h1F9 || cp[20:8] == 13'h1FA || cp[17]);
    end
    wire       is_wide = far ? far_wide : wpos[0];
    // Glyph being printed (kept for REP)
    reg [9:0]  glyph;
    reg        braille, wide, half;        // half: writing a wide character's right cell
    reg [6:0]  rep;

    // CSI collection
    reg [7:0]  final_b, prefix, inter;
    reg [13:0] pv, p0, p1;
    reg        pcolon;
    reg [5:0]  pn, pi;                     // number of parameters, index
    reg [6:0]  n;                          // p0, default 1, limited to 127
    wire [13:0] pv10 = {pv[10:0], 3'b000} + {pv[12:0], 1'b0} + b[3:0];

    // SGR
    reg [1:0]  tgt;                        // 38/48/58 in progress: 1 fg 2 bg 3 underline
    reg [1:0]  tm;                         // 0 expecting type, 1 index, 2 RGB, 3 ignore
    reg [1:0]  tk;
    reg        tcolon, ul_sub;
    reg [11:0] sh;
    wire [13:0] v      = s_q[13:0];
    wire [11:0] sh_nxt = {sh[7:0], v[7:4]};

    // scroll / clear / shift work registers
    reg [5:0]  r_top, r_bot, r_i, r_first;
    reg        r_down;
    reg [6:0]  r_n;
    reg [5:0]  c_row, c_end, line;
    reg [6:0]  c_col, c_ecol;
    reg [6:0]  x, sn;
    reg        s_ins;
    reg [47:0] hold;
    reg        t_back;
    reg [6:0]  t_n;

    wire [5:0] r_prev  = r_down ? r_i - 1'b1 : r_i + 1'b1;
    wire [5:0] r_last  = r_down ? r_top : r_bot;
    // Registered to shorten paths; row, col and the region are settled before CSI_X
    reg  [6:0] room, left_cur, left_all;
    always @(posedge clk) if (ce) begin
        room     <= 7'd80 - col;
        left_cur <= rb - row + 1'b1;       // rows from the cursor to the region's end
        left_all <= rb - rt + 1'b1;
    end
    reg  [6:0] n_room, n_cur, n_all;          // n limited to what is left
    always @(posedge clk) if (ce) begin
        n_room <= (n > room) ? room : n;
        n_cur  <= (n > left_cur) ? left_cur : n;
        n_all  <= (n > left_all) ? left_all : n;
    end
    wire [6:0] x_from  = s_ins ? x - sn : x + sn;
    wire [6:0] c_max   = (c_row == c_end) ? c_ecol : 7'd79;
    reg        in_region;

    reg  [7:0] b;
    assign mem_on = (st != IDLE);
    assign m_rd   = (st == SHF_RD);
    assign rx_pop = (st == IDLE) && !rx_empty;

    // Cursor movement arithmetic
    wire [5:0] lim_up = (row >= rt) ? rt : 6'd0;
    wire [5:0] lim_dn = (row <= rb) ? rb : 6'd59;
    wire [7:0] row_up = {2'b0, row} - n;
    wire [7:0] row_dn = {2'b0, row} + n;
    wire [7:0] col_rt = {1'b0, col} + n;
    wire [5:0] up_to_d = (row_up[7] || row_up[5:0] < lim_up) ? lim_up : row_up[5:0];
    wire [5:0] dn_to_d = (row_dn > lim_dn) ? lim_dn : row_dn[5:0];
    wire [6:0] m1     = n - 1'b1;                                  // first parameter, from 0
    wire [7:0] vrow   = m1 + (origin ? {1'b0, rt} : 7'd0);
    wire [5:0] vmax   = origin ? rb : 6'd59;
    wire [5:0] go_row_d = (vrow > vmax) ? vmax : vrow[5:0];
    reg  [5:0] up_to, dn_to, go_row;
    reg  [6:0] go_col, col_r_to, col_l_to, m2;
    always @(posedge clk) if (ce) begin
        up_to <= up_to_d; dn_to <= dn_to_d; go_row <= go_row_d;
        go_col   <= (m1 > 79) ? 7'd79 : m1;
        col_r_to <= (col_rt > 79) ? 7'd79 : col_rt[6:0];
        col_l_to <= (n > col) ? 7'd0 : col - n;
        m2       <= (p1 == 0) ? 7'd0 : (p1 > 80) ? 7'd79 : p1[6:0] - 1'b1;
    end

    reg  [5:0] new_rb;
    reg        region_ok;
    always @(posedge clk) if (ce) begin
        new_rb    <= (p1 == 0 || p1 > 60) ? 6'd59 : p1[5:0] - 1'b1;
        region_ok <= m1 < new_rb;
        in_region <= (row >= rt) && (row <= rb);
    end

    // -------------------------------------------------- shared memory requests
    always @* begin
        m_we    = 1'b0;
        m_addr  = {line, x};
        m_wdata = hold;
        s_raddr = {1'b0, screen, row};
        case (st)
            PUT_W1:  begin
                m_we    = 1'b1;
                m_addr  = {line, half ? col + 1'b1 : col};
                m_wdata = {7'd0, w_bg[12], w_fg[12], blnk, ital, strike, under, braille,
                           (half && glyph == G_WIDE_L) ? G_WIDE_R : half ? 10'd0 : glyph, w_bg[11:0], w_fg[11:0]};
            end
            CLR_WR:  begin m_we = (c_col <= c_max); m_addr = {line, c_col}; m_wdata = blank; end
            SHF_RD:  m_addr = {line, x_from};
            SHF_WR:  m_we = 1'b1;
            ROT:     s_raddr = {1'b0, screen, r_first};
            ROT_NEXT:s_raddr = {1'b0, screen, r_prev};
            CLR:     s_raddr = {1'b0, screen, c_row};
            TAB_GOT: s_raddr = 8'd160 + x;
            SGR_RD, MODE_RD: s_raddr = {3'b100, pi[4:0]};
            default: ;
        endcase
    end

    // Clear a run of cells; use with ret
    task clear(input [5:0] r1, input [6:0] c1, input [5:0] r2, input [6:0] c2);
        begin c_row <= r1; c_col <= c1; c_end <= r2; c_ecol <= c2; st <= CLR; end
    endtask
    // Scroll rows a..b by k lines
    task scroll(input [5:0] a, input [5:0] z, input down, input [6:0] k);
        begin
            r_top <= a; r_bot <= z; r_down <= down; r_n <= k;
            r_first <= down ? z : a; r_i <= down ? z : a;
            st <= ROT;
        end
    endtask
    task attrs_off;
        begin
            {bold, dim, inv, hid, ital, under, strike, blnk} <= 0;
            fg_t <= 0; bg_t <= 0;
        end
    endtask
    task print(input [9:0] g);
        begin glyph <= g; braille <= 0; wide <= 0; half <= 0; rep <= 0; st <= PUT; end
    endtask

    always @(posedge clk) if (ce) begin
        s_we <= 1'b0;
        case (st)
        IDLE: if (!rx_empty) st <= PRE;
        PRE:  begin b <= rx_data; st <= DECODE; end

        // ================================================= one received byte
        DECODE: begin
            st <= IDLE;
            if (ps == P_STR) begin                       // OSC, DCS...: skip the contents
                if (b == 8'h07 || b == 8'h18 || b == 8'h1A) ps <= P_TEXT;
                if (b == 8'h1B) ps <= P_ESC;
            end else if (u_left != 0) begin
                if (b[7:6] == 2'b10) begin
                    cp <= {cp[14:0], b[5:0]};
                    u_left <= u_left - 1'b1;
                    if (u_left == 1) st <= LOOKP;
                end else begin u_left <= 0; st <= DECODE; end   // broken character: drop it
            end else if (b[7:5] == 0) case (b[4:0])      // ---- control characters
                5'h08: begin wrapn <= 0; if (col != 0) col <= col - 1'b1; end
                5'h09: if (!wrapn) begin x <= col; t_back <= 0; t_n <= 1; st <= TAB; end
                5'h0A, 5'h0B, 5'h0C: begin
                    if (lnm) col <= 0;
                    // form feed clears the screen unless a program has asked for raw line feeds
                    if (lnm && b == 8'h0C) begin row <= 0; wrapn <= 0; ret <= IDLE; clear(0, 0, 59, 79); end
                    else begin ret <= IDLE; st <= LINEFEED; end
                end
                5'h0D: begin col <= 0; wrapn <= 0; end
                5'h0E: gl <= 1;
                5'h0F: gl <= 0;
                5'h18, 5'h1A: ps <= P_TEXT;
                5'h1B: ps <= P_ESC;
                default: ;
            endcase
            else case (ps)
                P_TEXT:
                    if (b == 8'h7F) ;
                    else if (!b[7]) print(dec_gfx && b >= 8'h60 ? b - 1'b1 : b - 8'h20);
                    else if (b >= 8'hC2 && b < 8'hE0) begin cp <= b[4:0]; u_left <= 1; end
                    else if (b[7:4] == 4'hE)          begin cp <= b[3:0]; u_left <= 2; end
                    else if (b >= 8'hF0 && b < 8'hF5) begin cp <= b[2:0]; u_left <= 3; end
                    else print(G_UNKNOWN);
                P_ESC: begin
                    ps <= P_TEXT;
                    case (b)
                        "[": begin ps <= P_CSI; prefix <= 0; inter <= 0; pv <= 0; p0 <= 0; p1 <= 0; pn <= 0; pcolon <= 0; end
                        "]", "P", "X", "^", "_": ps <= P_STR;
                        "(": ps <= P_G0;
                        ")": ps <= P_G1;
                        "#", "%", "*", "+", " ", "-", ".", "/": ps <= P_SKIP;
                        "7": if (screen) saved1 <= save_word; else saved0 <= save_word;
                        "8": begin {row, col, wrapn, bold, dim, inv, hid, ital, under, strike, blnk,
                                    fg_t, bg_t, fg_v, bg_v, g0, g1, gl, origin} <= screen ? saved1 : saved0;
                                   ret <= IDLE; st <= COL0; end
                        "D": begin ret <= IDLE; st <= LINEFEED; end
                        "E": begin col <= 0; ret <= IDLE; st <= LINEFEED; end
                        "M": begin
                            wrapn <= 0; ret <= IDLE;
                            if (row == rt) scroll(rt, rb, 1'b1, 1);
                            else if (row != 0) row <= row - 1'b1;
                        end
                        "H": begin s_we <= 1; s_waddr <= 8'd160 + col; s_wdata <= 1; end
                        "c": st <= RESET;
                        default: ;
                    endcase
                end
                P_G0:   begin g0 <= (b == "0"); ps <= P_TEXT; end
                P_G1:   begin g1 <= (b == "0"); ps <= P_TEXT; end
                P_SKIP: ps <= P_TEXT;
                P_CSI:
                    if (b >= "0" && b <= "9") pv <= (pv > 999) ? 14'h3FFF : pv10;
                    else if (b[7:4] == 2) inter <= b;
                    else if (b >= 8'h3C && b <= 8'h3F) prefix <= b;
                    else if (b[7]) ps <= P_TEXT;
                    else begin                           // ; : or the final byte
                        if (!pn[5]) begin
                            s_we <= 1; s_waddr <= {3'b100, pn[4:0]}; s_wdata <= {pcolon, 1'b0, pv};
                            pn <= pn + 1'b1;
                        end
                        if (pn == 0) p0 <= pv;
                        if (pn == 1) p1 <= pv;
                        pv <= 0;
                        pcolon <= (b == ":");
                        if (b != ";" && b != ":") begin final_b <= b; ps <= P_TEXT; st <= CSI_N; end
                    end
                default: ps <= P_TEXT;
            endcase
        end

        // ============================== character -> glyph, by binary search
        LOOKP: st <= LOOK0;
        LOOK0: begin
            far <= 0; braille <= 0; half <= 0; rep <= 0;
            key <= cp[15:0];
            if (cp[20:11] == 10'h03E) key <= {5'b11011, cp[10:0]};          // 1F000-1F7FF
            else if (cp[20:16] != 0) far <= 1;
            pos <= 0; wpos <= 0; found <= 0; step <= 10'd512;
            st <= LOOK1;
            if (zerow) st <= IDLE;
            if (is_brl) begin                                   // braille
                glyph <= {2'b00, cp[7:0]}; braille <= 1; wide <= 0; st <= PUT;
            end
        end
        LOOK1: st <= LOOK2;                              // tables are being read
        LOOK2: begin
            if (try_k < 768 && key_q <= key) begin pos <= try_k; found <= (key_q == key); end
            if (step[9:8] == 0 && wide_q <= key) wpos <= try_w;
            step <= step >> 1;
            st <= step[0] ? LOOKEND : LOOK1;
        end
        LOOKEND: begin
            wide  <= is_wide;
            glyph <= (found && !far) ? pos : is_wide ? G_WIDE_L : G_UNKNOWN;
            st <= PUT;
        end

        // ======================================= put the glyph at the cursor
        PUT:
            if (autowrap && (wrapn || (wide && col == 79))) begin
                wrapn <= 0; col <= 0; ret <= PUT; st <= LINEFEED;
            end else if (insert && !half) begin
                s_ins <= 1; sn <= wide ? 7'd2 : 7'd1; ret <= PUT_MAP; st <= SHF;
            end else st <= PUT_MAP;
        PUT_MAP: st <= PUT_GOT;
        PUT_GOT: begin line <= s_q[5:0]; st <= PUT_W1; end
        PUT_W1: begin
            if (wide && !half && col != 79) half <= 1;
            else st <= PUT_W2;
        end
        PUT_W2: begin
            half <= 0;
            if (col + (wide ? 7'd2 : 7'd1) > 79) begin col <= 79; wrapn <= autowrap; end
            else col <= col + (wide ? 7'd2 : 7'd1);
            if (rep != 0) begin rep <= rep - 1'b1; st <= PUT; end
            else st <= IDLE;
        end

        // ========================================================= line feed
        LINEFEED: begin
            wrapn <= 0;
            st <= ret;
            if (row == rb) scroll(rt, rb, 1'b0, 1);
            else if (row != ROWS-1) row <= row + 1'b1;
        end

        // =========================== scroll a region by rotating its line map
        ROT:      st <= ROT_T;
        ROT_T:    begin line <= s_q[5:0]; st <= (r_first == r_last) ? ROT_END : ROT_NEXT; end
        ROT_NEXT: st <= ROT_WR;
        ROT_WR: begin
            s_we <= 1; s_waddr <= {1'b0, screen, r_i}; s_wdata <= s_q[5:0];
            r_i <= r_prev;
            st <= (r_prev == r_last) ? ROT_END : ROT_NEXT;
        end
        ROT_END: begin                                   // reuse the line scrolled out, blanked
            s_we <= 1; s_waddr <= {1'b0, screen, r_last}; s_wdata <= line;
            c_row <= r_last; c_end <= r_last; c_col <= 0; c_ecol <= 79;
            r_n <= r_n - 1'b1; r_i <= r_first;
            st <= CLR_WR;
        end

        // ============================================================= clear
        CLR:     if (!s_we) st <= CLR_GOT;
        CLR_GOT: begin line <= s_q[5:0]; st <= CLR_WR; end
        CLR_WR:
            if (c_col > c_max) begin
                c_col <= 0;
                if (c_row != c_end) begin c_row <= c_row + 1'b1; st <= CLR; end
                else if (r_n != 0) st <= ROT;
                else st <= ret;
            end else c_col <= c_col + 1'b1;

        // ============================ insert / delete characters in the line
        SHF:     begin x <= s_ins ? 7'd79 : col; st <= SHF_GOT; end
        SHF_GOT: begin line <= s_q[5:0]; st <= SHF_RD; end
        SHF_RD:
            if (s_ins ? (x < col + sn) : (x + sn > 79)) begin
                c_row <= row; c_end <= row;
                c_col  <= s_ins ? col : x;
                c_ecol <= s_ins ? col + sn - 1'b1 : 7'd79;
                st <= CLR_WR;
            end else st <= SHF_LAT;
        SHF_LAT: begin hold <= m_q; st <= SHF_WR; end
        SHF_WR: begin x <= s_ins ? x - 1'b1 : x + 1'b1; st <= SHF_RD; end

        // ============================================================== tabs
        TAB: begin                                       // step one column, then look for a stop
            if (t_n == 0 || x == (t_back ? 7'd0 : 7'd79)) begin col <= x; st <= IDLE; end
            else begin x <= t_back ? x - 1'b1 : x + 1'b1; st <= TAB_GOT; end
        end
        TAB_GOT: st <= TAB_CHK;
        TAB_CHK: begin if (s_q[0]) t_n <= t_n - 1'b1; st <= TAB; end
        TAB_CLR: begin                                   // write all stops: none, or every 8
            s_we <= 1; s_waddr <= 8'd160 + x; s_wdata <= t_back && x[2:0] == 0;
            x <= x + 1'b1;
            if (x == 79) st <= t_back ? COL0 : IDLE;
        end

        // ==================================================== CSI sequences
        CSI_N: begin
            n  <= (p0 == 0) ? 7'd1 : (p0 > 127) ? 7'd127 : p0[6:0];
            pi <= 0; tgt <= 0; ul_sub <= 0;
            st <= CSI_W;
        end
        CSI_W: begin pi <= 1; if (pi != 0) begin pi <= 0; st <= CSI_X; end end   // targets settle
        CSI_X: begin
            st <= IDLE; ret <= IDLE;
            if (inter == " " && final_b == "q") cur_style <= (p0 > 6) ? 3'd0 : p0[2:0];
            else if (inter == "!" && final_b == "p") begin            // soft reset
                attrs_off; insert <= 0; origin <= 0; show <= 1; autowrap <= 1; rt <= 0; rb <= 59;
                {g0, g1, gl} <= 0; saved0 <= 0; saved1 <= 0; cur_style <= 0;
                st <= COL0;
            end else if (inter != 0) ;
            else if (prefix == "?") case (final_b)
                "h", "l": st <= MODE_RD;
                "J", "K": begin prefix <= 0; st <= CSI_X; end
                default: ;
            endcase
            else if (prefix == 0) case (final_b)
                "A": begin row <= up_to; wrapn <= 0; end
                "B", "e": begin row <= dn_to; wrapn <= 0; end
                "C", "a": begin col <= col_r_to; wrapn <= 0; end
                "D": begin col <= col_l_to; wrapn <= 0; end
                "E": begin row <= dn_to; col <= 0; wrapn <= 0; end
                "F": begin row <= up_to; col <= 0; wrapn <= 0; end
                "G", "`": begin col <= go_col; wrapn <= 0; end
                "H", "f": begin row <= go_row; col <= m2; wrapn <= 0; end
                "d": begin row <= go_row; wrapn <= 0; end
                "I": if (!wrapn) begin x <= col; t_back <= 0; t_n <= n; st <= TAB; end
                "Z": begin wrapn <= 0; x <= col; t_back <= 1; t_n <= n; st <= TAB; end
                "J": case (p0)
                    0: clear(row, wrapn ? 7'd80 : col, 59, 79);
                    1: clear(0, 0, row, col);
                    2: clear(0, 0, 59, 79);
                    default: ;
                endcase
                "K": case (p0)
                    0: clear(row, wrapn ? 7'd80 : col, row, 79);
                    1: clear(row, 0, row, col);
                    2: clear(row, 0, row, 79);
                    default: ;
                endcase
                "X": begin wrapn <= 0; clear(row, col, row, col + n_room - 1'b1); end
                "@": begin wrapn <= 0; s_ins <= 1; sn <= n_room; st <= SHF; end
                "P": begin wrapn <= 0; s_ins <= 0; sn <= n_room; st <= SHF; end
                "L", "M": if (in_region) begin
                    col <= 0; wrapn <= 0;
                    scroll(row, rb, final_b == "L", n_cur);
                end
                "S": scroll(rt, rb, 1'b0, n_all);
                "T": if (pn == 1) scroll(rt, rb, 1'b1, n_all);
                "b": begin rep <= n - 1'b1; st <= PUT; end
                "g": if (p0 == 0) begin s_we <= 1; s_waddr <= 8'd160 + col; s_wdata <= 0; end
                     else if (p0 == 3) begin x <= 0; t_back <= 0; st <= TAB_CLR; end
                "h", "l": st <= MODE_RD;
                "m": st <= SGR_RD;
                "r": if (region_ok) begin
                    rt <= m1[5:0]; rb <= new_rb;
                    row <= origin ? m1[5:0] : 6'd0; col <= 0; wrapn <= 0;
                end
                "s": if (screen) saved1 <= save_word; else saved0 <= save_word;
                "u": begin {row, col, wrapn, bold, dim, inv, hid, ital, under, strike, blnk,
                            fg_t, bg_t, fg_v, bg_v, g0, g1, gl, origin} <= screen ? saved1 : saved0;
                           st <= COL0; end
                default: ;
            endcase
        end

        // ================================================ SGR: colours, styles
        SGR_RD: st <= SGR_X;
        SGR_X: begin
            pi <= pi + 1'b1;
            st <= (pi + 1'b1 == pn) ? COL0 : SGR_RD;
            if (s_q[15] || (tgt != 0 && !tcolon)) begin  // ---- part of an extended colour
                if (tgt == 0) begin if (ul_sub) under <= (v != 0); ul_sub <= 0; end
                else case (tm)
                    0: begin
                        tcolon <= s_q[15]; tk <= 0;
                        tm <= (v == 5) ? 2'd1 : (v == 2) ? 2'd2 : 2'd3;
                        if (v != 5 && v != 2 && !s_q[15]) tgt <= 0;
                    end
                    1: begin
                        if (tgt == 1) begin fg_t <= 1; fg_v <= v[7:0]; end
                        if (tgt == 2) begin bg_t <= 1; bg_v <= v[7:0]; end
                        tm <= 3; if (!tcolon) tgt <= 0;
                    end
                    // r, g, b; the colon form may have a colour-space number first
                    2: begin
                        sh <= sh_nxt; tk <= tk + 1'b1;
                        if (tk >= 2) begin
                            if (tgt == 1) begin fg_t <= 2; fg_v <= sh_nxt; end
                            if (tgt == 2) begin bg_t <= 2; bg_v <= sh_nxt; end
                            if (tcolon) tk <= 2; else tgt <= 0;
                        end
                    end
                    default: ;
                endcase
            end else begin
                tgt <= 0; tm <= 0; tcolon <= 0; ul_sub <= 0;
                if (v[13:7] == 0) case (v[6:0])
                    0:  attrs_off;
                    1:  bold <= 1;
                    2:  dim <= 1;
                    3:  ital <= 1;
                    4:  begin under <= 1; ul_sub <= 1; end
                    5, 6: blnk <= 1;
                    7:  inv <= 1;
                    8:  hid <= 1;
                    9:  strike <= 1;
                    21: under <= 1;
                    22: begin bold <= 0; dim <= 0; end
                    23: ital <= 0;
                    24: under <= 0;
                    25: blnk <= 0;
                    27: inv <= 0;
                    28: hid <= 0;
                    29: strike <= 0;
                    30, 31, 32, 33, 34, 35, 36, 37: begin fg_t <= 1; fg_v <= v[6:0] - 7'd30; end
                    40, 41, 42, 43, 44, 45, 46, 47: begin bg_t <= 1; bg_v <= v[6:0] - 7'd40; end
                    90, 91, 92, 93, 94, 95, 96, 97: begin fg_t <= 1; fg_v <= v[6:0] - 7'd82; end
                    100, 101, 102, 103, 104, 105, 106, 107: begin bg_t <= 1; bg_v <= v[6:0] - 7'd92; end
                    38: tgt <= 1;
                    48: tgt <= 2;
                    58: tgt <= 3;
                    39: fg_t <= 0;
                    49: bg_t <= 0;
                    default: ;
                endcase
            end
        end
        // Turn the current colours into RGB
        COL0: begin pal_sel <= 0; st <= COL1; end
        COL1: begin pal_sel <= 1; st <= COL2; end
        COL2: begin
            if (fg_t == 0) rfg <= dim ? D_DIM : bold ? D_BOLD : D_FG;
            else rfg <= dim ? {2'b00, fg_full[11:9], 1'b0, fg_full[7:5], 1'b0, fg_full[3:1]} : {1'b0, fg_full};
            st <= COL3;
        end
        COL3: begin rbg <= (bg_t == 0) ? D_BG : {1'b0, (bg_t == 1) ? pal_q : bg_v}; st <= ret; end

        // ===================================================== set/reset mode
        MODE_RD: if (pi == pn) st <= IDLE; else st <= MODE_X;
        MODE_X: begin
            pi <= pi + 1'b1; st <= MODE_RD; ret <= MODE_RD;
            if (prefix == 0) case (v)
                4:  insert <= (final_b == "h");
                20: lnm    <= (final_b == "h");
                default: ;
            endcase
            else case (v)
                5:  invert   <= (final_b == "h");
                6:  begin origin <= (final_b == "h"); row <= (final_b == "h") ? rt : 6'd0; col <= 0; wrapn <= 0; end
                7:  autowrap <= (final_b == "h");
                25: show     <= (final_b == "h");
                1048: if (final_b == "h") begin if (screen) saved1 <= save_word; else saved0 <= save_word; end
                      else begin {row, col, wrapn, bold, dim, inv, hid, ital, under, strike, blnk,
                                  fg_t, bg_t, fg_v, bg_v, g0, g1, gl, origin} <= screen ? saved1 : saved0; st <= COL0; end
                47, 1047, 1049:
                    if (final_b == "h") begin
                        if (v == 1049 && !screen) saved0 <= save_word;
                        if (!screen) clear(0, 0, 59, 79);
                        screen <= 1;
                    end else begin
                        if (v == 1049) begin
                            {row, col, wrapn, bold, dim, inv, hid, ital, under, strike, blnk,
                             fg_t, bg_t, fg_v, bg_v, g0, g1, gl, origin} <= saved0;
                            st <= COL0;
                        end
                        screen <= 0;
                    end
                default: ;
            endcase
        end

        // ======================================================== full reset
        RESET: begin                                     // LNM (LF = CR+LF) is left as it was
            row <= 0; col <= 0; wrapn <= 0; rt <= 0; rb <= 59; screen <= 0;
            attrs_off; insert <= 0; origin <= 0; autowrap <= 1; show <= 1;
            {g0, g1, gl} <= 0; saved0 <= 0; saved1 <= 0; cur_style <= 0; invert <= 0;
            rbg <= D_BG; rfg <= D_FG; r_n <= 0; rep <= 0;
            glyph <= 0; braille <= 0; wide <= 0; half <= 0;
            x <= 0; t_back <= 1; ret <= CLR; st <= TAB_CLR;
            c_row <= 0; c_col <= 0; c_end <= 59; c_ecol <= 79;
        end
        default: st <= IDLE;
        endcase

        // After a reset's clear, 'ret' must not loop back into CLR
        if (st == CLR && ret == CLR) ret <= IDLE;

        if (rst) begin
            st <= RESET; ps <= P_TEXT; u_left <= 0; lnm <= 1; s_we <= 0;
        end
    end
endmodule
`default_nettype wire
