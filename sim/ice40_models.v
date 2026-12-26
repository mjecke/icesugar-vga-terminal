// Minimal simulation models of the iCE40 cells used by the design.
module SB_GB_IO #(parameter [5:0] PIN_TYPE = 0) (input PACKAGE_PIN, output GLOBAL_BUFFER_OUTPUT);
    assign GLOBAL_BUFFER_OUTPUT = PACKAGE_PIN;
endmodule
// Double-data-rate output pin
module SB_IO #(parameter [5:0] PIN_TYPE = 0) (
    output PACKAGE_PIN, input OUTPUT_CLK, CLOCK_ENABLE, D_OUT_0, D_OUT_1);
    reg q0 = 0, q1 = 0;
    always @(posedge OUTPUT_CLK) q0 <= D_OUT_0;
    always @(negedge OUTPUT_CLK) q1 <= D_OUT_1;
    assign PACKAGE_PIN = OUTPUT_CLK ? q0 : q1;
endmodule
module SB_SPRAM256KA (
    input [13:0] ADDRESS, input [15:0] DATAIN, input [3:0] MASKWREN,
    input WREN, CHIPSELECT, CLOCK, STANDBY, SLEEP, POWEROFF, output reg [15:0] DATAOUT);
    reg [15:0] mem [0:16383];
    always @(posedge CLOCK) if (CHIPSELECT) begin
        if (WREN) begin mem[ADDRESS] <= DATAIN; DATAOUT <= 16'hDEAD; end   // output is undefined after a write
        else DATAOUT <= mem[ADDRESS];
    end
endmodule
