// =============================================================================
// Module  : eth_top
`timescale 1ns/1ps
// Function: 1000M / 100M 双速率 RGMII 以太网帧回环反射测试顶层
//           （FII-PRX100T / XC7A100T-2FGG676I / RTL8211E / AT24C02N）
//
// 一、时钟域
//   · 控制域固定 125MHz（clk125）：UART、SMI、EEPROM/I2C、统计、LED、初始化流程
//     —— 这样 UART 分频（CLK_FREQ=125MHz）不随速率变化
//   · phy 域 = phy_clk（BUFGMUX 输出）：
//       1000M：125MHz    100M：25MHz
//     里面是 rgmii_rx / eth_rx / eth_tx / rgmii_tx
//   · 跨域只有 4 处：
//       ① 速率选择 ctrl→phy（准静态，2FF）
//       ② phy_ready   ctrl→phy（准静态，2FF）
//       ③ 统计事件    phy→ctrl（toggle + 事件码，2FF 后边沿检测）
//       ④ phy 域复位  ctrl→phy（异步置位、2FF 同步释放）
//
// 二、上电/重新初始化流程（控制域状态机）
//     读 EEPROM[0] → 解析速率 → 配置 BUFGMUX → PHY 复位 10ms → 等 50ms
//     → RTL8211E RGMII 延迟配置（扩展页 7 的 0x1C，写 0x3000）
//     → 按速度配置 PHY（100M: reg0=0x2100；1G: reg9 通告 1000FD + reg0=0x1140 自协商）
//     → phy_ready
//
// 三、EEPROM 速率约定（AT24C02N，7bit 地址 0x50，SCL=R20 / SDA=R21）
//     EEPROM[0x00] = 0x01 → 1000M
//                  = 0x00 → 100M
//                  其它值（例如新片的 0xFF）→ 按 100M 处理
//
// 四、RTL8211E RGMII 延迟（Linux rtl8211e_config_init 的权威做法）
//     扩展页 7（reg 0x1F = 0x0007）里的 reg 0x1C：bit13=强制延迟、bit12=TX 延迟、
//     bit11=RX 延迟。板上实测 bit11 由 RXDLY strap 固定、写不进去，所以只写
//     bit13|bit12 = 0x3000（不去回读校验 bit11）。写页前/后各等 1ms。
//
// 五、UART 命令（115200-8-N-1，控制域 125MHz）
//   0x10 PHYAD REGAD           → 2 字节 SMI 读（高字节在前）
//   0x11 PHYAD REGAD DHI DLO   → 0xAA（SMI 写）
//   0x12                       → 4 字节 rx_frames[15:8] rx_frames[7:0] crc_err tx_frames
//   0x13                       → 0xAA（清统计）
//   0x14                       → 0xAA（重新初始化：重读 EEPROM + 重跑 PHY 配置）
//   0x15                       → 1 字节：EEPROM[0] 解析结果 00=100M / 01=1000M
//   0x16 VAL                   → 0xAA（写 EEPROM[0]=VAL，0→100M 1→1000M，并重init PHY）
//   0x17 ADDR                  → 1 字节：EEPROM 原始读
//   0x18 ADDR VAL              → 0xAA（EEPROM 原始写）
//   0x19                       → 3 字节：
//                                 b0 bit1=1 → 1000M（配置速率）
//                                 b1 bit0=1 → link up（BMSR[2]）
//                                 b2 bit0=1 → full duplex（PHYSR[13]）
//
// 参数（默认值=上板值；仿真时由 TB 覆盖以缩短时间）：
//   CLK_BYPASS       : 1 = 旁路 MMCM（仅仿真）
//   SPEED_FORCE      : 0=跟随 EEPROM；1=强制 100M；2=强制 1G（仅影响上电/0x14 的解析）
//   PHY_RST_CYCLES   : phy_rst_n 低电平时间，默认 1_250_000 = 10ms @125MHz
//   PHY_WAIT_CYCLES  : 复位释放后等待时间，默认 6_250_000 = 50ms @125MHz
//   MDIO_DIV         : MDC = 125MHz/(2*DIV)，默认 25 → 2.5MHz
//   LED_CYCLES       : 收到帧后 LED 点亮时间，默认 12_500_000 = 100ms @125MHz
//   I2C_DIV          : SCL 半周期 = I2C_DIV 个 clk125，默认 625 → 100kHz
//   EEPROM_WR_CYCLES : EEPROM 字节写周期等待，默认 700_000 ≈ 5.6ms @125MHz
//   CFG_DELAY_CYCLES : PHY 扩展页切换后的等待，默认 125_000 = 1ms @125MHz
// =============================================================================
module eth_top #(
    parameter integer CLK_BYPASS       = 0,
    parameter integer SPEED_FORCE      = 0,
    parameter integer PHY_RST_CYCLES   = 1_250_000,
    parameter integer PHY_WAIT_CYCLES  = 6_250_000,
    parameter integer MDIO_DIV         = 25,
    parameter integer LED_CYCLES       = 12_500_000,
    parameter integer I2C_DIV          = 625,
    parameter integer EEPROM_WR_CYCLES = 700_000,
    parameter integer CFG_DELAY_CYCLES = 125_000,
    // 0x1A 测频窗口（clk125 周期数）：默认 125000 = 1ms；
    // 仿真时 TB 会调小（如 1250 = 10us）以缩短仿真时间
    parameter integer FREQ_WIN_CYCLES  = 125_000
)(
    input  wire        sys_clk,
    input  wire        uart_rxd,
    output wire        uart_txd,
    output wire [3:0]  rgmii_txd_pin,
    output wire        rgmii_tx_ctl_pin,
    output wire        rgmii_txc_pin,
    input  wire [3:0]  rgmii_rxd_pin,
    input  wire        rgmii_rx_ctl_pin,
    input  wire        rgmii_rxc_pin,
    output wire        phy_rst_n,
    output wire        phy_mdc,
    inout  wire        phy_mdio,
    output wire        i2c_scl,
    inout  wire        i2c_sda,
    output wire [7:0]  led
);

    localparam [4:0]  PHY_ADDR = 5'd0;      // 板上 RTL8211E 的 SMI 地址
    localparam [6:0]  EE_ADDR  = 7'h50;     // AT24C02N 7bit 地址
    localparam [23:0] LED_CNT_MAX = LED_CYCLES[23:0];

    // 初始化状态机的状态（提前声明，供 phy 域复位使用）
    localparam [2:0] I_EPROM = 3'd0,   // 读 EEPROM[0]
                     I_SETSPD= 3'd1,   // 应用速率（BUFGMUX select）
                     I_RST   = 3'd2,   // phy_rst_n 低
                     I_WAIT  = 3'd3,   // 复位释放后等待
                     I_CFG   = 3'd4,   // SMI 配置序列
                     I_READY = 3'd5;

    reg [2:0] istate;
    reg       phy_ready_ctrl;      // PHY 配置完成（跨域用，提前声明）

    // =========================================================================
    // 1. 时钟生成 + 复位
    // =========================================================================
    wire clk125;        // 控制域（固定 125MHz）
    wire clk25;         // 100M phy 时钟源
    wire phy_clk;       // BUFGMUX 输出 = phy 域时钟
    wire mmcm_locked;

    reg  spd_1g_ctrl;   // 1 = 1000M（BUFGMUX 选择；准静态）

    clk_gen #(
        .SIM_BYPASS (CLK_BYPASS)
    ) u_clk_gen (
        .clk_in  (sys_clk),
        .speed_1g(spd_1g_ctrl),
        .clk125  (clk125),
        .clk25   (clk25),
        .phy_clk (phy_clk),
        .locked  (mmcm_locked)
    );

    // ---- 控制域复位（MMCM 锁定后同步释放）----
    wire sys_rst_n = 1'b1;
    reg  [2:0] rst_ctrl_sync = 3'b000;
    always @(posedge clk125 or negedge sys_rst_n) begin
        if (!sys_rst_n) rst_ctrl_sync <= 3'b000;
        else            rst_ctrl_sync <= {rst_ctrl_sync[1:0], 1'b1};
    end
    wire rst_ctrl_n = rst_ctrl_sync[2] & mmcm_locked;

    // ---- phy 域复位：控制域给电平，phy 域异步置位、同步释放 ----
    wire phy_dom_rst_n_ctrl = (istate == I_READY);
    reg  [1:0] rst_phy_sync;
    always @(posedge phy_clk or negedge phy_dom_rst_n_ctrl) begin
        if (!phy_dom_rst_n_ctrl) rst_phy_sync <= 2'b00;
        else                     rst_phy_sync <= {rst_phy_sync[0], 1'b1};
    end
    wire rst_phy_n = rst_phy_sync[1];

    // ---- 速率选择同步到 phy 域（准静态）----
    reg [1:0] spd_phy_sync;
    always @(posedge phy_clk or negedge rst_phy_n) begin
        if (!rst_phy_n) spd_phy_sync <= 2'b00;
        else            spd_phy_sync <= {spd_phy_sync[0], spd_1g_ctrl};
    end
    wire spd_1g_phy = spd_phy_sync[1];

    // =========================================================================
    // 2. phy 域：RGMII 收 → 帧接收/CRC → 反射变换 → RGMII 发
    // =========================================================================
    wire [7:0] rx_byte;
    wire       rx_ctl, rx_valid;

    rgmii_rx u_rgmii_rx (
        .clk_phy          (phy_clk),
        .rst_n            (rst_phy_n),
        .speed_1g         (spd_1g_phy),
        .rgmii_rxd_pin    (rgmii_rxd_pin),
        .rgmii_rx_ctl_pin (rgmii_rx_ctl_pin),
        .rgmii_rxc_pin    (rgmii_rxc_pin),
        .rx_byte          (rx_byte),
        .rx_ctl           (rx_ctl),
        .rx_valid         (rx_valid)
    );

    wire        frame_done;
    wire [15:0] frame_len;
    wire        crc_ok;
    wire        oversize;
    wire [7:0]  buf_raddr;
    wire [7:0]  buf_rdata;

    wire [7:0] tx_byte;
    wire       tx_phase;
    wire       tx_ctl;
    wire       tx_ce;
    wire       tx_busy;
    reg        tx_start_r;

    // phy_ready 同步到 phy 域（准静态）；phy_ready_ctrl 由初始化状态机驱动
    reg  [1:0] ready_phy_sync;
    always @(posedge phy_clk or negedge rst_phy_n) begin
        if (!rst_phy_n) ready_phy_sync <= 2'b00;
        else            ready_phy_sync <= {ready_phy_sync[0], phy_ready_ctrl};
    end
    wire phy_ready_phy = ready_phy_sync[1];

    eth_rx u_eth_rx (
        .clk        (phy_clk),
        .rst_n      (rst_phy_n),
        .rx_en      (~tx_busy),         // 半双工保护：发送期间丢弃接收
        .rx_byte    (rx_byte),
        .rx_ctl     (rx_ctl),
        .rx_valid   (rx_valid),
        .rd_addr    (buf_raddr),
        .rd_data    (buf_rdata),
        .frame_done (frame_done),
        .frame_len  (frame_len),
        .crc_ok     (crc_ok),
        .oversize   (oversize)
    );

    eth_tx u_eth_tx (
        .clk       (phy_clk),
        .rst_n     (rst_phy_n),
        .speed_1g  (spd_1g_phy),
        .start     (tx_start_r),
        .frame_len (frame_len),
        .rd_data   (buf_rdata),
        .rd_addr   (buf_raddr),
        .tx_byte   (tx_byte),
        .tx_phase  (tx_phase),
        .tx_ctl    (tx_ctl),
        .tx_ce     (tx_ce),
        .busy      (tx_busy)
    );

    rgmii_tx u_rgmii_tx (
        .clk_phy          (phy_clk),
        .rst_n            (rst_phy_n),
        .speed_1g         (spd_1g_phy),
        .tx_byte          (tx_byte),
        .tx_phase         (tx_phase),
        .tx_ctl           (tx_ctl),
        .tx_ce            (tx_ce),
        .rgmii_txd_pin    (rgmii_txd_pin),
        .rgmii_tx_ctl_pin (rgmii_tx_ctl_pin),
        .rgmii_txc_pin    (rgmii_txc_pin)
    );

    // 收完一帧、CRC 正确、长度合法、PHY 就绪且发送空闲 → 启动反射发送
    always @(posedge phy_clk or negedge rst_phy_n) begin
        if (!rst_phy_n) tx_start_r <= 1'b0;
        else            tx_start_r <= frame_done && crc_ok && (!oversize)
                                      && phy_ready_phy && (!tx_busy);
    end

    // ---- phy → ctrl 统计事件（toggle + 事件码）----
    reg       ev_toggle;      // 每收到 1 帧翻转
    reg [1:0] ev_code;        // {oversize, crc_ok}
    reg       tx_toggle;      // 每发起 1 次发送翻转

    always @(posedge phy_clk or negedge rst_phy_n) begin
        if (!rst_phy_n) begin
            ev_toggle <= 1'b0;
            ev_code   <= 2'b00;
            tx_toggle <= 1'b0;
        end else begin
            if (frame_done) begin
                ev_toggle <= ~ev_toggle;
                ev_code   <= {oversize, crc_ok};
            end
            if (tx_start_r)
                tx_toggle <= ~tx_toggle;
        end
    end

    // =========================================================================
    // 3. 控制域：统计计数（从 phy 域事件同步过来）
    // =========================================================================
    reg [15:0] rx_frames;
    reg [7:0]  crc_errors;
    reg [7:0]  tx_frames;
    reg [7:0]  oversize_cnt;
    reg        clr_stats;       // 单拍

    reg  [2:0] ev_sync;
    reg  [2:0] tx_sync;
    wire       ev_pulse = ev_sync[1] ^ ev_sync[2];
    wire       tx_pulse = tx_sync[1] ^ tx_sync[2];

    always @(posedge clk125 or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin
            ev_sync <= 3'b000;
            tx_sync <= 3'b000;
        end else begin
            ev_sync <= {ev_sync[1:0], ev_toggle};
            tx_sync <= {tx_sync[1:0], tx_toggle};
        end
    end

    always @(posedge clk125 or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin
            rx_frames    <= 16'd0;
            crc_errors   <= 8'd0;
            tx_frames    <= 8'd0;
            oversize_cnt <= 8'd0;
        end else if (clr_stats) begin
            rx_frames    <= 16'd0;
            crc_errors   <= 8'd0;
            tx_frames    <= 8'd0;
            oversize_cnt <= 8'd0;
        end else begin
            if (ev_pulse) begin
                if (ev_code == 2'b01)       rx_frames    <= rx_frames + 1'b1;
                else if (ev_code == 2'b00)  crc_errors   <= crc_errors + 1'b1;
                else                        oversize_cnt <= oversize_cnt + 1'b1;
            end
            if (tx_pulse)
                tx_frames <= tx_frames + 1'b1;
        end
    end
    // =========================================================================
    // 3b. 诊断计数器（UART 0x1A 用）
    //   · phy 域 32bit 自由计数器，输出格雷码（跨时钟域安全：每次只变 1 bit）
    //   · phy 域 32bit rx_valid 字节计数（32 位饱和），同样格雷码跨域
    //   · ctrl 域 2FF 同步格雷码 → 转二进制
    //   · ctrl 域每 FREQ_WIN_CYCLES 个 clk125（默认 125000 = 1ms）做一次窗口测频：
    //       phy_freq_1ms = 窗口内 phy_clk 的周期数（125MHz→≈125000，25MHz→≈25000）
    // =========================================================================
    function [31:0] bin2gray32;
        input [31:0] b;
        begin
            bin2gray32 = b ^ (b >> 1);
        end
    endfunction

    function [31:0] gray2bin32;
        // 格雷码 → 二进制：b[i] = XOR(g[31:i])
        // 用"前缀异或"的对数级写法（5 级），避免 32 级串行异或链在 125MHz 下时序不收敛
        input [31:0] g;
        reg [31:0] s1, s2, s3, s4, s5;
        begin
            s1 = g  ^ {1'b0,  g[31:1]};
            s2 = s1 ^ {2'b0,  s1[31:2]};
            s3 = s2 ^ {4'b0,  s2[31:4]};
            s4 = s3 ^ {8'b0,  s3[31:8]};
            s5 = s4 ^ {16'b0, s4[31:16]};
            gray2bin32 = s5;
        end
    endfunction

    // ---- phy 域：自由计数器 ----
    reg  [31:0] phy_free_cnt;
    always @(posedge phy_clk or negedge rst_phy_n) begin
        if (!rst_phy_n) phy_free_cnt <= 32'd0;
        else            phy_free_cnt <= phy_free_cnt + 1'b1;
    end
    wire [31:0] phy_free_gray = bin2gray32(phy_free_cnt);

    // ---- phy 域：rx_valid 字节计数（32 位饱和）----
    //   注意：rgmii_rx 每帧会额外给 1 个 rx_ctl=0 的结束标记拍，
    //   所以每帧的增量 = 线上字节数 + 1
    reg [31:0] rx_byte_cnt_phy;
    always @(posedge phy_clk or negedge rst_phy_n) begin
        if (!rst_phy_n)
            rx_byte_cnt_phy <= 32'd0;
        else if (rx_valid && (rx_byte_cnt_phy != 32'hFFFFFFFF))
            rx_byte_cnt_phy <= rx_byte_cnt_phy + 1'b1;
    end
    wire [31:0] rx_byte_gray = bin2gray32(rx_byte_cnt_phy);

    // ---- ctrl 域：格雷码 2FF 同步 + 转二进制 ----
    reg [31:0] phy_free_g1, phy_free_g2;
    reg [31:0] rx_byte_g1, rx_byte_g2;
    always @(posedge clk125 or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin
            phy_free_g1 <= 32'd0;
            phy_free_g2 <= 32'd0;
            rx_byte_g1  <= 32'd0;
            rx_byte_g2  <= 32'd0;
        end else begin
            phy_free_g1 <= phy_free_gray;
            phy_free_g2 <= phy_free_g1;
            rx_byte_g1  <= rx_byte_gray;
            rx_byte_g2  <= rx_byte_g1;
        end
    end
    wire [31:0] phy_free_bin = gray2bin32(phy_free_g2);
    wire [31:0] rx_byte_ctrl = gray2bin32(rx_byte_g2);

    // 再打一拍：把"格雷转二进制"和"窗口做差"分成两级，125MHz 下更容易收敛
    reg  [31:0] phy_free_ctrl;
    always @(posedge clk125 or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) phy_free_ctrl <= 32'd0;
        else             phy_free_ctrl <= phy_free_bin;
    end

    // ---- ctrl 域：窗口测频 ----
    reg [31:0] freq_win_cnt;
    reg [31:0] phy_freq_1ms;
    reg [31:0] phy_cnt_prev;
    wire       freq_win_tick = (freq_win_cnt == (FREQ_WIN_CYCLES - 1));

    always @(posedge clk125 or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin
            freq_win_cnt <= 32'd0;
            phy_freq_1ms <= 32'd0;
            phy_cnt_prev <= 32'd0;
        end else if (freq_win_tick) begin
            freq_win_cnt <= 32'd0;
            phy_freq_1ms <= phy_free_ctrl - phy_cnt_prev;
            phy_cnt_prev <= phy_free_ctrl;
        end else begin
            freq_win_cnt <= freq_win_cnt + 1'b1;
        end
    end


    // =========================================================================
    // 4. 控制域：EEPROM（AT24C02N）+ I2C 主机
    // =========================================================================
    // 请求（init 与 UART 各一路，按 phy_ready 状态天然互斥）
    reg        eep_req_init;        // 初始化状态机发出的单拍请求
    reg        eep_req_uart;        // UART 引擎发出的单拍请求
    reg        eep_rw_uart;
    reg  [7:0] eep_addr_uart;
    reg  [7:0] eep_wdata_uart;

    wire       eep_req    = eep_req_init | eep_req_uart;
    wire       eep_rw_m   = eep_req_init ? 1'b0 : eep_rw_uart;
    wire [7:0] eep_addr_m = eep_req_init ? 8'h00 : eep_addr_uart;
    wire [7:0] eep_wdata_m= eep_wdata_uart;

    reg        i2c_start;
    reg        i2c_rw_r;
    reg  [7:0] i2c_word, i2c_wdata;
    wire [7:0] i2c_rdata;
    wire       i2c_busy, i2c_done, i2c_ackerr;
    wire       i2c_scl_r;
    wire       i2c_sda_low;
    wire       i2c_sda_in = i2c_sda;

    assign i2c_scl = i2c_scl_r;
    assign i2c_sda = i2c_sda_low ? 1'b0 : 1'bz;

    i2c_master #(
        .CLK_DIV (I2C_DIV)
    ) u_i2c (
        .clk      (clk125),
        .rst_n    (rst_ctrl_n),
        .start    (i2c_start),
        // 注意：i2c_rw_r 是"1=写"（与 EEPROM 控制器语义一致），
        //       i2c_master 的 rw 是"0=写 / 1=读"，这里取反
        .rw       (~i2c_rw_r),
        .dev_addr (EE_ADDR),
        .word_addr(i2c_word),
        .wdata    (i2c_wdata),
        .rdata    (i2c_rdata),
        .busy     (i2c_busy),
        .done     (i2c_done),
        .ack_err  (i2c_ackerr),
        .scl      (i2c_scl_r),
        .sda_low  (i2c_sda_low),
        .sda_in   (i2c_sda_in)
    );

    // ---- EEPROM 控制器：一次 I2C 事务 + 写周期等待，包装成 req/done ----
    localparam [1:0] E_IDLE = 2'd0,
                     E_RUN  = 2'd1,
                     E_WRWT = 2'd2;

    reg [1:0]  est;
    reg        eep_wr_lat;
    reg [31:0] eep_wcnt;
    reg        eep_done;
    reg  [7:0] eep_rdata;
    reg        eep_ackerr;

    wire eep_busy = (est != E_IDLE);

    always @(posedge clk125 or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin
            est        <= E_IDLE;
            i2c_start  <= 1'b0;
            i2c_rw_r   <= 1'b0;
            i2c_word   <= 8'd0;
            i2c_wdata  <= 8'd0;
            eep_wr_lat <= 1'b0;
            eep_wcnt   <= 32'd0;
            eep_done   <= 1'b0;
            eep_rdata  <= 8'd0;
            eep_ackerr <= 1'b0;
        end else begin
            i2c_start <= 1'b0;
            eep_done  <= 1'b0;

            case (est)
                E_IDLE: begin
                    if (eep_req) begin
                        i2c_start  <= 1'b1;
                        i2c_rw_r   <= eep_rw_m;
                        i2c_word   <= eep_addr_m;
                        i2c_wdata  <= eep_wdata_m;
                        eep_wr_lat <= ~eep_rw_m;
                        est        <= E_RUN;
                    end
                end
                E_RUN: begin
                    if (i2c_done) begin
                        eep_rdata  <= i2c_rdata;
                        eep_ackerr <= i2c_ackerr;
                        if (eep_wr_lat) begin
                            eep_wcnt <= EEPROM_WR_CYCLES;
                            est      <= E_WRWT;
                        end else begin
                            eep_done <= 1'b1;
                            est      <= E_IDLE;
                        end
                    end
                end
                E_WRWT: begin
                    // AT24C02 字节写需要 ~5ms 内部写周期
                    if (eep_wcnt == 32'd0) begin
                        eep_done <= 1'b1;
                        est      <= E_IDLE;
                    end else begin
                        eep_wcnt <= eep_wcnt - 1'b1;
                    end
                end
                default: est <= E_IDLE;
            endcase
        end
    end

    // =========================================================================
    // 5. 控制域：SMI（MDC/MDIO）主机 + 命令锁存
    // =========================================================================
    reg        md_start;
    reg        md_op;
    reg  [4:0] md_phyad, md_regad;
    reg  [15:0] md_wdata;
    wire       md_busy, md_done;
    wire [15:0] md_rdata;
    wire       md_oe, md_out;

    // 条件请求（init 序列 / UART 命令），两者不同时有效
    reg        smi_req_init;
    reg  [4:0] smi_req_init_regad;
    reg  [15:0] smi_req_init_wdata;
    reg        smi_req_uart;
    reg        smi_req_uart_op;
    reg  [4:0] smi_req_uart_phyad;
    reg  [4:0] smi_req_uart_regad;
    reg  [15:0] smi_req_uart_wdata;

    wire       smi_req = smi_req_init | smi_req_uart;

    always @(posedge clk125 or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin
            md_start <= 1'b0;
            md_op    <= 1'b0;
            md_phyad <= 5'd0;
            md_regad <= 5'd0;
            md_wdata <= 16'd0;
        end else begin
            md_start <= smi_req;            // 延后一拍，保证命令字段已锁存
            if (smi_req_init) begin
                md_op    <= 1'b1;           // 初始化序列全是写
                md_phyad <= PHY_ADDR;
                md_regad <= smi_req_init_regad;
                md_wdata <= smi_req_init_wdata;
            end else if (smi_req_uart) begin
                md_op    <= smi_req_uart_op;
                md_phyad <= smi_req_uart_phyad;
                md_regad <= smi_req_uart_regad;
                md_wdata <= smi_req_uart_wdata;
            end
        end
    end

    mdio_master #(
        .DIV (MDIO_DIV)
    ) u_mdio (
        .clk      (clk125),
        .rst_n    (rst_ctrl_n),
        .start    (md_start),
        .op       (md_op),
        .phyad    (md_phyad),
        .regad    (md_regad),
        .wdata    (md_wdata),
        .rdata    (md_rdata),
        .busy     (md_busy),
        .done     (md_done),
        .mdc      (phy_mdc),
        .mdio_oe  (md_oe),
        .mdio_out (md_out),
        .mdio_in  (phy_mdio)
    );

    assign phy_mdio = md_oe ? md_out : 1'bz;

    // =========================================================================
    // 6. 控制域：初始化状态机（EEPROM 速率 → BUFGMUX → PHY 复位 → PHY 配置）
    // =========================================================================
    reg [31:0] icnt;
    reg        phy_rst_n_r;
    reg        eep_pending;       // init 发起的 EEPROM 请求等待中
    reg  [3:0] cfg_step;
    reg [31:0] cfg_cnt;
    reg        cfg_smi_sent;
    reg  [1:0] speed_req;         // EEPROM 解析出的速率 1 = 1000M

    // 来自 UART 引擎：重新初始化请求 + 0x16 直接指定的速率
    reg        reinit_req;        // 单拍
    reg        reinit_skip;       // 1 = 跳过 EEPROM 再读（0x16 已知新速率）
    reg        uart_speed_val;    // 0x16 写入的速率值

    // EEPROM 解析规则：0x01 → 1G，其余（含 0x00 / 0xFF）→ 100M
    wire eep_speed = (eep_rdata == 8'h01) ? 1'b1 : 1'b0;
    wire forced_speed = (SPEED_FORCE == 1) ? 1'b0 :
                        (SPEED_FORCE == 2) ? 1'b1 : eep_speed;
    wire spd_target   = reinit_skip ? uart_speed_val : speed_req[0];

    always @(posedge clk125 or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin
            istate         <= I_EPROM;
            icnt           <= 32'd0;
            phy_rst_n_r    <= 1'b0;
            phy_ready_ctrl <= 1'b0;
            eep_pending    <= 1'b0;
            eep_req_init   <= 1'b0;
            smi_req_init   <= 1'b0;
            smi_req_init_regad <= 5'd0;
            smi_req_init_wdata <= 16'd0;
            cfg_step       <= 3'd0;
            cfg_cnt        <= 32'd0;
            cfg_smi_sent   <= 1'b0;
            speed_req      <= 2'd0;
            spd_1g_ctrl    <= 1'b0;
        end else begin
            eep_req_init <= 1'b0;
            smi_req_init <= 1'b0;

            case (istate)
                // ---------------- 读 EEPROM[0] ----------------
                I_EPROM: begin
                    phy_rst_n_r    <= 1'b0;
                    phy_ready_ctrl <= 1'b0;
                    if (!eep_pending && !eep_busy) begin
                        eep_req_init <= 1'b1;
                        eep_pending  <= 1'b1;
                    end
                    if (eep_done) begin
                        eep_pending <= 1'b0;
                        speed_req   <= {1'b0, forced_speed};
                        icnt        <= 32'd0;
                        istate      <= I_SETSPD;
                    end
                end

                // ---------------- 应用速率（BUFGMUX）----------------
                I_SETSPD: begin
                    phy_rst_n_r <= 1'b0;
                    spd_1g_ctrl <= spd_target;
                    if (icnt == 32'd63) begin
                        icnt   <= 32'd0;
                        istate <= I_RST;
                    end else begin
                        icnt <= icnt + 1'b1;
                    end
                end

                // ---------------- PHY 硬复位 ----------------
                I_RST: begin
                    phy_rst_n_r <= 1'b0;
                    if (icnt == (PHY_RST_CYCLES - 1)) begin
                        icnt   <= 32'd0;
                        istate <= I_WAIT;
                    end else begin
                        icnt <= icnt + 1'b1;
                    end
                end

                // ---------------- 复位释放后等待 ----------------
                I_WAIT: begin
                    phy_rst_n_r <= 1'b1;
                    if (icnt == (PHY_WAIT_CYCLES - 1)) begin
                        icnt         <= 32'd0;
                        cfg_step     <= 3'd0;
                        cfg_cnt      <= 32'd0;
                        cfg_smi_sent <= 1'b0;
                        istate       <= I_CFG;
                    end else begin
                        icnt <= icnt + 1'b1;
                    end
                end

                // ---------------- RTL8211E 延迟 + 速率配置序列 ----------------
                //  ① 页 7    ② 等 1ms   ③ 写 0x1C=0x3000   ④ 等 1ms
                //  ⑤ 页 0    ⑥ 等 1ms   ⑦ 1G: reg9=0x0300  ⑧ reg0 按速率
                I_CFG: begin
                    phy_rst_n_r <= 1'b1;
                    case (cfg_step)
                        3'd0: begin
                            if (!md_busy && !cfg_smi_sent) begin
                                smi_req_init        <= 1'b1;
                                smi_req_init_regad  <= 5'h1F;
                                smi_req_init_wdata  <= 16'h0007;
                                cfg_smi_sent        <= 1'b1;
                            end else if (md_done) begin
                                cfg_smi_sent <= 1'b0;
                                cfg_cnt      <= 32'd0;
                                cfg_step     <= 3'd1;
                            end
                        end
                        3'd1: begin
                            if (cfg_cnt == (CFG_DELAY_CYCLES - 1)) begin
                                cfg_cnt  <= 32'd0;
                                cfg_step <= 3'd2;
                            end else cfg_cnt <= cfg_cnt + 1'b1;
                        end
                        3'd2: begin
                            if (!md_busy && !cfg_smi_sent) begin
                                smi_req_init        <= 1'b1;
                                smi_req_init_regad  <= 5'h1C;
                                smi_req_init_wdata  <= 16'h3000;
                                cfg_smi_sent        <= 1'b1;
                            end else if (md_done) begin
                                cfg_smi_sent <= 1'b0;
                                cfg_cnt      <= 32'd0;
                                cfg_step     <= 3'd3;
                            end
                        end
                        3'd3: begin
                            if (cfg_cnt == (CFG_DELAY_CYCLES - 1)) begin
                                cfg_cnt  <= 32'd0;
                                cfg_step <= 3'd4;
                            end else cfg_cnt <= cfg_cnt + 1'b1;
                        end
                        3'd4: begin
                            if (!md_busy && !cfg_smi_sent) begin
                                smi_req_init        <= 1'b1;
                                smi_req_init_regad  <= 5'h1F;
                                smi_req_init_wdata  <= 16'h0000;
                                cfg_smi_sent        <= 1'b1;
                            end else if (md_done) begin
                                cfg_smi_sent <= 1'b0;
                                cfg_cnt      <= 32'd0;
                                cfg_step     <= 3'd5;
                            end
                        end
                        3'd5: begin
                            if (cfg_cnt == (CFG_DELAY_CYCLES - 1)) begin
                                cfg_cnt  <= 32'd0;
                                cfg_step <= 3'd6;
                            end else cfg_cnt <= cfg_cnt + 1'b1;
                        end
                        3'd6: begin
                            // 100M：跳过 1000BASE-T 通告
                            if (!spd_1g_ctrl) begin
                                cfg_step <= 3'd7;
                            end else if (!md_busy && !cfg_smi_sent) begin
                                smi_req_init        <= 1'b1;
                                smi_req_init_regad  <= 5'h09;
                                smi_req_init_wdata  <= 16'h0300;
                                cfg_smi_sent        <= 1'b1;
                            end else if (md_done) begin
                                cfg_smi_sent <= 1'b0;
                                cfg_step     <= 3'd7;
                            end
                        end
                        3'd7: begin
                            if (!md_busy && !cfg_smi_sent) begin
                                smi_req_init        <= 1'b1;
                                smi_req_init_regad  <= 5'h00;
                                smi_req_init_wdata  <= spd_1g_ctrl ? 16'h1140 : 16'h2100;
                                cfg_smi_sent        <= 1'b1;
                            end else if (md_done) begin
                                cfg_smi_sent <= 1'b0;
                                cfg_step     <= 4'd8;
                            end
                        end
                        default: begin
                            phy_ready_ctrl <= 1'b1;
                            istate         <= I_READY;
                        end
                    endcase
                end

                // ---------------- 就绪：等重新初始化请求 ----------------
                I_READY: begin
                    phy_rst_n_r    <= 1'b1;
                    phy_ready_ctrl <= 1'b1;
                    if (reinit_req) begin
                        phy_ready_ctrl <= 1'b0;
                        icnt           <= 32'd0;
                        cfg_smi_sent   <= 1'b0;
                        istate         <= reinit_skip ? I_SETSPD : I_EPROM;
                    end
                end

                default: istate <= I_EPROM;
            endcase
        end
    end

    assign phy_rst_n = phy_rst_n_r;

    // =========================================================================
    // 7. 控制域：UART（115200-8-N-1） + 命令解析
    // =========================================================================
    wire [7:0] uart_rx_data;
    wire       uart_rx_valid;
    reg  [7:0] uart_tx_data;
    reg        uart_tx_start;
    wire       uart_tx_busy;

    uart_rx #(
        .CLK_FREQ  (125_000_000),
        .BAUD_RATE (115_200)
    ) u_uart_rx (
        .clk        (clk125),
        .rst_n      (rst_ctrl_n),
        .rx         (uart_rxd),
        .data_out   (uart_rx_data),
        .data_valid (uart_rx_valid)
    );

    uart_tx #(
        .CLK_FREQ  (125_000_000),
        .BAUD_RATE (115_200)
    ) u_uart_tx (
        .clk      (clk125),
        .rst_n    (rst_ctrl_n),
        .data_in  (uart_tx_data),
        .tx_start (uart_tx_start),
        .tx_busy  (uart_tx_busy),
        .tx       (uart_txd)
    );

    localparam [2:0] U_CMD      = 3'd0,
                     U_ARG      = 3'd1,
                     U_EXEC     = 3'd2,
                     U_MDIO_WAIT= 3'd3,
                     U_EP_WAIT  = 3'd4,
                     U_LINK1    = 3'd5,
                     U_LINK2    = 3'd6,
                     U_QUEUE    = 3'd7;

    reg [2:0]  ustate;
    reg [7:0]  ucmd;
    reg [7:0]  arg0, arg1, arg2, arg3;
    reg [2:0]  arg_cnt;
    reg [2:0]  arg_need;
    reg [7:0]  lat0, lat1, lat2, lat3, lat4, lat5, lat6, lat7;
    reg [3:0]  resp_n;
    reg        resp_req;

    reg [15:0] bmsr_lat;       // 0x19 第一步读到的 BMSR

    reg        eep_uart_wr;
    reg        eep_uart_pending;
    reg        uart_is_16;     // 0x16 流程标记

    reg [7:0]  resp [0:7];
    reg [3:0]  resp_len;
    reg [3:0]  resp_idx;
    reg        resp_ack;
    reg [1:0]  snd_state;

    localparam [1:0] SD_IDLE = 2'd0,
                     SD_W1   = 2'd1,
                     SD_W2   = 2'd2,
                     SD_NEXT = 2'd3;

    // 命令参数个数
    function [2:0] arg_count;
        input [7:0] c;
        begin
            case (c)
                8'h10:   arg_count = 3'd2;
                8'h11:   arg_count = 3'd4;
                8'h16:   arg_count = 3'd1;
                8'h17:   arg_count = 3'd1;
                8'h18:   arg_count = 3'd2;
                default: arg_count = 3'd0;
            endcase
        end
    endfunction

    // ---- 命令解析 ----
    always @(posedge clk125 or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin
            ustate           <= U_CMD;
            ucmd             <= 8'd0;
            arg0             <= 8'd0;
            arg1             <= 8'd0;
            arg2             <= 8'd0;
            arg3             <= 8'd0;
            arg_cnt          <= 3'd0;
            arg_need         <= 3'd0;
            lat0             <= 8'd0;
            lat1             <= 8'd0;
            lat2             <= 8'd0;
            lat3             <= 8'd0;
            lat4             <= 8'd0;
            lat5             <= 8'd0;
            lat6             <= 8'd0;
            lat7             <= 8'd0;
            resp_n           <= 4'd0;
            resp_req         <= 1'b0;
            clr_stats        <= 1'b0;
            smi_req_uart     <= 1'b0;
            smi_req_uart_op  <= 1'b0;
            smi_req_uart_phyad  <= 5'd0;
            smi_req_uart_regad  <= 5'd0;
            smi_req_uart_wdata  <= 16'd0;
            eep_req_uart     <= 1'b0;
            eep_rw_uart      <= 1'b0;
            eep_addr_uart    <= 8'd0;
            eep_wdata_uart   <= 8'd0;
            eep_uart_pending <= 1'b0;
            uart_is_16       <= 1'b0;
            bmsr_lat         <= 16'd0;
            reinit_req       <= 1'b0;
            reinit_skip      <= 1'b0;
            uart_speed_val   <= 1'b0;
        end else begin
            clr_stats      <= 1'b0;
            smi_req_uart   <= 1'b0;
            eep_req_uart   <= 1'b0;
            reinit_req     <= 1'b0;

            case (ustate)
                // ---------------- 收命令字节 ----------------
                U_CMD: begin
                    resp_req <= 1'b0;
                    if (uart_rx_valid) begin
                        ucmd     <= uart_rx_data;
                        arg_cnt  <= 3'd0;
                        arg_need <= arg_count(uart_rx_data);
                        if (arg_count(uart_rx_data) == 3'd0)
                            ustate <= U_EXEC;
                        else
                            ustate <= U_ARG;
                    end
                end

                // ---------------- 收参数 ----------------
                U_ARG: begin
                    if (uart_rx_valid) begin
                        case (arg_cnt)
                            3'd0: arg0 <= uart_rx_data;
                            3'd1: arg1 <= uart_rx_data;
                            3'd2: arg2 <= uart_rx_data;
                            3'd3: arg3 <= uart_rx_data;
                        endcase
                        if ((arg_cnt + 3'd1) == arg_need)
                            ustate <= U_EXEC;
                        else
                            arg_cnt <= arg_cnt + 1'b1;
                    end
                end

                // ---------------- 执行命令 ----------------
                U_EXEC: begin
                    case (ucmd)
                        // ---- SMI 读 ----
                        8'h10: begin
                            if (phy_ready_ctrl && !md_busy) begin
                                smi_req_uart        <= 1'b1;
                                smi_req_uart_op     <= 1'b0;
                                smi_req_uart_phyad  <= arg0[4:0];
                                smi_req_uart_regad  <= arg1[4:0];
                                smi_req_uart_wdata  <= 16'd0;
                                ustate <= U_MDIO_WAIT;
                            end
                        end
                        // ---- SMI 写 ----
                        8'h11: begin
                            if (phy_ready_ctrl && !md_busy) begin
                                smi_req_uart        <= 1'b1;
                                smi_req_uart_op     <= 1'b1;
                                smi_req_uart_phyad  <= arg0[4:0];
                                smi_req_uart_regad  <= arg1[4:0];
                                smi_req_uart_wdata  <= {arg2, arg3};
                                ustate <= U_MDIO_WAIT;
                            end
                        end
                        // ---- 读统计 ----
                        8'h12: begin
                            lat0     <= rx_frames[15:8];
                            lat1     <= rx_frames[7:0];
                            lat2     <= crc_errors;
                            lat3     <= tx_frames;
                            resp_n   <= 4'd4;
                            resp_req <= 1'b1;
                            ustate   <= U_QUEUE;
                        end
                        // ---- 清统计 ----
                        8'h13: begin
                            clr_stats <= 1'b1;
                            lat0      <= 8'hAA;
                            resp_n    <= 4'd1;
                            resp_req  <= 1'b1;
                            ustate    <= U_QUEUE;
                        end
                        // ---- 重新初始化 PHY（重读 EEPROM）----
                        8'h14: begin
                            if (phy_ready_ctrl) begin
                                reinit_skip <= 1'b0;
                                reinit_req  <= 1'b1;
                                lat0        <= 8'hAA;
                                resp_n      <= 4'd1;
                                resp_req    <= 1'b1;
                                ustate      <= U_QUEUE;
                            end
                        end
                        // ---- 读速率设置（EEPROM[0] 解析）----
                        8'h15: begin
                            if (phy_ready_ctrl && !eep_busy && !eep_uart_pending) begin
                                eep_req_uart     <= 1'b1;
                                eep_rw_uart      <= 1'b0;
                                eep_addr_uart    <= 8'h00;
                                eep_wdata_uart   <= 8'd0;
                                eep_uart_pending <= 1'b1;
                                uart_is_16       <= 1'b0;
                                ustate           <= U_EP_WAIT;
                            end
                        end
                        // ---- 写速率设置：写 EEPROM[0] 后重init PHY ----
                        8'h16: begin
                            if (phy_ready_ctrl && !eep_busy && !eep_uart_pending) begin
                                eep_req_uart     <= 1'b1;
                                eep_rw_uart      <= 1'b1;
                                eep_addr_uart    <= 8'h00;
                                eep_wdata_uart   <= (arg0 == 8'h01) ? 8'h01 : 8'h00;
                                eep_uart_pending <= 1'b1;
                                uart_is_16       <= 1'b1;
                                ustate           <= U_EP_WAIT;
                            end
                        end
                        // ---- 读 EEPROM 任意字节 ----
                        8'h17: begin
                            if (phy_ready_ctrl && !eep_busy && !eep_uart_pending) begin
                                eep_req_uart     <= 1'b1;
                                eep_rw_uart      <= 1'b0;
                                eep_addr_uart    <= arg0;
                                eep_wdata_uart   <= 8'd0;
                                eep_uart_pending <= 1'b1;
                                uart_is_16       <= 1'b0;
                                ustate           <= U_EP_WAIT;
                            end
                        end
                        // ---- 写 EEPROM 任意字节 ----
                        8'h18: begin
                            if (phy_ready_ctrl && !eep_busy && !eep_uart_pending) begin
                                eep_req_uart     <= 1'b1;
                                eep_rw_uart      <= 1'b1;
                                eep_addr_uart    <= arg0;
                                eep_wdata_uart   <= arg1;
                                eep_uart_pending <= 1'b1;
                                uart_is_16       <= 1'b0;
                                ustate           <= U_EP_WAIT;
                            end
                        end
                        // ---- 读链路状态：先读 BMSR ----
                        8'h19: begin
                            if (phy_ready_ctrl && !md_busy) begin
                                smi_req_uart        <= 1'b1;
                                smi_req_uart_op     <= 1'b0;
                                smi_req_uart_regad  <= 5'h01;
                                smi_req_uart_phyad  <= PHY_ADDR;
                                smi_req_uart_wdata  <= 16'd0;
                                ustate <= U_LINK1;
                            end
                        end
                        // ---- 诊断：phy_clk 1ms 窗口测频 + rx_valid 字节计数 ----
                        //   回 8 字节：
                        //     b0-b3 = phy_freq_1ms（最近 FREQ_WIN_CYCLES 个 clk125 内
                        //             phy_clk 周期数：125MHz→≈125000，25MHz→≈25000）
                        //     b4-b7 = rx_byte_cnt（累计 rx_valid 拍数，32 位饱和）
                        8'h1A: begin
                            lat0 <= phy_freq_1ms[31:24];
                            lat1 <= phy_freq_1ms[23:16];
                            lat2 <= phy_freq_1ms[15:8];
                            lat3 <= phy_freq_1ms[7:0];
                            lat4 <= rx_byte_ctrl[31:24];
                            lat5 <= rx_byte_ctrl[23:16];
                            lat6 <= rx_byte_ctrl[15:8];
                            lat7 <= rx_byte_ctrl[7:0];
                            resp_n   <= 4'd8;
                            resp_req <= 1'b1;
                            ustate   <= U_QUEUE;
                        end
                        default: ustate <= U_CMD;
                    endcase
                end

                // ---------------- 等 SMI 完成（0x10/0x11）----------------
                U_MDIO_WAIT: begin
                    if (md_done) begin
                        if (ucmd == 8'h10) begin       // 读：回 2 字节（高在前）
                            lat0   <= md_rdata[15:8];
                            lat1   <= md_rdata[7:0];
                            resp_n <= 4'd2;
                        end else begin                 // 写：回 0xAA
                            lat0   <= 8'hAA;
                            resp_n <= 4'd1;
                        end
                        resp_req <= 1'b1;
                        ustate   <= U_QUEUE;
                    end
                end

                // ---------------- 等 EEPROM 操作完成（0x15~0x18）----------------
                U_EP_WAIT: begin
                    if (eep_done) begin
                        eep_uart_pending <= 1'b0;
                        if (uart_is_16) begin
                            // 0x16：写速率设置后重init PHY（已知新速率，跳过 EEPROM 再读）
                            uart_speed_val <= (eep_wdata_uart == 8'h01);
                            reinit_skip    <= 1'b1;
                            reinit_req     <= 1'b1;
                            lat0           <= 8'hAA;
                            resp_n         <= 4'd1;
                        end else if (ucmd == 8'h15) begin
                            lat0   <= (eep_rdata == 8'h01) ? 8'h01 : 8'h00;
                            resp_n <= 4'd1;
                        end else if (ucmd == 8'h17) begin
                            lat0   <= eep_rdata;
                            resp_n <= 4'd1;
                        end else begin                 // 0x18：写
                            lat0   <= 8'hAA;
                            resp_n <= 4'd1;
                        end
                        resp_req <= 1'b1;
                        ustate   <= U_QUEUE;
                    end
                end

                // ---------------- 0x19：第 1 步已读 BMSR，接着读 PHYSR ----------------
                U_LINK1: begin
                    if (md_done) begin
                        bmsr_lat <= md_rdata;
                        smi_req_uart        <= 1'b1;
                        smi_req_uart_op     <= 1'b0;
                        smi_req_uart_regad  <= 5'h11;
                        smi_req_uart_phyad  <= PHY_ADDR;
                        smi_req_uart_wdata  <= 16'd0;
                        ustate <= U_LINK2;
                    end
                end
                U_LINK2: begin
                    if (md_done) begin
                        lat0 <= spd_1g_ctrl ? 8'h02 : 8'h00;      // bit1 = 1G
                        lat1 <= bmsr_lat[2] ? 8'h01 : 8'h00;      // link up
                        lat2 <= md_rdata[13] ? 8'h01 : 8'h00;     // full duplex
                        resp_n   <= 4'd3;
                        resp_req <= 1'b1;
                        ustate   <= U_QUEUE;
                    end
                end

                // ---------------- 等应答发送器装载完成 ----------------
                U_QUEUE: begin
                    if (resp_ack) begin
                        resp_req <= 1'b0;
                        ustate   <= U_CMD;
                    end
                end

                default: ustate <= U_CMD;
            endcase
        end
    end

    // ---- 应答发送：把 lat0..lat3/resp_n 装进队列，逐字节送 uart_tx ----
    always @(posedge clk125 or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n) begin
            resp[0]       <= 8'd0;
            resp[1]       <= 8'd0;
            resp[2]       <= 8'd0;
            resp[3]       <= 8'd0;
            resp[4]       <= 8'd0;
            resp[5]       <= 8'd0;
            resp[6]       <= 8'd0;
            resp[7]       <= 8'd0;
            resp_len      <= 4'd0;
            resp_idx      <= 4'd0;
            resp_ack      <= 1'b0;
            snd_state     <= SD_IDLE;
            uart_tx_data  <= 8'd0;
            uart_tx_start <= 1'b0;
        end else begin
            uart_tx_start <= 1'b0;
            resp_ack      <= 1'b0;

            // 装载（发送器空闲时才装载）
            if (resp_req && (resp_len == 4'd0) && (snd_state == SD_IDLE)) begin
                resp[0]  <= lat0;
                resp[1]  <= lat1;
                resp[2]  <= lat2;
                resp[3]  <= lat3;
                resp[4]  <= lat4;
                resp[5]  <= lat5;
                resp[6]  <= lat6;
                resp[7]  <= lat7;
                resp_len <= resp_n;
                resp_idx <= 4'd0;
                resp_ack <= 1'b1;
            end

            case (snd_state)
                SD_IDLE: begin
                    if (resp_len != 4'd0) begin
                        uart_tx_data  <= resp[resp_idx];
                        uart_tx_start <= 1'b1;
                        snd_state     <= SD_W1;
                    end
                end
                SD_W1: snd_state <= SD_W2;
                SD_W2: begin
                    if (!uart_tx_busy)
                        snd_state <= SD_NEXT;
                end
                SD_NEXT: begin
                    if ((resp_idx + 4'd1) < resp_len) begin
                        resp_idx  <= resp_idx + 1'b1;
                        snd_state <= SD_IDLE;
                    end else begin
                        resp_idx  <= 4'd0;
                        resp_len  <= 4'd0;
                        snd_state <= SD_IDLE;
                    end
                end
                default: snd_state <= SD_IDLE;
            endcase
        end
    end

    // =========================================================================
    // 8. LED
    // =========================================================================
    reg [23:0] led_cnt;

    always @(posedge clk125 or negedge rst_ctrl_n) begin
        if (!rst_ctrl_n)
            led_cnt <= 24'd0;
        else if (ev_pulse && (ev_code == 2'b01))
            led_cnt <= LED_CNT_MAX;             // 收到有效帧，点亮一段时间
        else if (led_cnt != 24'd0)
            led_cnt <= led_cnt - 1'b1;
    end

    // 板上 LED 是低电平点亮（与 06 例程一致），所以这里统一取反：
    //   输出 0 = 灯亮，输出 1 = 灯灭
    assign led[0]   = ~(led_cnt != 24'd0);      // 收帧闪烁（收到→亮）
    assign led[1]   = ~phy_ready_ctrl;          // PHY 初始化完成（完成→亮）
    assign led[2]   = ~(crc_errors != 8'd0);    // CRC 错误（有错→亮）
    assign led[3]   = ~spd_1g_ctrl;             // 当前 1G（1G→亮）
    assign led[7:4] = 4'b1111;                  // 未用，灭

endmodule
