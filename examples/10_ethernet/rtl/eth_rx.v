// =============================================================================
// Module  : eth_rx
`timescale 1ns/1ps
// Function: 以太网帧接收 + CRC32 校验（phy_clk 单时钟域，字节流输入）
//
//   输入：rgmii_rx 已把 RGMII 上/下沿拼好的字节流
//         rx_valid=1 时本拍 rx_byte 有效（1 拍 1 字节，与速率无关）
//         rx_ctl=1 表示帧内数据；rx_ctl=0 表示帧结束标记
//   处理：
//     1. 检测前导码：连续 7 个 0x55，再收到 SFD 0xD5 → 帧开始
//     2. 之后每个字节：写入 256×8 帧缓冲（reg 数组 → 分布式 RAM），
//        同时喂给 crc32_eth（含收到的 4 字节 FCS）
//     3. rx_ctl 拉低 → 帧结束，输出 frame_len（含 4 字节 FCS）、
//        frame_done（单拍）、crc_ok（residue == 32'hDEBB20E3）、
//        oversize（长度 > 256，帧被丢弃）
//
//   ★ 1000M 与 100M 的区别已经在 rgmii_rx 里消化掉了，本模块不用关心速率
//     （也不接 speed 信号），两种速率下都是"valid 来了处理 1 字节"。
// =============================================================================
module eth_rx (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        rx_en,        // 1: 正常接收；0: 丢弃（发送期间）
    input  wire [7:0]  rx_byte,
    input  wire        rx_ctl,       // 1 = 帧内数据，0 = 帧结束标记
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
    reg [3:0]  pre_cnt;       // 已收到的 0x55 前导字节数（1..7）
    reg [15:0] len;           // 已接收字节数（含 FCS）
    reg        ov;            // 本帧超长标志

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= ST_IDLE;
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
                pre_cnt    <= 4'd0;
                len        <= 16'd0;
                ov         <= 1'b0;
            end else if (!rx_en) begin
                // 半双工保护：发送期间丢弃接收
                state   <= ST_IDLE;
                pre_cnt <= 4'd0;
                len     <= 16'd0;
                ov      <= 1'b0;
            end else if (rx_valid) begin
                if (!rx_ctl) begin
                    // ---- 帧结束标记 ----
                    if (state == ST_FRAME)
                        state <= ST_FIN;          // 下一拍给结果
                    else begin
                        state   <= ST_IDLE;
                        pre_cnt <= 4'd0;
                        len     <= 16'd0;
                        ov      <= 1'b0;
                    end
                end else begin
                    case (state)
                        // -------------------- 等前导码第 1 个 0x55 --------------------
                        ST_IDLE: begin
                            if (rx_byte == 8'h55) begin
                                state   <= ST_PRE;
                                pre_cnt <= 4'd1;
                                len     <= 16'd0;
                                ov      <= 1'b0;
                            end
                        end

                        // -------------------- 前导码 + SFD --------------------
                        ST_PRE: begin
                            if (pre_cnt < 4'd7) begin
                                if (rx_byte == 8'h55)
                                    pre_cnt <= pre_cnt + 1'b1;
                                else
                                    state <= ST_IDLE;   // 前导码错，丢弃
                            end else begin
                                if (rx_byte == 8'hD5) begin
                                    state    <= ST_FRAME;
                                    len      <= 16'd0;
                                    ov       <= 1'b0;
                                    crc_init <= 1'b1;   // 从目的 MAC 开始算 CRC
                                end else begin
                                    state <= ST_IDLE;
                                end
                            end
                        end

                        // -------------------- 帧内容 --------------------
                        ST_FRAME: begin
                            if (len < 16'd256)
                                frame_buf[len[7:0]] <= rx_byte;
                            else
                                ov <= 1'b1;
                            crc_en   <= 1'b1;
                            crc_data <= rx_byte;
                            len      <= len + 1'b1;
                        end

                        default: state <= ST_IDLE;
                    endcase
                end
            end
        end
    end

endmodule
