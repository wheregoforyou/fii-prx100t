// =============================================================================
// Module  : tb_top
// Function: top 的端到端仿真
//           - 50 MHz 晶振 + 真实 clk_pll
//           - UART 115200 发送激励 / 接收监视
//           - W25Q128 行为模型（Mode 0，支持 9F/03/02/05/20/C7/06）
//           验证：JEDEC ID、读、写、扇区擦除、片擦除、状态寄存器
// =============================================================================
`timescale 1ns/1ps

module tb_top;

// ─── 时钟与 DUT 连接 ─────────────────────────────────────────
reg  sys_clk = 1'b0;
always #10 sys_clk = ~sys_clk;          // 50 MHz

reg  uart_rxd_tb = 1'b1;
wire uart_txd;
wire flash_cs_n, flash_clk, flash_mosi, flash_wp_n, flash_hold_n;
wire flash_miso;

top u_dut (
    .sys_clk      (sys_clk),
    .uart_rxd     (uart_rxd_tb),
    .uart_txd     (uart_txd),
    .flash_cs_n   (flash_cs_n),
    .flash_clk    (flash_clk),
    .flash_mosi   (flash_mosi),
    .flash_miso   (flash_miso),
    .flash_wp_n   (flash_wp_n),
    .flash_hold_n (flash_hold_n),
    .led          ()
);

wire dut_rst_n  = u_dut.rst_n;
wire dut_locked = u_dut.pll_locked;

// ─── 时间参数 ────────────────────────────────────────────────
localparam integer BIT_NS = 8680;       // 115200 bps → 8680.5 ns

// ─── UART 发送一字节（115200-8-N-1）───────────────────────────
task uart_send(input [7:0] b);
    integer i;
    begin
        uart_rxd_tb = 1'b0;             // 起始位
        #(BIT_NS);
        for (i = 0; i < 8; i = i + 1) begin
            uart_rxd_tb = b[i];         // LSB first
            #(BIT_NS);
        end
        uart_rxd_tb = 1'b1;             // 停止位
        #(BIT_NS);
    end
endtask

// ─── UART 接收监视 ───────────────────────────────────────────
reg [7:0] rx_q [0:63];
integer   rx_count = 0;
integer   k;
reg [7:0] rxb;

always @(negedge uart_txd) begin
    if (dut_rst_n === 1'b1) begin
        #(BIT_NS + BIT_NS/2);           // 移到 bit0 中心
        for (k = 0; k < 8; k = k + 1) begin
            rxb[k] = uart_txd;
            #(BIT_NS);
        end
        rx_q[rx_count] = rxb;
        rx_count = rx_count + 1;
        // 此处已位于停止位中心，立即重新武装，才能接住紧邻的下一帧起始位
    end
end

// ═════════════════════════════════════════════════════════════
// W25Q128 行为模型（SPI Mode 0）
// ═════════════════════════════════════════════════════════════
reg [7:0]  fmem [0:8191];
reg [7:0]  m_rx;
reg [7:0]  m_tx;
reg [3:0]  m_bit;
reg [7:0]  m_bi;
reg [7:0]  m_cmd;
reg [23:0] m_addr;
reg [3:0]  busy_left;
reg        miso_r = 1'b1;
integer    ei;

wire [7:0] rx_byte = {m_rx[6:0], flash_mosi};
assign flash_miso = miso_r;

// 第 bi 个字节应输出的内容
function [7:0] out_byte(input [7:0] c, input [7:0] bi, input [23:0] a);
    reg [7:0] r;
    begin
        r = 8'hFF;
        if (c == 8'h9F) begin                    // JEDEC ID
            if      (bi == 8'd1) r = 8'hEF;
            else if (bi == 8'd2) r = 8'h40;
            else if (bi == 8'd3) r = 8'h18;
        end else if (c == 8'h05) begin           // 读状态
            if (bi == 8'd1) r = {7'b0, (busy_left != 4'd0)};
        end else if (c == 8'h03) begin           // 读数据
            if (bi >= 8'd4) r = fmem[a[12:0] + bi - 8'd4];
        end
        out_byte = r;
    end
endfunction

initial begin
    for (ei = 0; ei < 8192; ei = ei + 1) fmem[ei] = 8'hFF;
    fmem[0] = 8'h5A;                            // 预置一个已知值用于读测试
end

// CS 下降沿：复位收发状态
always @(negedge flash_cs_n) begin
    m_bit  <= 4'd0;
    m_bi   <= 8'd0;
    m_rx   <= 8'h00;
    m_tx   <= 8'hFF;
    miso_r <= 1'b1;
end

// SCLK 上升沿：采样 MOSI，按字节解码
always @(posedge flash_clk) begin
    if (!flash_cs_n) begin
        m_rx <= rx_byte;
        if (m_bit == 4'd7) begin
            m_bit <= 4'd0;
            m_bi  <= m_bi + 8'd1;
            case (m_bi)
                8'd0: begin
                    m_cmd <= rx_byte;
                    m_tx  <= out_byte(rx_byte, 8'd1, m_addr);
                end
                8'd1: begin
                    m_addr[23:16] <= rx_byte;
                    m_tx <= out_byte(m_cmd, 8'd2, {rx_byte, m_addr[15:0]});
                end
                8'd2: begin
                    m_addr[15:8] <= rx_byte;
                    m_tx <= out_byte(m_cmd, 8'd3, {m_addr[23:16], rx_byte, m_addr[7:0]});
                end
                8'd3: begin
                    m_addr[7:0] <= rx_byte;
                    m_tx <= out_byte(m_cmd, 8'd4, {m_addr[23:8], rx_byte});
                end
                default: begin
                    m_tx <= out_byte(m_cmd, m_bi + 8'd1, m_addr);
                    // 页编程：第 4 字节之后的都是数据，顺序写入同一页
                    if (m_cmd == 8'h02 && m_bi >= 8'd4)
                        fmem[m_addr[12:0] + m_bi - 8'd4] <= rx_byte;
                end
            endcase
        end else begin
            m_bit <= m_bit + 4'd1;
            m_tx  <= {m_tx[6:0], 1'b0};         // 准备下一位（MSB first）
        end
    end
end

// SCLK 下降沿：更新 MISO
always @(negedge flash_clk) begin
    if (!flash_cs_n) miso_r <= m_tx[7];
end

// CS 上升沿：命令收尾（擦除/写完成 → 置 WIP 计数器）
always @(posedge flash_cs_n) begin
    if (m_cmd == 8'h02) begin
        busy_left <= 4'd3;
    end else if (m_cmd == 8'h20) begin
        for (ei = 0; ei < 8192; ei = ei + 1)
            if ((ei >> 12) == (m_addr >> 12)) fmem[ei] = 8'hFF;
        busy_left <= 4'd3;
    end else if (m_cmd == 8'hC7) begin
        for (ei = 0; ei < 8192; ei = ei + 1) fmem[ei] = 8'hFF;
        busy_left <= 4'd3;
    end else if (m_cmd == 8'h05 && busy_left != 4'd0) begin
        busy_left <= busy_left - 4'd1;
    end
end

// ─── 检查工具 ────────────────────────────────────────────────
integer errors = 0;

task expect_byte(input integer idx, input [7:0] exp, input [255:0] name);
    begin
        if (rx_q[idx] !== exp) begin
            errors = errors + 1;
            $display("  [FAIL] %0s  got=%02X  expect=%02X", name, rx_q[idx], exp);
        end else begin
            $display("  [ OK ] %0s  = %02X", name, rx_q[idx]);
        end
    end
endtask

// 等待收到至少 n 个字节（最多等 20 ms）
task wait_rx(input integer n);
    integer t;
    begin
        t = 0;
        while (rx_count < n && t < 20000) begin
            #1000;
            t = t + 1;
        end
    end
endtask

// 常用命令封装
task cmd_read(input [23:0] a);
    begin uart_send(8'h01); uart_send(a[23:16]); uart_send(a[15:8]); uart_send(a[7:0]); end
endtask

task cmd_write(input [23:0] a, input [7:0] d);
    begin uart_send(8'h02); uart_send(a[23:16]); uart_send(a[15:8]); uart_send(a[7:0]); uart_send(d); end
endtask

task cmd_erase(input [23:0] a);
    begin uart_send(8'h03); uart_send(a[23:16]); uart_send(a[15:8]); uart_send(a[7:0]); end
endtask

// 整页连载：0x07 ADDR[3] LEN
task cmd_read_page(input [23:0] a, input [7:0] n);
    begin uart_send(8'h07); uart_send(a[23:16]); uart_send(a[15:8]); uart_send(a[7:0]); uart_send(n); end
endtask

// 整页连写：0x08 ADDR[3] LEN DATA[0..n-1]
task cmd_write_page(input [23:0] a, input [7:0] n, input [7:0] seed);
    integer k;
    begin
        uart_send(8'h08);
        uart_send(a[23:16]); uart_send(a[15:8]); uart_send(a[7:0]);
        uart_send(n);
        for (k = 0; k < n; k = k + 1)
            uart_send(seed + k);
    end
endtask

// ─── 主测试流程 ──────────────────────────────────────────────
integer base;
integer k2;
integer bad;

initial begin
    $display("==============================================");
    $display(" spi_master / top 端到端仿真");
    $display("==============================================");

    wait (dut_locked === 1'b1 && dut_rst_n === 1'b1);
    #(BIT_NS * 4);
    $display(" PLL 已锁定，复位已释放，开始测试");

    // 1. JEDEC ID
    $display("\n[1] JEDEC ID (0x04)");
    base = rx_count;
    uart_send(8'h04);
    wait_rx(base + 3);
    expect_byte(base + 0, 8'hEF, "MF_ID ");
    expect_byte(base + 1, 8'h40, "DEV_ID1");
    expect_byte(base + 2, 8'h18, "DEV_ID2");

    // 2. 读预置值 mem[0] = 0x5A
    $display("\n[2] READ 0x000000 (期望 0x5A)");
    base = rx_count;
    cmd_read(24'h000000);
    wait_rx(base + 1);
    expect_byte(base, 8'h5A, "DATA");

    // 3. 写 0xA5 到地址 0x000001
    $display("\n[3] WRITE 0x000001 = 0xA5");
    base = rx_count;
    cmd_write(24'h000001, 8'hA5);
    wait_rx(base + 1);
    expect_byte(base, 8'hAA, "ACK ");

    // 4. 读回
    $display("\n[4] READ 0x000001 (期望 0xA5)");
    base = rx_count;
    cmd_read(24'h000001);
    wait_rx(base + 1);
    expect_byte(base, 8'hA5, "DATA");

    // 5. 读状态寄存器（此时应空闲 0x00）
    $display("\n[5] STATUS (0x05)");
    base = rx_count;
    uart_send(8'h05);
    wait_rx(base + 1);
    expect_byte(base, 8'h00, "SR  ");

    // 6. 扇区擦除
    $display("\n[6] SECTOR ERASE 0x000000");
    base = rx_count;
    cmd_erase(24'h000000);
    wait_rx(base + 1);
    expect_byte(base, 8'hAA, "ACK ");

    // 7. 擦除后读回应为 0xFF
    $display("\n[7] READ 0x000001 after erase (期望 0xFF)");
    base = rx_count;
    cmd_read(24'h000001);
    wait_rx(base + 1);
    expect_byte(base, 8'hFF, "DATA");

    // 8. 全片擦除
    $display("\n[8] CHIP ERASE (0x06)");
    base = rx_count;
    uart_send(8'h06);
    wait_rx(base + 1);
    expect_byte(base, 8'hAA, "ACK ");

    // 9. 写后立即读（验证 WIP 轮询与页编程）
    $display("\n[9] WRITE 0x000010 = 0x3C then READ back");
    base = rx_count;
    cmd_write(24'h000010, 8'h3C);
    wait_rx(base + 1);
    expect_byte(base, 8'hAA, "ACK ");
    base = rx_count;
    cmd_read(24'h000010);
    wait_rx(base + 1);
    expect_byte(base, 8'h3C, "DATA");

    // ─── 整页连续读写（新增功能）────────────────────────────
    $display("\n[10] PAGE WRITE 0x000100  len=32  data=01..20");
    base = rx_count;
    cmd_erase(24'h000100);
    wait_rx(base + 1);
    expect_byte(base, 8'hAA, "ERASE  ");

    base = rx_count;
    cmd_write_page(24'h000100, 8'd32, 8'h01);
    wait_rx(base + 1);
    expect_byte(base, 8'hAA, "PAGE-WR");

    $display("\n[11] PAGE READ 0x000100  len=32");
    base = rx_count;
    cmd_read_page(24'h000100, 8'd32);
    wait_rx(base + 32);
    bad = 0;
    for (k2 = 0; k2 < 32; k2 = k2 + 1) begin
        if (rx_q[base + k2] !== (k2 + 1)) begin
            bad = bad + 1;
            if (bad <= 4)
                $display("  [FAIL] byte %0d  got=%02X  expect=%02X", k2, rx_q[base + k2], k2 + 1);
        end
    end
    if (bad == 0) begin
        $display("  [ OK ] 32 字节全部匹配");
    end else begin
        $display("  [FAIL] %0d/32 字节不匹配，全部数据如下：", bad);
        for (k2 = 0; k2 < 32; k2 = k2 + 1)
            $display("        [%0d] got=%02X expect=%02X", k2, rx_q[base + k2], k2 + 1);
        errors = errors + bad;
    end

    // 结果
    $display("\n==============================================");
    if (errors == 0)
        $display(" 仿真结果：PASS（全部 %0d 项检查通过）", 11);
    else
        $display(" 仿真结果：FAIL（%0d 项不通过）", errors);
    $display("==============================================");
    $finish;
end

// 全局超时
initial begin
    #50_000_000;
    $display("!! 仿真超时退出");
    $finish;
end

endmodule
