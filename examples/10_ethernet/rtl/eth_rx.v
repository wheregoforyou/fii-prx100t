// =============================================================================
// Module  : eth_rx
`timescale 1ns/1ps
// Function: 以太网帧接收 + CRC32 校验（全部在 clk_25m 单时钟域）
//
//   输入：rgmii_rx 送来的 nibble 流（rx_valid 有效时每拍 1 个 nibble，
//         每字节先低 4 位、后高 4 位）
//   处理：
//     1. 检测前导码：连续 7 个 0x55，再收到 SFD 0xD5 → 帧开始
//     2. 之后每个字节：写入 256×8 帧缓冲（简单双口 RAM，reg 数组），
//        同时喂给 crc32_eth（含收到的 4 字节 FCS）
//     3. rx_ctl 拉低 → 帧结束，输出 frame_len（含 4 字节 FCS）、
//        frame_done（单拍）、crc_ok（crc residue == 32'hDEBB20E3）、
//        oversize（长度 > 256，帧被丢弃）
//
//   帧缓冲的读口给 eth_tx：rd_addr/rd_data（异步读 reg 数组 → 分布式 RAM）
//   rx_en = 0 时丢弃接收（半双工：发送期间不接收新帧，避免覆盖缓冲）
// =============================================================================
module eth_rx (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        rx_en,        // 1: 正常接收；0: 丢弃（发送期间）
    input  wire [3:0]  rx_nib,       // 先低后高的 nibble
    input  wire        rx_ctl,       // RGMII RX_CTL（帧内为 1）
    input  wire        rx_valid,
    input  wire [7:0]  rd_addr,      // eth_tx 读帧缓冲地址
    output wire [7:0]  rd_data,      // eth_tx 读帧缓冲数据（组合读）
    output reg         frame_done,   // 单拍
    output reg  [15:0] frame_len,    // 含 4 字节 FCS
    output reg         crc_ok,
    output reg         oversize
);

    // -------------------------------------------------------------------------
    // 帧缓冲：256 × 8，写在本模块，读口暴露给 eth_tx（简单双口 RAM）
    // -------------------------------------------------------------------------
    reg [7:0] frame_buf [0:255];

    assign rd_data = frame_buf[rd_addr];

    // -------------------------------------------------------------------------
    // CRC32（以太网 FCS 多项式，反射算法）
    // -------------------------------------------------------------------------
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

    localparam [31:0] CRC_RESIDUE = 32'hDEBB20E3;   // 帧+FCS 再算一遍应得此常数
    localparam [1:0]  ST_IDLE = 2'd0,
                      ST_PRE  = 2'd1,
                      ST_FRAME= 2'd2,
                      ST_FIN  = 2'd3;

    reg [1:0]  state;
    reg        nib_ph;        // 0: 下一个是低 nibble；1: 下一个是高 nibble
    reg [3:0]  nib_lo;        // 已收到的低 nibble
    reg [3:0]  pre_cnt;       // 前导码字节计数 0..7（第 8 个是 SFD）
    reg [15:0] len;           // 已接收字节数（含 FCS）
    reg        ov;            // 本帧超长标志

    // 两个 nibble 拼成的完整字节（当前拍是高 nibble）
    wire [7:0] byte_now = {rx_nib, nib_lo};

    // 结束帧 / 中途丢弃时的公共清理
    // （Verilog 里没有便利的 task 内非阻塞赋值，这里用重复语句展开）

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= ST_IDLE;
            nib_ph     <= 1'b0;
            nib_lo     <= 4'd0;
            pre_cnt    <= 4'd0;
            len        <= 16'd0;
            ov         <= 1'b0;
            frame_done <= 1'b0;
            frame_len  <= 16'd0;
            crc_ok     <= 1'b0;
            oversize   <= 1'b0;
            crc_init   <= 1'b0;
            crc_en     <= 1'b0;
            crc_data   <= 8'd0;
        end else begin
            // 默认：单拍脉冲全部回 0
            frame_done <= 1'b0;
            crc_init   <= 1'b0;
            crc_en     <= 1'b0;

            if (state == ST_FIN) begin
                // 帧结束后再等 1 拍：最后一个字节的 CRC 已在上一拍打入 crc32_eth
                frame_len  <= len;
                crc_ok     <= (crc_val == CRC_RESIDUE) && (!ov);
                oversize   <= ov;
                frame_done <= 1'b1;
                state      <= ST_IDLE;
                nib_ph     <= 1'b0;
                pre_cnt    <= 4'd0;
                len        <= 16'd0;
                ov         <= 1'b0;
            end else if (!rx_en) begin
                // 半双工保护：发送期间丢弃接收
                state   <= ST_IDLE;
                nib_ph  <= 1'b0;
                pre_cnt <= 4'd0;
                len     <= 16'd0;
                ov      <= 1'b0;
            end else if (rx_valid) begin
                if (!rx_ctl) begin
                    // ---- RX_CTL 拉低 = 帧结束（或空中）----
                    if (state == ST_FRAME)
                        state <= ST_FIN;          // 下一拍给结果
                    else begin
                        state   <= ST_IDLE;
                        nib_ph  <= 1'b0;
                        pre_cnt <= 4'd0;
                        len     <= 16'd0;
                        ov      <= 1'b0;
                    end
                end else if (!nib_ph) begin
                    // ---- 一个字节的低 nibble ----
                    nib_lo <= rx_nib;
                    nib_ph <= 1'b1;
                    if (state == ST_IDLE) begin
                        // 前导码第一个字节开始
                        state   <= ST_PRE;
                        pre_cnt <= 4'd0;
                        len     <= 16'd0;
                        ov      <= 1'b0;
                    end
                end else begin
                    // ---- 一个字节的高 nibble，拼成完整字节 ----
                    nib_ph <= 1'b0;
                    case (state)
                        ST_PRE: begin
                            if (pre_cnt < 4'd7) begin
                                // 前 7 个字节必须是 0x55
                                if (byte_now == 8'h55)
                                    pre_cnt <= pre_cnt + 1'b1;
                                else
                                    state <= ST_IDLE;     // 前导码错，丢弃
                            end else begin
                                // 第 8 个字节必须是 SFD 0xD5
                                if (byte_now == 8'hD5) begin
                                    state    <= ST_FRAME;
                                    len      <= 16'd0;
                                    ov       <= 1'b0;
                                    crc_init <= 1'b1;     // 从目的 MAC 开始算 CRC
                                end else begin
                                    state <= ST_IDLE;
                                end
                            end
                        end

                        ST_FRAME: begin
                            // 写缓冲（最多 256 字节，超出置 oversize 并停止写入）
                            if (len < 16'd256)
                                frame_buf[len[7:0]] <= byte_now;
                            else
                                ov <= 1'b1;
                            // 边收边算 CRC（收到的 4 字节 FCS 也一起算）
                            crc_en   <= 1'b1;
                            crc_data <= byte_now;
                            len      <= len + 1'b1;
                        end

                        default: begin
                            state <= ST_IDLE;
                        end
                    endcase
                end
            end
        end
    end

endmodule
