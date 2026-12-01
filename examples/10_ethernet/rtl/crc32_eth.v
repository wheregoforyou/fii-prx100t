// =============================================================================
// Module  : crc32_eth
`timescale 1ns/1ps
// Function: 以太网 FCS（CRC-32）
//           多项式 0x04C11DB7（反射形式 0xEDB88320）
//           初值 0xFFFFFFFF，结果取反后即 FCS
//
// 用法：
//   init 拉高一拍开始一帧 → 每来一个字节给 en 一拍 → 帧末取 ~crc 即为 FCS
//   接收侧：把收到的 FCS 4 字节也喂进去，最终结果应等于 32'hDEBB20E3（magic）
// =============================================================================
module crc32_eth (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        init,      // 1: 重新开始一帧（装载 FFFFFFFF）
    input  wire        en,        // 1: 吃进 data_in 一个字节
    input  wire [7:0]  data_in,
    output reg  [31:0] crc        // 未取反的 LFSR 值
);

    // 单字节 CRC 推进（反射算法，低位先算）
    function [31:0] crc_byte;
        input [31:0] c_in;
        input [7:0]  d;
        integer i;
        reg [31:0] c;
        begin
            c = c_in ^ {24'h000000, d};
            for (i = 0; i < 8; i = i + 1) begin
                if (c[0])
                    c = (c >> 1) ^ 32'hEDB88320;
                else
                    c = (c >> 1);
            end
            crc_byte = c;
        end
    endfunction

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            crc <= 32'hFFFFFFFF;
        else if (init)
            crc <= 32'hFFFFFFFF;
        else if (en)
            crc <= crc_byte(crc, data_in);
    end

endmodule
