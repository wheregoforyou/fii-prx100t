// =============================================================================
// tb_crc_mdio —— 验证 crc32_eth 与 mdio_master
//
// [1] CRC 标准 check 值：输入 "123456789"，取反后应为 0xCBF43926
// [2] 以太网 residue：帧 + 自身 FCS（LSB 先）再喂一遍，结果应为 0xDEBB20E3
// [3] MDIO 写：采样 MDC 上升沿得到的命令位，前 48 位应为 FFFFFFFF5080
// [4] MDIO 读：TB 模拟 PHY 回 0xBEEF，主机应读到 0xBEEF
// =============================================================================
`timescale 1ns/1ps
module tb_crc_mdio;

reg clk = 1'b0;
always #10 clk = ~clk;          // 50 MHz

reg rst_n = 1'b0;
integer errors = 0;

// ─────────────────────────── CRC ───────────────────────────
reg         crc_init = 0, crc_en = 0;
reg  [7:0]  crc_data = 0;
wire [31:0] crc_val;

crc32_eth u_crc (
    .clk (clk), .rst_n (rst_n),
    .init (crc_init), .en (crc_en), .data_in (crc_data), .crc (crc_val)
);

task crc_feed(input [7:0] d);
    begin
        @(posedge clk); crc_data <= d; crc_en <= 1'b1;
        @(posedge clk); crc_en <= 1'b0;
    end
endtask

task crc_start;
    begin
        @(posedge clk); crc_init <= 1'b1;
        @(posedge clk); crc_init <= 1'b0;
    end
endtask

// ─────────────────────────── MDIO ───────────────────────────
reg         md_start = 0, md_op = 0;
reg  [4:0]  md_phy = 0, md_reg = 0;
reg  [15:0] md_wdata = 0;
wire [15:0] md_rdata;
wire        md_busy, md_done, md_mdc, md_oe, md_out;
wire        mdio_line;

reg  [15:0] phy_reg_val = 16'hBEEF;    // 模拟 PHY 寄存器内容
reg  [63:0] cap_sh = 64'd0;            // 上升沿采样到的位流

// PHY 模型：读操作时由 TB 驱动 MDIO（bit_idx ≥ 47 起）
wire [6:0] md_bit = u_mdio.bit_idx;
wire       phy_drive = md_busy && (md_bit >= 7'd47);
wire       phy_val   = (md_bit >= 7'd48) ? phy_reg_val[63 - md_bit] : 1'b0;

assign mdio_line = phy_drive ? phy_val : (md_oe ? md_out : 1'bz);

mdio_master #(.DIV(2)) u_mdio (        // DIV=2 加快仿真
    .clk (clk), .rst_n (rst_n),
    .start (md_start), .op (md_op),
    .phyad (md_phy), .regad (md_reg), .wdata (md_wdata),
    .rdata (md_rdata), .busy (md_busy), .done (md_done),
    .mdc (md_mdc), .mdio_oe (md_oe), .mdio_out (md_out), .mdio_in (mdio_line)
);

// 真实 PHY 是在 MDC 上升沿采样，这里同样采样以便比对（只在主机驱动时）
always @(posedge md_mdc) begin
    if (md_busy) cap_sh <= {cap_sh[62:0], md_out};
end

// ─────────────────────────── 主流程 ───────────────────────────
integer i;
reg [7:0]  msg [0:8];
reg [31:0] fcs_lat;
initial begin
    msg[0]="1"; msg[1]="2"; msg[2]="3"; msg[3]="4"; msg[4]="5";
    msg[5]="6"; msg[6]="7"; msg[7]="8"; msg[8]="9";

    repeat (5) @(posedge clk);
    rst_n <= 1'b1;
    repeat (5) @(posedge clk);

    // ── [1] CRC check 值 ──
    $display("=== [1] CRC32 标准 check 值 ===");
    crc_start;
    for (i = 0; i < 9; i = i + 1) crc_feed(msg[i]);
    @(posedge clk);
    $display("    CRC(123456789) 取反 = 0x%08X  (期望 0xCBF43926)", ~crc_val);
    if ((~crc_val) !== 32'hCBF43926) begin
        $display("  [FAIL]"); errors = errors + 1;
    end else $display("  [ OK ]");

    // ── [2] 帧 + FCS residue ──
    $display("=== [2] 帧 + FCS residue ===");
    crc_start;
    crc_feed(8'hFF); crc_feed(8'hFF); crc_feed(8'hFF); crc_feed(8'hFF);
    crc_feed(8'hFF); crc_feed(8'hFF);                       // 目的 MAC
    crc_feed(8'h24); crc_feed(8'h4B); crc_feed(8'hFE);
    crc_feed(8'h06); crc_feed(8'h9D); crc_feed(8'h22);      // 源 MAC
    crc_feed(8'h08); crc_feed(8'h00);                       // 类型
    crc_feed(8'h41); crc_feed(8'h42); crc_feed(8'h43);      // 载荷
    @(posedge clk);
    fcs_lat = ~crc_val;                                     // ★ 先锁存，再喂 FCS
    $display("    帧 CRC = 0x%08X   FCS = 0x%08X", crc_val, fcs_lat);
    crc_feed(fcs_lat[7:0]);   crc_feed(fcs_lat[15:8]);
    crc_feed(fcs_lat[23:16]); crc_feed(fcs_lat[31:24]);
    @(posedge clk);
    $display("    帧+FCS 再算 = 0x%08X  (期望 0xDEBB20E3)", crc_val);
    if (crc_val !== 32'hDEBB20E3) begin
        $display("  [FAIL]"); errors = errors + 1;
    end else $display("  [ OK ]");

    // ── [3] MDIO 写命令位 ──
    $display("=== [3] MDIO 写 ===");
    cap_sh = 64'd0;
    md_op <= 1'b1; md_phy <= 5'd1; md_reg <= 5'd0; md_wdata <= 16'h1140;
    @(posedge clk); md_start <= 1'b1;
    @(posedge clk); md_start <= 1'b0;
    wait (md_done);
    @(posedge clk);
    $display("    前 48 位 = %012X  (期望 FFFFFFFF5082)", cap_sh[63:16]);
    $display("    后 16 位(数据) = %04X (期望 1140)", cap_sh[15:0]);
    if (cap_sh[63:16] !== 48'hFFFFFFFF5082 || cap_sh[15:0] !== 16'h1140) begin
        $display("  [FAIL]"); errors = errors + 1;
    end else $display("  [ OK ]");

    // ── [4] MDIO 读 ──
    $display("=== [4] MDIO 读 ===");
    md_op <= 1'b0; md_phy <= 5'd1; md_reg <= 5'd2;
    @(posedge clk); md_start <= 1'b1;
    @(posedge clk); md_start <= 1'b0;
    wait (md_done);
    @(posedge clk);
    $display("    读回 = 0x%04X  (期望 0xBEEF)", md_rdata);
    if (md_rdata !== 16'hBEEF) begin
        $display("  [FAIL]"); errors = errors + 1;
    end else $display("  [ OK ]");

    $display("");
    $display("==============================================");
    $display(" 结果: %s", (errors == 0) ? "PASS" : "FAIL");
    $display("==============================================");
    $finish;
end

initial begin
    #5_000_000;
    $display("TIMEOUT");
    $finish;
end

endmodule
