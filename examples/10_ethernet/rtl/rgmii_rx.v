// =============================================================================
// Module  : rgmii_rx
`timescale 1ns/1ps
// Function: RGMII 接收（双速率：1000M 125MHz / 100M 25MHz），输出"字节流"
//
//   引脚 rxd[3:0]/rx_ctl 与 rxc 是源同步的：必须用 rxc 作 IDDR 采样时钟。
//   IDDR 用 SAME_EDGE_PIPELINED（Q1/Q2 成对输出、彼此对齐）：
//     1000M：Q1 = 上升沿 = 低 nibble，Q2 = 下降沿 = 高 nibble
//            每 1 个 rxc 周期就是 1 个完整字节 {Q2,Q1}
//     100M ：Q1 = Q2 = 同一 nibble（PHY 上下沿重复发同一个 nibble）
//            每 2 个 rxc 周期拼出 1 个字节（先低 nibble 后高 nibble）
//
//   跨时钟域：rxc 域（IDDR + 写指针）→ 异步 FIFO（9bit × 32）→ phy_clk 域
//   FIFO 数据 = {rx_ctl, byte[7:0]}；帧尾会额外补一个 rx_ctl=0 的结束标记。
//
//   输出（phy_clk 域寄存器输出）：
//     rx_valid = 1 表示本拍 rx_byte/rx_ctl 有效（每拍 1 字节）
//     rx_ctl   = 1 表示帧内数据，0 表示帧结束标记
//
//   ★ 1000M 时 phy_clk = 125MHz、rxc = 125MHz，读写同速，FIFO 深度足够。
//   ★ 100M  时 phy_clk = 25MHz、rxc = 25MHz，每 2 个 rxc 周期才写 1 字节，
//     读侧更快，FIFO 不会累积。
// =============================================================================
module rgmii_rx (
    input  wire       clk_phy,          // phy 域时钟（125MHz 或 25MHz）
    input  wire       rst_n,            // phy 域复位（异步置位、同步释放后使用）
    input  wire       speed_1g,         // 1 = 1000M
    input  wire [3:0] rgmii_rxd_pin,
    input  wire       rgmii_rx_ctl_pin,
    input  wire       rgmii_rxc_pin,
    output reg  [7:0] rx_byte,
    output reg        rx_ctl,
    output reg        rx_valid
);

    // -------------------------------------------------------------------------
    // 1. RXC 时钟缓冲 + rxc 域复位
    // -------------------------------------------------------------------------
    wire rxc_b;
    BUFG u_bufg_rxc (
        .I (rgmii_rxc_pin),
        .O (rxc_b)
    );

    reg [1:0] rst_rxc_sync;
    always @(posedge rxc_b or negedge rst_n) begin
        if (!rst_n) rst_rxc_sync <= 2'b00;
        else        rst_rxc_sync <= {rst_rxc_sync[0], 1'b1};
    end
    wire rst_rxc_n = rst_rxc_sync[1];

    // 速率选择是准静态信号，打两拍进 rxc 域（切换时 phy 域处于复位）
    reg [1:0] spd_sync;
    always @(posedge rxc_b or negedge rst_rxc_n) begin
        if (!rst_rxc_n) spd_sync <= 2'b00;
        else            spd_sync <= {spd_sync[0], speed_1g};
    end
    wire spd_1g_rxc = spd_sync[1];

    // -------------------------------------------------------------------------
    // 2. IDDR 采引脚（SAME_EDGE_PIPELINED：Q1/Q2 成对、对齐）
    // -------------------------------------------------------------------------
    wire [3:0] q1_d, q2_d;
    wire       q1_ctl, q2_ctl;

    genvar i;
    generate
        for (i = 0; i < 4; i = i + 1) begin : g_iddr_data
            IDDR #(
                .DDR_CLK_EDGE ("SAME_EDGE_PIPELINED"),
                .INIT_Q1      (1'b0),
                .INIT_Q2      (1'b0),
                .SRTYPE       ("SYNC")
            ) u_iddr (
                .Q1 (q1_d[i]),
                .Q2 (q2_d[i]),
                .C  (rxc_b),
                .CE (1'b1),
                .D  (rgmii_rxd_pin[i]),
                .R  (1'b0),
                .S  (1'b0)
            );
        end
    endgenerate

    IDDR #(
        .DDR_CLK_EDGE ("SAME_EDGE_PIPELINED"),
        .INIT_Q1      (1'b0),
        .INIT_Q2      (1'b0),
        .SRTYPE       ("SYNC")
    ) u_iddr_ctl (
        .Q1 (q1_ctl),
        .Q2 (q2_ctl),
        .C  (rxc_b),
        .CE (1'b1),
        .D  (rgmii_rx_ctl_pin),
        .R  (1'b0),
        .S  (1'b0)
    );

    // IDDR 输出再打一拍（同一时钟沿，Q1/Q2/ctl 保持对齐）
    reg [3:0] q1_r, q2_r;
    reg       ctl_r, ctl_r_d;
    always @(posedge rxc_b or negedge rst_rxc_n) begin
        if (!rst_rxc_n) begin
            q1_r    <= 4'd0;
            q2_r    <= 4'd0;
            ctl_r   <= 1'b0;
            ctl_r_d <= 1'b0;
        end else begin
            q1_r    <= q1_d;
            q2_r    <= q2_d;
            ctl_r   <= q1_ctl;      // 1G 下上升沿=RXDV；100M 下上下沿相同
            ctl_r_d <= ctl_r;
        end
    end

    // -------------------------------------------------------------------------
    // 3. 组字节 + 写异步 FIFO（rxc 域）
    // -------------------------------------------------------------------------
    reg [8:0] fifo_wdata;           // {ctl, byte}
    reg       fifo_wen;
    reg       ph;                   // 100M：0 = 本周期是低 nibble，1 = 高 nibble
    reg [3:0] nib_lo;

    wire ctl_fall = ctl_r_d & ~ctl_r;

    always @(posedge rxc_b or negedge rst_rxc_n) begin
        if (!rst_rxc_n) begin
            fifo_wdata <= 9'd0;
            fifo_wen   <= 1'b0;
            ph         <= 1'b0;
            nib_lo     <= 4'd0;
        end else if (spd_1g_rxc) begin
            // ---- 1000M：每周期 1 字节，Q1=低 nibble、Q2=高 nibble ----
            ph         <= 1'b0;
            nib_lo     <= q1_r;
            fifo_wdata <= {ctl_r, q2_r, q1_r};
            // 帧尾那个周期 ctl_r 已经为 0、ctl_r_d 还是 1 → 补一个结束标记
            fifo_wen   <= ctl_r | ctl_r_d;
        end else begin
            // ---- 100M：2 个周期 1 字节，同一 nibble 上下沿重复 ----
            if (!ctl_r) begin
                ph <= 1'b0;
                if (ctl_fall) begin
                    // 帧结束标记（字节内容无意义，下游只看 ctl=0）
                    fifo_wdata <= {1'b0, 8'h00};
                    fifo_wen   <= 1'b1;
                end else begin
                    fifo_wen   <= 1'b0;
                end
            end else if (!ph) begin
                nib_lo   <= q1_r;
                ph       <= 1'b1;
                fifo_wen <= 1'b0;
            end else begin
                fifo_wdata <= {1'b1, q1_r, nib_lo};
                fifo_wen   <= 1'b1;
                ph         <= 1'b0;
            end
        end
    end

    // -------------------------------------------------------------------------
    // 4. 异步 FIFO：9bit × 32（格雷码指针，标准双时钟 FIFO）
    // -------------------------------------------------------------------------
    localparam integer FW = 9;
    localparam integer AW = 5;

    reg [FW-1:0]  mem [0:(1<<AW)-1];
    reg [AW:0]    wbin, wgray;
    reg [AW:0]    rbin, rgray;
    reg [AW:0]    rgray_s1, rgray_s2;
    reg [AW:0]    wgray_s1, wgray_s2;

    // ---- 写侧（rxc 域）----
    wire [AW:0] wbin_nxt  = wbin + {{AW{1'b0}}, fifo_wen};
    wire [AW:0] wgray_nxt = (wbin_nxt >> 1) ^ wbin_nxt;

    always @(posedge rxc_b or negedge rst_rxc_n) begin
        if (!rst_rxc_n) begin
            wbin  <= {(AW+1){1'b0}};
            wgray <= {(AW+1){1'b0}};
        end else begin
            wbin  <= wbin_nxt;
            wgray <= wgray_nxt;
        end
    end

    always @(posedge rxc_b) begin
        if (fifo_wen) mem[wbin[AW-1:0]] <= fifo_wdata;
    end

    always @(posedge rxc_b or negedge rst_rxc_n) begin
        if (!rst_rxc_n) begin
            rgray_s1 <= {(AW+1){1'b0}};
            rgray_s2 <= {(AW+1){1'b0}};
        end else begin
            rgray_s1 <= rgray;
            rgray_s2 <= rgray_s1;
        end
    end

    // ---- 读侧（phy_clk 域）----
    wire          empty    = (rgray == wgray_s2);
    wire          rd_en    = ~empty;
    wire [FW-1:0] rd_data  = mem[rbin[AW-1:0]];    // FWFT

    wire [AW:0] rbin_nxt  = rbin + {{AW{1'b0}}, rd_en};
    wire [AW:0] rgray_nxt = (rbin_nxt >> 1) ^ rbin_nxt;

    always @(posedge clk_phy or negedge rst_n) begin
        if (!rst_n) begin
            rbin  <= {(AW+1){1'b0}};
            rgray <= {(AW+1){1'b0}};
        end else begin
            rbin  <= rbin_nxt;
            rgray <= rgray_nxt;
        end
    end

    always @(posedge clk_phy or negedge rst_n) begin
        if (!rst_n) begin
            wgray_s1 <= {(AW+1){1'b0}};
            wgray_s2 <= {(AW+1){1'b0}};
        end else begin
            wgray_s1 <= wgray;
            wgray_s2 <= wgray_s1;
        end
    end

    // -------------------------------------------------------------------------
    // 5. 输出寄存（phy_clk 域）：每拍输出 1 个字节
    // -------------------------------------------------------------------------
    always @(posedge clk_phy or negedge rst_n) begin
        if (!rst_n) begin
            rx_byte  <= 8'd0;
            rx_ctl   <= 1'b0;
            rx_valid <= 1'b0;
        end else if (rd_en) begin
            rx_byte  <= rd_data[7:0];
            rx_ctl   <= rd_data[8];
            rx_valid <= 1'b1;
        end else begin
            rx_valid <= 1'b0;
        end
    end

endmodule
