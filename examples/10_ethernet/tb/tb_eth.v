// =============================================================================
// tb_eth —— eth_top 双速率（1000M / 100M）RGMII 帧反射 + EEPROM 速率选择 仿真平台
`timescale 1ns/1ps
//
// 验证内容（同一仿真里两种速率都要跑一遍）：
//   [1]  上电 PHY 配置序列：RTL8211E 扩展页 7 → 0x1C=0x3000 → 页 0 → reg0 按速率
//   [2]  EEPROM 默认值 0xFF → 0x15 读速率设置返回 0x00（100M）
//   [3]  0x10 SMI 读 reg0 = 当前 BMCR
//   [4]  0x11 SMI 写（写回页 0）
//   [5]  0x17 读 EEPROM[0x10] 原始值 = 0xFF
//   [6]  0x18 写 EEPROM[0x10]=0x5A → ACK
//   [7]  0x17 再读 EEPROM[0x10] = 0x5A（验证 EEPROM 写模型 + 读回）
//   [8]  0x19 读链路状态 3 字节（bit1=1G / link / duplex）
//   [9]  0x14 重新初始化：phy_rst_n 再次拉低 + 重新配置 PHY
//   [10] 速率 A：坏 FCS 帧被丢弃（crc_errors+1）
//   [11] 速率 A：超长帧被丢弃（oversize+1）
//   [12] 速率 A：反射帧 MAC 互换
//   [13] 速率 A：帧内容最后一个字节 +1
//   [14] 速率 A：回发帧 FCS residue = 0xDEBB20E3
//   [15] 速率 A：0x12 统计 = 0001 01 01
//   [16] 0x16 写速率设置 → ACK，BUFGMUX/phy 时钟切换，PHY 重init 为新速率
//   [17] 速率 B：新配置序列（reg0 正确）+ 0x15 返回新解析值
//   [18] 速率 B：坏 FCS 帧被丢弃
//   [19] 速率 B：超长帧被丢弃
//   [20] 速率 B：反射帧 MAC 互换
//   [21] 速率 B：帧内容最后一个字节 +1
//   [22] 速率 B：回发帧 FCS residue
//   [23] 速率 B：0x12 统计
//   [24] 速率 B：0x19 链路状态含 1G 标志
//   [25] 0x16 切回速率 A → 反射一帧验证
//   [26] 0x13 清统计
//
// PHY 模型：
//   - SMI：读时按寄存器数组回值（reg0x11 PHYSR 动态反映速率/全双工/link）；
//          写时按 MDC 上升沿把 64 位命令移入，按完成沿更新寄存器并记录序列
//   - RGMII RX：100M 时每 25MHz 周期发一个 nibble（上下沿相同）；
//              1000M 时每个 rxc 边沿发一个 nibble（上升沿低、下降沿高）
//   - EEPROM：AT24C02N 同步模型（用 DUT 的 clk125 过采样 I2C 引脚），
//              256 字节存储，初值全 0xFF（模拟新片）
//
// 说明：
//   - DUT 用 CLK_BYPASS=1 旁路 MMCM（仿真快、相位可控）
//   - PHY 复位/等待/EEPROM 写周期/页切换延时都在 TB 里覆盖成很小的周期数
//   - SPEED_FORCE 可强制上电速率；本 TB 默认 0（跟随 EEPROM，新片 0xFF → 100M）
// =============================================================================
module tb_eth;

    // 上电速率来源：默认跟随 EEPROM（0 = 跟随, 1 = 强制 100M, 2 = 强制 1G）
    // 想强制测试某一档时，xvlog 加 -d SPEED_FORCE_1G 或 -d SPEED_FORCE_100M 重新编译即可
`ifdef SPEED_FORCE_1G
    parameter integer SPEED_FORCE = 2;
`elsif SPEED_FORCE_100M
    parameter integer SPEED_FORCE = 1;
`else
    parameter integer SPEED_FORCE = 0;
`endif

    // =========================================================================
    // 时钟与复位
    // =========================================================================
    reg sys_clk = 1'b0;
    always #10 sys_clk = ~sys_clk;          // 50MHz（旁路模式下 DUT 内部自产时钟）

    // RGMII RXC（PHY 侧）：频率随速率切换（100M=25MHz / 1000M=125MHz）
    reg [31:0] rxc_half_ns = 20;
    reg        rgmii_rxc   = 1'b0;
    initial begin
        rgmii_rxc = 1'b0;
        forever begin
            #(rxc_half_ns);
            rgmii_rxc = ~rgmii_rxc;
        end
    end

    reg uart_rxd = 1'b1;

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
    wire       i2c_scl;
    wire       i2c_sda;
    wire [7:0] led;

    reg cur_1g = 1'b0;      // TB 侧记录的当前速率
    reg cap_1g = 1'b0;      // TX 抓包模式

    // =========================================================================
    // DUT
    // =========================================================================
    eth_top #(
        .CLK_BYPASS       (1),
        .SPEED_FORCE      (SPEED_FORCE),
        .PHY_RST_CYCLES   (200),        // 仿真缩短：1.6us
        .PHY_WAIT_CYCLES  (600),        // 仿真缩短：4.8us
        .MDIO_DIV         (8),          // MDC ~7.8MHz（仿真快）
        .LED_CYCLES       (2000),
        .I2C_DIV          (8),          // SCL 半周期 64ns（仿真快）
        .EEPROM_WR_CYCLES (200),        // 写周期等待 1.6us
        .CFG_DELAY_CYCLES (100),        // 页切换等待 0.8us
        .FREQ_WIN_CYCLES  (1250)        // 0x1A 测频窗口：1250 clk = 10us（仿真缩短）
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
        .i2c_scl          (i2c_scl),
        .i2c_sda          (i2c_sda),
        .led              (led)
    );

    wire clk125 = u_dut.clk125;     // 用 DUT 的控制域时钟做 I2C 从机采样

    // =========================================================================
    // PHY 复位监视（0x14 检查用）
    // =========================================================================
    integer phy_rst_cnt = 0;
    always @(negedge phy_rst_n) phy_rst_cnt = phy_rst_cnt + 1;

    // =========================================================================
    // PHY 模型：SMI/MDIO
    // =========================================================================
    reg [15:0] phy_regs [0:31];
    integer    pi;

    initial begin
        for (pi = 0; pi < 32; pi = pi + 1)
            phy_regs[pi] = 16'h0000;
        phy_regs[0]  = 16'h2100;    // BMCR：复位默认
        phy_regs[1]  = 16'h786D;    // BMSR：link up（bit2=1）
        phy_regs[2]  = 16'h0141;    // PHYID1
        phy_regs[3]  = 16'h0DD0;    // PHYID2
    end

    // 通过层次引用观察 DUT 内部 MDIO 主机的状态
    wire [6:0]  md_bit  = u_dut.u_mdio.bit_idx;
    wire        md_busy = u_dut.u_mdio.busy;
    wire        md_op   = u_dut.u_mdio.op;
    wire        md_oe   = u_dut.u_mdio.mdio_oe;
    wire [4:0]  md_reg  = u_dut.u_mdio.regad;
    wire [15:0] phy_mdio_in = phy_mdio;

    // PHYSR（reg 0x11）随配置速率变化：bit15:14 速度（10=1G, 01=100M），
    // bit13 = 全双工，bit10 = link
    wire [15:0] psr_val = ((phy_regs[0] == 16'h1140) ? 16'h8000 : 16'h4000)
                          | 16'h2000 | 16'h0400;

    wire [15:0] phy_reg_sel = (md_reg == 5'h11) ? psr_val : phy_regs[md_reg];

    // 读操作：bit47 起由 PHY 驱动（TA 第一位 0，然后 16 位数据 MSB 先）
    wire phy_drv = md_busy && (md_op == 1'b0) && (md_bit >= 7'd47);
    wire phy_val = (md_bit >= 7'd48) ? phy_reg_sel[63 - md_bit] : 1'b0;

    assign phy_mdio = phy_drv ? phy_val : (md_oe ? u_dut.u_mdio.mdio_out : 1'bz);

    // 记录写命令（master 驱动期间在 MDC 上升沿移位，一次写 = 64 位）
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

    // 记录每一次 SMI 写的寄存器号/数据（用于检查初始化序列），并更新 PHY 寄存器模型
    reg [4:0]  smi_wr_reg  [0:63];
    reg [15:0] smi_wr_data [0:63];
    integer    smi_wr_n;
    initial smi_wr_n = 0;

    always @(negedge md_busy) begin
        if (md_op === 1'b1) begin
            smi_wr_reg[smi_wr_n]  = md_cap[22:18];
            smi_wr_data[smi_wr_n] = md_cap[15:0];
            smi_wr_n = smi_wr_n + 1;
            phy_regs[md_cap[22:18]] = md_cap[15:0];
        end
    end

    // 在 [base, smi_wr_n) 区间里找是否有 (regad, data) 这对写命令
    function integer smi_seq_find;
        input integer      base;
        input [4:0]        r;
        input [15:0]       d;
        integer            k;
        begin
            smi_seq_find = -1;
            for (k = base; k < smi_wr_n; k = k + 1) begin
                if ((smi_wr_reg[k] == r) && (smi_wr_data[k] == d) && (smi_seq_find < 0))
                    smi_seq_find = k;
            end
        end
    endfunction

    // =========================================================================
    // =========================================================================
    // EEPROM 模型：AT24C02N（I2C 从机，用 DUT 的 clk125 过采样 SCL/SDA）
    //   时序要点（I2C 标准）：
    //     · 从机在第 8 个数据位后的 SCL 下降沿拉低 SDA = ACK
    //     · 第 9 个时钟（ACK 时钟）的高电平期间保持低，下降沿才释放/处理本字节
    //     · 读方向：在 ACK 时钟的下降沿就开始驱动第 1 个数据位（MSB 先）
    // =========================================================================
    reg [7:0] ee_mem [0:255];
    integer   ei;

    reg        ee_drive = 1'b0;         // 1 = 拉低 SDA
    reg        ee_active = 1'b0;
    reg [3:0]  ee_bit = 4'd0;           // 0..7 数据位，8 = ACK 位
    reg [7:0]  ee_sh = 8'd0;
    reg [1:0]  ee_phase = 2'd0;         // 0=器件地址, 1=字地址, 2=写数据
    reg        ee_tx = 1'b0;            // 1 = 从机正在发数据
    reg        ee_ackph = 1'b0;         // 1 = ACK 时钟已过
    reg [7:0]  ee_txsh = 8'd0;
    reg [7:0]  ee_ptr = 8'd0;
    reg        scl_d = 1'b1;
    reg        sda_d = 1'b1;

    assign i2c_sda = ee_drive ? 1'b0 : 1'bz;
    pullup (i2c_sda);

    initial begin
        for (ei = 0; ei < 256; ei = ei + 1)
            ee_mem[ei] = 8'hFF;         // 新片默认全 0xFF
        ee_mem[0] = 8'hFF;              // 速率设置 == 0xFF → 按 100M 处理
    end

    always @(posedge clk125) begin
        scl_d <= i2c_scl;
        sda_d <= i2c_sda;

        // ---- START / STOP（SCL 高时 SDA 跳变）----
        if ((i2c_scl === 1'b1) && (scl_d === 1'b1)) begin
            if ((sda_d === 1'b1) && (i2c_sda === 1'b0)) begin          // START
                ee_active <= 1'b1;
                ee_bit    <= 4'd0;
                ee_phase  <= 2'd0;
                ee_tx     <= 1'b0;
                ee_ackph  <= 1'b0;
                $display("  [EE] %0t START", $time);
            end else if ((sda_d === 1'b0) && (i2c_sda === 1'b1)) begin // STOP
                ee_active <= 1'b0;
                $display("  [EE] %0t STOP", $time);
                ee_drive  <= 1'b0;
            end
        end

        // ---- SCL 上升沿：采样 ----
        if ((i2c_scl === 1'b1) && (scl_d === 1'b0) && ee_active) begin
            if (!ee_tx) begin
                if (ee_bit < 4'd8) begin
                    ee_sh  <= {ee_sh[6:0], i2c_sda};
                    ee_bit <= ee_bit + 1'b1;
                end else begin
                    ee_ackph <= 1'b1;          // 这是 ACK 时钟，SDA 保持低
                end
            end else begin
                if (ee_bit < 4'd8) begin
                    ee_bit <= ee_bit + 1'b1;
                end else begin
                    ee_bit <= 4'd0;            // 主机 ACK/NACK 时钟
                    if (i2c_sda === 1'b1)      // NACK（本设计只读 1 字节）
                        ee_tx <= 1'b0;
                end
            end
        end

        // ---- SCL 下降沿：驱动 SDA ----
        if ((i2c_scl === 1'b0) && (scl_d === 1'b1) && ee_active) begin
            if (!ee_tx) begin
                if (ee_bit == 4'd8) begin
                    if (!ee_ackph) begin
                        ee_drive <= 1'b1;                  // 拉低 = ACK
                    end else begin
                        // ACK 时钟结束：释放 SDA 并处理本字节
                        ee_ackph <= 1'b0;
                        ee_bit   <= 4'd0;
                        $display("  [EE] %0t byte done phase=%0d sh=%02X", $time, ee_phase, ee_sh);
                        case (ee_phase)
                            2'd0: begin
                                if (ee_sh[0]) begin        // 读方向
                                    ee_tx   <= 1'b1;
                                    ee_txsh <= {ee_mem[ee_ptr][6:0], 1'b0};
                                    ee_drive<= ~ee_mem[ee_ptr][7];
                                end else begin
                                    ee_phase <= 2'd1;
                                    ee_drive <= 1'b0;
                                end
                            end
                            2'd1: begin
                                ee_ptr   <= ee_sh;
                                ee_phase <= 2'd2;
                                ee_drive <= 1'b0;
                            end
                            2'd2: begin
                                ee_mem[ee_ptr] <= ee_sh;   // 单字节写
                                ee_drive <= 1'b0;
                            end
                            default: ee_drive <= 1'b0;
                        endcase
                    end
                end else begin
                    ee_drive <= 1'b0;
                end
            end else begin
                if (ee_bit < 4'd8) begin
                    ee_drive <= ~ee_txsh[7];
                    ee_txsh  <= {ee_txsh[6:0], 1'b0};
                end else begin
                    ee_drive <= 1'b0;
                end
            end
        end
    end

    // =========================================================================
    // RGMII TX 抓包（PHY 侧）
    //   100M：TXC 25MHz，每周期 1 个 nibble（在 negedge 采，等于本周期 nibble）
    //   1000M：TXC 125MHz，posedge 采低 nibble、negedge 采高 nibble
    // =========================================================================
    reg  [3:0] txn [0:1023];
    integer    tx_nib_cnt;
    reg        tx_cap_en;
    reg        tx_frame_end;

    initial begin
        tx_nib_cnt   = 0;
        tx_cap_en    = 1'b0;
        tx_frame_end = 1'b0;
    end

    always @(posedge rgmii_txc) begin
        if (cap_1g) begin
            #1;
            if (rgmii_tx_ctl === 1'b1 && (tx_nib_cnt < 1024)) begin
                txn[tx_nib_cnt] = rgmii_txd;
                tx_nib_cnt      = tx_nib_cnt + 1;
                tx_cap_en       = 1'b1;
            end
        end
    end

    always @(negedge rgmii_txc) begin
        if (!cap_1g) begin
            if (rgmii_tx_ctl === 1'b1 && (tx_nib_cnt < 1024)) begin
                txn[tx_nib_cnt] = rgmii_txd;
                tx_nib_cnt      = tx_nib_cnt + 1;
                tx_cap_en       = 1'b1;
            end else if (tx_cap_en) begin
                tx_cap_en    = 1'b0;
                tx_frame_end = 1'b1;      // 一帧抓完
            end
        end else begin
            #1;
            if (rgmii_tx_ctl === 1'b1 && (tx_nib_cnt < 1024)) begin
                txn[tx_nib_cnt] = rgmii_txd;
                tx_nib_cnt      = tx_nib_cnt + 1;
                tx_cap_en       = 1'b1;
            end else if (tx_cap_en) begin
                tx_cap_en    = 1'b0;
                tx_frame_end = 1'b1;
            end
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
    reg [7:0] frm     [0:511];     // 线上字节：前导+SFD+内容+FCS
    reg [7:0] txb     [0:511];     // 抓到的回发帧字节
    integer   frm_n;
    reg [31:0] crc_v;
    reg [31:0] fcs_v;
    integer    i;
    integer    err;
    integer    errors;
    integer    chk_no;
    integer    rst_cnt0;
    reg [7:0]  rb0, rb1, rb2, rb3;
    reg [7:0]  exp_last;
    integer    smi_base;

    localparam integer BIT_NS = 8680;   // 115200bps 一个 bit（125MHz 下 1085 拍 = 8680ns）
    localparam integer FREQ_WIN_CYCLES_SIM = 1250;   // 与 DUT 的 FREQ_WIN_CYCLES 保持一致
    localparam integer FREQ_WIN_NS         = 10000;  // 1250 * 8ns = 10us
    localparam integer MAX_WAIT_US = 20000;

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
    // CHECK 打印
    // =========================================================================
    task chk;
        input [8*60-1:0] name;
        input            cond;
        begin
            if (cond)
                $display("[CHECK %0d] %0s ... OK", chk_no, name);
            else begin
                $display("[CHECK %0d] %0s ... FAIL", chk_no, name);
                errors = errors + 1;
            end
            chk_no = chk_no + 1;
        end
    endtask

    // =========================================================================
    // 构造帧 / 发送帧 / 组装回发帧
    // =========================================================================
    task build_small_frame;
        integer t;
        begin
            for (t = 0; t < 7; t = t + 1) frm[t] = 8'h55;
            frm[7] = 8'hD5;
            for (t = 0; t < 22; t = t + 1) frm[8+t] = content[t];

            crc_v = 32'hFFFFFFFF;
            for (t = 0; t < 22; t = t + 1)
                crc_v = crc32_next(crc_v, content[t]);
            fcs_v = ~crc_v;

            frm[30] = fcs_v[7:0];
            frm[31] = fcs_v[15:8];
            frm[32] = fcs_v[23:16];
            frm[33] = fcs_v[31:24];
            frm_n = 34;
        end
    endtask

    // 超长帧：前导 8 字节 + 300 字节内容（>256，应被丢弃并置 oversize）
    task build_big_frame;
        integer t;
        begin
            for (t = 0; t < 8; t = t + 1)
                frm[t] = (t == 7) ? 8'hD5 : 8'h55;
            for (t = 8; t < 308; t = t + 1)
                frm[t] = 8'hAA;
            frm_n = 308;
        end
    endtask

    // 往 RGMII RX 引脚灌一帧（按当前速率）
    task send_frame;
        integer n;
        begin
            if (!cur_1g) begin
                // 100M：每 25MHz 周期 1 个 nibble，上下沿相同
                @(negedge rgmii_rxc);
                for (n = 0; n < frm_n; n = n + 1) begin
                    rgmii_rxd    = frm[n][3:0];
                    rgmii_rx_ctl = 1'b1;
                    @(negedge rgmii_rxc);
                    rgmii_rxd    = frm[n][7:4];
                    rgmii_rx_ctl = 1'b1;
                    @(negedge rgmii_rxc);
                end
                rgmii_rxd    = 4'd0;
                rgmii_rx_ctl = 1'b0;
                repeat (10) @(negedge rgmii_rxc);
            end else begin
                // 1000M：每 rxc 周期 1 字节，上升沿低 nibble、下降沿高 nibble
                @(negedge rgmii_rxc);
                #1;
                for (n = 0; n < frm_n; n = n + 1) begin
                    rgmii_rxd    = frm[n][3:0];
                    rgmii_rx_ctl = 1'b1;
                    @(posedge rgmii_rxc);
                    #1;
                    rgmii_rxd    = frm[n][7:4];
                    rgmii_rx_ctl = 1'b1;
                    @(negedge rgmii_rxc);
                    #1;
                end
                rgmii_rxd    = 4'd0;
                rgmii_rx_ctl = 1'b0;
                repeat (10) @(negedge rgmii_rxc);
            end
        end
    endtask

    // 把抓到的 nibble 拼回字节
    task assemble_tx;
        integer n;
        begin
            for (n = 0; n < (tx_nib_cnt / 2); n = n + 1)
                txb[n] = {txn[2*n+1], txn[2*n]};
        end
    endtask

    task clear_tx_capture;
        begin
            tx_nib_cnt   = 0;
            tx_cap_en    = 1'b0;
            tx_frame_end = 1'b0;
        end
    endtask

    // =========================================================================
    // 单速率完整反射测试（坏 FCS / 超长 / 正常帧三项 + 统计）
    // =========================================================================
    task reflect_group;
        integer n;
        begin
            // ---- 先清统计 ----
            fork
                uart_send_byte(8'h13);
                uart_recv_byte(rb0);
            join
            #2000;

            // ---------------- [坏 FCS 帧应被丢弃] ----------------
            build_small_frame();
            clear_tx_capture();
            $display("  send a frame with corrupted FCS (should be dropped) ...");
            frm[30] = frm[30] ^ 8'h01;             // 改坏 FCS 第一个字节
            send_frame();
            #(MAX_WAIT_US);
            $display("    speed=%s crc_errors=%0d tx_nib=%0d",
                     cur_1g ? "1G" : "100M", u_dut.crc_errors, tx_nib_cnt);
            chk("bad-FCS frame dropped, crc_errors=1",
                (tx_nib_cnt == 0) && (u_dut.crc_errors == 8'd1));

            // ---------------- [超长帧应被丢弃] ----------------
            $display("  send an oversize frame (%0d bytes on wire) ...", 308);
            build_big_frame();
            clear_tx_capture();
            send_frame();
            #(MAX_WAIT_US);
            $display("    oversize=%0d tx_nib=%0d", u_dut.oversize_cnt, tx_nib_cnt);
            chk("oversize frame dropped, oversize=1",
                (tx_nib_cnt == 0) && (u_dut.oversize_cnt == 8'd1));

            // ---------------- [正常帧：反射检查] ----------------
            $display("  send a valid frame into RGMII RX ...");
            build_small_frame();
            clear_tx_capture();
            send_frame();
            wait (tx_frame_end == 1'b1);
            #200;
            $display("    captured %0d TX nibbles (= %0d bytes)", tx_nib_cnt, tx_nib_cnt/2);
            assemble_tx();
            if (tx_nib_cnt >= 68) begin
                $display("    TX preamble : %02X %02X %02X %02X %02X %02X %02X %02X",
                         txb[0], txb[1], txb[2], txb[3], txb[4], txb[5], txb[6], txb[7]);
                $write("    TX frame    :");
                for (n = 8; n < 34; n = n + 1) $write(" %02X", txb[n]);
                $write("\n");
            end

            // MAC 互换
            err = 0;
            if (tx_nib_cnt != 68) err = err + 1;
            else begin
                for (n = 0; n < 6; n = n + 1)
                    if (txb[8+n] !== content[6+n]) err = err + 1;   // 新目的 = 原源
                for (n = 0; n < 6; n = n + 1)
                    if (txb[14+n] !== content[n]) err = err + 1;    // 新源   = 原目的
            end
            chk("MAC swap (dst<->src)", err == 0);

            // 内容最后一个字节 +1
            exp_last = content[21] + 8'd1;
            err = 0;
            if (tx_nib_cnt != 68) err = err + 1;
            else begin
                if (txb[8+21] !== exp_last) err = err + 1;
                for (n = 12; n < 21; n = n + 1)
                    if (txb[8+n] !== content[n]) err = err + 1;
            end
            chk("payload last byte +1", err == 0);

            // FCS residue
            err = 0;
            if (tx_nib_cnt != 68) err = err + 1;
            else begin
                crc_v = 32'hFFFFFFFF;
                for (n = 8; n < 34; n = n + 1)
                    crc_v = crc32_next(crc_v, txb[n]);
                if (crc_v !== 32'hDEBB20E3) err = err + 1;
            end
            chk("TX frame FCS residue = 0xDEBB20E3", err == 0);

            // ---- 统计：0001 01 01 ----
            #2000;
            fork
                uart_send_byte(8'h12);
                begin
                    uart_recv_byte(rb0);
                    uart_recv_byte(rb1);
                    uart_recv_byte(rb2);
                    uart_recv_byte(rb3);
                end
            join
            $display("    stats = %02X%02X %02X %02X", rb0, rb1, rb2, rb3);
            chk("UART 0x12 stats = 0001 01 01",
                (rb0 === 8'h00) && (rb1 === 8'h01) &&
                (rb2 === 8'h01) && (rb3 === 8'h01));
        end
    endtask

    // =========================================================================
    // 单帧反射检查（只做 MAC 互换 + FCS residue，用于切回验证）
    // =========================================================================
    task reflect_one;
        integer n;
        begin
            build_small_frame();
            clear_tx_capture();
            send_frame();
            wait (tx_frame_end == 1'b1);
            #200;
            assemble_tx();
            err = 0;
            if (tx_nib_cnt != 68) err = err + 1;
            else begin
                for (n = 0; n < 6; n = n + 1)
                    if (txb[8+n] !== content[6+n]) err = err + 1;
                crc_v = 32'hFFFFFFFF;
                for (n = 8; n < 34; n = n + 1)
                    crc_v = crc32_next(crc_v, txb[n]);
                if (crc_v !== 32'hDEBB20E3) err = err + 1;
            end
            chk("reflect one frame after switch back", err == 0);
            #2000;
        end
    endtask

    // =========================================================================
    // 切换 TB 侧 RXC 频率（配合 DUT 的 BUFGMUX 切换）
    // =========================================================================
    task set_rxc_rate;
        input is_1g;
        begin
            rxc_half_ns = is_1g ? 4 : 20;
            cap_1g      = is_1g;
            cur_1g      = is_1g;
            repeat (10) @(negedge rgmii_rxc);
        end
    endtask

    // =========================================================================
    // 等 PHY 重新初始化完成（phy_ready 先掉再起）
    // =========================================================================
    // 等重新初始化完成：先等出现新的 SMI 写（说明配置序列已开始），再等 phy_ready=1
    task wait_reinit_done;
        input integer base;
        integer wait_us;
        begin
            wait_us = 0;
            while ((smi_wr_n <= base) && (wait_us < 20000)) begin
                #1000;
                wait_us = wait_us + 1;
            end
            wait_us = 0;
            while ((u_dut.phy_ready_ctrl !== 1'b1) && (wait_us < 20000)) begin
                #1000;
                wait_us = wait_us + 1;
            end
            #2000;
            if (wait_us >= 20000) begin
                $display("  !! wait_reinit_done TIMEOUT (phy_ready=%b smi_wr_n=%0d base=%0d)",
                         u_dut.phy_ready_ctrl, smi_wr_n, base);
                errors = errors + 1;
            end
        end
    endtask
    // =========================================================================
    // 0x1A 诊断：读 phy_freq_1ms + rx_byte_cnt（8 字节应答）
    // =========================================================================
    task read_1a;
        output [31:0] freq_o;
        output [31:0] rx_o;
        reg [7:0] t0, t1, t2, t3, t4, t5, t6, t7;
        begin
            fork
                uart_send_byte(8'h1A);
                begin
                    uart_recv_byte(t0);
                    uart_recv_byte(t1);
                    uart_recv_byte(t2);
                    uart_recv_byte(t3);
                    uart_recv_byte(t4);
                    uart_recv_byte(t5);
                    uart_recv_byte(t6);
                    uart_recv_byte(t7);
                end
            join
            freq_o = {t0, t1, t2, t3};
            rx_o   = {t4, t5, t6, t7};
        end
    endtask

    // 0x1A 完整检查：频率 + rx 计数（含"发一帧后增量 = 线上字节数 + 1"）
    task diag_1a_test;
        input is_1g;
        input check_rx_zero;
        reg [31:0] f1, c1, f2, c2;
        integer    exp_freq;
        begin
            #(2*FREQ_WIN_NS);                    // 等 2 个完整测频窗口
            exp_freq = is_1g ? FREQ_WIN_CYCLES_SIM : (FREQ_WIN_CYCLES_SIM/5);
            read_1a(f1, c1);
            $display("  [0x1A] speed=%s phy_freq=%0d (expect ~%0d) rx_byte_cnt=%0d",
                     is_1g ? "1G" : "100M", f1, exp_freq, c1);
            chk("0x1A phy_freq matches phy_clk speed",
                (f1 > (exp_freq*95/100)) && (f1 < (exp_freq*105/100)));
            if (check_rx_zero)
                chk("0x1A rx_byte_cnt == 0 before any frame", c1 == 32'd0);
            else
                chk("0x1A rx_byte_cnt > 0 after frames", c1 != 32'd0);

            // 发一帧，验证 rx 计数增量（34 线上字节 + 1 个帧尾标记拍 = 35）
            build_small_frame();
            clear_tx_capture();
            send_frame();
            wait (tx_frame_end == 1'b1);
            #2000;
            read_1a(f2, c2);
            $display("  [0x1A] after one frame: rx_byte_cnt=%0d (+%0d, expect +35)",
                     c2, c2 - c1);
            chk("0x1A rx_byte_cnt +35 after one 34B frame", (c2 - c1) == 32'd35);
        end
    endtask

    // =========================================================================
    // 主流程
    // =========================================================================
    initial begin
        errors  = 0;
        chk_no  = 1;
        uart_rxd  = 1'b1;
        rgmii_rxd = 4'd0;
        rgmii_rx_ctl = 1'b0;

        // ---- 原始帧内容（22 字节）----
        for (i = 0; i < 32; i = i + 1) content[i] = 8'h00;
        for (i = 0; i < 6;  i = i + 1) content[i] = 8'hFF;        // 目的 MAC 广播
        content[6]  = 8'h24; content[7]  = 8'h4B; content[8]  = 8'hFE;
        content[9]  = 8'h06; content[10] = 8'h9D; content[11] = 8'h22;  // 源 MAC
        content[12] = 8'h08; content[13] = 8'h00;                  // 类型 0x0800
        content[14] = 8'h41; content[15] = 8'h42; content[16] = 8'h43;
        content[17] = 8'h44; content[18] = 8'h45; content[19] = 8'h46;
        content[20] = 8'h47; content[21] = 8'h48;                  // 载荷 41..48

        build_small_frame();

        $display("");
        $display("==========================================================");
        $display(" tb_eth : dual-speed (1000M/100M) RGMII reflect + EEPROM test");
        $display("==========================================================");
        $write("  origin frame content:");
        for (i = 0; i < 22; i = i + 1) $write(" %02X", content[i]);
        $write("\n  fcs = %08X\n", fcs_v);

        // ---- 等 PHY 初始化完成 ----
        wait (u_dut.phy_ready_ctrl == 1'b1);
        cur_1g = u_dut.spd_1g_ctrl;
        cap_1g = cur_1g;
        set_rxc_rate(cur_1g);
        repeat (50) @(posedge sys_clk);
        $display("");
        $display(" PHY ready. speed=%s  phy_rst_n=%b  smi_wr_n=%0d",
                 cur_1g ? "1000M" : "100M", phy_rst_n, smi_wr_n);

        // =====================================================================
        // [1] 上电 PHY 配置序列检查
        // =====================================================================
        $display("");
        $display("--- [1] power-up PHY config sequence (RTL8211E RGMII delay) ---");
        smi_base = 0;
        for (i = 0; i < smi_wr_n; i = i + 1)
            $display("    SMI WR reg 0x%02X <= 0x%04X", smi_wr_reg[i], smi_wr_data[i]);
        chk("PHY page7 select (0x1F=0x0007)",
            smi_seq_find(smi_base, 5'h1F, 16'h0007) >= 0);
        chk("RTL8211E reg 0x1C = 0x3000",
            smi_seq_find(smi_base, 5'h1C, 16'h3000) >= 0);
        chk("PHY page0 restore (0x1F=0x0000)",
            smi_seq_find(smi_base, 5'h1F, 16'h0000) >= 0);
        if (cur_1g) begin
            chk("PHY reg9 = 0x0300 (1000BASE-T advert)",
                smi_seq_find(smi_base, 5'h09, 16'h0300) >= 0);
            chk("PHY BMCR = 0x1140 (AN enable)",
                smi_seq_find(smi_base, 5'h00, 16'h1140) >= 0);
        end else begin
            chk("PHY BMCR = 0x2100 (100M full duplex)",
                smi_seq_find(smi_base, 5'h00, 16'h2100) >= 0);
        end

        // =====================================================================
        // [2] EEPROM 默认值 0xFF → 速率设置 100M
        // =====================================================================
        $display("");
        $display("--- [2] UART 0x15 read speed setting (EEPROM[0]=0xFF) ---");
        fork
            uart_send_byte(8'h15);
            uart_recv_byte(rb0);
        join
        $display("  reply = %02X", rb0);
        chk("0x15 speed setting = 00 (0xFF -> 100M)", rb0 === 8'h00);
        chk("speed setting parse matches EEPROM default", (cur_1g === 1'b0) || (SPEED_FORCE != 0));

        // =====================================================================
        // [3][4] SMI 读 reg0 / 写 reg0x1F
        // =====================================================================
        $display("");
        $display("--- [3][4] UART 0x10 SMI read reg0 / 0x11 SMI write ---");
        fork
            begin
                uart_send_byte(8'h10);
                uart_send_byte(8'h00);
                uart_send_byte(8'h00);
            end
            begin
                uart_recv_byte(rb0);
                uart_recv_byte(rb1);
            end
        join
        $display("  reg0 = %02X%02X", rb0, rb1);
        chk("0x10 SMI read reg0", ((rb0 === 8'h21) && (rb1 === 8'h00)) ||
                                  ((rb0 === 8'h11) && (rb1 === 8'h40)));

        smi_base = smi_wr_n;
        fork
            begin
                uart_send_byte(8'h11);
                uart_send_byte(8'h00);
                uart_send_byte(8'h1F);
                uart_send_byte(8'h00);
                uart_send_byte(8'h00);
            end
            uart_recv_byte(rb0);
        join
        $display("  reply = %02X  last SMI write = reg 0x%02X <= 0x%04X",
                 rb0, smi_wr_reg[smi_base], smi_wr_data[smi_base]);
        chk("0x11 SMI write page0 (0x1F=0x0000)",
            (rb0 === 8'hAA) && (smi_seq_find(smi_base, 5'h1F, 16'h0000) >= 0));

        // =====================================================================
        // [5][6][7] EEPROM 原始读写
        // =====================================================================
        $display("");
        $display("--- [5][6][7] EEPROM raw read/write (0x17 / 0x18) ---");
        fork
            begin
                uart_send_byte(8'h17);
                uart_send_byte(8'h10);
            end
            uart_recv_byte(rb0);
        join
        $display("  EEPROM[0x10] = %02X", rb0);
        chk("0x17 EEPROM[0x10] = 0xFF (new chip)", rb0 === 8'hFF);

        fork
            begin
                uart_send_byte(8'h18);
                uart_send_byte(8'h10);
                uart_send_byte(8'h5A);
            end
            uart_recv_byte(rb0);
        join
        chk("0x18 EEPROM write ACK", rb0 === 8'hAA);

        fork
            begin
                uart_send_byte(8'h17);
                uart_send_byte(8'h10);
            end
            uart_recv_byte(rb0);
        join
        $display("  EEPROM[0x10] readback = %02X", rb0);
        chk("0x17 EEPROM readback = 0x5A", rb0 === 8'h5A);

        // =====================================================================
        // [8] 链路状态 0x19
        // =====================================================================
        $display("");
        $display("--- [8] UART 0x19 link status ---");
        fork
            uart_send_byte(8'h19);
            begin
                uart_recv_byte(rb0);
                uart_recv_byte(rb1);
                uart_recv_byte(rb2);
            end
        join
        $display("  link status: speed_byte=%02X link=%02X duplex=%02X", rb0, rb1, rb2);
        chk("0x19 speed byte bit1 == configured 1G",
            ((rb0 & 8'h02) != 8'h00) == cur_1g);
        chk("0x19 link up flag", (rb1 & 8'h01) == 8'h01);
        chk("0x19 full duplex flag", (rb2 & 8'h01) == 8'h01);

        // =====================================================================
        // [9] 0x14 重新初始化 PHY
        // =====================================================================
        $display("");
        $display("--- [9] UART 0x14 re-init PHY ---");
        smi_base = smi_wr_n;
        rst_cnt0 = phy_rst_cnt;
        fork
            uart_send_byte(8'h14);
            uart_recv_byte(rb0);
        join
        wait_reinit_done(smi_base);
        $display("  reply=%02X phy_rst_cnt=%0d new smi writes=%0d",
                 rb0, phy_rst_cnt - rst_cnt0, smi_wr_n - smi_base);
        chk("0x14 reply AA + phy_rst_n toggled", (rb0 === 8'hAA) && (phy_rst_cnt > rst_cnt0));
        chk("0x14 config sequence rerun (0x1F=7, 0x1C=0x3000)",
            (smi_seq_find(smi_base, 5'h1F, 16'h0007) >= 0) &&
            (smi_seq_find(smi_base, 5'h1C, 16'h3000) >= 0));

        // =====================================================================
        // =====================================================================
        // [10] UART 0x1A 诊断（速率 A）：phy_clk 频率 + rx_valid 字节计数
        // =====================================================================
        $display("");
        $display("--- [10] UART 0x1A diagnostics at %s ---", cur_1g ? "1000M" : "100M");
        diag_1a_test(cur_1g, 1'b1);

        // [10]~[15] 速率 A 完整反射检查
        // =====================================================================
        $display("");
        $display("========== rate A = %s : reflect tests ==========", cur_1g ? "1000M" : "100M");
        reflect_group();

        // =====================================================================
        // [16][17] 0x16 切换速率
        // =====================================================================
        $display("");
        $display("--- [16] UART 0x16 write speed setting -> switch to %s ---",
                 cur_1g ? "100M" : "1000M");
        smi_base = smi_wr_n;
        fork
            begin
                uart_send_byte(8'h16);
                uart_send_byte(cur_1g ? 8'h00 : 8'h01);
            end
            uart_recv_byte(rb0);
        join
        set_rxc_rate(~cur_1g);              // TB 侧 RXC 换频
        wait_reinit_done(smi_base);
        $display("  reply=%02X speed_1g=%b smi writes=%0d",
                 rb0, u_dut.spd_1g_ctrl, smi_wr_n - smi_base);
        chk("0x16 reply AA + BUFGMUX switched",
            (rb0 === 8'hAA) && (u_dut.spd_1g_ctrl === cur_1g));

        $display("--- [17] new config sequence + 0x15 speed setting ---");
        for (i = smi_base; i < smi_wr_n; i = i + 1)
            $display("    SMI WR reg 0x%02X <= 0x%04X", smi_wr_reg[i], smi_wr_data[i]);
        chk("new config 0x1F=7 / 0x1C=0x3000",
            (smi_seq_find(smi_base, 5'h1F, 16'h0007) >= 0) &&
            (smi_seq_find(smi_base, 5'h1C, 16'h3000) >= 0));
        if (cur_1g) begin
            chk("new config reg9=0x0300 + BMCR=0x1140",
                (smi_seq_find(smi_base, 5'h09, 16'h0300) >= 0) &&
                (smi_seq_find(smi_base, 5'h00, 16'h1140) >= 0));
        end else begin
            chk("new config BMCR=0x2100",
                smi_seq_find(smi_base, 5'h00, 16'h2100) >= 0);
        end

        fork
            uart_send_byte(8'h15);
            uart_recv_byte(rb0);
        join
        $display("  0x15 speed setting = %02X", rb0);
        chk("0x15 speed setting reflects EEPROM[0] write",
            rb0 === (cur_1g ? 8'h01 : 8'h00));

        // =====================================================================
        // =====================================================================
        // [18] UART 0x1A 诊断（速率 B）：phy_clk 频率 + rx_valid 字节计数
        // =====================================================================
        $display("");
        $display("--- [18] UART 0x1A diagnostics at %s ---", cur_1g ? "1000M" : "100M");
        diag_1a_test(cur_1g, 1'b1);   // 切速会复位 phy 域，计数器清 0

        // [18]~[23] 速率 B 完整反射检查
        // =====================================================================
        $display("");
        $display("========== rate B = %s : reflect tests ==========", cur_1g ? "1000M" : "100M");
        reflect_group();

        // =====================================================================
        // [24] 新速率下 0x19
        // =====================================================================
        $display("");
        $display("--- [24] UART 0x19 link status at %s ---", cur_1g ? "1000M" : "100M");
        fork
            uart_send_byte(8'h19);
            begin
                uart_recv_byte(rb0);
                uart_recv_byte(rb1);
                uart_recv_byte(rb2);
            end
        join
        $display("  link status: speed_byte=%02X link=%02X duplex=%02X", rb0, rb1, rb2);
        chk("0x19 speed byte matches new rate",
            ((rb0 & 8'h02) != 8'h00) == cur_1g);
        chk("0x19 link/duplex at new rate",
            ((rb1 & 8'h01) == 8'h01) && ((rb2 & 8'h01) == 8'h01));

        // =====================================================================
        // [25] 0x16 切回速率 A
        // =====================================================================
        $display("");
        $display("--- [25] UART 0x16 switch back to %s ---", cur_1g ? "100M" : "1000M");
        smi_base = smi_wr_n;
        fork
            begin
                uart_send_byte(8'h16);
                uart_send_byte(cur_1g ? 8'h00 : 8'h01);
            end
            uart_recv_byte(rb0);
        join
        set_rxc_rate(~cur_1g);
        wait_reinit_done(smi_base);
        $display("  reply=%02X speed_1g=%b", rb0, u_dut.spd_1g_ctrl);
        chk("0x16 switch back ACK + BUFGMUX",
            (rb0 === 8'hAA) && (u_dut.spd_1g_ctrl === cur_1g));
        reflect_one();

        // =====================================================================
        // [26] 清统计
        // =====================================================================
        $display("");
        $display("--- [26] UART 0x13 clear stats ---");
        fork
            uart_send_byte(8'h13);
            uart_recv_byte(rb0);
        join
        #2000;
        chk("0x13 clear stats",
            (rb0 === 8'hAA) && (u_dut.rx_frames == 16'd0) &&
            (u_dut.crc_errors == 8'd0) && (u_dut.tx_frames == 8'd0));

        // =====================================================================
        // 结果
        // =====================================================================
        $display("");
        $display(" final speed = %s, rx_frames=%0d crc_errors=%0d tx_frames=%0d oversize=%0d",
                 cur_1g ? "1000M" : "100M",
                 u_dut.rx_frames, u_dut.crc_errors, u_dut.tx_frames, u_dut.oversize_cnt);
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
        #30_000_000;
        $display("");
        $display(" TIMEOUT !!!");
        $display("==========================================================");
        $display("                    RESULT : FAIL (timeout)");
        $display("==========================================================");
        $finish;
    end

endmodule
