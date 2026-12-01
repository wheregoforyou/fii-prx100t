// 最小复现：整页连续读（0x07），可改 LEN 观察反压影响
`timescale 1ns/1ps
module tb_burst;

localparam integer LEN = 8;         // <== 被测长度（FIFO 深 4，>4 才会触发反压）

reg sys_clk = 1'b0;
always #10 sys_clk = ~sys_clk;      // 50 MHz

reg  uart_rxd_tb = 1'b1;
wire uart_txd;
wire flash_cs_n, flash_clk, flash_mosi, flash_wp_n, flash_hold_n;
wire flash_miso;

top u_dut (
    .sys_clk (sys_clk), .uart_rxd (uart_rxd_tb), .uart_txd (uart_txd),
    .flash_cs_n (flash_cs_n), .flash_clk (flash_clk), .flash_mosi (flash_mosi),
    .flash_miso (flash_miso), .flash_wp_n (flash_wp_n),
    .flash_hold_n (flash_hold_n), .led ()
);
wire dut_rst_n  = u_dut.rst_n;
wire dut_locked = u_dut.pll_locked;

localparam integer BIT_NS = 8680;

task uart_send(input [7:0] b);
    integer i;
    begin
        uart_rxd_tb = 1'b0; #(BIT_NS);
        for (i = 0; i < 8; i = i + 1) begin uart_rxd_tb = b[i]; #(BIT_NS); end
        uart_rxd_tb = 1'b1; #(BIT_NS);
    end
endtask

reg [7:0] rx_q [0:63];
integer   rx_count = 0;
integer   k;
reg [7:0] rxb;
always @(negedge uart_txd) begin
    if (dut_rst_n === 1'b1) begin
        #(BIT_NS + BIT_NS/2);
        for (k = 0; k < 8; k = k + 1) begin rxb[k] = uart_txd; #(BIT_NS); end
        rx_q[rx_count] = rxb; rx_count = rx_count + 1;
        $display("  [RX] %0d -> %02X", rx_count-1, rxb);
    end
end

// ── Flash 行为模型 ──
reg [7:0]  fmem [0:8191];
reg [7:0]  m_rx, m_tx;
reg [3:0]  m_bit;
reg [7:0]  m_bi, m_cmd;
reg [23:0] m_addr;
reg [3:0]  busy_left;
reg        miso_r = 1'b1;
integer    ei;
wire [7:0] rx_byte = {m_rx[6:0], flash_mosi};
assign flash_miso = miso_r;

function [7:0] out_byte(input [7:0] c, input [7:0] bi, input [23:0] a);
    reg [7:0] r;
    begin
        r = 8'hFF;
        if (c == 8'h9F) begin
            if      (bi == 8'd1) r = 8'hEF;
            else if (bi == 8'd2) r = 8'h40;
            else if (bi == 8'd3) r = 8'h18;
        end else if (c == 8'h05) begin
            if (bi == 8'd1) r = {7'b0, (busy_left != 4'd0)};
        end else if (c == 8'h03) begin
            if (bi >= 8'd4) r = fmem[a[12:0] + bi - 8'd4];
        end
        out_byte = r;
    end
endfunction

initial begin
    for (ei = 0; ei < 8192; ei = ei + 1) fmem[ei] = 8'hFF;
    for (ei = 0; ei < 16; ei = ei + 1) fmem[16'h100 + ei] = ei + 1;   // 0x100.. = 01,02,03...
end

always @(negedge flash_cs_n) begin
    m_bit <= 4'd0; m_bi <= 8'd0; m_rx <= 8'h00; m_tx <= 8'hFF; miso_r <= 1'b1;
end

always @(posedge flash_clk) begin
    if (!flash_cs_n) begin
        m_rx <= rx_byte;
        if (m_bit == 4'd7) begin
            m_bit <= 4'd0;
            m_bi  <= m_bi + 8'd1;
            if (m_bi == 8'd0) begin
                m_cmd <= rx_byte;
                m_tx  <= out_byte(rx_byte, 8'd1, m_addr);
            end else if (m_bi == 8'd1) begin
                m_addr[23:16] <= rx_byte;
                m_tx <= out_byte(m_cmd, 8'd2, {rx_byte, m_addr[15:0]});
            end else if (m_bi == 8'd2) begin
                m_addr[15:8] <= rx_byte;
                m_tx <= out_byte(m_cmd, 8'd3, {m_addr[23:16], rx_byte, m_addr[7:0]});
            end else if (m_bi == 8'd3) begin
                m_addr[7:0] <= rx_byte;
                m_tx <= out_byte(m_cmd, 8'd4, {m_addr[23:8], rx_byte});
            end else begin
                m_tx <= out_byte(m_cmd, m_bi + 8'd1, m_addr);
                if (m_cmd == 8'h03)
                    $display("    [MODEL] 送第 %0d 个数据字节 = %02X  (t=%0t)",
                             m_bi - 8'd3, out_byte(m_cmd, m_bi + 8'd1, m_addr), $time);
            end
        end else begin
            m_bit <= m_bit + 4'd1;
            m_tx  <= {m_tx[6:0], 1'b0};
        end
    end
end

always @(negedge flash_clk) begin
    if (!flash_cs_n) miso_r <= m_tx[7];
end

integer j;
initial begin
    $display("=== 连续读测试: 07 00 01 00 %0d ===", LEN);
    wait (dut_locked === 1'b1 && dut_rst_n === 1'b1);
    #(BIT_NS * 2);
    uart_send(8'h07);
    uart_send(8'h00); uart_send(8'h01); uart_send(8'h00);
    uart_send(LEN[7:0]);
    #(BIT_NS * (LEN * 2 + 200));
    $display("=== 收到 %0d 字节（期望 %0d）===", rx_count, LEN);
    for (j = 0; j < rx_count; j = j + 1)
        $display("    [%0d] got=%02X expect=%02X", j, rx_q[j], j + 1);
    $finish;
end

initial begin
    #20_000_000;
    $display("TIMEOUT, rx=%0d", rx_count);
    $finish;
end

endmodule
