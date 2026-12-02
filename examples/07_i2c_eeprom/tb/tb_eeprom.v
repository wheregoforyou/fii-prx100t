`timescale 1ns/1ps
// =============================================================================
// Module  : tb_eeprom
// Function: top_eeprom 端到端仿真
//           - 50 MHz 时钟，仿真模型与原语时序一致
//           - 行为级 AT24C02 从机模型（7bit 地址 0x50、字节写、随机读、5ms 写周期）
//           - UART 主机行为：发送命令字节 / 后台接收并缓存应答字节
//
// 检查项：
//   1. 0x04 心跳              -> 0xAA
//   2. 0x02 写 1 字节          -> 0xAA，且 ACK 起始位距 I2C STOP >= 5 ms
//   3. 0x01 读回               -> 与写入值一致
//   4. 0x03 顺序读 6 字节       -> 与预置内容一致
//   5. 0x03 顺序读跨 0xFF 回绕  -> 4 字节正确
//   6. 非法命令被忽略，后续命令正常
// =============================================================================
module tb_eeprom;

// ─────────────────────────────────────────────────────────────────────────────
// 时钟 / DUT
// ─────────────────────────────────────────────────────────────────────────────
reg  sys_clk = 1'b0;
always #10 sys_clk = ~sys_clk;          // 50 MHz

reg  uart_rxd = 1'b1;
wire uart_txd;
wire eep_scl;
wire eep_sda;

pullup p_sda (eep_sda);                 // I2C 总线上拉（板上也有 4.7k 上拉）

top_eeprom u_dut (
    .sys_clk  (sys_clk),
    .uart_rxd (uart_rxd),
    .uart_txd (uart_txd),
    .eep_scl  (eep_scl),
    .eep_sda  (eep_sda)
);

at24c02_model u_eep (
    .scl (eep_scl),
    .sda (eep_sda)
);

// ─────────────────────────────────────────────────────────────────────────────
// 时间参数 / 统计
// ─────────────────────────────────────────────────────────────────────────────
localparam integer BIT_NS = 8680;       // 115200 bps -> 8680.5 ns/bit

integer checks = 0;
integer errors = 0;

task automatic check_byte(input [7:0] exp, input [7:0] got, input [8*40-1:0] name);
    begin
        checks = checks + 1;
        if (got !== exp) begin
            errors = errors + 1;
            $display("[%0d ns] FAIL %0s : exp=%02h got=%02h", $time, name, exp, got);
        end else begin
            $display("[%0d ns] PASS %0s : %02h", $time, name, got);
        end
    end
endtask

// ─────────────────────────────────────────────────────────────────────────────
// UART 主机：发送 1 字节（115200-8-N-1）
// ─────────────────────────────────────────────────────────────────────────────
task automatic uart_send(input [7:0] b);
    integer i;
    begin
        uart_rxd = 1'b0;                // 起始位
        #(BIT_NS);
        for (i = 0; i < 8; i = i + 1) begin
            uart_rxd = b[i];            // LSB first
            #(BIT_NS);
        end
        uart_rxd = 1'b1;                // 停止位
        #(BIT_NS);
    end
endtask

// ─────────────────────────────────────────────────────────────────────────────
// UART 主机：后台接收（一次采样 1 字节并缓存，带起始时刻）
// ─────────────────────────────────────────────────────────────────────────────
reg  [7:0] rx_q [0:255];
time       rx_t [0:255];
integer    rx_wp = 0;
integer    rx_rp = 0;
reg  [7:0] rxb;
integer    k;
time       trx;
time       last_rx_t = 0;

always @(negedge uart_txd) begin
    if (u_dut.rst_n === 1'b1) begin
        trx = $time;
        #(BIT_NS + BIT_NS/2);           // 移到 bit0 中点
        for (k = 0; k < 8; k = k + 1) begin
            rxb[k] = uart_txd;
            #(BIT_NS);
        end
        rx_q[rx_wp] = rxb;
        rx_t[rx_wp] = trx;
        rx_wp = rx_wp + 1;
    end
end

// 等待并校验 1 个应答字节
task automatic expect_byte(input [7:0] exp, input [8*40-1:0] name);
    integer guard;
    begin
        guard = 0;
        while (rx_wp == rx_rp && guard < 20000) begin
            #1000;
            guard = guard + 1;
        end
        if (rx_wp == rx_rp) begin
            checks = checks + 1;
            errors = errors + 1;
            $display("[%0d ns] FAIL %0s : TIMEOUT waiting for byte", $time, name);
        end else begin
            last_rx_t = rx_t[rx_rp];
            check_byte(exp, rx_q[rx_rp], name);
            rx_rp = rx_rp + 1;
        end
    end
endtask

// ─────────────────────────────────────────────────────────────────────────────
// 主测试流程
// ─────────────────────────────────────────────────────────────────────────────
integer i;
time    wr_gap;
time    t0;

initial begin
    // 预置 EEPROM 内容（模拟之前已写入的数据；避免多次 5ms 写周期拖长仿真）
    for (i = 0; i < 6; i = i + 1)
        u_eep.mem[8'h20 + i] = 8'hC0 + i;   // 0x20..0x25 = C0..C5
    u_eep.mem[8'hFE] = 8'h11;
    u_eep.mem[8'hFF] = 8'h22;
    u_eep.mem[8'h00] = 8'h33;
    u_eep.mem[8'h01] = 8'h44;
    u_eep.mem[8'h30] = 8'h7E;

    $display("==================================================");
    $display(" TB 07_i2c_eeprom : top_eeprom end-to-end sim");
    $display("==================================================");

    wait (u_dut.rst_n === 1'b1);
    #(20_000);                          // 等 UART / I2C 稳定

    // ── Test 1: 心跳 ────────────────────────────────────────────────
    $display("---- Test 1 : 0x04 heartbeat ----");
    t0 = $time;
    uart_send(8'h04);
    expect_byte(8'hAA, "0x04 heartbeat");

    // ── Test 2: 写 1 字节，检查 5ms 写周期 ──────────────────────────
    $display("---- Test 2 : 0x02 write 1 byte @0x10 = 0xA5 ----");
    uart_send(8'h02);
    uart_send(8'h10);
    uart_send(8'hA5);
    expect_byte(8'hAA, "0x02 write ACK");
    wr_gap = last_rx_t - u_eep.last_stop_time;
    checks = checks + 1;
    if (wr_gap < 5_000_000 || wr_gap > 5_100_000) begin
        errors = errors + 1;
        $display("[%0d ns] FAIL write-cycle delay : exp>=5000000 ns got=%0d ns",
                 $time, wr_gap);
    end else begin
        $display("[%0d ns] PASS write-cycle delay : %0d ns (>= 5 ms)",
                 $time, wr_gap);
    end
    check_byte(8'hA5, u_eep.mem[8'h10], "EEPROM[0x10] memory content");

    // ── Test 3: 读回刚写入的字节 ────────────────────────────────────
    $display("---- Test 3 : 0x01 read @0x10 ----");
    uart_send(8'h01);
    uart_send(8'h10);
    expect_byte(8'hA5, "0x01 read @0x10");

    // ── Test 4: 读预置地址（验证地址解析）──────────────────────────
    $display("---- Test 4 : 0x01 read @0x30 ----");
    uart_send(8'h01);
    uart_send(8'h30);
    expect_byte(8'h7E, "0x01 read @0x30");

    // ── Test 5: 顺序读 6 字节 ───────────────────────────────────────
    $display("---- Test 5 : 0x03 sequential read 6 bytes @0x20 ----");
    uart_send(8'h03);
    uart_send(8'h20);
    uart_send(8'd6);
    for (i = 0; i < 6; i = i + 1)
        expect_byte(8'hC0 + i, "0x03 seq read");

    // ── Test 6: 顺序读跨 0xFF 回绕 ─────────────────────────────────
    $display("---- Test 6 : 0x03 sequential read 4 bytes @0xFE (wrap) ----");
    uart_send(8'h03);
    uart_send(8'hFE);
    uart_send(8'd4);
    expect_byte(8'h11, "0x03 wrap @0xFE");
    expect_byte(8'h22, "0x03 wrap @0xFF");
    expect_byte(8'h33, "0x03 wrap @0x00");
    expect_byte(8'h44, "0x03 wrap @0x01");

    // ── Test 7: 非法命令忽略 ───────────────────────────────────────
    $display("---- Test 7 : invalid command is ignored ----");
    uart_send(8'h55);
    #(200_000);
    checks = checks + 1;
    if (rx_wp != rx_rp) begin
        errors = errors + 1;
        $display("[%0d ns] FAIL invalid cmd produced a response", $time);
    end else begin
        $display("[%0d ns] PASS invalid command ignored", $time);
    end
    uart_send(8'h04);
    expect_byte(8'hAA, "0x04 heartbeat after invalid cmd");

    // ── 汇总 ───────────────────────────────────────────────────────
    $display("==================================================");
    if (errors == 0)
        $display("RESULT: SIM PASS (%0d checks)", checks);
    else
        $display("RESULT: SIM FAIL (%0d errors / %0d checks)", errors, checks);
    $display("==================================================");
    $finish;
end

// 全局仿真超时保护
initial begin
    #40_000_000;
    $display("FAIL: global simulation timeout");
    $finish;
end

endmodule

// =============================================================================
// Module  : at24c02_model
// Function: AT24C02N 行为级 I2C 从机模型（仅仿真）
//
// 参数：256 字节存储、8 字节页、写周期 5 ms、7bit 器件地址 0x50
// 支持：字节写（{DEV,0}+WORD+DATA）、随机读（dummy write + 重复 START + 读 1 字节）
//       START / 重复 START / STOP；写周期内对地址 NACK（真实器件行为）
// =============================================================================
module at24c02_model (
    input  wire scl,
    inout  wire sda
);

    reg [7:0] mem [0:255];              // 256 字节 EEPROM

    // SDA 开漏驱动：1 = 拉低，0 = 释放（由上拉拉高）
    reg sda_low = 1'b0;
    assign sda = sda_low ? 1'b0 : 1'bz;

    // 写周期忙时间（真实 AT24C02 写周期内不响应）
    time busy_until     = 0;
    time last_stop_time = 0;

    localparam [1:0] KIND_ADDR = 2'd0,
                     KIND_WORD = 2'd1,
                     KIND_DATA = 2'd2;

    localparam [1:0] S_IDLE = 2'd0,
                     S_RX   = 2'd1,
                     S_TX   = 2'd2;

    reg [1:0] mst   = S_IDLE;
    reg [1:0] kind  = KIND_ADDR;
    reg [7:0] sh    = 8'h00;            // 接收移位寄存器
    reg [7:0] rd_sh = 8'h00;            // 发送移位寄存器
    reg [3:0] bit_cnt = 4'd0;
    reg       rw    = 1'b0;             // 当前地址字节的读写位
    reg       matched = 1'b0;           // 地址字节是否匹配
    reg [7:0] word_addr  = 8'h00;
    reg [7:0] wr_data    = 8'h00;
    reg       pending_write = 1'b0;

    wire sda_in = sda;

    // ── START / 重复 START：SCL 为高时 SDA 下降 ────────────────────
    always @(negedge sda) begin
        if (scl === 1'b1) begin
            mst     <= S_RX;
            kind    <= KIND_ADDR;
            bit_cnt <= 4'd0;
            sh      <= 8'h00;
            sda_low <= 1'b0;
            pending_write <= 1'b0;
        end
    end

    // ── STOP：SCL 为高时 SDA 上升 ─────────────────────────────────
    always @(posedge sda) begin
        if (scl === 1'b1) begin
            if (pending_write) begin
                mem[word_addr] <= wr_data;
                word_addr      <= word_addr + 1'b1;
                busy_until     <= $time + 5_000_000;   // 5 ms 写周期
                pending_write  <= 1'b0;
            end
            last_stop_time <= $time;
            mst     <= S_IDLE;
            sda_low <= 1'b0;
            bit_cnt <= 4'd0;
        end
    end

    // ── 接收：SCL 上升沿采样 8 bit ────────────────────────────────
    always @(posedge scl) begin
        if (mst == S_RX && bit_cnt < 4'd8) begin
            sh      <= {sh[6:0], sda_in};
            bit_cnt <= bit_cnt + 1'b1;
        end
    end

    // ── 发送 / 应答：SCL 下降沿改变 SDA ───────────────────────────
    always @(negedge scl) begin
        if (mst == S_RX) begin
            if (bit_cnt == 4'd8) begin
                // 第 9 个时钟：从机 ACK
                if (kind == KIND_ADDR) begin
                    if ((sh[7:1] == 7'h50) && ($time >= busy_until)) begin
                        matched <= 1'b1;
                        sda_low <= 1'b1;               // ACK
                    end else begin
                        matched <= 1'b0;
                        sda_low <= 1'b0;               // NACK（地址错 / 写周期忙）
                    end
                    rw <= sh[0];
                end else begin
                    sda_low <= 1'b1;                   // 字地址 / 数据字节 ACK
                end
                bit_cnt <= 4'd9;
            end else if (bit_cnt == 4'd9) begin
                // ACK 位结束，决定下一阶段
                sda_low <= 1'b0;
                bit_cnt <= 4'd0;
                if (kind == KIND_ADDR) begin
                    if (!matched) begin
                        mst <= S_IDLE;                 // 不匹配，等 STOP
                    end else if (rw) begin
                        // 随机读：立即发送 1 字节（先发 bit7）
                        sda_low <= ~mem[word_addr][7];
                        rd_sh   <= {mem[word_addr][6:0], 1'b0};
                        bit_cnt <= 4'd1;
                        mst     <= S_TX;
                    end else begin
                        kind <= KIND_WORD;             // 写地址：下一字节是字地址
                    end
                end else if (kind == KIND_WORD) begin
                    word_addr <= sh;                   // 锁存字地址
                    kind      <= KIND_DATA;            // 下一字节是写数据（或重复 START）
                end else begin
                    wr_data       <= sh;               // 收到写数据
                    pending_write <= 1'b1;
                    mst           <= S_IDLE;           // 等 STOP 提交
                end
            end
        end else if (mst == S_TX) begin
            if (bit_cnt < 4'd8) begin
                sda_low <= ~rd_sh[7];
                rd_sh   <= {rd_sh[6:0], 1'b0};
                bit_cnt <= bit_cnt + 1'b1;
            end else begin
                sda_low <= 1'b0;                       // 主机 NACK 后释放 SDA
                mst     <= S_IDLE;
            end
        end
    end

endmodule
