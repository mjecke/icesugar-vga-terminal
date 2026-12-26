// Self-check: sends one line of hex counters per second, at the selected baud rate.
//   T  seconds since the FPGA was configured (goes back to 0 if it reloads)
//   H  lines whose hsync period was not exactly LINE clocks
//   V  frames whose length was not exactly 525 lines
//   m,M  lowest and highest count of system clocks in 65536 clocks of the internal
//        12 MHz oscillator, over the last second (steady clock: nearly equal)
//   N  bytes received   R  cursor row   C  cursor column
`default_nettype none
module health #(parameter CLK_HZ = 12_000_000, LINE = 400) (
    input wire clk, hs, vs,
    input wire [31:0] status,
    input wire [10:0] div,
    output reg tx
);
    initial tx = 1'b1;
    // sync checks
    reg hs1 = 1, vs1 = 1, seen = 0, vseen = 0;
    reg [15:0] per = 0, lines = 0, he = 0, ve = 0;
    wire hf = hs1 & ~hs, vf = vs1 & ~vs;
    always @(posedge clk) begin
        hs1 <= hs; vs1 <= vs;
        per <= hf ? 16'd1 : per + 1'b1;
        if (hf) begin seen <= 1; if (seen && per != LINE) he <= he + 1'b1; end
        if (vf) begin vseen <= 1; if (vseen && lines != 525) ve <= ve + 1'b1; end
        lines <= vf ? {15'd0, hf} : lines + hf;
    end
    // clock against the internal oscillator
    reg [16:0] od = 0; wire osc;
    (* ROUTE_THROUGH_FABRIC = 1 *)         // the direct route uses the vga_g[3] pin block
    SB_HFOSC #(.CLKHF_DIV("0b10")) osci (.CLKHFPU(1'b1), .CLKHFEN(1'b1), .CLKHF(osc));
    always @(posedge osc) od <= od + 1'b1;
    reg [2:0] os = 0; reg [19:0] cnt = 0, lo = 20'hFFFFF, hi = 0; reg [1:0] skip = 3; reg clr = 0;
    always @(posedge clk) begin
        os <= {os[1:0], od[16]};
        cnt <= cnt + 1'b1;
        if (os[2] != os[1]) begin
            cnt <= 0;
            if (skip != 0) skip <= skip - 1'b1;
            else begin if (cnt < lo) lo <= cnt; if (cnt > hi) hi <= cnt; end
        end
        if (clr) begin lo <= 20'hFFFFF; hi <= 0; end
    end
    // report
    reg [24:0] sec = 0; reg [15:0] t = 0;
    reg [143:0] snap = 0;
    reg [5:0] idx = 63; reg [3:0] nb = 0; reg [10:0] dv = 0; reg [8:0] sh = 9'h1FF;
    reg [7:0] ch; reg hexd;
    // text: Ttttt Hhhhh Vvvvv mxxxxx Mxxxxx Nnnnn Rrr Ccc CR LF
    always @* begin
        hexd = 1; ch = 8'h20;
        case (idx)
            0: ch = "T"; 5: ch = " "; 6: ch = "H"; 11: ch = " "; 12: ch = "V"; 17: ch = " ";
            18: ch = "m"; 24: ch = " "; 25: ch = "M"; 31: ch = " "; 32: ch = "N"; 37: ch = " "; 38: ch = "R"; 41: ch = " ";
            42: ch = "C"; 45: ch = 8'h0D; 46: ch = 8'h0A;
            default: begin hexd = 0; ch = (snap[143:140] < 10) ? 8'h30 + snap[143:140] : 8'h37 + snap[143:140]; end
        endcase
    end
    always @(posedge clk) begin
        clr <= 0;
        sec <= (sec == CLK_HZ-1) ? 25'd0 : sec + 1'b1;
        if (sec == CLK_HZ-1) begin
            t <= t + 1'b1; clr <= 1; idx <= 0; nb <= 0; dv <= 0;
            snap <= {t, he, ve, lo, hi, status[31:16], status[15:0], 24'd0};
        end else if (idx < 47) begin
            if (dv != 0) dv <= dv - 1'b1;
            else begin
                dv <= div - 1'b1;
                if (nb == 0) begin tx <= 0; sh <= {1'b1, ch}; nb <= 1; if (!hexd) snap <= snap << 4; end
                else begin tx <= sh[0]; sh <= {1'b1, sh[8:1]}; nb <= (nb == 10) ? 4'd0 : nb + 1'b1; if (nb == 10) idx <= idx + 1'b1; end
            end
        end else tx <= 1'b1;
    end
endmodule
`default_nettype wire
