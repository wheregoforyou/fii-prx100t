// =============================================================================
// Module  : clk_gen
`timescale 1ns/1ps
// Function: 50MHz 板载晶振 → 125MHz + 25MHz 双时钟 + BUFGMUX 速率选择
//
//   本模块取代旧的 clk_25m.v。两种速率都从同一个 MMCM（同 VCO，相位确定）输出：
//     VCO     = 50MHz × CLKFBOUT_MULT_F(20) / DIVCLK_DIVIDE(1) = 1000MHz
//     CLKOUT0 = 1000MHz / 8   = 125MHz   （控制域固定 125MHz；1G 时也是 phy 域）
//     CLKOUT1 = 1000MHz / 40  = 25MHz    （100M 时的 phy 域时钟源）
//
//   phy_clk 用 BUFGMUX 在 125MHz / 25MHz 之间切换：
//     speed_1g = 1 → 125MHz；speed_1g = 0 → 25MHz
//   切换只在初始化/重新初始化、且 phy 域被复位期间发生（BUFGMUX 无毛刺切换），
//   所以运行中不会出现时钟切换导致的亚稳态。
//
// 参数 SIM_BYPASS:
//   0 = 综合/上板使用真正的 MMCM（默认）
//   1 = 仿真旁路：内部产生 125MHz 方波，再 5 分频得到 25MHz
//       ★ 仅仿真用（MMCM 行为模型锁定慢、仿真慢），综合时该分支不会生成
// =============================================================================
module clk_gen #(
    parameter integer SIM_BYPASS = 0
)(
    input  wire clk_in,       // 50MHz 晶振
    input  wire speed_1g,     // 1 = 1000M(125MHz), 0 = 100M(25MHz)
    output wire clk125,       // 125MHz 控制域时钟
    output wire clk25,        // 25MHz（100M phy 时钟源）
    output wire phy_clk,      // BUFGMUX 输出：phy 域时钟
    output wire locked
);

generate
    if (SIM_BYPASS != 0) begin : g_sim_bypass
        // ---------------------------------------------------------------------
        // 仿真旁路：内部振荡器 125MHz（周期 8ns），clk25 = clk125 / 5（40ns）
        // 两个时钟同源、相位确定，等价于真实 MMCM 的关系
        // ---------------------------------------------------------------------
        reg clk125_i = 1'b0;
        always #4 clk125_i = ~clk125_i;          // 125MHz

        reg [2:0] div5 = 3'd0;
        always @(posedge clk125_i)
            div5 <= (div5 == 3'd4) ? 3'd0 : (div5 + 1'b1);
        wire clk25_i = (div5 >= 3'd2);           // 占空比 3/5，周期 40ns

        BUFG u_bufg125 (
            .I (clk125_i),
            .O (clk125)
        );
        BUFG u_bufg25 (
            .I (clk25_i),
            .O (clk25)
        );

        BUFGMUX u_bufgmux (
            .O  (phy_clk),
            .I0 (clk25),
            .I1 (clk125),
            .S  (speed_1g)
        );

        assign locked = 1'b1;
    end else begin : g_mmcm
        // ---------------------------------------------------------------------
        // 真实实现：MMCME2_BASE，50MHz → 125MHz / 25MHz
        // ---------------------------------------------------------------------
        wire clkfb;
        wire clkout0_unbuf;      // 125MHz
        wire clkout1_unbuf;      // 25MHz

        MMCME2_BASE #(
            .BANDWIDTH          ("OPTIMIZED"),
            .CLKIN1_PERIOD      (20.0),      // 50MHz → 20ns
            .CLKFBOUT_MULT_F    (20.0),      // VCO = 50 × 20 = 1000MHz
            .DIVCLK_DIVIDE      (1),
            .CLKOUT0_DIVIDE_F   (8.0),       // 1000 / 8  = 125MHz
            .CLKOUT0_DUTY_CYCLE (0.5),
            .CLKOUT0_PHASE      (0.0),
            .CLKOUT1_DIVIDE     (40),        // 1000 / 40 = 25MHz
            .CLKOUT1_DUTY_CYCLE (0.5),
            .CLKOUT1_PHASE      (0.0),
            .CLKFBOUT_PHASE     (0.0),
            .STARTUP_WAIT       ("FALSE")
        ) u_mmcm (
            .CLKIN1    (clk_in),
            .CLKFBIN   (clkfb),
            .CLKFBOUT  (clkfb),
            .CLKFBOUTB (),
            .CLKOUT0   (clkout0_unbuf),
            .CLKOUT0B  (),
            .CLKOUT1   (clkout1_unbuf),
            .CLKOUT1B  (),
            .CLKOUT2   (), .CLKOUT2B  (),
            .CLKOUT3   (), .CLKOUT3B  (),
            .CLKOUT4   (),
            .CLKOUT5   (),
            .CLKOUT6   (),
            .LOCKED    (locked),
            .PWRDWN    (1'b0),
            .RST       (1'b0)
        );

        // MMCM 输出必须经 BUFG 进全局时钟网络
        BUFG u_bufg125 (
            .I (clkout0_unbuf),
            .O (clk125)
        );
        BUFG u_bufg25 (
            .I (clkout1_unbuf),
            .O (clk25)
        );

        // 速率选择：I0 = 25MHz（100M），I1 = 125MHz（1G）
        BUFGMUX u_bufgmux (
            .O  (phy_clk),
            .I0 (clk25),
            .I1 (clk125),
            .S  (speed_1g)
        );
    end
endgenerate

endmodule
