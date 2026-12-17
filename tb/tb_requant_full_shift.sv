`timescale 1ns/1ps
module tb_requant_full_shift;
 logic clk=0, rst_n=0, in_valid=0, relu=0;
 logic signed [31:0] acc_in=0,bias=0;
 logic [15:0] mult=0;
 logic [5:0] shift=0;
 wire out_valid,sat_hit;
 wire signed [7:0] y_out;
 requant #(.LANES(1)) dut (.clk(clk),.rst_n(rst_n),.en(1'b1),.in_valid(in_valid),.acc_in(acc_in),.bias(bias),.mult(mult),.shift(shift),.relu(relu),.out_valid(out_valid),.y_out(y_out),.sat_hit(sat_hit));
 always #5 clk=~clk;
 longint signed expected [0:767];
 bit expected_sat [0:767];
 int sent=0,got=0,errors=0;
 longint signed rounded,lo;
 always @(negedge clk) if(rst_n && out_valid) begin
   if(got>=sent) $fatal(1,"extra output");
   if(longint'(y_out) !== expected[got] || sat_hit !== expected_sat[got]) begin
     if(errors<5) $display("case=%0d relu=%0d shift=%0d got=%0d expected=%0d",(got/64)%6,got/384,got%64,y_out,expected[got]);
     errors++;
   end
   got++;
 end
 initial begin
   repeat(2) @(negedge clk); rst_n=1;
   for(int r=0;r<2;r++) for(int j=0;j<6;j++) for(int s=0;s<64;s++) begin
     @(posedge clk); #1;
     case(j)
       0:begin acc_in=32'sh7fff_ffff; bias=32'sh7fff_ffff; mult=16'hffff; end
       1:begin acc_in=32'sh8000_0000; bias=32'sh8000_0000; mult=16'hffff; end
       2:begin acc_in=-32'sd3; bias=0; mult=1; end
       3:begin acc_in=32'sd3; bias=0; mult=1; end
       4:begin acc_in=0; bias=0; mult=1; end
       5:begin acc_in=-32'sd511; bias=32'sd4; mult=7; end
     endcase
     relu=(r!=0); shift=6'(s); in_valid=1;
     rounded=(longint'(acc_in)+longint'(bias))*longint'(mult);
     if(s!=0) rounded=(rounded+(64'sd1<<(s-1)))>>>s;
     lo=r==0 ? -128 : 0;
     expected_sat[sent]=rounded<lo || rounded>127;
     expected[sent]=rounded<lo ? lo : rounded>127 ? 127 : rounded;
     sent++;
   end
   @(posedge clk); #1; in_valid=0;
   repeat(6) @(posedge clk);
   if(got!=sent || errors!=0) $fatal(1,"full shift sweep: %0d/%0d results, %0d mismatches",got,sent,errors);
   $display("PASS: %0d full-shift requant results and saturation flags",got); $finish;
 end
endmodule
