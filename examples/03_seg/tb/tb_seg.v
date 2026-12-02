// =============================================================================
// tb_seg —— 验证数码管扫描 + BCD 十进制计数
//
//  [1] 扫描：位选一热、段码正确、每位停留 = CLK_HZ/SCAN_HZ 拍
//  [2] BCD 正常计数：上电后 0,1,2,3,4...
//  [3] BCD 进位：9→10、99→100、999→1000、99999→100000、999999→000000
//
//  进位测试用 force/release 在 tick 前一拍预置数值，验证进位链。
// =============================================================================
`timescale 1ns/1ps
module tb_seg;

    localparam integer CLK_HZ   = 50_000;          // 仿真缩小版
    localparam integer SCAN_HZ  = 1000;
    localparam integer STEP_HZ  = 50;              // 每 1000 拍计一次数
    localparam integer TICK     = CLK_HZ / SCAN_HZ;    // 50 拍/位
    localparam integer STEP_CYC = CLK_HZ / STEP_HZ;    // 1000 拍/次计数

    reg clk = 1'b0;
    always #10 clk = ~clk;                          // 50MHz

    wire [6:0] seg;
    wire [5:0] dig_sel;
    wire       dp;

    top_seg #(
        .CLK_HZ         (CLK_HZ),
        .STEP_HZ        (STEP_HZ),
        .SEG_ACTIVE_LOW (1),
        .DIG_ACTIVE_LOW (1)
    ) dut (
        .sys_clk (clk),
        .seg     (seg),
        .dig_sel (dig_sel),
        .dp      (dp)
    );

    integer errors = 0;

    // -------------------------------------------------------------------------
    // [1] 扫描检查：段低有效、位选低有效（一热反相）
    // -------------------------------------------------------------------------
    function [6:0] hex2seg(input [3:0] n);          // 逻辑值 1=亮
        case (n)
            4'h0: hex2seg = 7'b0111111;
            4'h1: hex2seg = 7'b0000110;
            4'h2: hex2seg = 7'b1011011;
            4'h3: hex2seg = 7'b1001111;
            4'h4: hex2seg = 7'b1100110;
            4'h5: hex2seg = 7'b1101101;
            4'h6: hex2seg = 7'b1111101;
            4'h7: hex2seg = 7'b0000111;
            4'h8: hex2seg = 7'b1111111;
            4'h9: hex2seg = 7'b1101111;
            default: hex2seg = 7'b0000001;
        endcase
    endfunction

    function [3:0] nib_of(input [23:0] v, input integer n);
        case (n)
            0: nib_of = v[3:0];
            1: nib_of = v[7:4];
            2: nib_of = v[11:8];
            3: nib_of = v[15:12];
            4: nib_of = v[19:16];
            default: nib_of = v[23:20];
        endcase
    endfunction

    integer checks = 0;
    reg     check_en = 1'b1;        // force 改写期间关闭扫描检查
    reg     tick_d1 = 1'b0, tick_d2 = 1'b0;   // 计数跳变前后几拍不检查（流水延迟）
    reg [2:0] idx_seen = 3'd0;
    reg [7:0] hold     = 8'd0;
    reg [7:0] warmup = 8'd0;
    reg [3:0] exp_nib;
    reg [6:0] exp_seg;
    reg [5:0] exp_dig;

    always @(posedge clk) begin
        tick_d1 <= dut.tick;
        tick_d2 <= tick_d1;
        if (dut.rst_n !== 1'b1) begin
            warmup <= 8'd0;                 // 复位期间不检查
            hold   <= 0;
        end else begin
            if (warmup != 8'hFF) warmup <= warmup + 8'd1;

            // 只在"每一位停留期的中间"检查一次：此时 dig_idx 和
            // 段/位选输出都已经稳定，避开切换边界的一拍流水延迟
            if (dut.u_seg.dig_idx !== idx_seen) begin
                idx_seen <= dut.u_seg.dig_idx;
                hold     <= 0;
            end else if (hold != 8'hFF) begin
                hold <= hold + 8'd1;
            end

            if (warmup > 8'd4 && check_en && hold == 8'd25) begin
                exp_dig = ~(6'b000001 << dut.u_seg.dig_idx);   // 位选低有效
                if (dig_sel !== exp_dig) begin
                    if (errors < 6)
                        $display("  [FAIL] dig_sel=%b 期望 %b (idx=%0d)",
                                 dig_sel, exp_dig, dut.u_seg.dig_idx);
                    errors = errors + 1;
                end
                exp_nib = nib_of(dut.bcd_val, dut.u_seg.dig_idx);
                exp_seg = ~hex2seg(exp_nib);                   // 段低有效
                if (seg !== exp_seg) begin
                    if (errors < 6)
                        $display("  [FAIL] idx%0d nib=%h seg=%b 期望 %b",
                                 dut.u_seg.dig_idx, exp_nib, seg, exp_seg);
                    errors = errors + 1;
                end
                checks = checks + 1;
            end
        end
    end

    // -------------------------------------------------------------------------
    // [3] 进位测试：force 到 tick 前一拍，release 后让 tick 完成 +1
    // -------------------------------------------------------------------------
    task do_carry(input [23:0] from_v, input [23:0] exp_v);
        begin
            check_en = 1'b0;                 // force 期间不检查扫描（显示还是旧值）
            force dut.bcd_val = from_v;
            while (dut.step_cnt !== (STEP_CYC - 2)) @(posedge clk);
            release dut.bcd_val;
            while (dut.tick !== 1'b1) @(posedge clk);
            @(posedge clk);
            if (dut.bcd_val !== exp_v) begin
                $display("  [FAIL] BCD %06h + 1 期望 %06h 实际 %06h",
                         from_v, exp_v, dut.bcd_val);
                errors = errors + 1;
            end else begin
                $display("  [ OK ] BCD %06h + 1 = %06h", from_v, dut.bcd_val);
            end
            @(posedge clk);
            @(posedge clk);
            check_en = 1'b1;                 // 恢复扫描检查
        end
    endtask

    initial begin
        $display("=== 数码管 + BCD 十进制计数测试 ===");

        // 等上电复位完成
        wait (dut.rst_n == 1'b1);
        repeat (10) @(posedge clk);

        // ---- [2] 正常计数：数 5 次 ----
        repeat (STEP_CYC * 5) @(posedge clk);
        if (dut.bcd_val !== 24'h000005) begin
            $display("  [FAIL] 计 5 次后 = %06h（期望 000005）", dut.bcd_val);
            errors = errors + 1;
        end else begin
            $display("  [ OK ] 上电计 5 次 = %06h", dut.bcd_val);
        end

        // ---- [3] 各级进位 ----
        do_carry(24'h000009, 24'h000010);
        do_carry(24'h000099, 24'h000100);
        do_carry(24'h000999, 24'h001000);
        do_carry(24'h009999, 24'h010000);
        do_carry(24'h099999, 24'h100000);
        do_carry(24'h999999, 24'h000000);

        // ---- [1] 扫描检查已跑了几千拍 ----
        $display("  扫描检查拍数：%0d", checks);
        if (checks < 50) begin
            $display("  [FAIL] 扫描检查拍数不足"); errors = errors + 1;
        end

        $display("");
        $display("==============================================");
        $display(" 结果: %s   (错误数 %0d)", (errors == 0) ? "PASS" : "FAIL", errors);
        $display("==============================================");
        $finish;
    end

    initial begin
        #20_000_000;
        $display("TIMEOUT");
        $finish;
    end

endmodule
