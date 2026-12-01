// =============================================================================
// Module  : eth_tx
`timescale 1ns/1ps
// Function: 以太网帧发送（含"反射"变换 + 重算 FCS），25MHz 单时钟域
//
//   一帧的发送顺序（每字节 2 个 25MHz 周期：先低 nibble 后高 nibble）：
//     7×0x55 + 0xD5 前导码/SFD  →  内容字节(frame_len-4 个)  →  4 字节 FCS
//   其中 4 字节 FCS = ~crc，**低字节先发**。
//
//   字节变换规则（读帧缓冲时实时变换，不另开缓存；i 为输出内容字节索引）：
//     输出 0..5    ← 缓冲 6..11   （新目的 MAC = 原源 MAC）
//     输出 6..11   ← 缓冲 0..5    （新源 MAC   = 原目的 MAC）
//     输出 i == frame_len-5 ← 缓冲同位置值 + 1（帧内容最后一个字节 +1）
//     其余位置原样
//
//   发完拉低 tx_ctl，保持 IPG（100M 下 12 字节 = 24 个 nibble 周期）再回空闲。
//   tx_ce 送给 rgmii_tx 的 ODDR 时钟使能，空闲时拉低让引脚不再翻转。
// =============================================================================
module eth_tx (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        start,          // 单拍启动
    input  wire [15:0] frame_len,      // 含 4 字节 FCS（来自 eth_rx）
    input  wire [7:0]  rd_data,        // 帧缓冲读数据
    output reg  [7:0]  rd_addr,        // 帧缓冲读地址
    output reg  [3:0]  tx_nib,         // 送给 rgmii_tx 的 nibble
    output reg         tx_ctl,         // RGMII TX_CTL
    output reg         tx_ce,          // ODDR 时钟使能
    output reg         busy
);

    localparam [2:0] S_IDLE  = 3'd0,
                     S_PRE   = 3'd1,
                     S_DATA  = 3'd2,
                     S_FCS   = 3'd3,
                     S_IPG   = 3'd4;

    // 100M 下 IPG 要求 ≥ 12 字节 = 24 个 25MHz 周期
    localparam integer IPG_CYCLES = 24;

    reg [2:0]  state;
    reg [4:0]  pre_cnt;      // 0..15 前导码 nibble 计数
    reg [7:0]  n_content;    // 内容字节数 = frame_len - 4
    reg [7:0]  byte_idx;     // 当前内容字节索引
    reg        phase;        // 0: 发低 nibble；1: 发高 nibble
    reg [3:0]  hi_nib;       // 当前字节的高 nibble
    reg [2:0]  fcs_cnt;      // 0..7 FCS nibble 计数
    reg [4:0]  ipg_cnt;

    reg         crc_init;
    reg         crc_en;
    reg  [7:0]  crc_data;
    wire [31:0] crc_val;

    crc32_eth u_crc (
        .clk     (clk),
        .rst_n   (rst_n),
        .init    (crc_init),
        .en      (crc_en),
        .data_in (crc_data),
        .crc     (crc_val)
    );

    // -------------------------------------------------------------------------
    // 帧缓冲地址映射（只换 MAC，最后内容字节 +1）
    // -------------------------------------------------------------------------
    function [7:0] map_addr;
        input [7:0] i;
        begin
            if (i < 8'd6)
                map_addr = i + 8'd6;      // 新目的 MAC ← 原源 MAC
            else if (i < 8'd12)
                map_addr = i - 8'd6;      // 新源 MAC   ← 原目的 MAC
            else
                map_addr = i;             // 其余原样
        end
    endfunction

    wire is_last = (byte_idx == (n_content - 8'd1));          // 帧内容最后一个字节
    wire [7:0] cur_byte = rd_data + (is_last ? 8'd1 : 8'd0);  // 实时变换（+1）

    // -------------------------------------------------------------------------
    // 发送状态机：每拍输出 1 个 nibble（字节 = 2 拍）
    // -------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state    <= S_IDLE;
            pre_cnt  <= 5'd0;
            n_content<= 8'd0;
            byte_idx <= 8'd0;
            phase    <= 1'b0;
            hi_nib   <= 4'd0;
            fcs_cnt  <= 3'd0;
            ipg_cnt  <= 5'd0;
            tx_nib   <= 4'd0;
            tx_ctl   <= 1'b0;
            tx_ce    <= 1'b0;
            busy     <= 1'b0;
            rd_addr  <= 8'd0;
            crc_init <= 1'b0;
            crc_en   <= 1'b0;
            crc_data <= 8'd0;
        end else begin
            crc_init <= 1'b0;
            crc_en   <= 1'b0;

            case (state)
                // -----------------------------------------------------------------
                S_IDLE: begin
                    tx_ce  <= 1'b0;
                    tx_ctl <= 1'b0;
                    tx_nib <= 4'd0;
                    busy   <= 1'b0;
                    if (start && (frame_len >= 16'd18)) begin   // 最短合法帧 18 字节
                        n_content<= frame_len[7:0] - 8'd4;
                        pre_cnt  <= 5'd0;
                        byte_idx <= 8'd0;
                        phase    <= 1'b0;
                        tx_ce    <= 1'b1;
                        tx_ctl   <= 1'b1;
                        tx_nib   <= 4'h5;                   // 第 1 个前导 nibble
                        rd_addr  <= map_addr(8'd0);         // 预取第 1 个内容字节
                        crc_init <= 1'b1;                   // CRC 从目的 MAC 开始算
                        busy     <= 1'b1;
                        state    <= S_PRE;
                    end
                end

                // -----------------------------------------------------------------
                // 前导码：15 个 0x5（7×0x55 + SFD 低 4 位），第 16 个是 SFD 高 4 位 0xD
                S_PRE: begin
                    tx_ce  <= 1'b1;
                    tx_ctl <= 1'b1;
                    if (pre_cnt == 5'd14) begin
                        tx_nib  <= 4'hD;
                        pre_cnt <= pre_cnt + 1'b1;
                        state   <= S_DATA;
                    end else begin
                        tx_nib  <= 4'h5;
                        pre_cnt <= pre_cnt + 1'b1;
                    end
                end

                // -----------------------------------------------------------------
                // 内容字节：phase0 发低 nibble（同时读缓冲、算 CRC、预取下一个地址）
                //           phase1 发高 nibble
                S_DATA: begin
                    tx_ce  <= 1'b1;
                    tx_ctl <= 1'b1;
                    if (!phase) begin
                        tx_nib   <= cur_byte[3:0];
                        hi_nib   <= cur_byte[7:4];
                        crc_en   <= 1'b1;
                        crc_data <= cur_byte;
                        rd_addr  <= map_addr(byte_idx + 8'd1);  // 预取下一个字节
                        phase    <= 1'b1;
                    end else begin
                        tx_nib <= hi_nib;
                        phase  <= 1'b0;
                        if (byte_idx == (n_content - 8'd1)) begin
                            fcs_cnt <= 3'd0;
                            state   <= S_FCS;
                        end else begin
                            byte_idx <= byte_idx + 1'b1;
                        end
                    end
                end

                // -----------------------------------------------------------------
                // FCS：~crc，低字节先发，每字节先低 nibble 后高 nibble
                S_FCS: begin
                    tx_ce  <= 1'b1;
                    tx_ctl <= 1'b1;
                    case (fcs_cnt)
                        3'd0: tx_nib <= ~crc_val[3:0];
                        3'd1: tx_nib <= ~crc_val[7:4];
                        3'd2: tx_nib <= ~crc_val[11:8];
                        3'd3: tx_nib <= ~crc_val[15:12];
                        3'd4: tx_nib <= ~crc_val[19:16];
                        3'd5: tx_nib <= ~crc_val[23:20];
                        3'd6: tx_nib <= ~crc_val[27:24];
                        3'd7: tx_nib <= ~crc_val[31:28];
                    endcase
                    if (fcs_cnt == 3'd7) begin
                        // 最后一个 FCS nibble 仍要带 tx_ctl=1 发出去，
                        // 下一拍进入 S_IPG 才拉低 tx_ctl
                        ipg_cnt <= 5'd0;
                        state   <= S_IPG;
                    end else begin
                        fcs_cnt <= fcs_cnt + 1'b1;
                    end
                end

                // -----------------------------------------------------------------
                // IPG：TX_CTL 保持低
                S_IPG: begin
                    tx_ce  <= 1'b1;
                    tx_ctl <= 1'b0;
                    tx_nib <= 4'd0;
                    if (ipg_cnt == IPG_CYCLES-1) begin
                        tx_ce <= 1'b0;
                        busy  <= 1'b0;
                        state <= S_IDLE;
                    end else begin
                        ipg_cnt <= ipg_cnt + 1'b1;
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
