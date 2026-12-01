// =============================================================================
// Module  : clk_pll
// Function: 使用 MMCME2_BASE 原语（Artix-7 片上 MMCM）
//           输入 50 MHz → 输出 100 MHz，locked 信号供复位使用
//
// VCO 计算：
//   CLKFBOUT_MULT_F = 20  →  VCO = 50 * 20 / 1 = 1000 MHz（在 600-1200MHz 范围内）
//   CLKOUT0_DIVIDE_F = 10 →  CLK_OUT = 1000 / 10 = 100 MHz
// =============================================================================
module clk_pll (
    input  wire clk_in,    // 50 MHz 输入
    output wire clk_out,   // 100 MHz 输出（经 BUFG）
    output wire locked     // PLL 锁定信号，高有效
);

wire clkfb;
wire clkout0_unbuf;

MMCME2_BASE #(
    .BANDWIDTH          ("OPTIMIZED"),
    .CLKIN1_PERIOD      (20.0),     // 50 MHz → 周期 20 ns
    .CLKFBOUT_MULT_F    (20.0),     // VCO = 50 × 20 = 1000 MHz
    .DIVCLK_DIVIDE      (1),
    .CLKOUT0_DIVIDE_F   (10.0),     // 100 MHz
    .CLKOUT0_DUTY_CYCLE (0.5),
    .CLKOUT0_PHASE      (0.0),
    .CLKFBOUT_PHASE     (0.0),
    .STARTUP_WAIT       ("FALSE")
) u_mmcm (
    // 时钟输入
    .CLKIN1    (clk_in),
    // 反馈（内部回路）
    .CLKFBIN   (clkfb),
    .CLKFBOUT  (clkfb),
    .CLKFBOUTB (),
    // 时钟输出
    .CLKOUT0   (clkout0_unbuf),
    .CLKOUT0B  (),
    .CLKOUT1   (), .CLKOUT1B  (),
    .CLKOUT2   (), .CLKOUT2B  (),
    .CLKOUT3   (), .CLKOUT3B  (),
    .CLKOUT4   (),
    .CLKOUT5   (),
    .CLKOUT6   (),
    // 状态
    .LOCKED    (locked),
    // 控制（不使用复位和掉电）
    .PWRDWN    (1'b0),
    .RST       (1'b0)
);

// MMCM 输出必须经 BUFG 进入全局时钟网络
BUFG u_bufg (
    .I (clkout0_unbuf),
    .O (clk_out)
);

endmodule
