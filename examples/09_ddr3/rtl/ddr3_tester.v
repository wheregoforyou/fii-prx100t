`timescale 1ns/1ps
// =============================================================================
// Module  : ddr3_tester
// Function: DDR3 读写测试引擎，作为 MIG 7 Series Native (app) 用户接口的 master
//
// 工作方式：
//   1) 命令 start_req：把 [start_addr, start_addr+start_len) 范围（单位：32 位字）
//      的每一个 128 位 app 字先全部写入（app_cmd=0），
//      再全部读回（app_cmd=1）逐字比较，统计错误个数与首个错误地址；
//   2) 命令 rd_req / wr_req：对单个 32 位字做一次读 / 写；
//   3) 命令 clr_req：清错误计数。
//
// 地址换算（MIG native app_addr 的单位是"存储器数据宽度"= 16 bit = 2 字节）：
//   app_addr = 32 位字地址 * 2，且一次 app 传输 = 128 bit = 4 个 32 位字，
//   所以 app_addr 每次步进 8（即 16 字节），低 2 位 32 位字地址只用于选 lane。
//
// 测试数据 = 地址异或常数（可按地址反算），写/读使用同一公式：
//   word_addr K 的数据 = K ^ 32'hA5C3_5A96
//
// 时序：clk = MIG ui_clk（本配置 100 MHz），rst 高有效（ui_clk_sync_rst）
// =============================================================================
module ddr3_tester #(
    parameter integer APP_ADDR_WIDTH = 28,
    parameter integer APP_DATA_WIDTH = 128,
    parameter integer APP_MASK_WIDTH = 16
)(
    input  wire clk,
    input  wire rst,

    // ---- 命令（clk 域单周期脉冲） --------------------------------------
    input  wire        start_req,
    input  wire [31:0] start_addr,   // 起始 32 位字地址
    input  wire [31:0] start_len,    // 长度（32 位字个数）
    input  wire        rd_req,
    input  wire [31:0] rd_addr,
    input  wire        wr_req,
    input  wire [31:0] wr_addr,
    input  wire [31:0] wr_data,
    input  wire        clr_req,

    // ---- 状态 / 结果 ----------------------------------------------------
    output reg         busy,
    output reg         last_pass,
    output reg  [31:0] err_cnt,
    output reg  [31:0] first_err_addr,
    output reg  [31:0] rd_word_out,
    output reg         op_done,      // 单周期完成脉冲

    // ---- MIG app 接口 ---------------------------------------------------
    output wire [APP_ADDR_WIDTH-1:0] app_addr,
    output wire [2:0]                app_cmd,
    output wire                      app_en,
    input  wire                      app_rdy,
    output wire [APP_DATA_WIDTH-1:0] app_wdf_data,
    output wire                      app_wdf_end,
    output wire [APP_MASK_WIDTH-1:0] app_wdf_mask,
    output wire                      app_wdf_wren,
    input  wire                      app_wdf_rdy,
    input  wire [APP_DATA_WIDTH-1:0] app_rd_data,
    input  wire                      app_rd_data_end,
    input  wire                      app_rd_data_valid
);

// ---------------------------------------------------------------------------
// 地址/数据公式
// ---------------------------------------------------------------------------
// 数据公式：32 位字地址 -> 数据
function [31:0] pat32;
    input [31:0] word_addr;
    begin
        pat32 = word_addr ^ 32'hA5C3_5A96;
    end
endfunction

localparam [31:0] PAT_XOR = 32'hA5C3_5A96;

// ---------------------------------------------------------------------------
// 状态机
// ---------------------------------------------------------------------------
localparam [2:0] S_IDLE       = 3'd0,
                 S_WR         = 3'd1,   // 顺序写测试数据
                 S_GAP        = 3'd2,   // 写完后等几拍再读
                 S_RD_ISSUE   = 3'd3,   // 发读命令
                 S_RD_DATA    = 3'd4,   // 等读数据并比较
                 S_SWR        = 3'd5,   // 单字写
                 S_SRD_ISSUE  = 3'd6,   // 单字读：发命令
                 S_SRD_DATA   = 3'd7;   // 单字读：收数据

reg [2:0]  state;
reg [APP_ADDR_WIDTH-1:0] cur_addr;      // 当前 app 地址
reg [APP_ADDR_WIDTH-1:0] start_app;     // 测试起始 app 地址
reg [APP_ADDR_WIDTH-1:0] end_app;       // 测试结束 app 地址（含）
reg [1:0]  lane;                        // 单字访问落在 128 位中的哪个 32 位 lane
reg [APP_DATA_WIDTH-1:0] swr_data;      // 单字写的数据（复制到 4 个 lane）
reg [APP_MASK_WIDTH-1:0] swr_mask;      // 单字写的字节掩码
reg        err_found;                   // 是否已记录首错地址
reg [4:0]  gap_cnt;

// ---- 地址换算（33 bit 防止溢出） ------------------------------------------
wire [32:0] start_addr33 = {1'b0, start_addr};
wire [32:0] len33        = {1'b0, start_len};
wire [32:0] last_word33  = start_addr33 + len33 - 33'd1;
wire [32:0] start_app33  = ({1'b0, start_addr} & 33'h0_FFFF_FFFC) << 1;
wire [32:0] end_app33    = {last_word33[32:2], 3'b000};
wire [APP_ADDR_WIDTH-1:0] start_app_c = start_app33[APP_ADDR_WIDTH-1:0];
wire [APP_ADDR_WIDTH-1:0] end_app_c   = end_app33[APP_ADDR_WIDTH-1:0];
wire start_range_bad = last_word33[32] | (end_app_c < start_app_c);

// ---- 当前 app 字对应的 32 位字地址（4 个 lane 的基地址） -------------------
wire [31:0] wa = {5'b0, cur_addr[APP_ADDR_WIDTH-1:1]};
wire [31:0] wa0 = wa;
wire [31:0] wa1 = wa + 32'd1;
wire [31:0] wa2 = wa + 32'd2;
wire [31:0] wa3 = wa + 32'd3;

wire [31:0] exp0 = pat32(wa0);
wire [31:0] exp1 = pat32(wa1);
wire [31:0] exp2 = pat32(wa2);
wire [31:0] exp3 = pat32(wa3);
wire [APP_DATA_WIDTH-1:0] test_wdata = {exp3, exp2, exp1, exp0};

// 读回比较
wire [3:0] lane_err = { (app_rd_data[127:96] !== exp3),
                        (app_rd_data[95:64]  !== exp2),
                        (app_rd_data[63:32]  !== exp1),
                        (app_rd_data[31:0]   !== exp0) };
wire [2:0] beat_errs  = {1'b0, lane_err[0]} + {1'b0, lane_err[1]} +
                        {1'b0, lane_err[2]} + {1'b0, lane_err[3]};
wire [1:0] first_lane = lane_err[0] ? 2'd0 :
                        lane_err[1] ? 2'd1 :
                        lane_err[2] ? 2'd2 : 2'd3;

// ---- 单字读的结果（按 lane 选 32 位） -------------------------------------
wire [31:0] rd_word_slice = app_rd_data[{lane, 5'b0} +: 32];

// ---------------------------------------------------------------------------
// app 接口输出（组合逻辑，由状态驱动）
// ---------------------------------------------------------------------------
wire wr_issue = (state == S_WR) || (state == S_SWR);
wire rd_issue = (state == S_RD_ISSUE) || (state == S_SRD_ISSUE);

// 写命令与写数据必须在同一拍被 MIG 同时接受（本设计未用写入 FIFO）。
// 只拉一次：两者都 ready 时才同时置起 app_en 和 app_wdf_wren，
// 否则数据会比命令多推一个，导致之后所有读写数据错位。
wire wr_fire = wr_issue && app_rdy && app_wdf_rdy;

assign app_addr     = cur_addr;
assign app_cmd      = rd_issue ? 3'b001 : 3'b000;
assign app_en       = wr_fire | rd_issue;
assign app_wdf_wren = wr_fire;
assign app_wdf_end  = wr_fire;    // 4:1 时一个 128 bit 数据就是一个完整突发
assign app_wdf_mask = (state == S_SWR) ? swr_mask : {APP_MASK_WIDTH{1'b0}};
assign app_wdf_data = (state == S_SWR) ? swr_data : test_wdata;

// ---------------------------------------------------------------------------
// 主状态机
// ---------------------------------------------------------------------------
always @(posedge clk) begin
    op_done <= 1'b0;

    if (rst) begin
        state          <= S_IDLE;
        busy           <= 1'b0;
        last_pass      <= 1'b0;
        err_cnt        <= 32'd0;
        first_err_addr <= 32'd0;
        rd_word_out    <= 32'd0;
        cur_addr       <= {APP_ADDR_WIDTH{1'b0}};
        start_app      <= {APP_ADDR_WIDTH{1'b0}};
        end_app        <= {APP_ADDR_WIDTH{1'b0}};
        lane           <= 2'd0;
        swr_data       <= {APP_DATA_WIDTH{1'b0}};
        swr_mask       <= {APP_MASK_WIDTH{1'b1}};
        err_found      <= 1'b0;
        gap_cnt        <= 5'd0;
    end else begin
        case (state)
        // ------------------------------------------------------------------
        S_IDLE: begin
            busy <= 1'b0;
            if (clr_req) begin
                err_cnt        <= 32'd0;
                first_err_addr <= 32'd0;
                err_found      <= 1'b0;
                last_pass      <= 1'b0;
                op_done        <= 1'b1;
            end else if (start_req) begin
                err_cnt        <= 32'd0;
                first_err_addr <= 32'd0;
                err_found      <= 1'b0;
                last_pass      <= 1'b0;
                if (start_len == 32'd0) begin
                    // 空范围：直接算通过
                    last_pass <= 1'b1;
                    op_done   <= 1'b1;
                end else if (start_range_bad) begin
                    // 超范围/回绕：算失败（错误数保持 0，由 last_pass 指示）
                    last_pass <= 1'b0;
                    op_done   <= 1'b1;
                end else begin
                    start_app <= start_app_c;
                    end_app   <= end_app_c;
                    cur_addr  <= start_app_c;
                    busy      <= 1'b1;
                    state     <= S_WR;
                end
            end else if (rd_req) begin
                cur_addr <= ({1'b0, rd_addr} & 33'h0_FFFF_FFFC) << 1;
                lane     <= rd_addr[1:0];
                busy     <= 1'b1;
                state    <= S_SRD_ISSUE;
            end else if (wr_req) begin
                cur_addr <= ({1'b0, wr_addr} & 33'h0_FFFF_FFFC) << 1;
                lane     <= wr_addr[1:0];
                swr_data <= {4{wr_data}};
                swr_mask <= ~(16'h000F << {wr_addr[1:0], 2'b00});
                busy     <= 1'b1;
                state    <= S_SWR;
            end
        end

        // ------------------------------------------------------------------
        S_WR: begin
            if (app_rdy && app_wdf_rdy) begin
                if (cur_addr == end_app) begin
                    gap_cnt <= 5'd0;
                    state   <= S_GAP;
                end else begin
                    cur_addr <= cur_addr + 8;
                end
            end
        end

        // ------------------------------------------------------------------
        S_GAP: begin
            // 写命令全部被接收后，再等 32 拍，然后开始读回
            if (gap_cnt == 5'd31) begin
                cur_addr <= start_app;
                state    <= S_RD_ISSUE;
            end else begin
                gap_cnt <= gap_cnt + 1'b1;
            end
        end

        // ------------------------------------------------------------------
        S_RD_ISSUE: begin
            if (app_rdy) begin
                state <= S_RD_DATA;
            end
        end

        // ------------------------------------------------------------------
        S_RD_DATA: begin
            if (app_rd_data_valid) begin
                if (beat_errs != 3'd0) begin
                    err_cnt <= err_cnt + {29'd0, beat_errs};
                    if (!err_found) begin
                        err_found      <= 1'b1;
                        first_err_addr <= wa + {30'd0, first_lane};
                    end
                end

                if (cur_addr == end_app) begin
                    busy      <= 1'b0;
                    last_pass <= ((err_cnt == 32'd0) && (beat_errs == 3'd0));
                    op_done   <= 1'b1;
                    state     <= S_IDLE;
                end else begin
                    cur_addr <= cur_addr + 8;
                    state    <= S_RD_ISSUE;
                end
            end
        end

        // ------------------------------------------------------------------
        S_SWR: begin
            if (app_rdy && app_wdf_rdy) begin
                busy     <= 1'b0;
                op_done  <= 1'b1;
                state    <= S_IDLE;
            end
        end

        // ------------------------------------------------------------------
        S_SRD_ISSUE: begin
            if (app_rdy) begin
                state <= S_SRD_DATA;
            end
        end

        // ------------------------------------------------------------------
        S_SRD_DATA: begin
            if (app_rd_data_valid) begin
                rd_word_out <= rd_word_slice;
                busy        <= 1'b0;
                op_done     <= 1'b1;
                state       <= S_IDLE;
            end
        end

        // ------------------------------------------------------------------
        default: state <= S_IDLE;
        endcase
    end
end

// 未使用的输入，避免综合告警
wire unused_ok = app_rd_data_end;

endmodule
