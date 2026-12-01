// =============================================================================
// Module  : rgmii_tx
`timescale 1ns/1ps
// Function: RGMII 发送（双速率：1000M 125MHz / 100M 25MHz）
//
//   1000M：每个 phy_clk 周期发 1 字节 —— ODDR 的 D1 = 低 nibble、D2 = 高 nibble
//          （上升沿低 nibble、下降沿高 nibble，不重复）
//   100M ：每 2 个 phy_clk 周期发 1 字节 —— tx_phase=0 时 D1=D2=低 nibble，
//          tx_phase=1 时 D1=D2=高 nibble（同一 nibble 上下沿重复）
//
//   ODDR 相位（已用 unisim 实测确认）：
//     SAME_EDGE 模式：D1/D2 都在上升沿采样，Q 在 上升沿→下降沿 输出 D1、
//     下降沿→上升沿 输出 D2。
//
//   TXC：ODDR OPPOSITE_EDGE D1=1/D2=0，输出 phy_clk 频率的方波（1G=125MHz，
//        100M=25MHz），边沿与数据边沿对齐（RGMII 零延时发送，PHY 侧延迟由
//        RTL8211E 的 TX/RX delay 配置或板上 strap 决定）。
//   tx_ce = ODDR 时钟使能：IPG/空闲时拉低，引脚不再翻转。
// =============================================================================
module rgmii_tx (
    input  wire       clk_phy,
    input  wire       rst_n,
    input  wire       speed_1g,
    input  wire [7:0] tx_byte,
    input  wire       tx_phase,       // 100M：0=低 nibble，1=高 nibble
    input  wire       tx_ctl,
    input  wire       tx_ce,
    output wire [3:0] rgmii_txd_pin,
    output wire       rgmii_tx_ctl_pin,
    output wire       rgmii_txc_pin
);

    // 1000M：D1=低 nibble、D2=高 nibble
    // 100M ：D1=D2=当前 nibble
    wire [3:0] d1 = speed_1g ? tx_byte[3:0] : (tx_phase ? tx_byte[7:4] : tx_byte[3:0]);
    wire [3:0] d2 = speed_1g ? tx_byte[7:4] : d1;

    genvar i;
    generate
        for (i = 0; i < 4; i = i + 1) begin : g_oddr_data
            ODDR #(
                .DDR_CLK_EDGE ("SAME_EDGE"),
                .INIT         (1'b0),
                .SRTYPE       ("SYNC")
            ) u_oddr (
                .Q  (rgmii_txd_pin[i]),
                .C  (clk_phy),
                .CE (tx_ce),
                .D1 (d1[i]),
                .D2 (d2[i]),
                .R  (1'b0),
                .S  (1'b0)
            );
        end
    endgenerate

    ODDR #(
        .DDR_CLK_EDGE ("SAME_EDGE"),
        .INIT         (1'b0),
        .SRTYPE       ("SYNC")
    ) u_oddr_ctl (
        .Q  (rgmii_tx_ctl_pin),
        .C  (clk_phy),
        .CE (tx_ce),
        .D1 (tx_ctl),
        .D2 (tx_ctl),
        .R  (1'b0),
        .S  (1'b0)
    );

    // TXC：ODDR 产生 phy_clk 频率的方波，边沿与数据对齐
    ODDR #(
        .DDR_CLK_EDGE ("OPPOSITE_EDGE"),
        .INIT         (1'b0),
        .SRTYPE       ("SYNC")
    ) u_oddr_clk (
        .Q  (rgmii_txc_pin),
        .C  (clk_phy),
        .CE (1'b1),
        .D1 (1'b1),
        .D2 (1'b0),
        .R  (1'b0),
        .S  (1'b0)
    );

endmodule
