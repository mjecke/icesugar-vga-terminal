// iCESugar v1.5 (iCE40UP5K-SG48) top level: clock, reset, pins.
//
// Everything runs directly from the board's 12 MHz crystal clock. Two pixels are
// sent per clock, one on each edge, giving a 24 MHz pixel rate (57 Hz refresh).
// The PLL is deliberately not used: with a design this size it kept losing lock.
`default_nettype none
module top #(
    parameter DIAG           = 0,          // 1: border and colour bars over the picture
    parameter TELEMETRY      = 0           // 1: report health on uart_tx once a second
) (
    input  wire       clk12,      // 12 MHz from iCELink (jumper J1)
    input  wire       uart_rx,    // from USB serial    (jumper J5)
    output wire       uart_tx,
    input  wire [3:0] sw_n,       // DIP switches 1..4 (jumpers on PMOD4), 0 = ON
    output wire [3:0] vga_r, vga_g, vga_b,
    output wire       vga_hs, vga_vs,
    output wire       led_r, led_g
);
    localparam CLK_HZ = 12_000_000;
    wire clk;
    SB_GB_IO #(.PIN_TYPE(6'b0000_01)) clkpin (.PACKAGE_PIN(clk12), .GLOBAL_BUFFER_OUTPUT(clk));

    // Reset for the first 5 ms
    reg [15:0] boot = 0;
    reg        rst  = 1'b1;
    reg [22:0] beat = 0;
    always @(posedge clk) begin
        beat <= beat + 1'b1;
        if (rst) begin boot <= boot + 1'b1; if (&boot) rst <= 1'b0; end
    end
    // LEDs are active low: 1 = off. For a green heartbeat, swap the two led_g lines.
    // assign led_g = ~(beat[22:20] == 0);
    assign led_g = 1'b1;
    assign led_r = 1'b1;

    // ------------------------------------------------------------ DIP switches
    // Read every 22 ms, which ignores contact bounce. Changes apply at once.
    reg [3:0] sw_a = 4'hF, sw_b = 4'hF, sw = 4'h0;     // sw: 1 = ON, sw[0] = switch 1
    always @(posedge clk) begin
        sw_a <= sw_n; sw_b <= sw_a;
        if (rst || beat[17:0] == 0) sw <= ~sw_b;
    end

    reg [10:0] baud_div;                   // 12 MHz / baud rate
    always @(posedge clk) case (sw[1:0])   // {switch 2, switch 1}
        2'b00: baud_div <= 104;            // 115200
        2'b01: baud_div <= 1250;           // 9600
        2'b10: baud_div <= 26;             // 460800
        2'b11: baud_div <= 13;             // 921600
    endcase

    reg [47:0] theme;                      // RGB444:  dim      back     bold     text
    always @(posedge clk) case (sw[3:2])   // {switch 4, switch 3}
        2'b00: theme <= {12'h666, 12'h000, 12'hFFF, 12'hCCC};    // grey on black
        2'b01: theme <= {12'h171, 12'h000, 12'hAFA, 12'h3E3};    // green
        2'b10: theme <= {12'h850, 12'h000, 12'hFD7, 12'hFA0};    // amber
        2'b11: theme <= {12'h888, 12'hFFF, 12'h000, 12'h333};    // dark on white
    endcase

    wire [11:0] rgb0, rgb1;                // left and right pixel of each pair
    wire [31:0] status;
    serial_terminal #(
        .DIAG(DIAG)
    ) term (
        .clk(clk), .rst(rst), .uart_rx(uart_rx), .baud_div(baud_div), .theme(theme),
        .rgb0(rgb0), .rgb1(rgb1), .vga_hs(vga_hs), .vga_vs(vga_vs), .status(status)
    );

    // Double-data-rate outputs: the pin shows D_OUT_0 while the clock is high and
    // D_OUT_1 while it is low. D_OUT_1 is taken half a clock later, hence rgb1_d.
    reg [11:0] rgb1_d;
    always @(posedge clk) rgb1_d <= rgb1;
    wire [11:0] pins;
    assign {vga_r, vga_g, vga_b} = pins;
    genvar i;
    generate for (i = 0; i < 12; i = i + 1) begin : ddr
        SB_IO #(.PIN_TYPE(6'b0100_01)) io (
            .PACKAGE_PIN(pins[i]), .OUTPUT_CLK(clk), .CLOCK_ENABLE(1'b1),
            .D_OUT_0(rgb0[i]), .D_OUT_1(rgb1_d[i]));
    end endgenerate

    generate if (TELEMETRY) begin : g_tm
        health #(.CLK_HZ(CLK_HZ), .LINE(400)) h (
            .clk(clk), .hs(vga_hs), .vs(vga_vs), .status(status), .div(baud_div), .tx(uart_tx));
    end else assign uart_tx = 1'b1;
    endgenerate
endmodule
`default_nettype wire
