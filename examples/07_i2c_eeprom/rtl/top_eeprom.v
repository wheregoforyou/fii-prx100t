`timescale 1ns/1ps
// =============================================================================
// Module  : top_eeprom
// Function: FII-PRX100T 串口 <-> I2C EEPROM (AT24C02N) 读写示例顶层
//
// 板卡   : FII-PRX100T  XC7A100T-2FGG676I
// 时钟   : sys_clk = 50 MHz (D18)
// 串口   : 115200-8-N-1 (L17/L18, 经板载 CP2102)
// I2C    : EEPROM  SCL=R20  SDA=R21 (SDA 开漏, 需上拉)
//
// 串口命令（低字节先传，应答按字节顺序返回）：
//   0x01 ADDR          -> 读 1 字节: 返回 EEPROM[ADDR]
//   0x02 ADDR DATA     -> 写 1 字节: 等待 5 ms 写周期后返回 0xAA
//   0x03 ADDR LEN      -> 顺序读: 返回 LEN 字节 (LEN=0 表示 256)
//   0x04               -> 心跳: 返回 0xAA
//
// 时序参数（50 MHz）：
//   SCL      = 50 MHz / (2 * 250) = 100 kHz
//   写周期   = 250000 周期 = 5 ms
//   参数超时 = 2500000 周期 = 50 ms（命令字节后等不到参数则回 IDLE）
//
// 层次：
//   uart_rx  ─┐
//             ├─ 命令解析 FSM ─ i2c_master ─ EEPROM
//   uart_tx  ─┘
// =============================================================================
module top_eeprom #(
    parameter integer I2C_CLK_DIV = 250,      // SCL 半周期 = I2C_CLK_DIV 个 sys_clk
    parameter integer WR_CYCLE    = 250_000,  // 5 ms @ 50 MHz
    parameter integer TMO_CYCLE   = 2_500_000 // 50 ms @ 50 MHz
)(
    input  wire sys_clk,      // 50 MHz（D18）
    input  wire uart_rxd,     // L17
    output wire uart_txd,     // L18
    output wire eep_scl,      // R20
    inout  wire eep_sda       // R21
);

// ─────────────────────────────────────────────────────────────────────────────
// 常量
// ─────────────────────────────────────────────────────────────────────────────
localparam [6:0] DEV_ADDR  = 7'h50;   // AT24C02 7bit 器件地址 (A2A1A0=000)
localparam [7:0] CMD_READ1 = 8'h01,
                 CMD_WRITE1= 8'h02,
                 CMD_RDSEQ = 8'h03,
                 CMD_PING  = 8'h04,
                 ACK_BYTE  = 8'hAA;
localparam [23:0] WR_LAST = WR_CYCLE - 1;
localparam [23:0] TMO_LAST = TMO_CYCLE - 1;

// ─────────────────────────────────────────────────────────────────────────────
// 上电复位：无外部复位脚，上电后数 256 拍释放（约 5.1 us）
// ─────────────────────────────────────────────────────────────────────────────
reg [8:0] por_cnt = 9'd0;
reg       rst_n   = 1'b0;

always @(posedge sys_clk) begin
    if (!por_cnt[8]) begin
        por_cnt <= por_cnt + 1'b1;
    end else begin
        rst_n <= 1'b1;
    end
end

// ─────────────────────────────────────────────────────────────────────────────
// UART 收发（50 MHz, 115200）
// ─────────────────────────────────────────────────────────────────────────────
wire [7:0] urx_data;
wire       urx_valid;

uart_rx #(
    .CLK_FREQ  (50_000_000),
    .BAUD_RATE (115_200)
) u_uart_rx (
    .clk        (sys_clk),
    .rst_n      (rst_n),
    .rx         (uart_rxd),
    .data_out   (urx_data),
    .data_valid (urx_valid)
);

reg  [7:0] utx_data;
reg        utx_start;
wire       utx_busy;

uart_tx #(
    .CLK_FREQ  (50_000_000),
    .BAUD_RATE (115_200)
) u_uart_tx (
    .clk      (sys_clk),
    .rst_n    (rst_n),
    .data_in  (utx_data),
    .tx_start (utx_start),
    .tx_busy  (utx_busy),
    .tx       (uart_txd)
);

// ─────────────────────────────────────────────────────────────────────────────
// I2C 主机（100 kHz）
//   SCL 推挽输出；SDA 开漏：sda_low=1 拉低，否则释放（板上/约束上拉为高）
// ─────────────────────────────────────────────────────────────────────────────
reg        i2c_start;
reg  [7:0] i2c_word;
reg  [7:0] i2c_wdata;
wire [7:0] i2c_rdata;
wire       i2c_busy, i2c_done, i2c_ack_err;
wire       i2c_scl, i2c_sda_low;
wire       i2c_rw;          // 0 = 写, 1 = 随机读（由 r_cmd 决定）

i2c_master #(
    .CLK_DIV (I2C_CLK_DIV)
) u_i2c (
    .clk      (sys_clk),
    .rst_n    (rst_n),
    .start    (i2c_start),
    .rw       (i2c_rw),
    .dev_addr (DEV_ADDR),
    .word_addr(i2c_word),
    .wdata    (i2c_wdata),
    .rdata    (i2c_rdata),
    .busy     (i2c_busy),
    .done     (i2c_done),
    .ack_err  (i2c_ack_err),
    .scl      (i2c_scl),
    .sda_low  (i2c_sda_low),
    .sda_in   (eep_sda)
);

assign eep_scl = i2c_scl;
assign eep_sda = i2c_sda_low ? 1'b0 : 1'bz;

// ─────────────────────────────────────────────────────────────────────────────
// 命令解析 / 执行状态机
// ─────────────────────────────────────────────────────────────────────────────
localparam [3:0] ST_CMD    = 4'd0,  // 等待命令字节
                 ST_ADDR   = 4'd1,  // 等待地址字节
                 ST_DATA   = 4'd2,  // 等待写数据字节（0x02）
                 ST_LEN    = 4'd3,  // 等待长度字节（0x03）
                 ST_ISSUE  = 4'd4,  // 发出 I2C start 脉冲
                 ST_WAIT   = 4'd5,  // 等待 I2C 事务完成
                 ST_WRWAIT = 4'd6,  // 等待 5 ms 写周期
                 ST_TX     = 4'd7;  // 等待 UART 空闲后发送 1 字节

reg [3:0]  st;
reg [7:0]  r_cmd;       // 当前命令
reg [7:0]  r_addr;      // EEPROM 字地址
reg [7:0]  r_wdata;     // 写数据
reg [8:0]  r_left;      // 顺序读剩余字节数（0 表示读完了）
reg [7:0]  r_txbyte;    // 待发送字节
reg [23:0] r_wait;      // 5 ms 写周期计数
reg [23:0] r_tmo;       // 参数等待超时计数

// 0x02 为写；0x01 / 0x03 为随机读（i2c_master 内部做 dummy write + 重复 START）
assign i2c_rw = (r_cmd == CMD_WRITE1) ? 1'b0 : 1'b1;

always @(posedge sys_clk or negedge rst_n) begin
    if (!rst_n) begin
        st         <= ST_CMD;
        r_cmd      <= 8'h00;
        r_addr     <= 8'h00;
        r_wdata    <= 8'h00;
        r_left     <= 9'd0;
        r_txbyte   <= 8'h00;
        r_wait     <= 24'd0;
        r_tmo      <= 24'd0;
        i2c_start  <= 1'b0;
        i2c_word   <= 8'h00;
        i2c_wdata  <= 8'h00;
        utx_data   <= 8'h00;
        utx_start  <= 1'b0;
    end else begin
        // 默认：单拍脉冲、超时计数清零条件由各状态维护
        i2c_start <= 1'b0;
        utx_start <= 1'b0;

        case (st)
            // ── 等待命令字节 ────────────────────────────────────────────
            ST_CMD: begin
                if (urx_valid) begin
                    case (urx_data)
                        CMD_PING: begin
                            r_cmd   <= 8'h00;
                            r_left  <= 9'd0;
                            r_txbyte<= ACK_BYTE;
                            st      <= ST_TX;
                        end
                        CMD_READ1, CMD_WRITE1, CMD_RDSEQ: begin
                            r_cmd  <= urx_data;
                            r_tmo  <= 24'd0;
                            st     <= ST_ADDR;
                        end
                        default: ;   // 非法命令忽略
                    endcase
                end
            end

            // ── 等待地址字节 ────────────────────────────────────────────
            ST_ADDR: begin
                if (urx_valid) begin
                    r_addr <= urx_data;
                    r_tmo  <= 24'd0;
                    if (r_cmd == CMD_READ1) begin
                        r_left <= 9'd0;
                        st     <= ST_ISSUE;
                    end else if (r_cmd == CMD_WRITE1) begin
                        st     <= ST_DATA;
                    end else begin
                        st     <= ST_LEN;
                    end
                end else if (r_tmo >= TMO_LAST) begin
                    st <= ST_CMD;              // 参数超时 → 回 IDLE
                end else begin
                    r_tmo <= r_tmo + 1'b1;
                end
            end

            // ── 等待写数据字节 ──────────────────────────────────────────
            ST_DATA: begin
                if (urx_valid) begin
                    r_wdata <= urx_data;
                    st      <= ST_ISSUE;
                end else if (r_tmo >= TMO_LAST) begin
                    st <= ST_CMD;
                end else begin
                    r_tmo <= r_tmo + 1'b1;
                end
            end

            // ── 等待长度字节 ────────────────────────────────────────────
            ST_LEN: begin
                if (urx_valid) begin
                    // 0 表示 256 字节
                    r_left <= (urx_data == 8'd0) ? 9'd256 : {1'b0, urx_data};
                    st     <= ST_ISSUE;
                end else if (r_tmo >= TMO_LAST) begin
                    st <= ST_CMD;
                end else begin
                    r_tmo <= r_tmo + 1'b1;
                end
            end

            // ── 发起一次 I2C 事务 ───────────────────────────────────────
            ST_ISSUE: begin
                if (!i2c_busy) begin
                    i2c_word  <= r_addr;
                    i2c_wdata <= r_wdata;
                    i2c_start <= 1'b1;
                    st        <= ST_WAIT;
                end
            end

            // ── 等待 I2C 事务完成 ───────────────────────────────────────
            ST_WAIT: begin
                if (i2c_done) begin
                    if (r_cmd == CMD_WRITE1) begin
                        // 写操作：等 5 ms 写周期，再回 ACK
                        r_wait <= WR_LAST;
                        st     <= ST_WRWAIT;
                    end else begin
                        // 读操作：读到的字节直接交给 UART
                        r_txbyte <= i2c_rdata;
                        if (r_cmd == CMD_RDSEQ && r_left != 9'd0)
                            r_left <= r_left - 1'b1;
                        st <= ST_TX;
                    end
                end
            end

            // ── 5 ms 写周期等待 ─────────────────────────────────────────
            ST_WRWAIT: begin
                if (r_wait == 24'd0) begin
                    r_txbyte <= ACK_BYTE;
                    st       <= ST_TX;
                end else begin
                    r_wait <= r_wait - 1'b1;
                end
            end

            // ── UART 发送 1 字节；顺序读时紧接着发起下一字节读 ──────────
            ST_TX: begin
                if (!utx_busy) begin
                    utx_data  <= r_txbyte;
                    utx_start <= 1'b1;
                    if (r_cmd == CMD_RDSEQ && r_left != 9'd0) begin
                        r_addr <= r_addr + 1'b1;   // 地址自增（8bit 自然回绕）
                        st     <= ST_ISSUE;
                    end else begin
                        st <= ST_CMD;
                    end
                end
            end

            default: st <= ST_CMD;
        endcase
    end
end

// i2c_ack_err：本示例协议未定义错误应答，暂不上报（见 README「已知限制」）。
// 保留连线，便于后续扩展为错误码回传。
wire unused_ack_err = i2c_ack_err;

endmodule
