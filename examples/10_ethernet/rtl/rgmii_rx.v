// =============================================================================
// Module  : rgmii_rx
`timescale 1ns/1ps
// Function: RGMII 接收（100M，25MHz，4bit DDR，同一 nibble 上下沿重复）
//
//   引脚 rxd[3:0]/rx_ctl 与 rxc 是**源同步**的：数据由 PHY 用 rxc 的边沿送出，
//   所以必须用 rxc 作为 IDDR 的采样时钟（写死在硬件里，不能换成 FPGA 本地时钟）。
//   IDDR 的 Q1/Q2 在 100M 下内容相同，这里只取 Q1。
//
//   每个 rxc 周期得到 1 个 nibble。为了把 nibble 交给 25MHz 单时钟域的后续逻辑
//   （eth_rx 等），模块内部放了一个 5bit × 16 的异步 FIFO（{rx_ctl, nibble}）：
//
//     rxc 域（IDDR + 写指针）  ──►  异步 FIFO  ──►  clk_25m 域（读指针 + 输出寄存器）
//
//   ★ 为什么不能让 clk_25m 直接采样 IDDR 输出：rxc 是 PHY 从线路恢复出来的时钟，
//     和板载 50MHz 晶振（MMCM 出的 clk_25m）是两个不同源、标称同频的时钟，
//     直接同频采样会有相位漂移/亚稳态。FIFO 只在一帧期间有数据，读写速率相同，
//     深度 16 足够；帧间 FIFO 会被读空，不会累积漂移。
//
//   ★ FIFO 只在一帧期间写（rx_ctl 为高的周期 + 帧尾补 1 个 ctl=0 的结束标记），
//     空闲时不写，这样避免长时间运行的读写速率失配导致 FIFO 溢出。
//
//   输出 rx_nib/rx_ctl/rx_valid 全部是 clk_25m 域寄存器输出：
//     rx_valid = 1 表示本拍有一个有效 nibble（字节先低 nibble 后高 nibble）
// =============================================================================
module rgmii_rx (
    input  wire       clk_25m,
    input  wire       rst_n,
    input  wire [3:0] rgmii_rxd_pin,
    input  wire       rgmii_rx_ctl_pin,
    input  wire       rgmii_rxc_pin,
    output wire [3:0] rx_nib,
    output wire       rx_ctl,
    output wire       rx_valid
);

    // -------------------------------------------------------------------------
    // 1. RXC 时钟缓冲（PHY 送来的接收时钟，源同步采样用）
    // -------------------------------------------------------------------------
    wire rxc_b;
    BUFG u_bufg_rxc (
        .I (rgmii_rxc_pin),
        .O (rxc_b)
    );

    // rxc 域复位：异步置位、同步释放
    reg [1:0] rst_rxc_sync;
    always @(posedge rxc_b or negedge rst_n) begin
        if (!rst_n) rst_rxc_sync <= 2'b00;
        else        rst_rxc_sync <= {rst_rxc_sync[0], 1'b1};
    end
    wire rst_rxc_n = rst_rxc_sync[1];

    // -------------------------------------------------------------------------
    // 2. IDDR 采引脚：4 位数据 + 1 位 rx_ctl；只取 Q1
    // -------------------------------------------------------------------------
    wire [3:0] q1_d;
    wire       q1_ctl;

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
                .Q2 (),                     // 100M 下 Q2 == Q1，不用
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
        .Q2 (),
        .C  (rxc_b),
        .CE (1'b1),
        .D  (rgmii_rx_ctl_pin),
        .R  (1'b0),
        .S  (1'b0)
    );

    // IDDR 输出再打一拍，作为 FIFO 写数据
    reg [3:0] nib_r;
    reg       ctl_r;
    reg       ctl_r_d;
    always @(posedge rxc_b or negedge rst_rxc_n) begin
        if (!rst_rxc_n) begin
            nib_r   <= 4'd0;
            ctl_r   <= 1'b0;
            ctl_r_d <= 1'b0;
        end else begin
            nib_r   <= q1_d;
            ctl_r   <= q1_ctl;
            ctl_r_d <= ctl_r;
        end
    end

    wire [4:0] wr_data = {ctl_r, nib_r};
    // 一帧写 N 个 ctl=1 的 nibble，帧尾再补 1 个 ctl=0 的"结束标记"
    wire       wr_en   = ctl_r | ctl_r_d;

    // -------------------------------------------------------------------------
    // 3. 异步 FIFO：5bit × 16（格雷码指针，标准双时钟 FIFO）
    //    ★ 一帧最多 256 字节 = 512 个 nibble，深度 16 足够：
    //      读写都是 25MHz，帧内累积漂移 < 1 个 nibble，帧间读空归零。
    // -------------------------------------------------------------------------
    localparam integer FW = 5;     // 数据位宽
    localparam integer AW = 4;     // 地址位宽（深度 16）

    reg [FW-1:0]  mem [0:(1<<AW)-1];
    reg [AW:0]    wbin, wgray;     // 写指针（rxc 域）
    reg [AW:0]    rbin, rgray;     // 读指针（clk_25m 域）
    reg [AW:0]    rgray_s1, rgray_s2;  // 读指针同步到 rxc 域
    reg [AW:0]    wgray_s1, wgray_s2;  // 写指针同步到 clk_25m 域

    // ---- 写侧（rxc 域）----
    wire [AW:0] wbin_nxt  = wbin + {{AW{1'b0}}, wr_en};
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
        if (wr_en) mem[wbin[AW-1:0]] <= wr_data;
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

    // ---- 读侧（clk_25m 域）----
    wire        empty      = (rgray == wgray_s2);
    wire        rd_en      = ~empty;
    wire [FW-1:0] rd_data  = mem[rbin[AW-1:0]];   // FWFT：异步读，指针处即当前数据

    wire [AW:0] rbin_nxt  = rbin + {{AW{1'b0}}, rd_en};
    wire [AW:0] rgray_nxt = (rbin_nxt >> 1) ^ rbin_nxt;

    always @(posedge clk_25m or negedge rst_n) begin
        if (!rst_n) begin
            rbin  <= {(AW+1){1'b0}};
            rgray <= {(AW+1){1'b0}};
        end else begin
            rbin  <= rbin_nxt;
            rgray <= rgray_nxt;
        end
    end

    always @(posedge clk_25m or negedge rst_n) begin
        if (!rst_n) begin
            wgray_s1 <= {(AW+1){1'b0}};
            wgray_s2 <= {(AW+1){1'b0}};
        end else begin
            wgray_s1 <= wgray;
            wgray_s2 <= wgray_s1;
        end
    end

    // -------------------------------------------------------------------------
    // 4. 输出寄存（clk_25m 域）：每个非空周期弹出一个 {ctl, nib}
    // -------------------------------------------------------------------------
    reg [3:0] rx_nib_r;
    reg       rx_ctl_r;
    reg       rx_valid_r;

    always @(posedge clk_25m or negedge rst_n) begin
        if (!rst_n) begin
            rx_nib_r   <= 4'd0;
            rx_ctl_r   <= 1'b0;
            rx_valid_r <= 1'b0;
        end else if (rd_en) begin
            rx_nib_r   <= rd_data[3:0];
            rx_ctl_r   <= rd_data[4];
            rx_valid_r <= 1'b1;
        end else begin
            rx_valid_r <= 1'b0;
        end
    end

    assign rx_nib   = rx_nib_r;
    assign rx_ctl   = rx_ctl_r;
    assign rx_valid = rx_valid_r;

endmodule
