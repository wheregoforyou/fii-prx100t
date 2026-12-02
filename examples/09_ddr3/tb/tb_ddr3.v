`timescale 1ns/1ps
// =============================================================================
// Module  : tb_ddr3
// Function: ddr3_tester 单元仿真（不跑 MIG，用一个行为级 app 接口模型代替）
//
// 覆盖内容：
//   1. 单字写 + 单字读（对齐地址 / 非对齐 lane）
//   2. 整段测试：写 1 KB 数据（256 个 128 bit 字）再读回比较，应全部通过
//   3. 独立读取验证：直接读出一个字，与地址公式算出的期望值比对
//   4. 错误注入：让模型在某个 128 bit 字读回时翻转 1 个字节，
//      检查 err_cnt 与 first_err_addr 是否正确
//   5. 清错误命令
//
// 运行（在 examples/09_ddr3/tb 下）：
//   vivado -mode batch -source run_sim.tcl
// 或手动：
//   xvlog ../rtl/ddr3_tester.v tb_ddr3.v
//   xelab tb_ddr3 -debug typical -s tb_ddr3_sim
//   xsim tb_ddr3_sim -runall
//
// 说明：完整 MIG + DDR3 模型的系统仿真很重（需要编译 MIG 生成的 100+ 个 RTL
//       文件并跑完 MIG 校准），本工程只做测试引擎的单元仿真；系统级行为
//       由 build.tcl 生成的 bit 上板验证。
// =============================================================================
module tb_ddr3;

// ---------------------------------------------------------------------------
// 时钟 / 复位
// ---------------------------------------------------------------------------
reg clk = 1'b0;
always #5 clk = ~clk;          // 100 MHz，与 MIG ui_clk 一致

reg rst = 1'b1;

// ---------------------------------------------------------------------------
// 命令接口
// ---------------------------------------------------------------------------
reg        start_req = 1'b0;
reg [31:0] start_addr = 32'd0;
reg [31:0] start_len  = 32'd0;
reg        rd_req   = 1'b0;
reg [31:0] rd_addr  = 32'd0;
reg        wr_req   = 1'b0;
reg [31:0] wr_addr  = 32'd0;
reg [31:0] wr_data  = 32'd0;
reg        clr_req  = 1'b0;

wire        busy;
wire        last_pass;
wire [31:0] err_cnt;
wire [31:0] first_err_addr;
wire [31:0] rd_word_out;
wire        op_done;

wire [27:0]  app_addr;
wire [2:0]   app_cmd;
wire         app_en;
wire [127:0] app_wdf_data;
wire         app_wdf_end;
wire [15:0]  app_wdf_mask;
wire         app_wdf_wren;
wire [127:0] app_rd_data;
wire         app_rd_data_end;
wire         app_rd_data_valid;
wire         app_rdy;
wire         app_wdf_rdy;

// ---------------------------------------------------------------------------
// DUT
// ---------------------------------------------------------------------------
ddr3_tester #(
    .APP_ADDR_WIDTH (28),
    .APP_DATA_WIDTH (128),
    .APP_MASK_WIDTH (16)
) dut (
    .clk             (clk),
    .rst             (rst),
    .start_req       (start_req),
    .start_addr      (start_addr),
    .start_len       (start_len),
    .rd_req          (rd_req),
    .rd_addr         (rd_addr),
    .wr_req          (wr_req),
    .wr_addr         (wr_addr),
    .wr_data         (wr_data),
    .clr_req         (clr_req),
    .busy            (busy),
    .last_pass       (last_pass),
    .err_cnt         (err_cnt),
    .first_err_addr  (first_err_addr),
    .rd_word_out     (rd_word_out),
    .op_done         (op_done),
    .app_addr        (app_addr),
    .app_cmd         (app_cmd),
    .app_en          (app_en),
    .app_rdy         (app_rdy),
    .app_wdf_data    (app_wdf_data),
    .app_wdf_end     (app_wdf_end),
    .app_wdf_mask    (app_wdf_mask),
    .app_wdf_wren    (app_wdf_wren),
    .app_wdf_rdy     (app_wdf_rdy),
    .app_rd_data     (app_rd_data),
    .app_rd_data_end (app_rd_data_end),
    .app_rd_data_valid (app_rd_data_valid)
);

// ---------------------------------------------------------------------------
// 行为级 MIG app 接口模型（带轻微反压 + 可控错误注入）
// ---------------------------------------------------------------------------
localparam integer MEM_WORDS = 2048;   // 2048 x 128 bit = 32 KB
localparam integer INJ_IDX   = 300;    // 注入错误的 app 字索引

reg [127:0] mem [0:MEM_WORDS-1];
reg         inject_en = 1'b0;
reg [3:0]   cyc = 4'd0;
always @(posedge clk) cyc <= cyc + 1'b1;

reg        rd_pending = 1'b0;
reg [3:0]  rd_lat = 4'd0;
reg [27:0] rd_addr_lat = 28'd0;

wire app_rdy_m     = !rd_pending && (cyc[2:0] != 3'd5);   // 模拟 app_rdy 反压
wire app_wdf_rdy_m = (cyc[1:0] != 2'd1);                  // 模拟写数据 FIFO 反压
assign app_rdy     = app_rdy_m;
assign app_wdf_rdy = app_wdf_rdy_m;

wire [10:0] mem_idx = app_addr[13:3];
wire [10:0] rd_idx  = rd_addr_lat[13:3];

// 写数据按字节掩码合并（mask=1 表示该字节不写）
reg [127:0] wnew;
integer bi;
always @(*) begin
    wnew = mem[mem_idx];
    for (bi = 0; bi < 16; bi = bi + 1) begin
        if (!app_wdf_mask[bi]) wnew[bi*8 +: 8] = app_wdf_data[bi*8 +: 8];
    end
end

// 读数据（可注入错误）
reg [127:0] rdata_raw;
always @(*) begin
    rdata_raw = mem[rd_idx];
    if (inject_en && (rd_idx == INJ_IDX))
        rdata_raw[7:0] = rdata_raw[7:0] ^ 8'hFF;
end

reg         rd_valid_m = 1'b0;
reg [127:0] rd_data_m = 128'd0;
assign app_rd_data       = rd_data_m;
assign app_rd_data_valid = rd_valid_m;
assign app_rd_data_end   = rd_valid_m;

always @(posedge clk) begin
    if (rst) begin
        rd_pending  <= 1'b0;
        rd_lat      <= 4'd0;
        rd_valid_m  <= 1'b0;
        rd_data_m   <= 128'd0;
        rd_addr_lat <= 28'd0;
    end else begin
        rd_valid_m <= 1'b0;

        // 写
        if (app_en && app_rdy_m && (app_cmd == 3'b000) && app_wdf_wren && app_wdf_rdy_m)
            mem[mem_idx] <= wnew;

        // 读命令
        if (app_en && app_rdy_m && (app_cmd == 3'b001)) begin
            rd_pending  <= 1'b1;
            rd_addr_lat <= app_addr;
            rd_lat      <= 4'd0;
        end

        // 读数据（固定 4 拍延迟）
        if (rd_pending) begin
            if (rd_lat == 4'd3) begin
                rd_data_m  <= rdata_raw;
                rd_valid_m <= 1'b1;
                rd_pending <= 1'b0;
            end else begin
                rd_lat <= rd_lat + 1'b1;
            end
        end
    end
end

// ---------------------------------------------------------------------------
// 地址/数据公式（与 ddr3_tester 内部一致）
// ---------------------------------------------------------------------------
function [31:0] pat32;
    input [31:0] a;
    begin
        pat32 = a ^ 32'hA5C3_5A96;
    end
endfunction

// ---------------------------------------------------------------------------
// 测试激励
// ---------------------------------------------------------------------------
integer errors = 0;

task do_wr(input [31:0] a, input [31:0] d);
begin
    @(posedge clk);
    wr_addr <= a;
    wr_data <= d;
    wr_req  <= 1'b1;
    @(posedge clk);
    wr_req  <= 1'b0;
    @(posedge op_done);
    #2;
end
endtask

task do_rd(input [31:0] a, input [31:0] exp);
begin
    @(posedge clk);
    rd_addr <= a;
    rd_req  <= 1'b1;
    @(posedge clk);
    rd_req  <= 1'b0;
    @(posedge op_done);
    #2;
    if (rd_word_out !== exp) begin
        $display("FAIL: read @%h = %h, expected %h", a, rd_word_out, exp);
        errors = errors + 1;
    end else begin
        $display("PASS: read @%08h = %08h", a, rd_word_out);
    end
end
endtask

task do_start(input [31:0] a, input [31:0] l);
begin
    @(posedge clk);
    start_addr <= a;
    start_len  <= l;
    start_req  <= 1'b1;
    @(posedge clk);
    start_req  <= 1'b0;
    @(posedge op_done);
    #2;
end
endtask

task do_clear;
begin
    @(posedge clk);
    clr_req <= 1'b1;
    @(posedge clk);
    clr_req <= 1'b0;
    @(posedge op_done);
    #2;
end
endtask

initial begin
    $display("=====================================================");
    $display(" tb_ddr3 : ddr3_tester unit test");
    $display("=====================================================");

    for (bi = 0; bi < MEM_WORDS; bi = bi + 1) mem[bi] = 128'd0;

    rst = 1'b1;
    repeat (20) @(posedge clk);
    rst = 1'b0;
    repeat (5) @(posedge clk);

    // ---- 1) 单字写 / 读（lane 0） --------------------------------------
    do_wr(32'h0000_0040, 32'hCAFE_1234);
    do_rd(32'h0000_0040, 32'hCAFE_1234);

    // ---- 2) 单字写 / 读（非对齐，lane 3） ------------------------------
    do_wr(32'h0000_0047, 32'h55AA_00FF);
    do_rd(32'h0000_0047, 32'h55AA_00FF);

    // ---- 3) 整段测试：1 KB 字 = 256 个 128 bit 字，应全部通过 ------------
    inject_en = 1'b0;
    do_start(32'h0000_0400, 32'h0000_0400);   // 0x400 起 1024 个 32 位字
    if (busy !== 1'b0 || last_pass !== 1'b1 || err_cnt !== 32'd0) begin
        $display("FAIL: clean test pass=%b err=%0d first=%h",
                 last_pass, err_cnt, first_err_addr);
        errors = errors + 1;
    end else begin
        $display("PASS: clean test over 1 KB words (256 app words)");
    end

    // ---- 4) 独立读取验证：读第 37 个字，和地址公式比对 ------------------
    do_rd(32'h0000_0400 + 32'd37, pat32(32'h0000_0400 + 32'd37));

    // ---- 5) 错误注入：读回时翻转 1 字节 -> 应报 1 个错误 ---------------
    inject_en = 1'b1;
    do_start(32'h0000_0400, 32'h0000_0400);
    if (last_pass !== 1'b0 || err_cnt !== 32'd1 ||
        first_err_addr !== (INJ_IDX * 4)) begin
        $display("FAIL: injected test pass=%b err=%0d first=%h (expected err=1 first=%h)",
                 last_pass, err_cnt, first_err_addr, INJ_IDX * 4);
        errors = errors + 1;
    end else begin
        $display("PASS: error injection caught, err_cnt=%0d first_err_addr=%08h",
                 err_cnt, first_err_addr);
    end

    // ---- 6) 清错误 ------------------------------------------------------
    do_clear;
    if (err_cnt !== 32'd0 || first_err_addr !== 32'd0) begin
        $display("FAIL: clear err_cnt=%0d first=%h", err_cnt, first_err_addr);
        errors = errors + 1;
    end else begin
        $display("PASS: clear error counters");
    end

    $display("=====================================================");
    if (errors == 0) $display(" TB RESULT: ALL PASS");
    else             $display(" TB RESULT: %0d FAILURE(S)", errors);
    $display("=====================================================");
    $finish;
end

// 超时保护
initial begin
    #2_000_000;   // 2 ms
    $display("FAIL: simulation timeout");
    $finish;
end

endmodule
