`timescale 1ns/1ps
// =============================================================================
// Module  : uart_rx
// Function: UART 接收模块，115200-8-N-1
//           接收完整一帧后输出 data_out + data_valid（单时钟脉冲）
// Clock   : 50 MHz (CLK_FREQ 参数可调)
//
// 同步链：rx→rx_d0→rx_d1（最新同步值）→rx_d2（对比用）
// 下降沿：rx_d2=1 且 rx_d1=0
// =============================================================================

module uart_rx #(
    parameter CLK_FREQ  = 50_000_000,
    parameter BAUD_RATE = 115_200
)(
    input  wire       clk,
    input  wire       rst_n,
    input  wire       rx,
    output reg  [7:0] data_out,
    output reg        data_valid   // 1 clk 宽度有效脉冲
);

// ─── 波特率分频 ───────────────────────────────────────────────
localparam integer BAUD_DIV  = CLK_FREQ / BAUD_RATE;       // 434
localparam integer HALF_DIV  = BAUD_DIV / 2;               // 217

// ─── 2 级同步器 + 边沿检测 ───────────────────────────────────
// rx_d0: 1拍延迟  rx_d1: 2拍延迟（同步输出）  rx_d2: 仅用于边沿对比
// 下降沿：rx_d2=1（上一拍高）且 rx_d1=0（本拍低）→ rx_d2 & ~rx_d1
reg rx_d0, rx_d1, rx_d2;
wire rx_fall = rx_d2 & ~rx_d1;   // 正确的下降沿检测

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        rx_d0 <= 1'b1; rx_d1 <= 1'b1; rx_d2 <= 1'b1;
    end else begin
        rx_d0 <= rx;
        rx_d1 <= rx_d0;
        rx_d2 <= rx_d1;
    end
end

// ─── 状态机 ──────────────────────────────────────────────────
localparam [1:0] IDLE   = 2'd0,
                 START  = 2'd1,
                 DATA   = 2'd2,
                 STOP   = 2'd3;

reg [1:0]  state;
reg [15:0] cnt;
reg [2:0]  bit_idx;   // 0-7
reg [7:0]  shift;

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        state      <= IDLE;
        cnt        <= 0;
        bit_idx    <= 0;
        shift      <= 0;
        data_out   <= 0;
        data_valid <= 0;
    end else begin
        data_valid <= 1'b0;

        case (state)
            // ── 空闲 ─────────────────────────────────────────
            IDLE: begin
                if (rx_fall) begin
                    cnt   <= HALF_DIV - 1;  // 等到起始位中点
                    state <= START;
                end
            end

            // ── 起始位采样 ───────────────────────────────────
            START: begin
                if (cnt == 0) begin
                    if (rx_d1 == 1'b0) begin   // 确认起始位仍为低（用最新同步值）
                        bit_idx <= 0;
                        cnt     <= BAUD_DIV - 1;
                        state   <= DATA;
                    end else begin              // 噪声，丢弃
                        state <= IDLE;
                    end
                end else begin
                    cnt <= cnt - 1;
                end
            end

            // ── 数据位 (LSB first) ───────────────────────────
            DATA: begin
                if (cnt == 0) begin
                    shift   <= {rx_d1, shift[7:1]};  // 采样 rx_d1（最新同步值）
                    cnt     <= BAUD_DIV - 1;
                    if (bit_idx == 7) begin
                        state <= STOP;
                    end else begin
                        bit_idx <= bit_idx + 1;
                    end
                end else begin
                    cnt <= cnt - 1;
                end
            end

            // ── 停止位 ───────────────────────────────────────
            STOP: begin
                if (cnt == 0) begin
                    if (rx_d1 == 1'b1) begin   // 合法停止位（采样 rx_d1）
                        data_out   <= shift;
                        data_valid <= 1'b1;
                    end
                    state <= IDLE;
                end else begin
                    cnt <= cnt - 1;
                end
            end

            default: state <= IDLE;
        endcase
    end
end

endmodule
