// =============================================================================
// Module  : eth_tx
`timescale 1ns/1ps
// Function: 以太网帧发送（含"反射"变换 + 重算 FCS），phy_clk 单时钟域、字节流输出
//
//   一帧的发送顺序（字节流，交给 rgmii_tx 按速率串成 RGMII 上/下沿）：
//     7×0x55 + 0xD5 前导码/SFD  →  内容字节(frame_len-4 个)  →  4 字节 FCS
//   其中 4 字节 FCS = ~crc，**低字节先发**。
//
//   速率差异在这里消化：
//     1000M：每拍输出 1 个新字节（tx_phase 恒 0）
//     100M ：每 2 拍输出 1 个字节（tx_phase 0/1 让 rgmii_tx 上下沿重复发 nibble）
//
//   字节变换规则（读帧缓冲时实时变换，不另开缓存；i 为内容字节索引）：
//     输出 0..5    ← 缓冲 6..11   （新目的 MAC = 原源 MAC）
//     输出 6..11   ← 缓冲 0..5    （新源 MAC   = 原目的 MAC）
//     输出 i == frame_len-5 ← 缓冲同位置值 + 1（帧内容最后一个字节 +1）
//     其余位置原样
//
//   ★ 内容字节用"扁平 slot 序号"k 调度：
//       k=0..6 → 0x55；k=7 → 0xD5；k=8..8+n-1 → 内容；再往后 4 个 → FCS
//     这样前导码/内容/FCS 都在同一个计数器下推进，1G 与 100M 的差别只在
//     "每拍推进" 还是 "每 2 拍推进"。
//
//   IPG：发完拉低 tx_ctl，1G 保持 12 拍、100M 保持 24 拍（都等于 12 个字节时间）。
//   tx_ce 送给 rgmii_tx 的 ODDR 时钟使能，空闲时拉低让引脚不再翻转。
// =============================================================================
module eth_tx (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        speed_1g,
    input  wire        start,          // 单拍启动
    input  wire [15:0] frame_len,      // 含 4 字节 FCS（来自 eth_rx）
    input  wire [7:0]  rd_data,        // 帧缓冲读数据
    output reg  [7:0]  rd_addr,        // 帧缓冲读地址
    output reg  [7:0]  tx_byte,        // 当前要发的字节
    output reg         tx_phase,       // 100M：0=低 nibble，1=高 nibble
    output reg         tx_ctl,         // RGMII TX_CTL
    output reg         tx_ce,          // ODDR 时钟使能
    output reg         busy
);

    localparam ST_IDLE = 1'b0,
               ST_RUN  = 1'b1;

    // -------------------------------------------------------------------------
    // 帧缓冲地址映射（只换 MAC）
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

    // 单字节 CRC 推进（与 crc32_eth 内算法一致；用于提前算出 FCS 第 1 字节）
    function [31:0] crc_byte_step;
        input [31:0] c_in;
        input [7:0]  d;
        integer      i;
        reg   [31:0] c;
        begin
            c = c_in ^ {24'h000000, d};
            for (i = 0; i < 8; i = i + 1) begin
                if (c[0])
                    c = (c >> 1) ^ 32'hEDB88320;
                else
                    c = (c >> 1);
            end
            crc_byte_step = c;
        end
    endfunction

    // FCS 字节选择：~crc，低字节先发
    function [7:0] fcs_byte_sel;
        input [31:0] c;
        input [1:0]  i;
        begin
            case (i)
                2'd0:    fcs_byte_sel = ~c[7:0];
                2'd1:    fcs_byte_sel = ~c[15:8];
                2'd2:    fcs_byte_sel = ~c[23:16];
                default: fcs_byte_sel = ~c[31:24];
            endcase
        end
    endfunction

    // -------------------------------------------------------------------------
    // 状态寄存器
    // -------------------------------------------------------------------------
    reg        st;
    reg        in_ipg;
    reg [8:0]  k;             // 当前 slot 序号
    reg [8:0]  n_content;     // 内容字节数
    reg [8:0]  data_end;      // 内容结束 slot = 8 + n_content
    reg [8:0]  flat_end;      // 帧结束 slot     = data_end + 4
    reg [4:0]  ipg_cnt;

    reg         crc_init;
    wire [31:0] crc_val;

    // -------------------------------------------------------------------------
    // 下一拍要发的字节（组合计算）
    // -------------------------------------------------------------------------
    wire [8:0] nk        = k + 9'd1;
    wire [7:0] nk_idx    = nk[7:0] - 8'd8;              // 内容索引
    wire       nk_pre    = (nk < 9'd7);                 // 前导码 0x55
    wire       nk_sfd    = (nk == 9'd7);                // SFD 0xD5
    wire       nk_data   = (nk >= 9'd8) && (nk < data_end);
    wire       nk_fcs    = (nk >= data_end) && (nk < flat_end);
    wire [8:0] nk_fcs_i  = nk - data_end;

    wire       nk_is_last   = (nk_idx == (n_content[7:0] - 8'd1));
    wire [7:0] nk_data_byte = rd_data + (nk_is_last ? 8'd1 : 8'd0);

    // FCS 第 1 字节要在"最后一个内容字节刚发完"那一拍算，此时 crc_val 还没把
    // 最后一个内容字节打进去，所以这里提前算一拍（用当前正在发送的 tx_byte）
    wire [31:0] crc_for_fcs  = (k == (data_end - 9'd1)) ? crc_byte_step(crc_val, tx_byte)
                                                        : crc_val;
    wire [7:0]  nk_fcs_byte  = fcs_byte_sel(crc_for_fcs, nk_fcs_i[1:0]);

    wire [7:0]  nk_byte = nk_pre  ? 8'h55 :
                          nk_sfd  ? 8'hD5 :
                          nk_data ? nk_data_byte :
                                    nk_fcs_byte;

    // 1000M 每拍推进；100M 每 2 拍推进（tx_phase=1 的那拍结束当前字节）
    wire adv = speed_1g ? 1'b1 : (tx_phase == 1'b1);

    // 当前 slot 是否是内容字节（用于把"已发出的字节"计入 CRC）
    wire cur_is_data = (k >= 9'd8) && (k < data_end);

    // IPG 拍数：1G = 12 拍，100M = 24 拍（都等于 12 字节时间）
    wire [4:0] ipg_cycles = speed_1g ? 5'd12 : 5'd24;

    // -------------------------------------------------------------------------
    // CRC 使能做成组合信号（不是寄存器）：
    //   crc32_eth 在当拍末的时钟沿吃进 tx_byte，于是 1G（每拍 1 字节）与
    //   100M（每 2 拍 1 字节）两种节奏下，FCS 计算都恰好不漏最后一个内容字节。
    //   （如果 en/data 再打一拍，1G 下算 FCS 时会少算前一个内容字节）
    // -------------------------------------------------------------------------
    wire crc_en_w   = (st == ST_RUN) && (in_ipg == 1'b0) && adv && cur_is_data;
    wire [7:0] crc_data_w = tx_byte;

    crc32_eth u_crc (
        .clk     (clk),
        .rst_n   (rst_n),
        .init    (crc_init),
        .en      (crc_en_w),
        .data_in (crc_data_w),
        .crc     (crc_val)
    );

    // -------------------------------------------------------------------------
    // 主状态机
    // -------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st       <= ST_IDLE;
            in_ipg   <= 1'b0;
            k        <= 9'd0;
            n_content<= 9'd0;
            data_end <= 9'd0;
            flat_end <= 9'd0;
            ipg_cnt  <= 5'd0;
            rd_addr  <= 8'd0;
            tx_byte  <= 8'd0;
            tx_phase <= 1'b0;
            tx_ctl   <= 1'b0;
            tx_ce    <= 1'b0;
            busy     <= 1'b0;
            crc_init <= 1'b0;
        end else begin
            crc_init <= 1'b0;

            case (st)
                // -----------------------------------------------------------------
                ST_IDLE: begin
                    tx_ce    <= 1'b0;
                    tx_ctl   <= 1'b0;
                    tx_byte  <= 8'd0;
                    tx_phase <= 1'b0;
                    busy     <= 1'b0;
                    if (start && (frame_len >= 16'd18)) begin   // 最短合法帧 18 字节
                        n_content <= frame_len[15:0] - 16'd4;
                        data_end  <= frame_len[15:0] + 16'd4;
                        flat_end  <= frame_len[15:0] + 16'd8;
                        k         <= 9'd0;
                        in_ipg    <= 1'b0;
                        ipg_cnt   <= 5'd0;
                        tx_byte   <= 8'h55;                 // slot0 = 前导码第 1 字节
                        tx_phase  <= 1'b0;
                        tx_ctl    <= 1'b1;
                        tx_ce     <= 1'b1;
                        busy      <= 1'b1;
                        rd_addr   <= map_addr(8'd0);        // 预取第 1 个内容字节
                        crc_init  <= 1'b1;                  // CRC 从目的 MAC 开始算
                        st        <= ST_RUN;
                    end
                end

                // -----------------------------------------------------------------
                ST_RUN: begin
                    tx_ce <= 1'b1;
                    if (in_ipg) begin
                        // ---- 帧间间隔：TX_CTL 保持低 ----
                        tx_ctl   <= 1'b0;
                        tx_byte  <= 8'd0;
                        tx_phase <= 1'b0;
                        if (ipg_cnt == (ipg_cycles - 5'd1)) begin
                            ipg_cnt <= 5'd0;
                            tx_ce   <= 1'b0;
                            busy    <= 1'b0;
                            st      <= ST_IDLE;
                        end else begin
                            ipg_cnt <= ipg_cnt + 1'b1;
                        end
                    end else begin
                        tx_ctl <= 1'b1;
                        if (adv) begin
                            if (nk < flat_end) begin
                                tx_byte  <= nk_byte;
                                k        <= nk;
                                tx_phase <= 1'b0;
                                if (nk_data)
                                    rd_addr <= map_addr(nk_idx + 8'd1);  // 预取下一内容字节
                            end else begin
                                // 最后一个 FCS nibble 已送出 → 进入 IPG
                                // 同一拍就要拉低 tx_ctl，否则引脚上会多一个 ctl=1 的周期
                                in_ipg   <= 1'b1;
                                ipg_cnt  <= 5'd0;
                                tx_byte  <= 8'd0;
                                tx_phase <= 1'b0;
                                tx_ctl   <= 1'b0;
                            end
                        end else begin
                            tx_phase <= 1'b1;   // 100M：本字节的第二个（高 nibble）周期
                        end
                    end
                end

                default: st <= ST_IDLE;
            endcase
        end
    end

endmodule
