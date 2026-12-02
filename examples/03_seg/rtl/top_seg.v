// =============================================================================
// Module  : top_seg
`timescale 1ns/1ps
// Function: 6 位数码管显示示例 —— 十进制 BCD 计数器（0 ~ 999999）
//
//   · 直接用 BCD 计数（6 个十进制位，不用二进制转 BCD 的组合除法）
//   · 每秒 +1，到 999999 后回绕到 000000
//   · 动态扫描显示（每位 1kHz，整屏约 166Hz 无闪烁）
//
//   本板实测极性（依据原理图）：
//     数码管 LG3661BH 为**共阳**，段线经 R67~R74 串阻接 SEG_PA..PG
//        → 段低有效（SEG_ACTIVE_LOW=1）
//     位选由 NDS336P（P 沟道 MOS）高边开关驱动，栅极经 2K 接 SEG_3V3_D0..D5
//        → P-MOS 栅极拉低导通，位选低有效（DIG_ACTIVE_LOW=1）
// =============================================================================
module top_seg #(
    parameter integer CLK_HZ         = 50_000_000,
    parameter integer STEP_HZ        = 1,          // 计数步进频率（Hz，1 秒一次）
    parameter         SEG_ACTIVE_LOW = 1,          // 段极性：1 = 低有效（本板共阳）
    parameter         DIG_ACTIVE_LOW = 1           // 位选极性：1 = 低有效（P-MOS 高边）
)(
    input  wire       sys_clk,      // 50 MHz 晶振
    output wire [6:0] seg,          // A..G
    output wire [5:0] dig_sel,      // D0..D5（D0 = 最右位）
    output wire       dp
);

    // -------------------------------------------------------------------------
    // 上电复位（板上无外部复位键）
    // -------------------------------------------------------------------------
    reg [7:0] por_cnt = 8'd0;
    always @(posedge sys_clk) begin
        if (por_cnt != 8'hFF)
            por_cnt <= por_cnt + 8'd1;
    end
    wire rst_n = (por_cnt == 8'hFF);

    // -------------------------------------------------------------------------
    // 秒脉冲
    // -------------------------------------------------------------------------
    localparam integer STEP_CYC = CLK_HZ / STEP_HZ;

    reg [31:0] step_cnt;
    reg        tick;
    always @(posedge sys_clk or negedge rst_n) begin
        if (!rst_n) begin
            step_cnt <= 32'd0;
            tick     <= 1'b0;
        end else if (step_cnt == STEP_CYC - 1) begin
            step_cnt <= 32'd0;
            tick     <= 1'b1;
        end else begin
            step_cnt <= step_cnt + 32'd1;
            tick     <= 1'b0;
        end
    end

    // -------------------------------------------------------------------------
    // BCD 计数：6 个十进制位打包成 24 bit，{万位...个位}
    //   每位 4 bit，取值 0~9；进位条件是"低所有位都是 9"
    // -------------------------------------------------------------------------
    reg [23:0] bcd_val;

    wire [3:0] d0 = bcd_val[3:0];      // 个位
    wire [3:0] d1 = bcd_val[7:4];      // 十位
    wire [3:0] d2 = bcd_val[11:8];     // 百位
    wire [3:0] d3 = bcd_val[15:12];    // 千位
    wire [3:0] d4 = bcd_val[19:16];    // 万位
    wire [3:0] d5 = bcd_val[23:20];    // 十万位

    wire c0 = (d0 == 4'd9);                    // 个位满 → 进位
    wire c1 = c0 & (d1 == 4'd9);               // 十位满
    wire c2 = c1 & (d2 == 4'd9);               // 百位满
    wire c3 = c2 & (d3 == 4'd9);               // 千位满
    wire c4 = c3 & (d4 == 4'd9);               // 万位满

    always @(posedge sys_clk or negedge rst_n) begin
        if (!rst_n) begin
            bcd_val <= 24'd0;
        end else if (tick) begin
            bcd_val[3:0]   <= c0 ? 4'd0 : d0 + 4'd1;
            bcd_val[7:4]   <= c0 ? (c1 ? 4'd0 : d1 + 4'd1) : d1;
            bcd_val[11:8]  <= c1 ? (c2 ? 4'd0 : d2 + 4'd1) : d2;
            bcd_val[15:12] <= c2 ? (c3 ? 4'd0 : d3 + 4'd1) : d3;
            bcd_val[19:16] <= c3 ? (c4 ? 4'd0 : d4 + 4'd1) : d4;
            bcd_val[23:20] <= c4 ? ((d5 == 4'd9) ? 4'd0 : d5 + 4'd1) : d5;
        end
    end

    // -------------------------------------------------------------------------
    // 扫描显示（BCD 每位 0~9，用十六进制译码表显示正好是十进制数字）
    // -------------------------------------------------------------------------
    seg_scan #(
        .CLK_HZ         (CLK_HZ),
        .SCAN_HZ        (1000),
        .SEG_ACTIVE_LOW (SEG_ACTIVE_LOW),
        .DIG_ACTIVE_LOW (DIG_ACTIVE_LOW)
    ) u_seg (
        .clk     (sys_clk),
        .rst_n   (rst_n),
        .value   (bcd_val),
        .dp_en   (1'b0),
        .seg     (seg),
        .dig_sel (dig_sel),
        .dp      (dp)
    );

endmodule
