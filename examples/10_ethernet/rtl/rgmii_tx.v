// =============================================================================
// Module  : rgmii_tx
`timescale 1ns/1ps
// Function: RGMII 发送（100M，25MHz，4bit DDR，同一 nibble 上下沿各发一次）
//
//   100M RGMII 的规则：每个 25MHz 周期只送 1 个 nibble，用 ODDR 把**同一个 nibble**
//   同时放到 D1/D2，于是上升沿和下降沿上是同一个值（接收端任取一个边沿都行）。
//   1 字节 = 2 个 25MHz 周期（先低 4 位，后高 4 位）→ 12.5MB/s = 100Mbps。
//
//   ODDR 用法：
//     - 数据 ODDR：DDR_CLK_EDGE = "SAME_EDGE"，D1 = D2 = tx_nib
//       （SAME_EDGE 模式在时钟上升沿同时锁存 D1/D2，整个周期输出不变；
//        若用 OPPOSITE_EDGE，D2 会在下降沿再次采样，输入一变输出就变，
//        就不是"同一 nibble 重复两次"了）
//     - 控制 ODDR：D1 = D2 = tx_ctl
//     - 时钟 ODDR：D1=1 / D2=0，25MHz，边沿与数据对齐（RGMII TXC）
//
//   tx_ce = ODDR 的时钟使能：为 0 时输出保持（空闲时数据不再翻转，省功耗）
// =============================================================================
module rgmii_tx (
    input  wire       clk_25m,
    input  wire       rst_n,
    input  wire [3:0] tx_nib,
    input  wire       tx_ctl,
    input  wire       tx_ce,
    output wire [3:0] rgmii_txd_pin,
    output wire       rgmii_tx_ctl_pin,
    output wire       rgmii_txc_pin
);

    genvar i;
    generate
        for (i = 0; i < 4; i = i + 1) begin : g_oddr_data
            ODDR #(
                .DDR_CLK_EDGE ("SAME_EDGE"),
                .INIT         (1'b0),
                .SRTYPE       ("SYNC")
            ) u_oddr (
                .Q  (rgmii_txd_pin[i]),
                .C  (clk_25m),
                .CE (tx_ce),
                .D1 (tx_nib[i]),
                .D2 (tx_nib[i]),          // ★ D1 = D2：同一 nibble 上下沿各发一次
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
        .C  (clk_25m),
        .CE (tx_ce),
        .D1 (tx_ctl),
        .D2 (tx_ctl),
        .R  (1'b0),
        .S  (1'b0)
    );

    // TXC：ODDR 产生 25MHz 方波（上升沿在 clk_25m 上升沿），与数据边沿对齐
    ODDR #(
        .DDR_CLK_EDGE ("OPPOSITE_EDGE"),
        .INIT         (1'b0),
        .SRTYPE       ("SYNC")
    ) u_oddr_clk (
        .Q  (rgmii_txc_pin),
        .C  (clk_25m),
        .CE (1'b1),
        .D1 (1'b1),
        .D2 (1'b0),
        .R  (1'b0),
        .S  (1'b0)
    );

endmodule
