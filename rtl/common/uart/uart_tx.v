`timescale 1ns/1ps
// =============================================================================
// Module  : uart_tx
// Function: UART 发送模块，115200-8-N-1
//           输入 data_in + tx_start(单周期脉冲) 即开始发送
//           发送期间 tx_busy = 1，不接受新数据
// Clock   : 50 MHz
// =============================================================================

module uart_tx #(
    parameter CLK_FREQ  = 50_000_000,
    parameter BAUD_RATE = 115_200
)(
    input  wire       clk,
    input  wire       rst_n,
    input  wire [7:0] data_in,
    input  wire       tx_start,   // 单周期脉冲，触发发送
    output reg        tx_busy,
    output reg        tx          // 串口 TXD
);

localparam integer BAUD_DIV = CLK_FREQ / BAUD_RATE;  // 434

// ─── 发送帧格式：起始位(0) + 8数据位(LSB first) + 停止位(1) ──
// shift[0] 先发送，共 10 位
reg [9:0]  shift;       // {stop, d7..d0, start}
reg [3:0]  bit_cnt;     // 0-9
reg [15:0] cnt;

always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        tx      <= 1'b1;
        tx_busy <= 1'b0;
        shift   <= 10'h3FF;
        bit_cnt <= 0;
        cnt     <= 0;
    end else begin
        if (!tx_busy) begin
            tx <= 1'b1;
            if (tx_start) begin
                // tx_start 和 data_in 均来自寄存器 NB 输出，同拍稳定
                // 打包：[9]=停止位 1, [8:1]=数据(MSB在高位), [0]=起始位 0
                shift   <= {1'b1, data_in, 1'b0};
                bit_cnt <= 0;
                cnt     <= BAUD_DIV - 1;
                tx_busy <= 1'b1;
                tx      <= 1'b0;   // 起始位立即输出
            end
        end else begin
            if (cnt == 0) begin
                cnt <= BAUD_DIV - 1;
                if (bit_cnt == 9) begin
                    // 停止位已在线路上保持满一个 bit，此时才释放总线
                    tx_busy <= 1'b0;
                    tx      <= 1'b1;
                end else begin
                    bit_cnt <= bit_cnt + 1;
                    shift   <= {1'b1, shift[9:1]};   // 右移，补 1（停止位）
                    tx      <= shift[1];             // 下一位（移位前 shift[1]）
                end
            end else begin
                cnt <= cnt - 1;
            end
        end
    end
end

endmodule
