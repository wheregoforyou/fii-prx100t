// =============================================================================
// Module  : mdio_master
`timescale 1ns/1ps
// Function: SMI（MDC/MDIO）主机，读写 PHY 寄存器（IEEE 802.3 Clause 22）
//
// 64 位命令帧（MSB 先出）：
//   63..32  preamble 全 1
//   31..30  ST  = 01
//   29..28  OP  = 10(读) / 01(写)
//   27..23  PHYAD
//   22..18  REGAD
//   17..16  TA  = 10(写) / 释放(读)
//   15..0   DATA
//
// 时序：启动时立即驱动 bit63；每个 MDC 下降沿换下一位；上升沿采样
// =============================================================================
module mdio_master #(
    parameter integer DIV = 8          // MDC = clk / (2*DIV)，25MHz/16 ≈ 1.56 MHz
)(
    input  wire        clk,
    input  wire        rst_n,
    input  wire        start,          // 单拍启动
    input  wire        op,             // 0 = 读, 1 = 写
    input  wire [4:0]  phyad,
    input  wire [4:0]  regad,
    input  wire [15:0] wdata,
    output reg  [15:0] rdata,
    output reg         busy,
    output reg         done,           // 单拍完成
    output reg         mdc,
    output wire        mdio_oe,        // 1 = 主机驱动
    output reg         mdio_out,
    input  wire        mdio_in
);

    localparam S_IDLE = 2'd0;
    localparam S_RUN  = 2'd1;
    localparam S_END  = 2'd2;

    reg [1:0]  state;
    reg [7:0]  div_cnt;      // ★ 位宽要能装下 2*DIV-1（MDIO_DIV=25 → 49）
    reg [6:0]  bit_idx;                // 0..63，0 = 帧头 bit63
    reg [63:0] sh;                     // 移位寄存器
    reg [15:0] sh_in;

    wire mdc_rise = (div_cnt == (DIV - 1));
    wire mdc_fall = (div_cnt == (2*DIV - 1));

    // 前 46 位（前导/ST/OP/PHYAD/REGAD）主机驱动；写操作再多驱动 TA+DATA
    assign mdio_oe = (state == S_RUN) && (bit_idx < 7'd46 || (op == 1'b1 && bit_idx < 7'd64));

    // 组合构造 64 位命令帧
    reg [63:0] frame;
    always @(*) begin
        frame[63:32] = 32'hFFFFFFFF;
        frame[31]    = 1'b0;               // ST
        frame[30]    = 1'b1;
        frame[29]    = ~op;                // OP: 读=10, 写=01
        frame[28]    =  op;
        frame[27:23] = phyad;
        frame[22:18] = regad;
        frame[17]    = op ? 1'b1 : 1'b0;   // TA
        frame[16]    = 1'b0;
        frame[15:0]  = wdata;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state    <= S_IDLE;
            div_cnt  <= 8'd0;
            mdc      <= 1'b0;
            bit_idx  <= 7'd0;
            mdio_out <= 1'b1;
            sh       <= 64'd0;
            sh_in    <= 16'd0;
            rdata    <= 16'd0;
            busy     <= 1'b0;
            done     <= 1'b0;
        end else begin
            done <= 1'b0;

            // MDC 分频：div_cnt 0..2DIV-1，后半周期 mdc=1
            if (div_cnt == (2*DIV - 1))
                div_cnt <= 8'd0;
            else
                div_cnt <= div_cnt + 1'b1;
            mdc <= (div_cnt >= DIV);

            case (state)
                S_IDLE: begin
                    div_cnt  <= 8'd0;
                    mdc      <= 1'b0;
                    if (start) begin
                        sh       <= frame;
                        mdio_out <= frame[63];      // 启动即驱动 bit63
                        bit_idx  <= 7'd0;
                        busy     <= 1'b1;
                        state    <= S_RUN;
                    end
                end

                S_RUN: begin
                    // 下降沿：换成下一位
                    if (mdc_fall) begin
                        if (bit_idx == 7'd63) begin
                            state <= S_END;
                        end else begin
                            bit_idx  <= bit_idx + 1'b1;
                            mdio_out <= sh[62];
                            sh       <= {sh[62:0], 1'b0};
                        end
                    end
                    // 上升沿：读操作采样数据位（bit_idx 48..63）
                    if (mdc_rise && op == 1'b0 && bit_idx >= 7'd48)
                        sh_in <= {sh_in[14:0], mdio_in};
                end

                S_END: begin
                    busy  <= 1'b0;
                    done  <= 1'b1;
                    rdata <= sh_in;
                    mdc   <= 1'b0;
                    state <= S_IDLE;
                end
            endcase
        end
    end

endmodule
