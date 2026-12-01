// =============================================================================
// Module  : clk_25m
`timescale 1ns/1ps
// Function: 50MHz 板载晶振 → 25MHz 系统时钟（Artix-7 MMCME2_BASE 原语）
//
//   VCO  = 50MHz × CLKFBOUT_MULT_F(20) / DIVCLK_DIVIDE(1) = 1000MHz
//   CLKOUT0 = 1000MHz / CLKOUT0_DIVIDE_F(40) = 25MHz
//   LOCKED 在 MMCM 锁定后拉高，供顶层复位使用
//
// 参数 SIM_BYPASS:
//   0 = 综合/上板使用真正的 MMCM（默认）
//   1 = 仿真旁路，把 clk_in 二分频得到 25MHz（MMCM 行为模型仿真慢/需要较长时间
//       才锁定，且输出相位不确定，仿真时直接旁路更省时间、也更可控）
//       ★ 仅仿真用，上板综合时该分支不会生成
// =============================================================================
module clk_25m #(
    parameter integer SIM_BYPASS = 0
)(
    input  wire clk_in,     // 50MHz 晶振输入
    output wire clk_out,    // 25MHz 系统时钟
    output wire locked
);

generate
    if (SIM_BYPASS != 0) begin : g_sim_bypass
        // ---------------------------------------------------------------------
        // 仿真旁路：50MHz 二分频 → 25MHz，占空比 50%
        // （输出仍经 BUFG，和真实设计一样走全局时钟网络）
        // ---------------------------------------------------------------------
        reg div_r;
        initial div_r = 1'b0;
        always @(posedge clk_in)
            div_r <= ~div_r;

        BUFG u_bufg (
            .I (div_r),
            .O (clk_out)
        );
        assign locked = 1'b1;
    end else begin : g_mmcm
        // ---------------------------------------------------------------------
        // 真实实现：MMCME2_BASE，50MHz → 25MHz
        // ---------------------------------------------------------------------
        wire clkfb;
        wire clkout0_unbuf;

        MMCME2_BASE #(
            .BANDWIDTH          ("OPTIMIZED"),
            .CLKIN1_PERIOD      (20.0),     // 50MHz → 20ns
            .CLKFBOUT_MULT_F    (20.0),     // VCO = 50 × 20 = 1000MHz
            .DIVCLK_DIVIDE      (1),
            .CLKOUT0_DIVIDE_F   (40.0),     // 1000 / 40 = 25MHz
            .CLKOUT0_DUTY_CYCLE (0.5),
            .CLKOUT0_PHASE      (0.0),
            .CLKFBOUT_PHASE     (0.0),
            .STARTUP_WAIT       ("FALSE")
        ) u_mmcm (
            .CLKIN1    (clk_in),
            .CLKFBIN   (clkfb),
            .CLKFBOUT  (clkfb),
            .CLKFBOUTB (),
            .CLKOUT0   (clkout0_unbuf),
            .CLKOUT0B  (),
            .CLKOUT1   (), .CLKOUT1B  (),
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
        BUFG u_bufg (
            .I (clkout0_unbuf),
            .O (clk_out)
        );
    end
endgenerate

endmodule
