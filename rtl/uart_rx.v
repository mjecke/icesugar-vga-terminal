// 8N1 UART receiver. Samples each bit once, at its centre.
// 'data' is stable from the 'valid' pulse until the next byte completes.
`default_nettype none
module uart_rx (
    input  wire       clk,
    input  wire [10:0] div,      // clocks per bit; may change at any time
    input  wire       rst,
    input  wire       rx,
    output reg  [7:0] data,
    output reg        valid      // one-clock pulse per good byte
);
    reg [1:0]   sync = 2'b11;    // metastability guard
    reg [10:0]  tick = 0;
    reg [3:0]   nbit = 0;        // 0 = idle, 1 = start, 2..9 = data, 10 = stop,
                                 // 11 = bad stop, wait for idle line
    reg [7:0]   sh   = 0;
    wire        rxs  = sync[1];

    always @(posedge clk) begin
        sync  <= {sync[0], rx};
        valid <= 1'b0;
        if (rst) nbit <= 0;
        else if (nbit == 0) begin
            tick <= div[10:1] - 1'b1;
            if (!rxs) nbit <= 1;
        end else if (nbit == 11) begin
            if (rxs) nbit <= 0;
        end else if (tick != 0) tick <= tick - 1'b1;
        else begin
            tick <= div - 1'b1;
            nbit <= nbit + 1'b1;
            if (nbit == 1) begin
                if (rxs) nbit <= 0;              // glitch, not a start bit
            end else if (nbit == 10) begin
                nbit <= rxs ? 4'd0 : 4'd11;      // drop bytes with a bad stop bit
                if (rxs) begin
                    data  <= sh;
                    valid <= 1'b1;
                end
            end else sh <= {rxs, sh[7:1]};
        end
    end
endmodule
`default_nettype wire
