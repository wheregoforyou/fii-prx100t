// =============================================================================
// Module  : top
// Function: SPI Master Flash 测试顶层
//
// 串口协议（115200-8-N-1）：
//   读 1 字节   → 发: 0x01 ADDR[23:16] ADDR[15:8] ADDR[7:0]
//               收: DATA(1字节)
//   写 1 字节   → 发: 0x02 ADDR[23:16] ADDR[15:8] ADDR[7:0] DATA
//               收: 0xAA (完成 ACK)
//   扇区擦除   → 发: 0x03 ADDR[23:16] ADDR[15:8] ADDR[7:0]
//               收: 0xAA (完成 ACK)
//   读 JEDEC ID → 发: 0x04
//               收: MF_ID DEV_ID1 DEV_ID2 (3字节)
//   读状态寄存器→ 发: 0x05
//               收: STATUS(1字节)
//   片擦除     → 发: 0x06
//               收: 0xAA (完成 ACK，耗时约 30s)
//   整页连读   → 发: 0x07 ADDR[23:16] ADDR[15:8] ADDR[7:0] LEN
//               收: LEN 字节（LEN=0 表示 256）
//   整页连写   → 发: 0x08 ADDR[23:16] ADDR[15:8] ADDR[7:0] LEN DATA[0..LEN-1]
//               收: 0xAA (完成 ACK)（LEN=0 表示 256，最多 256 字节/页）
//
// 板卡 FII-PRX100T  FPGA: xc7a100tfgg676-2  CLK: 50 MHz
//
// 【本版修订】
//   1. 补上 clk_pll 例化：50 MHz → 100 MHz，此前 clk 悬空导致整片逻辑被优化掉
//   2. 复位改为「PLL 锁定 + 256 拍」双条件，且放在 clk 域内
//   3. 全部时序逻辑统一到 clk（100 MHz）单一时钟域，消除 FIFO 跨时钟采样
//   4. 新增 0x07 / 0x08 整页连续读写（页缓冲 256 字节 + FIFO 反压限速）
// =============================================================================
module top (
    input  wire       sys_clk,      // 50 MHz @ D18
    // UART
    input  wire       uart_rxd,     // PC→FPGA  @ L17
    output wire       uart_txd,     // FPGA→PC  @ L18
    // SPI Flash
    output wire       flash_cs_n,   // 片选      @ P18
    output wire       flash_clk,    // 时钟      @ M22
    output wire       flash_mosi,   // 主出从入  @ R14
    input  wire       flash_miso,   // 主入从出  @ R15
    output wire       flash_wp_n,   // 写保护    @ P14（驱动高）
    output wire       flash_hold_n, // 保持      @ N14（驱动高）
    // LED（低有效）
    output wire [7:0] led
);

// WP/HOLD 固定拉高，禁用写保护和 HOLD 功能
assign flash_wp_n   = 1'b1;
assign flash_hold_n = 1'b1;

// ─── 时钟：50 MHz 晶振 → MMCM → 100 MHz ──────────────────────
wire clk;
wire pll_locked;

clk_pll u_pll (
    .clk_in  (sys_clk),
    .clk_out (clk),
    .locked  (pll_locked)
);

// ─── 复位：等 PLL 锁定后，再在 clk 域内数 128 拍释放 ──────────
// rst_n 低有效；pll_locked 未拉高前一直保持复位
reg [7:0] por_cnt = 8'd0;
reg       rst_n   = 1'b0;

always @(posedge clk or negedge pll_locked) begin
    if (!pll_locked) begin
        por_cnt <= 8'd0;
        rst_n   <= 1'b0;
    end else if (!por_cnt[7]) begin
        por_cnt <= por_cnt + 1'b1;
        rst_n   <= 1'b0;
    end else begin
        rst_n   <= 1'b1;
    end
end

// ─── UART RX ─────────────────────────────────────────────────
wire [7:0] urx_data;
wire       urx_valid;

uart_rx #(
    .CLK_FREQ  (100_000_000),
    .BAUD_RATE (115_200)
) u_uart_rx (
    .clk        (clk),
    .rst_n      (rst_n),
    .rx         (uart_rxd),
    .data_out   (urx_data),
    .data_valid (urx_valid)
);

// ─── UART TX ─────────────────────────────────────────────────
reg  [7:0] utx_data;
reg        utx_start;
wire       utx_busy;

uart_tx #(
    .CLK_FREQ  (100_000_000),
    .BAUD_RATE (115_200)
) u_uart_tx (
    .clk      (clk),
    .rst_n    (rst_n),
    .data_in  (utx_data),
    .tx_start (utx_start),
    .tx_busy  (utx_busy),
    .tx       (uart_txd)
);

// ─── SPI Master ──────────────────────────────────────────────
wire        spi_start;
wire [7:0]  spi_tx;
wire [7:0]  spi_rx;
wire        spi_done;
wire        spi_busy;
wire        spi_sclk;
wire        spi_mosi_w;
wire        spi_cs_n;

spi_master #(
    .CLK_DIV (8)   // 100 MHz / 16 = 6.25 MHz
) u_spi_master (
    .clk     (clk),
    .rst_n   (rst_n),
    .start   (spi_start),
    .tx_data (spi_tx),
    .rx_data (spi_rx),
    .done    (spi_done),
    .busy    (spi_busy),
    .sclk    (spi_sclk),
    .mosi    (spi_mosi_w),
    .miso    (flash_miso)
);

assign flash_clk  = spi_sclk;
assign flash_mosi = spi_mosi_w;
assign flash_cs_n = spi_cs_n;

// ─── Flash 控制器 ─────────────────────────────────────────────
wire [2:0]  fc_op;
wire [23:0] fc_addr;
wire [7:0]  fc_data;
wire [7:0]  fc_len;
wire        fc_valid;
wire        fc_ready;
wire [7:0]  fc_resp_data;
wire        fc_resp_valid;
wire [7:0]  fc_buf_addr;
wire [7:0]  fc_buf_data;
wire        fc_rsp_ready;

flash_ctrl u_flash_ctrl (
    .clk        (clk),
    .rst_n      (rst_n),
    .op_code    (fc_op),
    .op_addr    (fc_addr),
    .op_data    (fc_data),
    .op_len     (fc_len),
    .op_valid   (fc_valid),
    .op_ready   (fc_ready),
    .resp_data  (fc_resp_data),
    .resp_valid (fc_resp_valid),
    .resp_ready (fc_rsp_ready),
    .buf_addr   (fc_buf_addr),
    .buf_data   (fc_buf_data),
    .spi_start  (spi_start),
    .spi_tx     (spi_tx),
    .spi_rx     (spi_rx),
    .spi_done   (spi_done),
    .cs_n       (spi_cs_n)
);

// ══════════════════════════════════════════════════════════════
// 命令解析状态机
// ══════════════════════════════════════════════════════════════
localparam [3:0]
    CP_CMD       = 4'd0,   // 等待命令字节
    CP_ADDR2     = 4'd1,   // 等待地址 [23:16]
    CP_ADDR1     = 4'd2,   // 等待地址 [15:8]
    CP_ADDR0     = 4'd3,   // 等待地址 [7:0]
    CP_LEN       = 4'd4,   // 等待长度字节（仅 0x07 / 0x08）
    CP_WR_DATA   = 4'd5,   // 收集写数据（单字节 1 个 / 整页 N 个）
    CP_EXEC      = 4'd6,   // 等 flash_ctrl 就绪后提交命令脉冲
    CP_EXEC_HOLD = 4'd7,   // 延迟 1 周期等 op_ready 降低
    CP_WAIT      = 4'd8;   // 等待 flash_ctrl 再次变为 ready

reg [3:0]  cp_state;
reg [2:0]  r_op;
reg [23:0] r_addr;
reg [7:0]  r_len;        // 传输长度：0 表示 256
reg [8:0]  wr_left;      // 还需要接收的数据字节数
reg [7:0]  pbuf_waddr;   // 页缓冲写指针
reg        r_burst;      // 本条命令是否带长度字节（0x07 / 0x08）
reg        fc_valid_reg;

// 页缓冲：整页读写共用。写页时先收满再交给 flash_ctrl；
// 读页时由 flash_ctrl 通过 buf_addr 直接取（这里只用写口）
reg [7:0]  pbuf [0:255];

assign fc_op    = r_op;
assign fc_addr  = r_addr;
assign fc_data  = 8'h00;
assign fc_len   = r_len;
assign fc_valid = fc_valid_reg;
assign fc_buf_data  = pbuf[fc_buf_addr];

// 命令字节是否需要地址
function needs_addr;
    input [7:0] c;
    begin
        needs_addr = (c >= 8'h01 && c <= 8'h03) || (c >= 8'h07 && c <= 8'h08);
    end
endfunction

// 是否为整页（带长度字节）命令
function is_burst;
    input [7:0] c;
    begin
        is_burst = (c == 8'h07) || (c == 8'h08);
    end
endfunction

// 命令字节 → 操作码（0x07→读、0x08→写）
function [2:0] cmd_to_op;
    input [7:0] c;
    begin
        if (c == 8'h07)      cmd_to_op = 3'd1;
        else if (c == 8'h08) cmd_to_op = 3'd2;
        else                 cmd_to_op = c[2:0];
    end
endfunction

// 命令是否有效
function valid_cmd;
    input [7:0] b;
    begin
        valid_cmd = (b >= 8'h01) && (b <= 8'h08);
    end
endfunction

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        cp_state     <= CP_CMD;
        r_op         <= 3'd0;
        r_addr       <= 24'h0;
        r_len        <= 8'd1;
        wr_left      <= 9'd1;
        pbuf_waddr   <= 8'd0;
        r_burst      <= 1'b0;
        fc_valid_reg <= 1'b0;
    end else begin
        fc_valid_reg <= 1'b0;   // 默认清除

        case (cp_state)
            CP_CMD: begin
                if (urx_valid && valid_cmd(urx_data)) begin
                    r_op    <= cmd_to_op(urx_data);
                    r_burst <= is_burst(urx_data);
                    if (needs_addr(urx_data))
                        cp_state <= CP_ADDR2;
                    else
                        cp_state <= CP_EXEC;
                end
            end

            CP_ADDR2: begin
                if (urx_valid) begin
                    r_addr[23:16] <= urx_data;
                    cp_state      <= CP_ADDR1;
                end
            end

            CP_ADDR1: begin
                if (urx_valid) begin
                    r_addr[15:8] <= urx_data;
                    cp_state     <= CP_ADDR0;
                end
            end

            CP_ADDR0: begin
                if (urx_valid) begin
                    r_addr[7:0] <= urx_data;
                    if (r_burst) begin
                        // 0x07 / 0x08：下一字节是长度
                        cp_state <= CP_LEN;
                    end else if (r_op == 3'd2) begin
                        // 0x02：单字节写，8 位数据直接进页缓冲
                        r_len      <= 8'd1;
                        wr_left    <= 9'd1;
                        pbuf_waddr <= 8'd0;
                        cp_state   <= CP_WR_DATA;
                    end else begin
                        r_len    <= 8'd1;
                        cp_state <= CP_EXEC;
                    end
                end
            end

            CP_LEN: begin
                if (urx_valid) begin
                    r_len <= urx_data;          // 0 表示 256
                    if (r_op == 3'd2) begin
                        wr_left    <= (urx_data == 8'd0) ? 9'd256 : {1'b0, urx_data};
                        pbuf_waddr <= 8'd0;
                        cp_state   <= CP_WR_DATA;
                    end else begin
                        cp_state   <= CP_EXEC;
                    end
                end
            end

            CP_WR_DATA: begin
                if (urx_valid) begin
                    pbuf[pbuf_waddr] <= urx_data;
                    pbuf_waddr      <= pbuf_waddr + 1'b1;
                    wr_left         <= wr_left - 1'b1;
                    if (wr_left == 9'd1)
                        cp_state <= CP_EXEC;    // 收满了，交给 flash_ctrl
                end
            end

            CP_EXEC: begin
                // 等 flash_ctrl 就绪（idle）后发出命令脉冲
                if (fc_ready) begin
                    fc_valid_reg <= 1'b1;
                    cp_state     <= CP_EXEC_HOLD;
                end
            end

            CP_EXEC_HOLD: begin
                // 延迟 1 周期：此时 flash_ctrl 已采样 op_valid=1，
                // op_ready 将在本周期结束时变为 0
                cp_state <= CP_WAIT;
            end

            CP_WAIT: begin
                // 等到 flash_ctrl 完成并回到 ready（op_ready=1）
                // 此时 op_ready 已经历 1→0→1 过渡，无竞争
                if (fc_ready) begin
                    cp_state <= CP_CMD;
                end
            end

            default: cp_state <= CP_CMD;
        endcase
    end
end

// ══════════════════════════════════════════════════════════════
// 响应 FIFO（4 深，8 位宽）
// 显式寄存器 + 单 always 块，计数器唯一 NB 赋值（避免双重覆盖）
// ══════════════════════════════════════════════════════════════
reg [7:0] fifo_r[0:3];
reg [1:0] fifo_wp;
reg [1:0] fifo_rp;
reg [2:0] fifo_cnt;

wire fifo_empty = (fifo_cnt == 3'd0);
wire fifo_full  = (fifo_cnt == 3'd4);

// 突发读限速：响应 FIFO 有空位时才允许 flash_ctrl 继续读下一字节
assign fc_rsp_ready = ~fifo_full;

// 用 wire 提前计算使能，供 always 块内统一 case 使用
wire do_wr = fc_resp_valid && !fifo_full;
wire do_rd = !fifo_empty && !utx_busy && !utx_start;

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        fifo_r[0] <= 8'h00; fifo_r[1] <= 8'h00;
        fifo_r[2] <= 8'h00; fifo_r[3] <= 8'h00;
        fifo_wp   <= 2'd0;
        fifo_rp   <= 2'd0;
        fifo_cnt  <= 3'd0;
        utx_data  <= 8'h00;
        utx_start <= 1'b0;
    end else begin
        utx_start <= 1'b0;

        // ── 写入 ─────────────────────────────────────────────
        if (do_wr) begin
            case (fifo_wp)
                2'd0: fifo_r[0] <= fc_resp_data;
                2'd1: fifo_r[1] <= fc_resp_data;
                2'd2: fifo_r[2] <= fc_resp_data;
                2'd3: fifo_r[3] <= fc_resp_data;
            endcase
            fifo_wp <= fifo_wp + 1'b1;
        end

        // ── 读出 → UART TX ────────────────────────────────────
        if (do_rd) begin
            case (fifo_rp)
                2'd0: utx_data <= fifo_r[0];
                2'd1: utx_data <= fifo_r[1];
                2'd2: utx_data <= fifo_r[2];
                2'd3: utx_data <= fifo_r[3];
            endcase
            utx_start <= 1'b1;
            fifo_rp   <= fifo_rp + 1'b1;
        end

        // ── 计数器：唯一赋值，避免双重 NB 覆盖 ───────────────
        // do_wr=1 & do_rd=1 时净变化=0，不修改（default 分支）
        case ({do_wr, do_rd})
            2'b10: fifo_cnt <= fifo_cnt + 1'b1;
            2'b01: fifo_cnt <= fifo_cnt - 1'b1;
            default: ;
        endcase
    end
end

// ══════════════════════════════════════════════════════════════
// LED 指示（低有效）
// ══════════════════════════════════════════════════════════════
// 心跳计数器（约 0.5Hz）
reg [25:0] heartbeat_cnt;
always @(posedge clk or negedge rst_n) begin
    if (!rst_n) heartbeat_cnt <= 0;
    else        heartbeat_cnt <= heartbeat_cnt + 1'b1;
end

// RX 活动指示（暂时点亮 ~0.5s）
reg [25:0] rx_act_cnt;
always @(posedge clk or negedge rst_n) begin
    if (!rst_n)         rx_act_cnt <= 0;
    else if (urx_valid) rx_act_cnt <= 26'hFFFFFF;
    else if (rx_act_cnt > 0) rx_act_cnt <= rx_act_cnt - 1'b1;
end

// Flash 操作状态
// flash_busy_led=1 时 Flash 正忙，LED 低有效所以取反后亮
assign led[0] = ~heartbeat_cnt[25];      // 心跳
assign led[1] = ~(rx_act_cnt > 0);       // UART RX 活动
assign led[2] = fc_ready;                 // Flash 操作中（低=忙）
assign led[3] = ~fc_resp_valid;           // 响应输出
assign led[4] = ~utx_busy;               // UART TX 忙
assign led[5] = 1'b1;                    // 熄灭
assign led[6] = 1'b1;
assign led[7] = 1'b1;

endmodule
