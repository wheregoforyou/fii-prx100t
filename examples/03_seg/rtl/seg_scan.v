// =============================================================================
// Module  : seg_scan
`timescale 1ns/1ps
// Function: 6 位七段数码管动态扫描显示
//
//   板卡 FII-PRX100T：6 位数码管，段线 PA~PG、位选 D0~D5、小数点 DP
//   段序：seg[0]=A, seg[1]=B, ..., seg[6]=G
//
//   动态扫描：每个时刻只点亮一位，靠视觉暂留形成"同时显示"效果
//   刷新率 = SCAN_HZ / 6，SCAN_HZ=1000 时整屏刷新 166Hz，无闪烁
//
//   极性由参数决定（不同板子可能不同，上板实测后再定）：
//     SEG_ACTIVE_LOW = 1  → 段输出 0 点亮（共阳数码管常见）
//     DIG_ACTIVE_LOW = 1  → 位选输出 0 选中
// =============================================================================
module seg_scan #(
    parameter integer CLK_HZ         = 50_000_000,
    parameter integer SCAN_HZ        = 1000,      // 每位刷新频率
    parameter         SEG_ACTIVE_LOW = 1,         // 段低有效
    parameter         DIG_ACTIVE_LOW = 0          // 位选高有效
)(
    input  wire        clk,
    input  wire        rst_n,
    input  wire [23:0] value,        // 6 位十六进制显示值（每 4 bit 一位）
    input  wire        dp_en,        // 小数点使能（显示在最右位）
    output reg  [6:0]  seg,          // A..G
    output reg  [5:0]  dig_sel,      // D0..D5（D0 = 最右位）
    output reg         dp
);

    localparam integer TICK = CLK_HZ / SCAN_HZ;

    // -------------------------------------------------------------------------
    // 扫描计数：每 TICK 个时钟换一位
    // -------------------------------------------------------------------------
    reg [31:0] tick_cnt;
    reg [2:0]  dig_idx;              // 0..5

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tick_cnt <= 32'd0;
            dig_idx  <= 3'd0;
        end else if (tick_cnt == TICK - 1) begin
            tick_cnt <= 32'd0;
            dig_idx  <= (dig_idx == 3'd5) ? 3'd0 : (dig_idx + 3'd1);
        end else begin
            tick_cnt <= tick_cnt + 32'd1;
        end
    end

    // -------------------------------------------------------------------------
    // 当前位对应的 4 bit 数值
    // -------------------------------------------------------------------------
    reg [3:0] cur_nib;
    always @(*) begin
        case (dig_idx)
            3'd0:    cur_nib = value[3:0];
            3'd1:    cur_nib = value[7:4];
            3'd2:    cur_nib = value[11:8];
            3'd3:    cur_nib = value[15:12];
            3'd4:    cur_nib = value[19:16];
            default: cur_nib = value[23:20];
        endcase
    end

    // -------------------------------------------------------------------------
    // 十六进制 → 七段码（段序 {G,F,E,D,C,B,A}，1 = 该段点亮）
    // -------------------------------------------------------------------------
    reg [6:0] seg_raw;               // 逻辑值：1 = 亮
    always @(*) begin
        case (cur_nib)
            4'h0: seg_raw = 7'b0111111;   // ABCDEF
            4'h1: seg_raw = 7'b0000110;   // BC
            4'h2: seg_raw = 7'b1011011;   // ABDEG
            4'h3: seg_raw = 7'b1001111;   // ABCDG
            4'h4: seg_raw = 7'b1100110;   // BCFG
            4'h5: seg_raw = 7'b1101101;   // ACDFG
            4'h6: seg_raw = 7'b1111101;   // ACDEFG
            4'h7: seg_raw = 7'b0000111;   // ABC
            4'h8: seg_raw = 7'b1111111;   // ABCDEFG
            4'h9: seg_raw = 7'b1101111;   // ABCDFG
            4'hA: seg_raw = 7'b1110111;   // ABCEFG
            4'hB: seg_raw = 7'b1111100;   // CDEFG
            4'hC: seg_raw = 7'b0111001;   // ADEF
            4'hD: seg_raw = 7'b1011110;   // BCDEG
            4'hE: seg_raw = 7'b1111001;   // ADEFG
            default: seg_raw = 7'b1110001; // AEF
        endcase
    end

    // -------------------------------------------------------------------------
    // 位选 + 极性输出（段/位选同一时钟沿输出，保证扫描干净）
    // -------------------------------------------------------------------------
    reg [5:0] dig_raw;               // 逻辑值：1 = 选中该位
    always @(*) begin
        dig_raw = 6'b000000;
        dig_raw[dig_idx] = 1'b1;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            seg     <= SEG_ACTIVE_LOW ? 7'h7F : 7'h00;
            dig_sel <= DIG_ACTIVE_LOW ? 6'h3F : 6'h00;
            dp      <= SEG_ACTIVE_LOW;
        end else begin
            seg     <= SEG_ACTIVE_LOW ? ~seg_raw : seg_raw;
            dig_sel <= DIG_ACTIVE_LOW ? ~dig_raw : dig_raw;
            dp      <= SEG_ACTIVE_LOW ? ~(dp_en & (dig_idx == 3'd0))
                                      :  (dp_en & (dig_idx == 3'd0));
        end
    end

endmodule
