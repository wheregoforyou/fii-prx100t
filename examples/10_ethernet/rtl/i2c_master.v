// =============================================================================
// Module  : i2c_master
`timescale 1ns/1ps
// Function: I2C 主机（标准 100kHz 模式），面向 AT24C02N EEPROM
//
// 支持两种操作（一次 start 完成一个完整事务）：
//   rw = 0 字节写： START → {DEV,0} + ACK → WORD_ADDR + ACK → DATA + ACK → STOP
//   rw = 1 随机读： START → {DEV,0} + ACK → WORD_ADDR + ACK
//                       → 重复 START → {DEV,1} + ACK → 读 1 字节 → 主机 NACK → STOP
//
// 时序：CLK_DIV = SCL 半周期包含的 clk 个数
//   100kHz @125MHz 控制域：CLK_DIV = 625 → SCL 周期 = 2×625×8ns = 10us
//   （仿真时 TB 会把 CLK_DIV 调小以加快速度，协议时序与真板一致）
//
// 引脚处理：
//   SCL 由主机推挽驱动（AT24C02 不做时钟拉伸，可安全推挽）
//   SDA 开漏：sda_low = 1 时拉低，= 0 时释放（外部上拉为高）；
//       写数据/START/STOP/ACK 时驱动，读数据时释放
// =============================================================================
module i2c_master #(
    parameter integer CLK_DIV = 625
)(
    input  wire       clk,
    input  wire       rst_n,
    input  wire       start,        // 单拍启动（busy=0、done 之后才能再启动）
    input  wire       rw,           // 0 = 字节写, 1 = 随机读
    input  wire [6:0] dev_addr,     // 7bit 器件地址（AT24C02 = 7'h50）
    input  wire [7:0] word_addr,    // EEPROM 字地址
    input  wire [7:0] wdata,        // 写数据
    output reg  [7:0] rdata,        // 读数据（读操作结束时有效）
    output reg        busy,
    output reg        done,         // 单拍，事务结束
    output reg        ack_err,      // 从机 NACK（地址/数据没被应答）
    output reg        scl,
    output reg        sda_low,      // 1 = 拉低 SDA
    input  wire       sda_in        // SDA 实际电平
);

    // -------------------------------------------------------------------------
    // 状态机
    // -------------------------------------------------------------------------
    localparam [4:0] S_IDLE    = 5'd0,
                     S_START1  = 5'd1,    // SCL=1 SDA=1
                     S_START2  = 5'd2,    // SCL=1 SDA=0  (START)
                     S_START3  = 5'd3,    // SCL=0
                     S_SEND_LO = 5'd4,    // SCL=0 放数据位
                     S_SEND_HI = 5'd5,    // SCL=1
                     S_ACK_LO  = 5'd6,    // SCL=0 释放 SDA
                     S_ACK_HI  = 5'd7,    // SCL=1 采样 ACK
                     S_RST1    = 5'd8,    // 重复 START：SCL=0 SDA=1
                     S_RST2    = 5'd9,    // SCL=1 SDA=1
                     S_RST3    = 5'd10,   // SCL=1 SDA=0  (repeated START)
                     S_RST4    = 5'd11,   // SCL=0
                     S_RCV_LO  = 5'd12,   // SCL=0 主机释放 SDA
                     S_RCV_HI  = 5'd13,   // SCL=1 采样从机数据
                     S_NACK_LO = 5'd14,   // SCL=0 主机发 NACK（释放 SDA）
                     S_NACK_HI = 5'd15,   // SCL=1
                     S_STOP1   = 5'd16,   // SCL=0 SDA=0
                     S_STOP2   = 5'd17,   // SCL=1 SDA=0
                     S_STOP3   = 5'd18;   // SCL=1 SDA=1  (STOP)

    // 事务阶段
    localparam [2:0] P_DEVW  = 3'd0,   // 发 {DEV,0}
                     P_WORD  = 3'd1,   // 发字地址
                     P_DATAW = 3'd2,   // 发写数据
                     P_DEVR  = 3'd3,   // 发 {DEV,1}
                     P_RECV  = 3'd4;   // 收读数据

    reg [4:0]  st;
    reg [15:0] cnt;
    reg [3:0]  bit_cnt;
    reg [7:0]  sh;
    reg [2:0]  phase;
    reg        rw_r;

    wire tick = (cnt == 16'd0);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st      <= S_IDLE;
            cnt     <= 16'd0;
            bit_cnt <= 4'd0;
            sh      <= 8'd0;
            phase   <= P_DEVW;
            rw_r    <= 1'b0;
            scl     <= 1'b1;
            sda_low <= 1'b0;
            busy    <= 1'b0;
            done    <= 1'b0;
            ack_err <= 1'b0;
            rdata   <= 8'd0;
        end else begin
            done <= 1'b0;

            case (st)
                // -----------------------------------------------------------------
                S_IDLE: begin
                    scl     <= 1'b1;
                    sda_low <= 1'b0;
                    busy    <= 1'b0;
                    if (start) begin
                        rw_r    <= rw;
                        phase   <= P_DEVW;
                        bit_cnt <= 4'd0;
                        ack_err <= 1'b0;
                        busy    <= 1'b1;
                        cnt     <= CLK_DIV - 1;
                        st      <= S_START1;
                    end
                end

                // ---------------- START 条件 ----------------
                S_START1: begin
                    scl <= 1'b1; sda_low <= 1'b0;      // 总线空闲（SDA 上拉为高）
                    if (tick) begin cnt <= CLK_DIV - 1; st <= S_START2; end
                    else       cnt <= cnt - 1'b1;
                end
                S_START2: begin
                    scl <= 1'b1; sda_low <= 1'b1;      // SDA 在 SCL 高时下降 = START
                    if (tick) begin cnt <= CLK_DIV - 1; st <= S_START3; end
                    else       cnt <= cnt - 1'b1;
                end
                S_START3: begin
                    scl <= 1'b0; sda_low <= 1'b1;
                    if (tick) begin
                        sh      <= {dev_addr, 1'b0};
                        bit_cnt <= 4'd0;
                        phase   <= P_DEVW;
                        cnt     <= CLK_DIV - 1;
                        st      <= S_SEND_LO;
                    end else cnt <= cnt - 1'b1;
                end

                // ---------------- 发 1 字节（8 bit + 从机 ACK）----------------
                S_SEND_LO: begin
                    scl     <= 1'b0;
                    sda_low <= ~sh[7];                 // MSB 先发
                    if (tick) begin cnt <= CLK_DIV - 1; st <= S_SEND_HI; end
                    else       cnt <= cnt - 1'b1;
                end
                S_SEND_HI: begin
                    scl <= 1'b1;
                    if (tick) begin
                        if (bit_cnt == 4'd7) begin
                            cnt <= CLK_DIV - 1;
                            st  <= S_ACK_LO;
                        end else begin
                            bit_cnt <= bit_cnt + 1'b1;
                            sh      <= {sh[6:0], 1'b0};
                            cnt     <= CLK_DIV - 1;
                            st      <= S_SEND_LO;
                        end
                    end else cnt <= cnt - 1'b1;
                end

                // ---------------- 读从机 ACK ----------------
                S_ACK_LO: begin
                    scl <= 1'b0; sda_low <= 1'b0;      // 释放 SDA 给从机应答
                    if (tick) begin cnt <= CLK_DIV - 1; st <= S_ACK_HI; end
                    else       cnt <= cnt - 1'b1;
                end
                S_ACK_HI: begin
                    scl <= 1'b1; sda_low <= 1'b0;
                    if (tick) begin
                        bit_cnt <= 4'd0;
                        cnt     <= CLK_DIV - 1;
                        if (sda_in) begin              // NACK
                            ack_err <= 1'b1;
                            st      <= S_STOP1;
                        end else begin
                            case (phase)
                                P_DEVW: begin
                                    sh      <= word_addr;
                                    phase   <= P_WORD;
                                    st      <= S_SEND_LO;
                                end
                                P_WORD: begin
                                    if (!rw_r) begin
                                        sh    <= wdata;
                                        phase <= P_DATAW;
                                        st    <= S_SEND_LO;
                                    end else begin
                                        st <= S_RST1;      // 随机读：重复 START
                                    end
                                end
                                P_DATAW: begin
                                    st <= S_STOP1;
                                end
                                P_DEVR: begin
                                    bit_cnt <= 4'd0;
                                    phase   <= P_RECV;
                                    st      <= S_RCV_LO;
                                end
                                default: st <= S_STOP1;
                            endcase
                        end
                    end else cnt <= cnt - 1'b1;
                end

                // ---------------- 重复 START ----------------
                S_RST1: begin
                    scl <= 1'b0; sda_low <= 1'b0;
                    if (tick) begin cnt <= CLK_DIV - 1; st <= S_RST2; end
                    else       cnt <= cnt - 1'b1;
                end
                S_RST2: begin
                    scl <= 1'b1; sda_low <= 1'b0;
                    if (tick) begin cnt <= CLK_DIV - 1; st <= S_RST3; end
                    else       cnt <= cnt - 1'b1;
                end
                S_RST3: begin
                    scl <= 1'b1; sda_low <= 1'b1;      // = 重复 START
                    if (tick) begin cnt <= CLK_DIV - 1; st <= S_RST4; end
                    else       cnt <= cnt - 1'b1;
                end
                S_RST4: begin
                    scl <= 1'b0; sda_low <= 1'b1;
                    if (tick) begin
                        sh      <= {dev_addr, 1'b1};
                        bit_cnt <= 4'd0;
                        phase   <= P_DEVR;
                        cnt     <= CLK_DIV - 1;
                        st      <= S_SEND_LO;
                    end else cnt <= cnt - 1'b1;
                end

                // ---------------- 收 1 字节 ----------------
                S_RCV_LO: begin
                    scl <= 1'b0; sda_low <= 1'b0;      // 主机释放 SDA
                    if (tick) begin cnt <= CLK_DIV - 1; st <= S_RCV_HI; end
                    else       cnt <= cnt - 1'b1;
                end
                S_RCV_HI: begin
                    scl <= 1'b1; sda_low <= 1'b0;
                    if (tick) begin
                        sh <= {sh[6:0], sda_in};
                        if (bit_cnt == 4'd7) begin
                            cnt <= CLK_DIV - 1;
                            st  <= S_NACK_LO;
                        end else begin
                            bit_cnt <= bit_cnt + 1'b1;
                            cnt     <= CLK_DIV - 1;
                            st      <= S_RCV_LO;
                        end
                    end else cnt <= cnt - 1'b1;
                end

                // ---------------- 主机 NACK ----------------
                S_NACK_LO: begin
                    scl <= 1'b0; sda_low <= 1'b0;      // SDA 保持高 = NACK
                    if (tick) begin cnt <= CLK_DIV - 1; st <= S_NACK_HI; end
                    else       cnt <= cnt - 1'b1;
                end
                S_NACK_HI: begin
                    scl <= 1'b1; sda_low <= 1'b0;
                    if (tick) begin cnt <= CLK_DIV - 1; st <= S_STOP1; end
                    else       cnt <= cnt - 1'b1;
                end

                // ---------------- STOP 条件 ----------------
                S_STOP1: begin
                    scl <= 1'b0; sda_low <= 1'b1;      // SCL 低时拉低 SDA
                    if (tick) begin cnt <= CLK_DIV - 1; st <= S_STOP2; end
                    else       cnt <= cnt - 1'b1;
                end
                S_STOP2: begin
                    scl <= 1'b1; sda_low <= 1'b1;      // 先抬 SCL
                    if (tick) begin cnt <= CLK_DIV - 1; st <= S_STOP3; end
                    else       cnt <= cnt - 1'b1;
                end
                S_STOP3: begin
                    scl <= 1'b1; sda_low <= 1'b0;      // 再放 SDA = STOP
                    if (tick) begin
                        rdata <= sh;
                        done  <= 1'b1;
                        busy  <= 1'b0;
                        st    <= S_IDLE;
                        cnt   <= 16'd0;
                    end else cnt <= cnt - 1'b1;
                end

                default: st <= S_IDLE;
            endcase
        end
    end

endmodule
