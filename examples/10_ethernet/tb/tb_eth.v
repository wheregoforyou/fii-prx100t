// =============================================================================
// tb_eth —— eth_top（100M RGMII 帧反射）仿真平台
`timescale 1ns/1ps
//
// 验证内容：
//   [1] PHY 初始化：SMI 写 PHY 寄存器 0 = 0x2100（PHY 模型记录写命令）
//   [2] 坏 FCS 的帧被丢弃（不回发，crc_errors 计数 +1）
//   [3] 超长帧（>256 字节）被丢弃（不回发，oversize 计数 +1）
//   [4] 反射帧目的 MAC = 原源 MAC，源 MAC = 原目的 MAC
//   [5] 帧内容最后一个字节 = 原值 + 1
//   [6] 回发帧 FCS 正确（整帧 + FCS 再算 residue == 32'hDEBB20E3）
//   [7] UART 命令 0x10 读 PHY 寄存器 0 → 回 2 字节 0x21 0x00
//   [8] UART 命令 0x14 重新初始化 PHY → 回 0xAA，复位流程 + 0x2100 重写一遍
//   [9] UART 命令 0x11 写 PHY 寄存器 0 = 0x1140 → 回 0xAA，写命令正确
//   [10] UART 命令 0x12 读统计 → 4 字节 00 01 01 01
//   [11] UART 命令 0x13 清统计 → 回 0xAA，计数器归零
//
// PHY 模型：
//   - MDIO：master 读的时候在 TA/数据阶段驱动固定寄存器值（reg0 = 0x2100），
//           写命令则按 MDC 上升沿把 64 位命令移入 md_cap 记录
//   - RGMII RX：在 rxc 下降沿更新 rxd/rx_ctl（等效 PHY 内部 RX 延时），
//               IDDR 在 rxc 上升沿采样时数据是稳定的
//
// 说明：
//   - sys_clk 给 50MHz；rgmii_rxc 是 PHY 侧独立的 25MHz 时钟
//   - DUT 用 CLK_BYPASS=1 旁路 MMCM（仿真快、相位可控），上板综合默认走真 MMCM
//     （如需仿真真实 MMCM，xvlog 时加 -d USE_REAL_MMCM）
//   - PHY 复位/等待时间在 TB 里被覆盖成很小的周期数，否则 10ms+50ms 太慢
// =============================================================================
module tb_eth;

    // =========================================================================
    // 时钟与复位
    // =========================================================================
    reg sys_clk = 1'b0;
    always #10 sys_clk = ~sys_clk;          // 50MHz

    // RGMII RXC（PHY 侧 25MHz）：
    //   默认照常从 0 开始翻转（第一个上升沿在 20ns）。
    //   xvlog 加 -d RXC_SHIFT=<ns> 可以把整条 rxc 平移，用来证明接收侧
    //   跨时钟域 FIFO 与 rxc / clk_25m 的相位关系无关。
`ifdef RXC_SHIFT
    reg rgmii_rxc = 1'b0;
    initial begin
        #(`RXC_SHIFT);
        forever #20 rgmii_rxc = ~rgmii_rxc;
    end
`else
    reg rgmii_rxc = 1'b0;
    always #20 rgmii_rxc = ~rgmii_rxc;      // 25MHz（PHY 送来的 RXC）
`endif

    reg sys_rst_n = 1'b0;
    reg uart_rxd  = 1'b1;

    // RGMII RX 引脚（TB 当 PHY 驱动给 DUT）
    reg  [3:0] rgmii_rxd    = 4'd0;
    reg        rgmii_rx_ctl = 1'b0;

    // DUT 输出
    wire [3:0] rgmii_txd;
    wire       rgmii_tx_ctl;
    wire       rgmii_txc;
    wire       uart_txd;
    wire       phy_rst_n;
    wire       phy_mdc;
    wire       phy_mdio;
    wire [7:0] led;

    // =========================================================================
    // DUT
    // =========================================================================
`ifdef USE_REAL_MMCM
    localparam integer CLK_BYPASS = 0;
`else
    localparam integer CLK_BYPASS = 1;
`endif

    eth_top #(
        .CLK_BYPASS      (CLK_BYPASS),
        .PHY_RST_CYCLES  (200),         // 仿真缩短：8us
        .PHY_WAIT_CYCLES (600),         // 仿真缩短：24us
        .MDIO_DIV        (8),
        .LED_CYCLES      (2000)
    ) u_dut (
        .sys_clk          (sys_clk),
            .uart_rxd         (uart_rxd),
        .uart_txd         (uart_txd),
        .rgmii_txd_pin    (rgmii_txd),
        .rgmii_tx_ctl_pin (rgmii_tx_ctl),
        .rgmii_txc_pin    (rgmii_txc),
        .rgmii_rxd_pin    (rgmii_rxd),
        .rgmii_rx_ctl_pin (rgmii_rx_ctl),
        .rgmii_rxc_pin    (rgmii_rxc),
        .phy_rst_n        (phy_rst_n),
        .phy_mdc          (phy_mdc),
        .phy_mdio         (phy_mdio),
        .led              (led)
    );

    // =========================================================================
    // PHY 复位监视（用于 0x14 重新初始化检查）
    // =========================================================================
    reg phy_rst_seen;
    initial phy_rst_seen = 1'b0;

    always @(negedge phy_rst_n)
        phy_rst_seen = 1'b1;

    // =========================================================================
    // PHY 模型：SMI/MDIO
    // =========================================================================
    reg [15:0] phy_regs [0:31];
    integer    pi;

    initial begin
        for (pi = 0; pi < 32; pi = pi + 1)
            phy_regs[pi] = 16'h0000;
        phy_regs[0]  = 16'h2100;    // BMCR：100M 全双工，关自协商
        phy_regs[1]  = 16'h786D;    // BMSR
        phy_regs[2]  = 16'h0141;    // PHYID1
        phy_regs[3]  = 16'h0DD0;    // PHYID2
    end

    // 通过层次引用观察 DUT 内部 MDIO 主机的状态
    wire [6:0]  md_bit  = u_dut.u_mdio.bit_idx;
    wire        md_busy = u_dut.u_mdio.busy;
    wire        md_op   = u_dut.u_mdio.op;
    wire        md_oe   = u_dut.u_mdio.mdio_oe;
    wire [4:0]  md_reg  = u_dut.u_mdio.regad;

    wire [15:0] phy_reg_sel = phy_regs[md_reg];

    // 读操作：bit47 起由 PHY 驱动（TA 第一位 0，然后 16 位数据 MSB 先）
    wire phy_drv = md_busy && (md_op == 1'b0) && (md_bit >= 7'd47);
    wire phy_val = (md_bit >= 7'd48) ? phy_reg_sel[63 - md_bit] : 1'b0;

    assign phy_mdio = phy_drv ? phy_val : (md_oe ? u_dut.u_mdio.mdio_out : 1'bz);

    // 记录写命令：master 驱动期间在 MDC 上升沿移位，一次写 = 64 位
    reg [63:0] md_cap;
    integer    md_bits;
    initial begin
        md_cap  = 64'd0;
        md_bits = 0;
    end

    always @(posedge phy_mdc) begin
        if (md_busy && md_oe) begin
            md_cap  <= {md_cap[62:0], phy_mdio};
            md_bits <= md_bits + 1;
        end
    end

    // =========================================================================
    // RGMII TX 抓包（PHY 侧）：在 TXC 下降沿采样（100M 下上下沿数据相同，
    // 取下降沿可避开数据/TXC 上升沿对齐的竞争）
    // =========================================================================
    reg  [3:0] txn [0:255];
    integer    tx_nib_cnt;
    reg        tx_cap_en;
    reg        tx_frame_end;

    initial begin
        tx_nib_cnt   = 0;
        tx_cap_en    = 1'b0;
        tx_frame_end = 1'b0;
    end

    always @(negedge rgmii_txc) begin
        if (rgmii_tx_ctl === 1'b1) begin
            if (tx_nib_cnt < 256) begin
                txn[tx_nib_cnt] = rgmii_txd;
                tx_nib_cnt      = tx_nib_cnt + 1;
            end
            tx_cap_en = 1'b1;
        end else if (tx_cap_en) begin
            tx_cap_en    = 1'b0;
            tx_frame_end = 1'b1;      // 一帧抓完
        end
    end

    // =========================================================================
    // 参考 CRC32（以太网 FCS，反射算法）
    // =========================================================================
    function [31:0] crc32_next;
        input [31:0] c_in;
        input [7:0]  d;
        integer      j;
        reg   [31:0] c;
        begin
            c = c_in ^ {24'h000000, d};
            for (j = 0; j < 8; j = j + 1) begin
                if (c[0])
                    c = (c >> 1) ^ 32'hEDB88320;
                else
                    c = (c >> 1);
            end
            crc32_next = c;
        end
    endfunction

    // =========================================================================
    // 测试数据 / 中间变量
    // =========================================================================
    reg [7:0] content [0:31];      // 原始帧内容（不含 FCS）
    reg [7:0] wire_b  [0:63];      // 线上字节：前导+SFD+内容+FCS
    reg [3:0] wire_n  [0:1023];    // 拆成 nibble 的线上数据（超长帧测试也要够大）
    reg [7:0] tx_b    [0:63];      // 抓到的回发帧字节

    integer   n_wire_bytes;
    integer   n_nibbles;
    reg [31:0] crc_v;
    reg [31:0] fcs_v;
    integer    i;
    integer    err;
    integer    errors;
    reg [7:0]  rb0, rb1, rb2, rb3;   // UART 应答字节
    reg [7:0]  exp_last;           // 期望的"最后一个内容字节"

    localparam integer BIT_NS = 8680;   // 115200bps 一个 bit（25MHz 下 217 拍=8680ns）

    // =========================================================================
    // UART 位发送 / 接收（TB 侧 bit-bang）
    // =========================================================================
    task uart_send_byte;
        input [7:0] b;
        integer     n;
        begin
            uart_rxd = 1'b0;                 // 起始位
            #(BIT_NS);
            for (n = 0; n < 8; n = n + 1) begin
                uart_rxd = b[n];             // LSB 先发
                #(BIT_NS);
            end
            uart_rxd = 1'b1;                 // 停止位
            #(BIT_NS);
        end
    endtask

    task uart_recv_byte;
        output [7:0] b;
        integer      n;
        begin
            @(negedge uart_txd);             // 起始位下降沿
            #(BIT_NS + BIT_NS/2);            // 对齐到 bit0 中点
            for (n = 0; n < 8; n = n + 1) begin
                b[n] = uart_txd;
                #(BIT_NS);
            end
            // 结束时位于停止位中点
        end
    endtask

    // =========================================================================
    // 往 RGMII RX 引脚灌一帧（在 rxc 下降沿更新，IDDR 上升沿采样）
    // =========================================================================
    task send_frame;
        integer n;
        begin
            @(negedge rgmii_rxc);
            for (n = 0; n < n_nibbles; n = n + 1) begin
                rgmii_rxd    = wire_n[n];
                rgmii_rx_ctl = 1'b1;
                @(negedge rgmii_rxc);
            end
            rgmii_rxd    = 4'd0;
            rgmii_rx_ctl = 1'b0;
            repeat (10) @(negedge rgmii_rxc);    // 帧后空闲
        end
    endtask

    // =========================================================================
    // 构造线上 nibble 序列
    // =========================================================================
    // 正常小帧：7×0x55 + 0xD5 + content[0..21] + 4 字节 FCS（低字节先）
    task build_small_frame;
        integer t;
        begin
            for (t = 0; t < 7; t = t + 1) wire_b[t] = 8'h55;
            wire_b[7] = 8'hD5;
            for (t = 0; t < 22; t = t + 1) wire_b[8+t] = content[t];

            crc_v = 32'hFFFFFFFF;
            for (t = 0; t < 22; t = t + 1)
                crc_v = crc32_next(crc_v, content[t]);
            fcs_v = ~crc_v;

            wire_b[30] = fcs_v[7:0];
            wire_b[31] = fcs_v[15:8];
            wire_b[32] = fcs_v[23:16];
            wire_b[33] = fcs_v[31:24];

            n_wire_bytes = 34;
            n_nibbles    = 68;
            for (t = 0; t < 34; t = t + 1) begin
                wire_n[2*t]   = wire_b[t][3:0];
                wire_n[2*t+1] = wire_b[t][7:4];
            end
        end
    endtask

    // 超长帧：前导 8 字节 + 300 字节内容（>256，应被丢弃并置 oversize）
    task build_big_frame;
        integer t;
        begin
            n_nibbles = (8 + 300) * 2;
            for (t = 0; t < 16; t = t + 1)
                wire_n[t] = (t == 15) ? 4'hD : 4'h5;      // 7×0x55 + 0xD5
            for (t = 16; t < n_nibbles; t = t + 1)
                wire_n[t] = 4'hA;                        // 300 字节 0xAA
        end
    endtask

    // =========================================================================
    // 主流程
    // =========================================================================
    initial begin
        errors = 0;
        sys_rst_n = 1'b0;
        uart_rxd  = 1'b1;
        rgmii_rxd = 4'd0;
        rgmii_rx_ctl = 1'b0;

        // ---- 原始帧内容（26 字节线上帧 = 22 内容 + 4 FCS）----
        for (i = 0; i < 32; i = i + 1) content[i] = 8'h00;
        for (i = 0; i < 6;  i = i + 1) content[i] = 8'hFF;        // 目的 MAC 广播
        content[6]  = 8'h24; content[7]  = 8'h4B; content[8]  = 8'hFE;
        content[9]  = 8'h06; content[10] = 8'h9D; content[11] = 8'h22;  // 源 MAC
        content[12] = 8'h08; content[13] = 8'h00;                  // 类型 0x0800
        content[14] = 8'h41; content[15] = 8'h42; content[16] = 8'h43;
        content[17] = 8'h44; content[18] = 8'h45; content[19] = 8'h46;
        content[20] = 8'h47; content[21] = 8'h48;                  // 载荷 41..48

        build_small_frame();                                       // 算 FCS、拆 nibble

        $display("");
        $display("==========================================================");
        $display(" tb_eth : 100M RGMII frame reflect test");
        $display("==========================================================");
        $display(" origin frame (22B content + 4B FCS):");
        $write("   content:");
        for (i = 0; i < 22; i = i + 1) $write(" %02X", content[i]);
        $write("\n   fcs    : %08X\n", fcs_v);

        // ---- 复位释放 ----
        repeat (20) @(posedge sys_clk);
        sys_rst_n = 1'b1;

        // ---- 等 PHY 初始化完成 ----
        wait (u_dut.phy_ready_r == 1'b1);
        $display("");
        $display(" PHY ready. phy_rst_n=%b", phy_rst_n);
        repeat (20) @(posedge sys_clk);

        // ---------------------------------------------------------------------
        // [1] PHY 初始化 SMI 写：寄存器 0 ← 0x2100
        //     64 位命令 = FFFFFFFF + ST/OP(0101) + PHYAD(00000) + REGAD(00000)
        //                 + TA(10) + DATA(2100)
        // ---------------------------------------------------------------------
        if (md_cap === 64'hFFFFFFFF50022100) begin
            $display("[CHECK 1] PHY init MDIO write : reg0 <= 0x2100 ...... OK");
        end else begin
            $display("[CHECK 1] PHY init MDIO write : got %016X, want FFFFFFFF50022100 ... FAIL",
                     md_cap);
            errors = errors + 1;
        end

        // ---------------------------------------------------------------------
        // [2] 坏 FCS 的帧应被丢弃：不回发，crc_errors +1
        // ---------------------------------------------------------------------
        $display("");
        $display(" send a frame with corrupted FCS (should be dropped) ...");
        wire_n[60] = wire_n[60] ^ 4'h1;         // 把 FCS 第一个字节的低 nibble 改错
        send_frame();
        #20000;                                  // 20us 足够判断有没有误发
        if ((tx_nib_cnt == 0) && (u_dut.crc_errors == 8'd1))
            $display("[CHECK 2] bad-FCS frame dropped, crc_errors=1 ......... OK");
        else begin
            $display("[CHECK 2] bad-FCS frame: tx_nib_cnt=%0d crc_errors=%0d ... FAIL",
                     tx_nib_cnt, u_dut.crc_errors);
            errors = errors + 1;
        end

        // ---------------------------------------------------------------------
        // [3] 超长帧（>256 字节）应被丢弃：不回发，oversize 计数 +1
        // ---------------------------------------------------------------------
        $display("");
        $display(" send an oversize frame (308B on wire) ...");
        build_big_frame();
        send_frame();
        #20000;
        if ((tx_nib_cnt == 0) && (u_dut.oversize_cnt == 8'd1))
            $display("[CHECK 3] oversize frame dropped, oversize=1 .......... OK");
        else begin
            $display("[CHECK 3] oversize frame: tx_nib_cnt=%0d oversize=%0d ... FAIL",
                     tx_nib_cnt, u_dut.oversize_cnt);
            errors = errors + 1;
        end

        // ---------------------------------------------------------------------
        // 恢复正确帧，灌一帧到 RGMII RX
        // ---------------------------------------------------------------------
        build_small_frame();
        $display("");
        $display(" send a valid frame into RGMII RX ...");
        send_frame();

        // ---------------------------------------------------------------------
        // 等回发帧抓完
        // ---------------------------------------------------------------------
        wait (tx_frame_end == 1'b1);
        #200;

        $display(" captured %0d TX nibbles (= %0d bytes)", tx_nib_cnt, tx_nib_cnt/2);

        // 把 nibble 拼回字节
        if (tx_nib_cnt >= 68) begin
            for (i = 0; i < 34; i = i + 1)
                tx_b[i] = {txn[2*i+1], txn[2*i]};
            $display(" TX preamble : %02X %02X %02X %02X %02X %02X %02X %02X",
                     tx_b[0], tx_b[1], tx_b[2], tx_b[3],
                     tx_b[4], tx_b[5], tx_b[6], tx_b[7]);
            $write(" TX frame    :");
            for (i = 8; i < 34; i = i + 1) $write(" %02X", tx_b[i]);
            $write("\n");
        end

        $display("");
        $display("----------------------------------------------------------");

        // ---------------------------------------------------------------------
        // [4] MAC 互换
        // ---------------------------------------------------------------------
        err = 0;
        if (tx_nib_cnt != 68) err = err + 1;
        else begin
            for (i = 0; i < 6; i = i + 1)
                if (tx_b[8+i] !== content[6+i]) err = err + 1;   // 新目的 = 原源
            for (i = 0; i < 6; i = i + 1)
                if (tx_b[14+i] !== content[i]) err = err + 1;    // 新源   = 原目的
        end
        if (err == 0)
            $display("[CHECK 4] MAC swap (dst<->src) ................ OK");
        else begin
            $display("[CHECK 4] MAC swap (dst<->src) ................ FAIL (%0d bytes)", err);
            errors = errors + 1;
        end

        // ---------------------------------------------------------------------
        // [5] 帧内容最后一个字节 +1，其余载荷不变
        //     frame_len=26 → 最后一个内容字节是内容索引 21（对应 TX 字节 8+21）
        // ---------------------------------------------------------------------
        exp_last = content[21] + 8'd1;
        err = 0;
        if (tx_nib_cnt != 68) err = err + 1;
        else begin
            if (tx_b[8+21] !== exp_last) err = err + 1;
            for (i = 12; i < 21; i = i + 1)                       // type + 前 7 字节载荷不变
                if (tx_b[8+i] !== content[i]) err = err + 1;
        end
        if (err == 0)
            $display("[CHECK 5] payload last byte +1 (0x%02X->0x%02X) ........ OK",
                     content[21], exp_last);
        else begin
            $display("[CHECK 5] payload last byte +1 (0x%02X->0x%02X) ........ FAIL",
                     content[21], exp_last);
            errors = errors + 1;
        end

        // ---------------------------------------------------------------------
        // [6] 回发帧 FCS：整帧(内容+FCS) 再算 CRC 应得 residue 0xDEBB20E3
        // ---------------------------------------------------------------------
        err = 0;
        if (tx_nib_cnt != 68) err = err + 1;
        else begin
            crc_v = 32'hFFFFFFFF;
            for (i = 8; i < 34; i = i + 1)
                crc_v = crc32_next(crc_v, tx_b[i]);
            if (crc_v !== 32'hDEBB20E3) err = err + 1;
        end
        if (err == 0)
            $display("[CHECK 6] TX frame FCS residue = 0xDEBB20E3 ........... OK");
        else begin
            $display("[CHECK 6] TX frame FCS residue = 0x%08X (want DEBB20E3) FAIL", crc_v);
            errors = errors + 1;
        end

        // ---------------------------------------------------------------------
        // [7] UART 命令 0x10：读 PHY 寄存器 0（PHYAD=0, REGAD=0）
        //     期望回 2 字节 0x21 0x00（高字节在前）
        // ---------------------------------------------------------------------
        $display("");
        $display(" send UART cmd 0x10 00 00 (SMI read PHY reg0) ...");
        uart_send_byte(8'h10);
        uart_send_byte(8'h00);
        uart_send_byte(8'h00);
        uart_recv_byte(rb0);
        uart_recv_byte(rb1);

        if ((rb0 === 8'h21) && (rb1 === 8'h00))
            $display("[CHECK 7] UART 0x10 SMI read reg0 = 0x%02X%02X ......... OK", rb0, rb1);
        else begin
            $display("[CHECK 7] UART 0x10 SMI read reg0 = 0x%02X%02X (want 0x2100) FAIL",
                     rb0, rb1);
            errors = errors + 1;
        end

        // ---------------------------------------------------------------------
        // [8] UART 命令 0x14：重新走一遍 PHY 复位/配置流程
        //     期望：回 0xAA；phy_rst_n 再次拉低 → phy_ready 重新拉高；
        //           SMI 重新写 reg0 = 0x2100（PHY 模型再次记录到该命令）
        // ---------------------------------------------------------------------
        $display("");
        $display(" send UART cmd 0x14 (re-init PHY) ...");
        phy_rst_seen = 1'b0;
        // 0x14 的应答几乎是立刻就发（不像 0x10 要等 SMI 读），
        // 所以"发送命令"和"接收应答"必须并行，否则会错过应答的起始位
        fork
            uart_send_byte(8'h14);
            uart_recv_byte(rb0);
            begin
                wait (phy_rst_seen == 1'b1);           // phy_rst_n 再次拉低
                wait (u_dut.phy_ready_r == 1'b1);      // 初始化重新完成
            end
        join

        if ((rb0 === 8'hAA) && (md_cap === 64'hFFFFFFFF50022100))
            $display("[CHECK 8] UART 0x14 re-init PHY (reply AA, cfg rewritten) OK");
        else begin
            $display("[CHECK 8] UART 0x14 re-init: reply=%02X md_cap=%016X ... FAIL",
                     rb0, md_cap);
            errors = errors + 1;
        end

        // ---------------------------------------------------------------------
        // [9] UART 命令 0x11：SMI 写 PHY 寄存器 0 = 0x1140
        //     期望：回 0xAA；PHY 模型再次记录到 64 位写命令
        // ---------------------------------------------------------------------
        $display("");
        $display(" send UART cmd 0x11 00 00 11 40 (SMI write reg0) ...");
        uart_send_byte(8'h11);
        uart_send_byte(8'h00);
        uart_send_byte(8'h00);
        uart_send_byte(8'h11);
        uart_send_byte(8'h40);
        uart_recv_byte(rb0);

        if ((rb0 === 8'hAA) && (md_cap === 64'hFFFFFFFF50021140))
            $display("[CHECK 9] UART 0x11 SMI write reg0=0x1140 ........... OK");
        else begin
            $display("[CHECK 9] UART 0x11 write: reply=%02X md_cap=%016X ... FAIL",
                     rb0, md_cap);
            errors = errors + 1;
        end

        // ---------------------------------------------------------------------
        // [10] UART 命令 0x12：读统计 4 字节
        //      rx_frames[15:8] rx_frames[7:0] crc_errors tx_frames
        //      此时应为 00 01 01 01（收到 1 个好帧、1 个坏 CRC、反射 1 帧）
        // ---------------------------------------------------------------------
        $display("");
        $display(" send UART cmd 0x12 (read stats) ...");
        // 0x12 的应答也是立刻就发，收发并行才不会错过起始位
        fork
            uart_send_byte(8'h12);
            begin
                uart_recv_byte(rb0);
                uart_recv_byte(rb1);
                uart_recv_byte(rb2);
                uart_recv_byte(rb3);
            end
        join

        if ((rb0 === 8'h00) && (rb1 === 8'h01) &&
            (rb2 === 8'h01) && (rb3 === 8'h01))
            $display("[CHECK 10] UART 0x12 stats = %02X%02X %02X %02X ......... OK",
                     rb0, rb1, rb2, rb3);
        else begin
            $display("[CHECK 10] UART 0x12 stats = %02X%02X %02X %02X (want 0001 01 01) FAIL",
                     rb0, rb1, rb2, rb3);
            errors = errors + 1;
        end

        // ---------------------------------------------------------------------
        // [11] UART 命令 0x13：清统计 → 回 0xAA，计数器归零
        // ---------------------------------------------------------------------
        $display("");
        $display(" send UART cmd 0x13 (clear stats) ...");
        fork
            uart_send_byte(8'h13);
            uart_recv_byte(rb0);
        join

        if ((rb0 === 8'hAA) && (u_dut.rx_frames == 16'd0) &&
            (u_dut.crc_errors == 8'd0) && (u_dut.tx_frames == 8'd0))
            $display("[CHECK 11] UART 0x13 clear stats .................... OK");
        else begin
            $display("[CHECK 11] UART 0x13 clear stats: reply=%02X rx=%0d crc=%0d tx=%0d FAIL",
                     rb0, u_dut.rx_frames, u_dut.crc_errors, u_dut.tx_frames);
            errors = errors + 1;
        end

        // ---------------------------------------------------------------------
        // 统计信息
        // ---------------------------------------------------------------------
        $display("");
        $display(" stats (after 0x13 clear): rx_frames=%0d crc_errors=%0d tx_frames=%0d oversize=%0d",
                 u_dut.rx_frames, u_dut.crc_errors, u_dut.tx_frames, u_dut.oversize_cnt);
        $display(" dut   : frame_len=%0d crc_ok=%b", u_dut.frame_len, u_dut.crc_ok);

        $display("");
        $display("==========================================================");
        if (errors == 0)
            $display("                    RESULT : PASS");
        else
            $display("                    RESULT : FAIL (%0d errors)", errors);
        $display("==========================================================");
        $display("");
        $finish;
    end

    // 超时保护
    initial begin
        #5_000_000;
        $display("");
        $display(" TIMEOUT !!!");
        $display("==========================================================");
        $display("                    RESULT : FAIL (timeout)");
        $display("==========================================================");
        $finish;
    end

endmodule
