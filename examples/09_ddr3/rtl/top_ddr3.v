`timescale 1ns/1ps
// =============================================================================
// Module  : top_ddr3
// Function: FII-PRX100T DDR3 读写测试顶层
//
//   sys_clk_i (50 MHz, D18) --> MIG 7 Series (native, 4:1) --> DDR3 (x16, 256MB)
//   UART 115200-8-N-1 <-- CP2102 --> 命令解析 / 结果返回 (50 MHz 域)
//   测试引擎运行在 MIG ui_clk (100 MHz) 域，通过 toggle 握手跨时钟域。
//
// 串口协议（大端）：
//   0x01                          -> 4B 状态 {calib_done, busy, last_pass, 0}
//   0x02 ADDR[4] LEN[4]           -> AA  启动测试（地址/长度单位：32 位字）
//   0x03                          -> 8B 结果 {err_cnt[4], first_err_addr[4]}
//   0x04 ADDR[4]                  -> 4B 读回的 32 位字
//   0x05 ADDR[4] DATA[4]          -> AA  写 1 个 32 位字
//   0x06                          -> AA  清错误计数
//   非法/忙时返回 0xEE
//
// 注意：DDR3 芯片 CS# 在板上直接接 GND，MIG 配置里 Controller CS = Disable，
//       因此本设计没有 ddr3_cs_n 端口。
// =============================================================================
module top_ddr3 #(
    parameter integer CLK_FREQ  = 50_000_000,
    parameter integer BAUD_RATE = 115_200,
    parameter integer TMO_CYCLE = 24_000_000      // 480 ms @ 50 MHz，单字操作超时
)(
    // 时钟 / 串口
    input  wire sys_clk_i,      // 50 MHz，D18（MIG 生成的 XDC 已约束此引脚）
    input  wire uart_rxd,       // L17
    output wire uart_txd,       // L18
    // DDR3 物理接口（端口名必须与 MIG 生成的 XDC 一致）
    output wire [13:0] ddr3_addr,
    output wire [2:0]  ddr3_ba,
    output wire        ddr3_ras_n,
    output wire        ddr3_cas_n,
    output wire        ddr3_we_n,
    output wire        ddr3_reset_n,
    output wire [0:0]  ddr3_ck_p,
    output wire [0:0]  ddr3_ck_n,
    output wire [0:0]  ddr3_cke,
    output wire [1:0]  ddr3_dm,
    output wire [0:0]  ddr3_odt,
    inout  wire [15:0] ddr3_dq,
    inout  wire [1:0]  ddr3_dqs_p,
    inout  wire [1:0]  ddr3_dqs_n
);

// ---------------------------------------------------------------------------
// 时钟
//   板上只有 50 MHz 晶振；MIG 的 "Use System Clock" 参考时钟模式要求系统时钟
//   本身就是 IDELAYCTRL 的 200 MHz 参考时钟（MIG 内部把 sys_clk_i 直接接到
//   IDELAYCTRL 的 REFCLK）。所以这里用 MMCM 把 50 MHz 倍频到 200 MHz，
//   再以 SystemClock = "No Buffer" 方式送进 MIG。
//   50 MHz（clk_50）供 UART / 命令逻辑使用。
// ---------------------------------------------------------------------------
wire clk_50_ibuf;
wire clk_50;
wire clk_200_unbuf;
wire clk_200;
wire mmcm_fb;

IBUF ibuf_sys_clk (
    .I (sys_clk_i),
    .O (clk_50_ibuf)
);

BUFG bufg_sys_clk (
    .I (clk_50_ibuf),
    .O (clk_50)
);

MMCME2_BASE #(
    .BANDWIDTH          ("OPTIMIZED"),
    .CLKFBOUT_MULT_F    (16.0),       // 50 MHz * 16 = 800 MHz VCO
    .CLKFBOUT_PHASE     (0.0),
    .CLKIN1_PERIOD      (20.0),
    .CLKOUT0_DIVIDE_F   (4.0),        // 800 MHz / 4 = 200 MHz
    .CLKOUT0_DUTY_CYCLE (0.5),
    .CLKOUT0_PHASE      (0.0),
    .DIVCLK_DIVIDE      (1),
    .REF_JITTER1        (0.010),
    .STARTUP_WAIT       ("FALSE")
) u_mmcm_200 (
    .CLKOUT0  (clk_200_unbuf),
    .CLKOUT1  (),
    .CLKOUT2  (),
    .CLKOUT3  (),
    .CLKOUT4  (),
    .CLKOUT5  (),
    .CLKFBOUT (mmcm_fb),
    .CLKFBIN  (mmcm_fb),
    .CLKIN1   (clk_50),
    .LOCKED   (),
    .PWRDWN   (1'b0),
    .RST      (1'b0)
);

BUFG bufg_200 (
    .I (clk_200_unbuf),
    .O (clk_200)
);

// ---------------------------------------------------------------------------
// 上电复位（板上无复位按键，上电后 256 拍释放，约 5.1 us）
// ---------------------------------------------------------------------------
reg [8:0] por_cnt = 9'd0;
reg       rst_n   = 1'b0;

always @(posedge clk_50) begin
    if (!por_cnt[8]) por_cnt <= por_cnt + 1'b1;
    else             rst_n   <= 1'b1;
end

// ---------------------------------------------------------------------------
// MIG 7 Series 实例（native 接口）
// ---------------------------------------------------------------------------
wire        ui_clk;
wire        ui_clk_sync_rst;
wire        init_calib_complete;
wire [11:0] device_temp;

wire [27:0]  app_addr;
wire [2:0]   app_cmd;
wire         app_en;
wire         app_rdy;
wire [127:0] app_wdf_data;
wire         app_wdf_end;
wire [15:0]  app_wdf_mask;
wire         app_wdf_wren;
wire         app_wdf_rdy;
wire [127:0] app_rd_data;
wire         app_rd_data_end;
wire         app_rd_data_valid;

mig_0 u_mig (
    .ddr3_dq            (ddr3_dq),
    .ddr3_dqs_n         (ddr3_dqs_n),
    .ddr3_dqs_p         (ddr3_dqs_p),
    .ddr3_addr          (ddr3_addr),
    .ddr3_ba            (ddr3_ba),
    .ddr3_ras_n         (ddr3_ras_n),
    .ddr3_cas_n         (ddr3_cas_n),
    .ddr3_we_n          (ddr3_we_n),
    .ddr3_reset_n       (ddr3_reset_n),
    .ddr3_ck_p          (ddr3_ck_p),
    .ddr3_ck_n          (ddr3_ck_n),
    .ddr3_cke           (ddr3_cke),
    .ddr3_dm            (ddr3_dm),
    .ddr3_odt           (ddr3_odt),
    .sys_clk_i          (clk_200),
    .app_addr           (app_addr),
    .app_cmd            (app_cmd),
    .app_en             (app_en),
    .app_wdf_data       (app_wdf_data),
    .app_wdf_end        (app_wdf_end),
    .app_wdf_mask       (app_wdf_mask),
    .app_wdf_wren       (app_wdf_wren),
    .app_rd_data        (app_rd_data),
    .app_rd_data_end    (app_rd_data_end),
    .app_rd_data_valid  (app_rd_data_valid),
    .app_rdy            (app_rdy),
    .app_wdf_rdy        (app_wdf_rdy),
    .app_sr_req         (1'b0),
    .app_ref_req        (1'b0),
    .app_zq_req         (1'b0),
    .app_sr_active      (),
    .app_ref_ack        (),
    .app_zq_ack         (),
    .ui_clk             (ui_clk),
    .ui_clk_sync_rst    (ui_clk_sync_rst),
    .init_calib_complete(init_calib_complete),
    .device_temp        (device_temp),
    .sys_rst            (rst_n)
);

// ---------------------------------------------------------------------------
// UART 收发（50 MHz, 115200）
// ---------------------------------------------------------------------------
wire [7:0] urx_data;
wire       urx_valid;

uart_rx #(
    .CLK_FREQ  (CLK_FREQ),
    .BAUD_RATE (BAUD_RATE)
) u_uart_rx (
    .clk        (clk_50),
    .rst_n      (rst_n),
    .rx         (uart_rxd),
    .data_out   (urx_data),
    .data_valid (urx_valid)
);

reg  [7:0] utx_data;
reg        utx_start;
wire       utx_busy;

uart_tx #(
    .CLK_FREQ  (CLK_FREQ),
    .BAUD_RATE (BAUD_RATE)
) u_uart_tx (
    .clk      (clk_50),
    .rst_n    (rst_n),
    .data_in  (utx_data),
    .tx_start (utx_start),
    .tx_busy  (utx_busy),
    .tx       (uart_txd)
);

// ---------------------------------------------------------------------------
// 跨时钟域：50 MHz -> ui_clk（命令）
//   命令参数在 50 MHz 域先稳定，再翻转 toggle；ui_clk 侧同步后取用。
// ---------------------------------------------------------------------------
reg        req_toggle;
reg [2:0]  req_kind;          // 1=start, 2=read1, 3=write1, 4=clear
reg [31:0] req_a;             // addr
reg [31:0] req_b;             // len / wdata

reg rq_s0, rq_s1, rq_s2;
always @(posedge ui_clk) begin
    if (ui_clk_sync_rst) begin
        rq_s0 <= 1'b0;
        rq_s1 <= 1'b0;
        rq_s2 <= 1'b0;
    end else begin
        rq_s0 <= req_toggle;
        rq_s1 <= rq_s0;
        rq_s2 <= rq_s1;
    end
end
wire req_pulse = rq_s1 ^ rq_s2;

reg        start_req_u, rd_req_u, wr_req_u, clr_req_u;
reg [31:0] req_a_u, req_b_u;

always @(posedge ui_clk) begin
    start_req_u <= 1'b0;
    rd_req_u    <= 1'b0;
    wr_req_u    <= 1'b0;
    clr_req_u   <= 1'b0;
    if (ui_clk_sync_rst) begin
        req_a_u <= 32'd0;
        req_b_u <= 32'd0;
    end else if (req_pulse) begin
        req_a_u <= req_a;
        req_b_u <= req_b;
        case (req_kind)
            3'd1: start_req_u <= 1'b1;
            3'd2: rd_req_u    <= 1'b1;
            3'd3: wr_req_u    <= 1'b1;
            3'd4: clr_req_u   <= 1'b1;
            default: ;
        endcase
    end
end

// ---------------------------------------------------------------------------
// 测试引擎（ui_clk 域）
// ---------------------------------------------------------------------------
wire        busy_u;
wire        last_pass_u;
wire [31:0] err_cnt_u;
wire [31:0] first_err_u;
wire [31:0] rd_word_u;
wire        op_done_u;

ddr3_tester #(
    .APP_ADDR_WIDTH (28),
    .APP_DATA_WIDTH (128),
    .APP_MASK_WIDTH (16)
) u_tester (
    .clk            (ui_clk),
    .rst            (ui_clk_sync_rst),
    .start_req      (start_req_u),
    .start_addr     (req_a_u),
    .start_len      (req_b_u),
    .rd_req         (rd_req_u),
    .rd_addr        (req_a_u),
    .wr_req         (wr_req_u),
    .wr_addr        (req_a_u),
    .wr_data        (req_b_u),
    .clr_req        (clr_req_u),
    .busy           (busy_u),
    .last_pass      (last_pass_u),
    .err_cnt        (err_cnt_u),
    .first_err_addr (first_err_u),
    .rd_word_out    (rd_word_u),
    .op_done        (op_done_u),
    .app_addr       (app_addr),
    .app_cmd        (app_cmd),
    .app_en         (app_en),
    .app_rdy        (app_rdy),
    .app_wdf_data   (app_wdf_data),
    .app_wdf_end    (app_wdf_end),
    .app_wdf_mask   (app_wdf_mask),
    .app_wdf_wren   (app_wdf_wren),
    .app_wdf_rdy    (app_wdf_rdy),
    .app_rd_data    (app_rd_data),
    .app_rd_data_end(app_rd_data_end),
    .app_rd_data_valid(app_rd_data_valid)
);

// ---------------------------------------------------------------------------
// 跨时钟域：ui_clk -> 50 MHz（完成脉冲 / 状态）
// ---------------------------------------------------------------------------
reg done_toggle;
always @(posedge ui_clk) begin
    if (ui_clk_sync_rst)   done_toggle <= 1'b0;
    else if (op_done_u)    done_toggle <= ~done_toggle;
end

reg dt_s0, dt_s1, dt_s2;
always @(posedge clk_50 or negedge rst_n) begin
    if (!rst_n) begin
        dt_s0 <= 1'b0;
        dt_s1 <= 1'b0;
        dt_s2 <= 1'b0;
    end else begin
        dt_s0 <= done_toggle;
        dt_s1 <= dt_s0;
        dt_s2 <= dt_s1;
    end
end
wire done_pulse = dt_s1 ^ dt_s2;

// 状态同步
reg busy_s0, busy_s1;
reg cal_s0,  cal_s1;
always @(posedge clk_50 or negedge rst_n) begin
    if (!rst_n) begin
        busy_s0 <= 1'b0;
        busy_s1 <= 1'b0;
        cal_s0  <= 1'b0;
        cal_s1  <= 1'b0;
    end else begin
        busy_s0 <= busy_u;
        busy_s1 <= busy_s0;
        cal_s0  <= init_calib_complete;
        cal_s1  <= cal_s0;
    end
end

// 结果锁存（引擎在 op_done 后保持稳定，无需多级同步）
reg [31:0] res_err;
reg [31:0] res_first;
reg [31:0] res_rd;
reg        res_pass;
reg        done_flag;
reg        clr_done_flag;     // 由命令解析器置位，清掉旧的完成标志

always @(posedge clk_50 or negedge rst_n) begin
    if (!rst_n) begin
        res_err   <= 32'd0;
        res_first <= 32'd0;
        res_rd    <= 32'd0;
        res_pass  <= 1'b0;
        done_flag <= 1'b0;
    end else begin
        if (done_pulse) begin
            res_err   <= err_cnt_u;
            res_first <= first_err_u;
            res_pass  <= last_pass_u;
            res_rd    <= rd_word_u;
            done_flag <= 1'b1;
        end
        if (clr_done_flag) done_flag <= 1'b0;
    end
end

// ---------------------------------------------------------------------------
// UART 命令解析 / 响应（50 MHz 域）
// ---------------------------------------------------------------------------
localparam [2:0] P_IDLE  = 3'd0,
                 P_ARG    = 3'd1,
                 P_ISSUE  = 3'd2,
                 P_WAIT   = 3'd3,
                 P_TX     = 3'd4,
                 P_TXW    = 3'd5;   // 等 TX busy 拉高（防止连发丢字节）

localparam [7:0] ACK = 8'hAA,
                 ERR = 8'hEE;

reg [2:0]  p_state;
reg [7:0]  p_cmd;
reg [3:0]  p_need;
reg [3:0]  p_got;
reg [63:0] p_shift;
reg [2:0]  p_reqkind;
reg [31:0] p_reqa, p_reqb;
reg [2:0]  p_waitkind;
reg [31:0] p_tmo;

reg [63:0] tx_data;
reg [3:0]  tx_left;
reg        tx_active;

wire [63:0] p_shift_next = {p_shift[55:0], urx_data};
wire [6:0]  tx_idx        = {tx_left - 4'd1, 3'b000};

// 状态字：首字节 calib_done, 次字节 busy, 第 3 字节 last_pass, 第 4 字节保留
wire [31:0] status_word = { {5'b0, cal_s1}, {7'b0, busy_s1}, {7'b0, res_pass}, 8'h00 };

always @(posedge clk_50 or negedge rst_n) begin
    if (!rst_n) begin
        p_state      <= P_IDLE;
        p_cmd        <= 8'h00;
        p_need       <= 4'd0;
        p_got        <= 4'd0;
        p_shift      <= 64'd0;
        p_reqkind    <= 3'd0;
        p_reqa       <= 32'd0;
        p_reqb       <= 32'd0;
        p_waitkind   <= 3'd0;
        p_tmo        <= 32'd0;
        req_toggle   <= 1'b0;
        req_kind     <= 3'd0;
        req_a        <= 32'd0;
        req_b        <= 32'd0;
        tx_data      <= 64'd0;
        tx_left      <= 4'd0;
        tx_active    <= 1'b0;
        utx_data     <= 8'h00;
        utx_start    <= 1'b0;
        clr_done_flag<= 1'b0;
    end else begin
        utx_start     <= 1'b0;
        clr_done_flag <= 1'b0;

        case (p_state)
        // ------------------------------------------------------------------
        P_IDLE: begin
            if (urx_valid) begin
                clr_done_flag <= 1'b1;   // 新命令开始，清掉旧的完成标志
                p_got         <= 4'd0;
                p_shift       <= 64'd0;
                p_tmo         <= 32'd0;
                case (urx_data)
                8'h01: begin      // 状态
                    tx_data   <= {32'd0, status_word};
                    tx_left   <= 4'd4;
                    tx_active <= 1'b1;
                    p_state   <= P_TX;
                end
                8'h02: begin      // 启动测试
                    if (busy_s1) begin
                        tx_data   <= {56'd0, ERR};
                        tx_left   <= 4'd1;
                        tx_active <= 1'b1;
                        p_state   <= P_TX;
                    end else begin
                        p_cmd   <= 8'h02;
                        p_need  <= 4'd8;
                        p_state <= P_ARG;
                    end
                end
                8'h03: begin      // 结果
                    tx_data   <= {res_err, res_first};
                    tx_left   <= 4'd8;
                    tx_active <= 1'b1;
                    p_state   <= P_TX;
                end
                8'h04: begin      // 读 1 个字
                    if (busy_s1) begin
                        tx_data   <= {56'd0, ERR};
                        tx_left   <= 4'd1;
                        tx_active <= 1'b1;
                        p_state   <= P_TX;
                    end else begin
                        p_cmd   <= 8'h04;
                        p_need  <= 4'd4;
                        p_state <= P_ARG;
                    end
                end
                8'h05: begin      // 写 1 个字
                    if (busy_s1) begin
                        tx_data   <= {56'd0, ERR};
                        tx_left   <= 4'd1;
                        tx_active <= 1'b1;
                        p_state   <= P_TX;
                    end else begin
                        p_cmd   <= 8'h05;
                        p_need  <= 4'd8;
                        p_state <= P_ARG;
                    end
                end
                8'h06: begin      // 清错误
                    if (busy_s1) begin
                        tx_data   <= {56'd0, ERR};
                        tx_left   <= 4'd1;
                        tx_active <= 1'b1;
                        p_state   <= P_TX;
                    end else begin
                        p_cmd     <= 8'h06;
                        p_reqkind <= 3'd4;
                        p_state   <= P_ISSUE;
                    end
                end
                default: ;        // 非法命令忽略
                endcase
            end
        end

        // ------------------------------------------------------------------
        P_ARG: begin
            if (urx_valid) begin
                if (p_got == p_need - 4'd1) begin
                    // 最后一个参数字节
                    if (p_cmd == 8'h02) begin
                        p_reqa    <= p_shift_next[63:32];   // ADDR
                        p_reqb    <= p_shift_next[31:0];    // LEN
                        p_reqkind <= 3'd1;
                    end else if (p_cmd == 8'h04) begin
                        p_reqa    <= p_shift_next[31:0];    // ADDR
                        p_reqkind <= 3'd2;
                    end else begin
                        p_reqa    <= p_shift_next[63:32];   // ADDR
                        p_reqb    <= p_shift_next[31:0];    // DATA
                        p_reqkind <= 3'd3;
                    end
                    p_state <= P_ISSUE;
                end else begin
                    p_shift <= p_shift_next;
                    p_got   <= p_got + 1'b1;
                end
            end
        end

        // ------------------------------------------------------------------
        P_ISSUE: begin
            if (busy_s1) begin
                tx_data   <= {56'd0, ERR};
                tx_left   <= 4'd1;
                tx_active <= 1'b1;
                p_state   <= P_TX;
            end else begin
                req_kind      <= p_reqkind;
                req_a         <= p_reqa;
                req_b         <= p_reqb;
                req_toggle    <= ~req_toggle;
                clr_done_flag <= 1'b1;
                if (p_reqkind == 3'd1) begin
                    // 启动测试：立即回 ACK，测试在后台运行
                    tx_data   <= {56'd0, ACK};
                    tx_left   <= 4'd1;
                    tx_active <= 1'b1;
                    p_state   <= P_TX;
                end else begin
                    p_waitkind  <= p_reqkind;
                    p_tmo       <= 32'd0;
                    p_state     <= P_WAIT;
                end
            end
        end

        // ------------------------------------------------------------------
        P_WAIT: begin
            if (done_flag) begin
                if (p_waitkind == 3'd2) begin        // 单字读
                    tx_data <= {32'd0, res_rd};
                    tx_left <= 4'd4;
                end else begin                       // 单字写 / 清错误
                    tx_data <= {56'd0, ACK};
                    tx_left <= 4'd1;
                end
                tx_active <= 1'b1;
                p_state   <= P_TX;
            end else if (p_tmo >= TMO_CYCLE - 1) begin
                tx_data   <= {56'd0, ERR};
                tx_left   <= 4'd1;
                tx_active <= 1'b1;
                p_state   <= P_TX;
            end else begin
                p_tmo <= p_tmo + 1'b1;
            end
        end

        // ------------------------------------------------------------------
        P_TX: begin
            if (!tx_active) begin
                p_state <= P_IDLE;
            end else if (!utx_busy) begin
                if (tx_left != 4'd0) begin
                    utx_data  <= tx_data[tx_idx +: 8];
                    utx_start <= 1'b1;
                    tx_left   <= tx_left - 1'b1;
                    p_state   <= P_TXW;          // 先等 busy 拉高，否则会连发丢字节
                end else begin
                    tx_active <= 1'b0;
                end
            end
        end

        // ------------------------------------------------------------------
        // 等 UART TX 真正进入 busy（start 脉冲后 busy 要下一拍才拉高）
        P_TXW: begin
            if (utx_busy) p_state <= P_TX;
        end

        // ------------------------------------------------------------------
        default: p_state <= P_IDLE;
        endcase
    end
end

// 未使用信号
wire unused_ok = app_rd_data_end;

endmodule
