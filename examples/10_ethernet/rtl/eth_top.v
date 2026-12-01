// =============================================================================
// Module  : eth_top
`timescale 1ns/1ps
// Function: 100M RGMII 以太网帧回环反射测试顶层（FII-PRX100T / XC7A100T-2FGG676I）
//
// 功能：
//   1. 50MHz 晶振 → clk_25m（25MHz）。除 rgmii_rx 内部"RXC 源同步采样"那一小段
//      之外，整个设计都跑在 clk_25m 单时钟域（rgmii_rx 用异步 FIFO 把 nibble 跨过来）
//   2. PHY 上电流程：phy_rst_n 拉低 ≥10ms → 释放 → 等 50ms
//      → SMI 写 PHY 寄存器 0 = 0x2100（100M 全双工，关自协商）→ phy_ready
//   3. RGMII 收（rgmii_rx）→ 帧接收 + CRC32 校验（eth_rx）
//      → 反射变换 + 重算 FCS（eth_tx）→ RGMII 发（rgmii_tx）
//   4. UART 命令（115200-8-N-1）转发 SMI 读写 PHY 寄存器、读/清统计
//   5. LED：收到一帧闪一下
//
// 命令协议（PC → FPGA，FPGA 应答）：
//   0x10 PHYAD REGAD          → 2 字节 SMI 读结果（高字节在前）
//   0x11 PHYAD REGAD DHI DLO  → 1 字节 0xAA（SMI 写）
//   0x12                      → 4 字节 rx_frames[15:8] rx_frames[7:0]
//                                      crc_errors[7:0] tx_frames[7:0]
//   0x13                      → 1 字节 0xAA（清统计）
//   0x14                      → 1 字节 0xAA（重新走一遍 PHY 复位/配置流程）
//
// 参数（默认值=上板值；仿真时由 TB 覆盖以缩短时间）：
//   CLK_BYPASS      : 1 = 旁路 MMCM 用 clk_in/2 当 25MHz（仅仿真）
//   PHY_RST_CYCLES  : phy_rst_n 低电平时间，默认 250000 = 10ms @25MHz
//   PHY_WAIT_CYCLES : 复位释放后等待时间，默认 1250000 = 50ms @25MHz
//   MDIO_DIV        : SMI 分频，MDC = 25MHz/(2*DIV) ≈ 1.56MHz（DIV=8）
//   LED_CYCLES      : 收到帧后 LED 点亮时间，默认 2500000 = 100ms
// =============================================================================
module eth_top #(
    parameter integer CLK_BYPASS      = 0,
    parameter integer PHY_RST_CYCLES  = 250_000,
    parameter integer PHY_WAIT_CYCLES = 1_250_000,
    parameter integer MDIO_DIV        = 8,
    parameter integer LED_CYCLES      = 2_500_000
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
    output wire [7:0]  led
);

    // =========================================================================
    // 1. 时钟与复位
    // =========================================================================
    wire clk25;
    wire mmcm_locked;

    clk_25m #(
        .SIM_BYPASS (CLK_BYPASS)
    ) u_clk_25m (
        .clk_in (sys_clk),
        .clk_out(clk25),
        .locked (mmcm_locked)
    );

    // 复位：板卡没有外部复位按键，这里只在 MMCM 锁定后同步释放
    // （原设计依赖外部 sys_rst_n，已改为内部常高）
    // 注意：rst_sync 必须给上电初值 0，否则仿真里是 X，
    //       rst_n_25 也是 X，下游 if(!rst_n_25) 会被判为假，状态机永远不进复位分支
    wire sys_rst_n = 1'b1;
    reg [2:0] rst_sync = 3'b000;
    always @(posedge clk25 or negedge sys_rst_n) begin
        if (!sys_rst_n) rst_sync <= 3'b000;
        else            rst_sync <= {rst_sync[1:0], 1'b1};
    end
    wire rst_n_25 = rst_sync[2] & mmcm_locked;

    // =========================================================================
    // 2. RGMII 收 / 帧接收 / 帧发送 / RGMII 发
    // =========================================================================
    wire [3:0] rx_nib;
    wire       rx_ctl;
    wire       rx_valid;

    rgmii_rx u_rgmii_rx (
        .clk_25m          (clk25),
        .rst_n            (rst_n_25),
        .rgmii_rxd_pin    (rgmii_rxd_pin),
        .rgmii_rx_ctl_pin (rgmii_rx_ctl_pin),
        .rgmii_rxc_pin    (rgmii_rxc_pin),
        .rx_nib           (rx_nib),
        .rx_ctl           (rx_ctl),
        .rx_valid         (rx_valid)
    );

    wire        frame_done;
    wire [15:0] frame_len;
    wire        crc_ok;
    wire        oversize;
    wire [7:0]  buf_raddr;     // eth_tx → eth_rx 帧缓冲读地址
    wire [7:0]  buf_rdata;     // eth_rx  → eth_tx 帧缓冲读数据

    wire [3:0] tx_nib;
    wire       tx_ctl;
    wire       tx_ce;
    wire       tx_busy;
    reg        tx_start_r;

    // PHY 上电流程相关
    reg [1:0]  pstate;
    reg [31:0] pcnt;
    reg        phy_md_start;     // 启动 SMI 写（单拍）
    reg        phy_ready_r;
    reg        phy_rst_n_r;

    // SMI 主机 / UART 共用信号
    wire        mdio_busy;
    wire        mdio_done;
    wire [15:0] mdio_rdata;
    wire        mdio_oe;
    wire        mdio_out;
    wire        mdio_in_w = phy_mdio;
    reg         reinit_req;      // 0x14：PHY 重新初始化请求（单拍）

    eth_rx u_eth_rx (
        .clk        (clk25),
        .rst_n      (rst_n_25),
        .rx_en      (~tx_busy),          // 半双工：发送期间丢弃接收
        .rx_nib     (rx_nib),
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
        .clk       (clk25),
        .rst_n     (rst_n_25),
        .start     (tx_start_r),
        .frame_len (frame_len),
        .rd_data   (buf_rdata),
        .rd_addr   (buf_raddr),
        .tx_nib    (tx_nib),
        .tx_ctl    (tx_ctl),
        .tx_ce     (tx_ce),
        .busy      (tx_busy)
    );

    rgmii_tx u_rgmii_tx (
        .clk_25m          (clk25),
        .rst_n            (rst_n_25),
        .tx_nib           (tx_nib),
        .tx_ctl           (tx_ctl),
        .tx_ce            (tx_ce),
        .rgmii_txd_pin    (rgmii_txd_pin),
        .rgmii_tx_ctl_pin (rgmii_tx_ctl_pin),
        .rgmii_txc_pin    (rgmii_txc_pin)
    );

    // 收完一帧、CRC 正确、长度合法、PHY 就绪且发送空闲 → 启动反射发送
    always @(posedge clk25 or negedge rst_n_25) begin
        if (!rst_n_25) tx_start_r <= 1'b0;
        else           tx_start_r <= frame_done && crc_ok && (!oversize)
                                      && phy_ready_r && (!tx_busy);
    end

    // =========================================================================
    // 3. PHY 上电/复位流程 + SMI（MDIO）主机
    // =========================================================================
    localparam [1:0] P_RST   = 2'd0,   // phy_rst_n 拉低
                     P_WAIT  = 2'd1,   // 复位释放后等待
                     P_MDIO  = 2'd2,   // SMI 写寄存器 0 = 0x2100
                     P_READY = 2'd3;

    always @(posedge clk25 or negedge rst_n_25) begin
        if (!rst_n_25) begin
            pstate       <= P_RST;
            pcnt         <= 32'd0;
            phy_md_start <= 1'b0;
            phy_ready_r  <= 1'b0;
            phy_rst_n_r  <= 1'b0;
        end else begin
            phy_md_start <= 1'b0;

            case (pstate)
                P_RST: begin
                    phy_rst_n_r <= 1'b0;
                    phy_ready_r <= 1'b0;
                    if (pcnt == (PHY_RST_CYCLES - 1)) begin
                        pcnt   <= 32'd0;
                        pstate <= P_WAIT;
                    end else begin
                        pcnt <= pcnt + 1'b1;
                    end
                end

                P_WAIT: begin
                    phy_rst_n_r <= 1'b1;          // 释放 PHY 复位
                    if (pcnt == (PHY_WAIT_CYCLES - 1)) begin
                        pcnt         <= 32'd0;
                        phy_md_start <= 1'b1;     // 发起 SMI 写
                        pstate       <= P_MDIO;
                    end else begin
                        pcnt <= pcnt + 1'b1;
                    end
                end

                P_MDIO: begin
                    phy_rst_n_r <= 1'b1;
                    if (mdio_done) begin           // 0x2100 写完成
                        phy_ready_r <= 1'b1;
                        pstate      <= P_READY;
                    end
                end

                P_READY: begin
                    phy_rst_n_r <= 1'b1;
                    phy_ready_r <= 1'b1;
                    if (reinit_req) begin          // 0x14：重新走一遍 PHY 复位流程
                        phy_ready_r <= 1'b0;
                        pcnt        <= 32'd0;
                        pstate      <= P_RST;
                    end
                end

                default: pstate <= P_RST;
            endcase
        end
    end

    assign phy_rst_n = phy_rst_n_r;

    // ---- SMI 主机 ----
    // PHY 上电配置 / UART 命令共用一套 SMI 总线（UART 命令要等 phy_ready 后才发起）
    // ★ 命令字段必须在整个 64 位传输期间保持稳定（mdio_master 内部用 op 控制
    //   mdio_oe 的三态方向），所以这里锁存一份，start 也延后一拍发出。
    reg         uart_md_start;
    reg         uart_md_op;
    reg  [4:0]  uart_md_phyad;
    reg  [4:0]  uart_md_regad;
    reg  [15:0] uart_md_wdata;

    wire        md_req   = phy_md_start | uart_md_start;   // 组合请求拍
    reg         md_start;
    reg         md_op;
    reg  [4:0]  md_phyad;
    reg  [4:0]  md_regad;
    reg  [15:0] md_wdata;

    always @(posedge clk25 or negedge rst_n_25) begin
        if (!rst_n_25) begin
            md_start <= 1'b0;
            md_op    <= 1'b0;
            md_phyad <= 5'd0;
            md_regad <= 5'd0;
            md_wdata <= 16'd0;
        end else begin
            md_start <= md_req;              // 延后一拍，保证命令字段已锁存
            if (phy_md_start) begin
                md_op    <= 1'b1;
                md_phyad <= 5'd0;
                md_regad <= 5'd0;
                md_wdata <= 16'h2100;        // BMCR：100M 全双工，关自协商
            end else if (uart_md_start) begin
                md_op    <= uart_md_op;
                md_phyad <= uart_md_phyad;
                md_regad <= uart_md_regad;
                md_wdata <= uart_md_wdata;
            end
        end
    end

    mdio_master #(
        .DIV (MDIO_DIV)
    ) u_mdio (
        .clk      (clk25),
        .rst_n    (rst_n_25),
        .start    (md_start),
        .op       (md_op),
        .phyad    (md_phyad),
        .regad    (md_regad),
        .wdata    (md_wdata),
        .rdata    (mdio_rdata),
        .busy     (mdio_busy),
        .done     (mdio_done),
        .mdc      (phy_mdc),
        .mdio_oe  (mdio_oe),
        .mdio_out (mdio_out),
        .mdio_in  (mdio_in_w)
    );

    assign phy_mdio = mdio_oe ? mdio_out : 1'bz;

    // =========================================================================
    // 4. 统计计数器
    // =========================================================================
    reg [15:0] rx_frames;
    reg [7:0]  crc_errors;
    reg [7:0]  tx_frames;
    reg [7:0]  oversize_cnt;
    reg        clr_stats;

    always @(posedge clk25 or negedge rst_n_25) begin
        if (!rst_n_25) begin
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
            if (frame_done) begin
                if (oversize)
                    oversize_cnt <= oversize_cnt + 1'b1;
                else if (crc_ok)
                    rx_frames    <= rx_frames + 1'b1;
                else
                    crc_errors   <= crc_errors + 1'b1;
            end
            if (tx_start_r)
                tx_frames <= tx_frames + 1'b1;
        end
    end

    // =========================================================================
    // 5. LED：收到帧闪一下
    // =========================================================================
    reg [23:0] led_cnt;

    always @(posedge clk25 or negedge rst_n_25) begin
        if (!rst_n_25)
            led_cnt <= 24'd0;
        else if (frame_done && crc_ok && (!oversize))
            led_cnt <= LED_CYCLES;              // 收到有效帧，点亮一段时间
        else if (led_cnt != 24'd0)
            led_cnt <= led_cnt - 1'b1;
    end

    assign led[0]   = (led_cnt != 24'd0);       // 收帧闪烁
    assign led[1]   = phy_ready_r;              // PHY 初始化完成
    assign led[2]   = (crc_errors != 8'd0);     // CRC 错误（常亮）
    assign led[7:3] = 5'b00000;

    // =========================================================================
    // 6. UART（115200-8-N-1） + 命令解析
    // =========================================================================
    wire [7:0] uart_rx_data;
    wire       uart_rx_valid;
    reg  [7:0] uart_tx_data;
    reg        uart_tx_start;
    wire       uart_tx_busy;

    uart_rx #(
        .CLK_FREQ  (25_000_000),
        .BAUD_RATE (115_200)
    ) u_uart_rx (
        .clk        (clk25),
        .rst_n      (rst_n_25),
        .rx         (uart_rxd),
        .data_out   (uart_rx_data),
        .data_valid (uart_rx_valid)
    );

    uart_tx #(
        .CLK_FREQ  (25_000_000),
        .BAUD_RATE (115_200)
    ) u_uart_tx (
        .clk      (clk25),
        .rst_n    (rst_n_25),
        .data_in  (uart_tx_data),
        .tx_start (uart_tx_start),
        .tx_busy  (uart_tx_busy),
        .tx       (uart_txd)
    );

    reg [2:0]  ustate;
    reg [7:0]  ucmd;
    reg [7:0]  arg0, arg1, arg2, arg3;
    reg [2:0]  arg_cnt;
    reg [2:0]  arg_need;
    reg [7:0]  lat0, lat1, lat2, lat3;
    reg [2:0]  resp_n;
    reg        resp_req;

    reg [7:0]  resp [0:3];
    reg [2:0]  resp_len;
    reg [2:0]  resp_idx;
    reg        resp_ack;
    reg [1:0]  snd_state;

    localparam [2:0] U_CMD      = 3'd0,
                     U_ARG      = 3'd1,
                     U_MDIO_REQ = 3'd2,
                     U_MDIO_WAIT= 3'd3,
                     U_QUEUE    = 3'd4;

    localparam [1:0] SD_IDLE = 2'd0,
                     SD_W1   = 2'd1,   // start 脉冲已发出
                     SD_W2   = 2'd2,   // 等 uart_tx busy 落
                     SD_NEXT = 2'd3;

    // ---- 命令解析 ----
    always @(posedge clk25 or negedge rst_n_25) begin
        if (!rst_n_25) begin
            ustate        <= U_CMD;
            ucmd          <= 8'd0;
            arg0          <= 8'd0;
            arg1          <= 8'd0;
            arg2          <= 8'd0;
            arg3          <= 8'd0;
            arg_cnt       <= 3'd0;
            arg_need      <= 3'd0;
            uart_md_start <= 1'b0;
            uart_md_op    <= 1'b0;
            uart_md_phyad <= 5'd0;
            uart_md_regad <= 5'd0;
            uart_md_wdata <= 16'd0;
            lat0          <= 8'd0;
            lat1          <= 8'd0;
            lat2          <= 8'd0;
            lat3          <= 8'd0;
            resp_n        <= 3'd0;
            resp_req      <= 1'b0;
            reinit_req    <= 1'b0;
            clr_stats     <= 1'b0;
        end else begin
            uart_md_start <= 1'b0;
            reinit_req    <= 1'b0;
            clr_stats     <= 1'b0;

            case (ustate)
                U_CMD: begin
                    if (uart_rx_valid) begin
                        ucmd    <= uart_rx_data;
                        arg_cnt <= 3'd0;
                        case (uart_rx_data)
                            8'h10: begin                       // SMI 读
                                arg_need <= 3'd2;
                                ustate   <= U_ARG;
                            end
                            8'h11: begin                       // SMI 写
                                arg_need <= 3'd4;
                                ustate   <= U_ARG;
                            end
                            8'h12: begin                       // 读统计
                                lat0     <= rx_frames[15:8];
                                lat1     <= rx_frames[7:0];
                                lat2     <= crc_errors;
                                lat3     <= tx_frames;
                                resp_n   <= 3'd4;
                                resp_req <= 1'b1;
                                ustate   <= U_QUEUE;
                            end
                            8'h13: begin                       // 清统计
                                clr_stats<= 1'b1;
                                lat0     <= 8'hAA;
                                resp_n   <= 3'd1;
                                resp_req <= 1'b1;
                                ustate   <= U_QUEUE;
                            end
                            8'h14: begin                       // 重新初始化 PHY
                                reinit_req <= 1'b1;
                                lat0       <= 8'hAA;
                                resp_n     <= 3'd1;
                                resp_req   <= 1'b1;
                                ustate     <= U_QUEUE;
                            end
                            default: ustate <= U_CMD;
                        endcase
                    end
                end

                U_ARG: begin
                    if (uart_rx_valid) begin
                        case (arg_cnt)
                            3'd0: arg0 <= uart_rx_data;
                            3'd1: arg1 <= uart_rx_data;
                            3'd2: arg2 <= uart_rx_data;
                            3'd3: arg3 <= uart_rx_data;
                        endcase
                        if ((arg_cnt + 3'd1) == arg_need)
                            ustate <= U_MDIO_REQ;
                        else
                            arg_cnt <= arg_cnt + 1'b1;
                    end
                end

                U_MDIO_REQ: begin
                    // 等 PHY 就绪且 SMI 总线空闲再发起
                    if (phy_ready_r && (!mdio_busy)) begin
                        uart_md_start <= 1'b1;
                        uart_md_op    <= (ucmd == 8'h11);
                        uart_md_phyad <= arg0[4:0];
                        uart_md_regad <= arg1[4:0];
                        uart_md_wdata <= {arg2, arg3};
                        ustate        <= U_MDIO_WAIT;
                    end
                end

                U_MDIO_WAIT: begin
                    if (mdio_done) begin
                        if (ucmd == 8'h10) begin       // 读：回 2 字节（高在前）
                            lat0   <= mdio_rdata[15:8];
                            lat1   <= mdio_rdata[7:0];
                            resp_n <= 3'd2;
                        end else begin                 // 写：回 0xAA
                            lat0   <= 8'hAA;
                            resp_n <= 3'd1;
                        end
                        resp_req <= 1'b1;
                        ustate   <= U_QUEUE;
                    end
                end

                U_QUEUE: begin
                    // 等应答发送器装载完成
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
    always @(posedge clk25 or negedge rst_n_25) begin
        if (!rst_n_25) begin
            resp[0]       <= 8'd0;
            resp[1]       <= 8'd0;
            resp[2]       <= 8'd0;
            resp[3]       <= 8'd0;
            resp_len      <= 3'd0;
            resp_idx      <= 3'd0;
            resp_ack      <= 1'b0;
            snd_state     <= SD_IDLE;
            uart_tx_data  <= 8'd0;
            uart_tx_start <= 1'b0;
        end else begin
            uart_tx_start <= 1'b0;
            resp_ack      <= 1'b0;

            // 装载（发送器空闲时才装载）
            if (resp_req && (resp_len == 3'd0) && (snd_state == SD_IDLE)) begin
                resp[0]  <= lat0;
                resp[1]  <= lat1;
                resp[2]  <= lat2;
                resp[3]  <= lat3;
                resp_len <= resp_n;
                resp_idx <= 3'd0;
                resp_ack <= 1'b1;
            end

            case (snd_state)
                SD_IDLE: begin
                    if (resp_len != 3'd0) begin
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
                    if ((resp_idx + 3'd1) < resp_len) begin
                        resp_idx  <= resp_idx + 1'b1;
                        snd_state <= SD_IDLE;
                    end else begin
                        resp_idx  <= 3'd0;
                        resp_len  <= 3'd0;
                        snd_state <= SD_IDLE;
                    end
                end
                default: snd_state <= SD_IDLE;
            endcase
        end
    end

endmodule
