// =============================================================================
// Module  : spi_master
// Function: SPI 主机控制器，Mode 0（CPOL=0，CPHA=0）
//           每次传输 1 字节（8 bit，MSB first）
//           CS 由上层 flash_ctrl 管理
//
// SPI 时序：
//   SCLK 空闲低电平，上升沿采样 MISO，下降沿更新 MOSI
//   SPI_CLK = sys_clk / (2 * CLK_DIV)
//   默认 CLK_DIV=4 → 50MHz / 8 = 6.25 MHz
// =============================================================================
module spi_master #(
    parameter CLK_DIV = 4   // SPI 半周期分频
)(
    input  wire       clk,
    input  wire       rst_n,

    // 控制接口
    input  wire       start,      // 单周期脉冲，启动一个字节传输
    input  wire [7:0] tx_data,    // start 时锁存的发送数据
    output reg  [7:0] rx_data,    // done 脉冲时有效
    output reg        done,       // 一字节传输完成，单周期脉冲
    output reg        busy,       // 传输进行中

    // SPI 物理接口（CS 由外部控制）
    output reg        sclk,
    output reg        mosi,
    input  wire       miso
);

// ─── 计数器与状态 ─────────────────────────────────────────────
localparam [1:0] S_IDLE   = 2'd0,
                 S_LOW    = 2'd1,   // SCLK 低半周
                 S_HIGH   = 2'd2;   // SCLK 高半周

reg [1:0]  state;
reg [7:0]  clk_cnt;   // 半周期计数
reg [2:0]  bit_idx;   // 当前位索引 (7..0)
reg [7:0]  shift_tx;  // 发送移位寄存器
reg [7:0]  shift_rx;  // 接收移位寄存器

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        state     <= S_IDLE;
        sclk      <= 1'b0;
        mosi      <= 1'b0;
        done      <= 1'b0;
        busy      <= 1'b0;
        rx_data   <= 8'h00;
        shift_tx  <= 8'h00;
        shift_rx  <= 8'h00;
        clk_cnt   <= 0;
        bit_idx   <= 7;
    end else begin
        done <= 1'b0;   // 默认清除

        case (state)
            // ── 空闲，等待 start ────────────────────────────
            S_IDLE: begin
                sclk <= 1'b0;
                if (start) begin
                    shift_tx <= tx_data;
                    mosi     <= tx_data[7];   // 提前输出 MSB
                    bit_idx  <= 7;
                    clk_cnt  <= CLK_DIV - 1;
                    busy     <= 1'b1;
                    state    <= S_LOW;
                end
            end

            // ── SCLK 低半周 ─────────────────────────────────
            // 计数完成后拉高 SCLK，同时采样 MISO
            S_LOW: begin
                if (clk_cnt == 0) begin
                    clk_cnt  <= CLK_DIV - 1;
                    sclk     <= 1'b1;                       // 上升沿
                    shift_rx <= {shift_rx[6:0], miso};      // 采样 MISO（LSB 进入）
                    state    <= S_HIGH;
                end else begin
                    clk_cnt <= clk_cnt - 1;
                end
            end

            // ── SCLK 高半周 ─────────────────────────────────
            // 计数完成后拉低 SCLK，更新 MOSI（下一位）
            S_HIGH: begin
                if (clk_cnt == 0) begin
                    clk_cnt <= CLK_DIV - 1;
                    sclk    <= 1'b0;                        // 下降沿

                    if (bit_idx == 0) begin
                        // 所有 8 位传输完成，shift_rx 已含全部位（在 S_LOW 中移入）
                        rx_data <= shift_rx;
                        done    <= 1'b1;
                        busy    <= 1'b0;
                        state   <= S_IDLE;
                    end else begin
                        bit_idx  <= bit_idx - 1;
                        shift_tx <= {shift_tx[6:0], 1'b0}; // 左移
                        mosi     <= shift_tx[6];            // 输出下一位（移位后的 bit6→bit7 位置）
                        state    <= S_LOW;
                    end
                end else begin
                    clk_cnt <= clk_cnt - 1;
                end
            end

            default: state <= S_IDLE;
        endcase
    end
end

endmodule
