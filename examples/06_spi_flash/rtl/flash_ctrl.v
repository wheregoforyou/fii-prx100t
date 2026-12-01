// =============================================================================
// Module  : flash_ctrl
// Function: Flash 命令控制器
//           解析上层命令，生成 SPI 时序，访问 W25Q128 Flash
//
// 支持命令（op_code）：
//   3'd1 = READ       → 读 1 字节，返回 1 字节数据
//   3'd2 = WRITE      → 写 1 字节（含 WREN + 轮询），返回 0xAA
//   3'd3 = SECT_ERASE → 扇区擦除（含 WREN + 轮询），返回 0xAA
//   3'd4 = JEDEC_ID   → 读 JEDEC ID，返回 3 字节
//   3'd5 = RD_STATUS  → 读状态寄存器，返回 1 字节
//   3'd6 = CHIP_ERASE → 片擦除（含 WREN + 轮询），返回 0xAA
// =============================================================================
module flash_ctrl (
    input  wire        clk,
    input  wire        rst_n,

    // ── 上层命令接口 ──────────────────────────────────────────
    input  wire [2:0]  op_code,     // 操作码
    input  wire [23:0] op_addr,     // 24 位地址
    input  wire [7:0]  op_data,     // 写入数据（单字节模式用，现改为页缓冲）
    input  wire [7:0]  op_len,      // 传输长度：0 表示 256，1..255 表示该字节数
    input  wire        op_valid,    // 命令有效脉冲

    output reg         op_ready,    // 空闲，可接受命令

    // ── 返回数据接口 ──────────────────────────────────────────
    output reg  [7:0]  resp_data,
    output reg         resp_valid,  // 单周期脉冲
    input  wire        resp_ready,  // 上层 FIFO 有空位；为 0 时暂停突发读

    // ── 页缓冲读口（写页时从这里取数据）───────────────────────
    output reg  [7:0]  buf_addr,
    input  wire [7:0]  buf_data,

    // ── SPI Master 接口 ───────────────────────────────────────
    output reg         spi_start,
    output reg  [7:0]  spi_tx,
    input  wire [7:0]  spi_rx,
    input  wire        spi_done,
    // input  wire        spi_busy,  // 未用，用 done 握手

    // ── CS 控制 ───────────────────────────────────────────────
    output reg         cs_n
);

// ─── Flash SPI 命令字 ─────────────────────────────────────────
localparam FLASH_RDSR   = 8'h05;  // Read Status Register
localparam FLASH_WREN   = 8'h06;  // Write Enable
localparam FLASH_READ   = 8'h03;  // Read Data
localparam FLASH_PP     = 8'h02;  // Page Program
localparam FLASH_SE     = 8'h20;  // Sector Erase
localparam FLASH_CE     = 8'hC7;  // Chip Erase
localparam FLASH_JEDEC  = 8'h9F;  // Read JEDEC ID

// ─── 操作码定义 ──────────────────────────────────────────────
localparam OP_READ       = 3'd1;
localparam OP_WRITE      = 3'd2;
localparam OP_SECT_ERASE = 3'd3;
localparam OP_JEDEC      = 3'd4;
localparam OP_STATUS     = 3'd5;
localparam OP_CHIP_ERASE = 3'd6;

// ─── CS 高电平保持时间 ────────────────────────────────────────
// W25Q128 的 tSHSL（相邻两条命令之间 CS 高电平的最小时间）= 50 ns。
// 100 MHz 下 1 拍 = 10 ns，此处给 16 拍 = 160 ns，留足裕量。
localparam [4:0] CS_GAP = 5'd16;

// ─── 主状态机 ────────────────────────────────────────────────
localparam [5:0]
    S_IDLE        = 6'd0,

    // ─ 通用 SPI 发送一字节 ─
    S_SEND_BYTE   = 6'd1,   // 拉低 CS，触发 spi_start
    S_SEND_WAIT   = 6'd2,   // 等待 spi_done

    // ─ 通用 SPI 接收一字节（发 0xFF dummy）─
    S_RECV_BYTE   = 6'd3,
    S_RECV_WAIT   = 6'd4,

    // ─ CS 拉高 ─
    S_RD_SETTLE   = 6'd5,   // 突发读：捕获后空转一拍，等上层 FIFO 计数更新

    // ─ 轮询 WIP 位 ─
    S_POLL_CS_L   = 6'd6,
    S_POLL_RDSR   = 6'd7,
    S_POLL_WAIT   = 6'd8,
    S_POLL_RX     = 6'd9,
    S_POLL_CS_H   = 6'd10,
    S_POLL_CHECK  = 6'd11,

    // ─ 各命令各阶段 ─
    // READ
    S_RD_CS_L     = 6'd12,
    S_RD_CMD      = 6'd13,
    S_RD_A2       = 6'd14,
    S_RD_A1       = 6'd15,
    S_RD_A0       = 6'd16,
    S_RD_DATA     = 6'd17,
    S_RD_DONE     = 6'd18,

    // WRITE (WREN + PP)
    S_WR_WREN_CSL = 6'd19,
    S_WR_WREN_TX  = 6'd20,
    S_WR_WREN_CSH = 6'd21,
    S_WR_CS_L     = 6'd22,
    S_WR_CMD      = 6'd23,
    S_WR_A2       = 6'd24,
    S_WR_A1       = 6'd25,
    S_WR_A0       = 6'd26,
    S_WR_DATA     = 6'd27,
    S_WR_CS_H     = 6'd28,
    S_WR_POLL     = 6'd29,
    S_WR_DONE     = 6'd30,

    // SECTOR ERASE
    S_SE_WREN_CSL = 6'd31,
    S_SE_WREN_TX  = 6'd32,
    S_SE_WREN_CSH = 6'd33,
    S_SE_CS_L     = 6'd34,
    S_SE_CMD      = 6'd35,
    S_SE_A2       = 6'd36,
    S_SE_A1       = 6'd37,
    S_SE_A0       = 6'd38,
    S_SE_CS_H     = 6'd39,
    S_SE_POLL     = 6'd40,
    S_SE_DONE     = 6'd41,

    // JEDEC ID
    S_JD_CS_L     = 6'd42,
    S_JD_CMD      = 6'd43,
    S_JD_B0       = 6'd44,
    S_JD_B1       = 6'd45,
    S_JD_B2       = 6'd46,
    S_JD_CS_H     = 6'd47,

    // STATUS
    S_ST_CS_L     = 6'd48,
    S_ST_CMD      = 6'd49,
    S_ST_RX       = 6'd50,
    S_ST_CS_H     = 6'd51,
    S_ST_DONE     = 6'd52,

    // CHIP ERASE
    S_CE_WREN_CSL = 6'd53,
    S_CE_WREN_TX  = 6'd54,
    S_CE_WREN_CSH = 6'd55,
    S_CE_CS_L     = 6'd56,
    S_CE_CMD      = 6'd57,
    S_CE_CS_H     = 6'd58,
    S_CE_POLL     = 6'd59,
    S_CE_DONE     = 6'd60,

    // ─ 突发（连续读/写一页）─
    S_RD_GAP      = 6'd61,   // 突发读：等上层 FIFO 有空位再继续
    S_WR_NEXT     = 6'd62,   // 突发写：页缓冲地址 +1
    S_WR_LAUNCH   = 6'd63;   // 突发写：用新地址的数据启动下一字节

reg [5:0] state;

// 锁存的命令参数
reg [23:0] r_addr;
reg [7:0]  r_data;
reg [2:0]  r_op;
reg [4:0]  gap_cnt;   // CS 高电平间隙计时
reg [7:0]  r_len;     // 本次命令的传输长度（0 视为 256）
reg [8:0]  len_left;  // 剩余未传字节数

// ─── 状态机（各命令按步骤内联实现，每步等待 spi_done）────────

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        state      <= S_IDLE;
        cs_n       <= 1'b1;
        spi_start  <= 1'b0;
        spi_tx     <= 8'h00;
        resp_data  <= 8'h00;
        resp_valid <= 1'b0;
        op_ready   <= 1'b1;
        r_addr     <= 24'h0;
        r_data     <= 8'h0;
        r_op       <= 3'h0;
        gap_cnt    <= 5'd0;
        r_len      <= 8'd0;
        len_left   <= 9'd0;
        buf_addr   <= 8'd0;
    end else begin
        spi_start  <= 1'b0;   // 默认清除
        resp_valid <= 1'b0;   // 默认清除

        case (state)

        // ══════════════════════════════════════════════════════
        // 空闲，等待命令
        // ══════════════════════════════════════════════════════
        S_IDLE: begin
            cs_n     <= 1'b1;
            op_ready <= 1'b1;
            if (op_valid) begin
                op_ready <= 1'b0;
                r_addr   <= op_addr;
                r_data   <= op_data;
                r_op     <= op_code;
                r_len    <= op_len;
                case (op_code)
                    OP_READ:       state <= S_RD_CS_L;
                    OP_WRITE:      state <= S_WR_WREN_CSL;
                    OP_SECT_ERASE: state <= S_SE_WREN_CSL;
                    OP_JEDEC:      state <= S_JD_CS_L;
                    OP_STATUS:     state <= S_ST_CS_L;
                    OP_CHIP_ERASE: state <= S_CE_WREN_CSL;
                    default:       state <= S_IDLE;
                endcase
            end
        end

        // ══════════════════════════════════════════════════════
        // READ：CS_L → 0x03 → A2 → A1 → A0 → dummy(rx) → CS_H
        // ══════════════════════════════════════════════════════
        S_RD_CS_L: begin
            cs_n      <= 1'b0;
            spi_tx    <= FLASH_READ;
            spi_start <= 1'b1;
            state     <= S_RD_CMD;
        end
        S_RD_CMD: begin
            if (spi_done) begin
                spi_tx    <= r_addr[23:16];
                spi_start <= 1'b1;
                state     <= S_RD_A2;
            end
        end
        S_RD_A2: begin
            if (spi_done) begin
                spi_tx    <= r_addr[15:8];
                spi_start <= 1'b1;
                state     <= S_RD_A1;
            end
        end
        S_RD_A1: begin
            if (spi_done) begin
                spi_tx    <= r_addr[7:0];
                spi_start <= 1'b1;
                state     <= S_RD_A0;
            end
        end
        S_RD_A0: begin
            if (spi_done) begin
                len_left  <= (r_len == 8'd0) ? 9'd256 : {1'b0, r_len};
                spi_tx    <= 8'hFF;   // dummy，驱动 SCLK
                spi_start <= 1'b1;
                state     <= S_RD_DATA;
            end
        end
        S_RD_DATA: begin
            if (spi_done) begin
                resp_data  <= spi_rx;
                resp_valid <= 1'b1;
                len_left   <= len_left - 1'b1;
                if (len_left == 9'd1) begin
                    cs_n  <= 1'b1;          // 最后一个字节，收尾
                    state <= S_RD_DONE;
                end else begin
                    state <= S_RD_SETTLE;   // 先等一拍，再判断 FIFO 是否有空位
                end
            end
        end
        S_RD_SETTLE: begin
            // resp_valid 在本拍写入 FIFO，计数要到下一拍才更新，
            // 所以这里空转一拍，S_RD_GAP 里看到的才是最新计数
            state <= S_RD_GAP;
        end
        S_RD_GAP: begin
            // 突发读限速：FIFO 满时暂停拉时钟，数据不会丢
            if (resp_ready) begin
                spi_tx    <= 8'hFF;
                spi_start <= 1'b1;
                state     <= S_RD_DATA;
            end
        end
        S_RD_DONE: begin
            op_ready <= 1'b1;
            state    <= S_IDLE;
        end

        // ══════════════════════════════════════════════════════
        // WRITE：WREN → CS_L → 0x02 → A2→A1→A0 → DATA → CS_H → POLL
        // ══════════════════════════════════════════════════════
        S_WR_WREN_CSL: begin
            cs_n      <= 1'b0;
            spi_tx    <= FLASH_WREN;
            spi_start <= 1'b1;
            state     <= S_WR_WREN_TX;
        end
        S_WR_WREN_TX: begin
            if (spi_done) begin
                cs_n    <= 1'b1;
                gap_cnt <= CS_GAP - 1'b1;
                state   <= S_WR_WREN_CSH;
            end
        end
        S_WR_WREN_CSH: begin
            // CS 保持高电平 CS_GAP 拍（tSHSL），再发 Page Program
            cs_n <= 1'b1;
            if (gap_cnt == 5'd0) begin
                cs_n      <= 1'b0;
                spi_tx    <= FLASH_PP;
                spi_start <= 1'b1;
                state     <= S_WR_CMD;
            end else begin
                gap_cnt <= gap_cnt - 1'b1;
            end
        end
        S_WR_CMD: begin
            if (spi_done) begin
                spi_tx    <= r_addr[23:16];
                spi_start <= 1'b1;
                state     <= S_WR_A2;
            end
        end
        S_WR_A2: begin
            if (spi_done) begin
                spi_tx    <= r_addr[15:8];
                spi_start <= 1'b1;
                state     <= S_WR_A1;
            end
        end
        S_WR_A1: begin
            if (spi_done) begin
                spi_tx    <= r_addr[7:0];
                spi_start <= 1'b1;
                state     <= S_WR_A0;
            end
        end
        S_WR_A0: begin
            if (spi_done) begin
                len_left <= (r_len == 8'd0) ? 9'd256 : {1'b0, r_len};
                buf_addr <= 8'd0;
                state    <= S_WR_LAUNCH;   // 多等一拍，让 buf_data 反映新地址
            end
        end
        S_WR_LAUNCH: begin
            spi_tx    <= buf_data;
            spi_start <= 1'b1;
            state     <= S_WR_DATA;
        end
        S_WR_DATA: begin
            if (spi_done) begin
                if (len_left == 9'd1) begin
                    cs_n    <= 1'b1;
                    gap_cnt <= CS_GAP - 1'b1;
                    state   <= S_WR_CS_H;
                end else begin
                    len_left <= len_left - 1'b1;
                    state    <= S_WR_NEXT;
                end
            end
        end
        S_WR_NEXT: begin
            buf_addr <= buf_addr + 1'b1;
            state    <= S_WR_LAUNCH;
        end
        S_WR_CS_H: begin
            // CS 拉高后保持 CS_GAP 拍，再进入轮询
            cs_n <= 1'b1;
            if (gap_cnt == 5'd0) state <= S_WR_POLL;
            else                 gap_cnt <= gap_cnt - 1'b1;
        end
        S_WR_POLL: begin
            // 轮询复用状态：先发 RDSR（0x05），收 1 字节
            cs_n      <= 1'b0;
            spi_tx    <= FLASH_RDSR;
            spi_start <= 1'b1;
            state     <= S_POLL_RDSR;
        end

        // ══════════════════════════════════════════════════════
        // SECTOR ERASE
        // ══════════════════════════════════════════════════════
        S_SE_WREN_CSL: begin
            cs_n      <= 1'b0;
            spi_tx    <= FLASH_WREN;
            spi_start <= 1'b1;
            state     <= S_SE_WREN_TX;
        end
        S_SE_WREN_TX: begin
            if (spi_done) begin
                cs_n    <= 1'b1;
                gap_cnt <= CS_GAP - 1'b1;
                state   <= S_SE_WREN_CSH;
            end
        end
        S_SE_WREN_CSH: begin
            cs_n <= 1'b1;
            if (gap_cnt == 5'd0) begin
                cs_n      <= 1'b0;
                spi_tx    <= FLASH_SE;
                spi_start <= 1'b1;
                state     <= S_SE_CMD;
            end else begin
                gap_cnt <= gap_cnt - 1'b1;
            end
        end
        S_SE_CMD: begin
            if (spi_done) begin
                spi_tx    <= r_addr[23:16];
                spi_start <= 1'b1;
                state     <= S_SE_A2;
            end
        end
        S_SE_A2: begin
            if (spi_done) begin
                spi_tx    <= r_addr[15:8];
                spi_start <= 1'b1;
                state     <= S_SE_A1;
            end
        end
        S_SE_A1: begin
            if (spi_done) begin
                spi_tx    <= r_addr[7:0];
                spi_start <= 1'b1;
                state     <= S_SE_A0;
            end
        end
        S_SE_A0: begin
            if (spi_done) begin
                cs_n    <= 1'b1;
                gap_cnt <= CS_GAP - 1'b1;
                state   <= S_SE_CS_H;
            end
        end
        S_SE_CS_H: begin
            cs_n <= 1'b1;
            if (gap_cnt == 5'd0) state <= S_SE_POLL;
            else                 gap_cnt <= gap_cnt - 1'b1;
        end
        S_SE_POLL: begin
            cs_n      <= 1'b0;
            spi_tx    <= FLASH_RDSR;
            spi_start <= 1'b1;
            state     <= S_POLL_RDSR;
        end

        // ══════════════════════════════════════════════════════
        // CHIP ERASE
        // ══════════════════════════════════════════════════════
        S_CE_WREN_CSL: begin
            cs_n      <= 1'b0;
            spi_tx    <= FLASH_WREN;
            spi_start <= 1'b1;
            state     <= S_CE_WREN_TX;
        end
        S_CE_WREN_TX: begin
            if (spi_done) begin
                cs_n    <= 1'b1;
                gap_cnt <= CS_GAP - 1'b1;
                state   <= S_CE_WREN_CSH;
            end
        end
        S_CE_WREN_CSH: begin
            cs_n <= 1'b1;
            if (gap_cnt == 5'd0) begin
                cs_n      <= 1'b0;
                spi_tx    <= FLASH_CE;
                spi_start <= 1'b1;
                state     <= S_CE_CMD;
            end else begin
                gap_cnt <= gap_cnt - 1'b1;
            end
        end
        S_CE_CMD: begin
            if (spi_done) begin
                cs_n    <= 1'b1;
                gap_cnt <= CS_GAP - 1'b1;
                state   <= S_CE_CS_H;
            end
        end
        S_CE_CS_H: begin
            cs_n <= 1'b1;
            if (gap_cnt == 5'd0) state <= S_CE_POLL;
            else                 gap_cnt <= gap_cnt - 1'b1;
        end
        S_CE_POLL: begin
            cs_n      <= 1'b0;
            spi_tx    <= FLASH_RDSR;
            spi_start <= 1'b1;
            state     <= S_POLL_RDSR;
        end

        // ══════════════════════════════════════════════════════
        // 通用 WIP 轮询（Write In Progress）
        // 发 RDSR 命令，读状态，若 bit0=1 继续轮询，否则完成
        // 各写操作在进入 S_POLL_RDSR 前已拉低 CS
        // ══════════════════════════════════════════════════════
        S_POLL_RDSR: begin
            if (spi_done) begin
                // RDSR 命令已发，改发 0xFF 读数据
                spi_tx    <= 8'hFF;
                spi_start <= 1'b1;
                state     <= S_POLL_RX;
            end
        end
        S_POLL_RX: begin
            if (spi_done) begin
                cs_n    <= 1'b1;
                gap_cnt <= CS_GAP - 1'b1;
                state   <= S_POLL_CS_H;
            end
        end
        S_POLL_CS_H: begin
            // CS 保持高电平 CS_GAP 拍（tSHSL）后再检查 WIP
            cs_n <= 1'b1;
            if (gap_cnt == 5'd0) state <= S_POLL_CHECK;
            else                 gap_cnt <= gap_cnt - 1'b1;
        end
        S_POLL_CHECK: begin
            if (spi_rx[0] == 1'b0) begin
                // WIP=0，操作完成
                case (r_op)
                    OP_WRITE:
                    begin resp_data <= 8'hAA; resp_valid <= 1'b1; state <= S_WR_DONE; end
                    OP_SECT_ERASE:
                    begin resp_data <= 8'hAA; resp_valid <= 1'b1; state <= S_SE_DONE; end
                    OP_CHIP_ERASE:
                    begin resp_data <= 8'hAA; resp_valid <= 1'b1; state <= S_CE_DONE; end
                    default: state <= S_IDLE;
                endcase
            end else begin
                // WIP=1，继续轮询
                cs_n      <= 1'b0;
                spi_tx    <= FLASH_RDSR;
                spi_start <= 1'b1;
                state     <= S_POLL_RDSR;
            end
        end
        S_WR_DONE: begin op_ready <= 1'b1; state <= S_IDLE; end
        S_SE_DONE: begin op_ready <= 1'b1; state <= S_IDLE; end
        S_CE_DONE: begin op_ready <= 1'b1; state <= S_IDLE; end

        // ══════════════════════════════════════════════════════
        // JEDEC ID：CS_L → 0x9F → rx×3 → CS_H
        // ══════════════════════════════════════════════════════
        S_JD_CS_L: begin
            cs_n      <= 1'b0;
            spi_tx    <= FLASH_JEDEC;
            spi_start <= 1'b1;
            state     <= S_JD_CMD;
        end
        S_JD_CMD: begin
            if (spi_done) begin
                spi_tx    <= 8'hFF;
                spi_start <= 1'b1;
                state     <= S_JD_B0;
            end
        end
        S_JD_B0: begin
            if (spi_done) begin
                resp_data  <= spi_rx;
                resp_valid <= 1'b1;
                spi_tx     <= 8'hFF;
                spi_start  <= 1'b1;
                state      <= S_JD_B1;
            end
        end
        S_JD_B1: begin
            if (spi_done) begin
                resp_data  <= spi_rx;
                resp_valid <= 1'b1;
                spi_tx     <= 8'hFF;
                spi_start  <= 1'b1;
                state      <= S_JD_B2;
            end
        end
        S_JD_B2: begin
            if (spi_done) begin
                resp_data  <= spi_rx;
                resp_valid <= 1'b1;
                cs_n       <= 1'b1;
                state      <= S_JD_CS_H;
            end
        end
        S_JD_CS_H: begin
            op_ready <= 1'b1;
            state    <= S_IDLE;
        end

        // ══════════════════════════════════════════════════════
        // READ STATUS：CS_L → 0x05 → rx → CS_H
        // ══════════════════════════════════════════════════════
        S_ST_CS_L: begin
            cs_n      <= 1'b0;
            spi_tx    <= FLASH_RDSR;
            spi_start <= 1'b1;
            state     <= S_ST_CMD;
        end
        S_ST_CMD: begin
            if (spi_done) begin
                spi_tx    <= 8'hFF;
                spi_start <= 1'b1;
                state     <= S_ST_RX;
            end
        end
        S_ST_RX: begin
            if (spi_done) begin
                cs_n       <= 1'b1;
                resp_data  <= spi_rx;
                resp_valid <= 1'b1;
                state      <= S_ST_CS_H;
            end
        end
        S_ST_CS_H: begin
            state <= S_ST_DONE;
        end
        S_ST_DONE: begin
            op_ready <= 1'b1;
            state    <= S_IDLE;
        end

        default: state <= S_IDLE;
        endcase
    end
end

endmodule
