module itch50_decoder (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        cfg_clear_stats,

    // Watchlist of four 8-byte ASCII ticker symbols (right-padded with spaces)
    input  logic [63:0] cfg_sym0,
    input  logic [63:0] cfg_sym1,
    input  logic [63:0] cfg_sym2,
    input  logic [63:0] cfg_sym3,

    // Message-aligned 64-bit input from deframer
    input  logic [63:0] s_msg_tdata,
    input  logic        s_msg_valid,
    output logic        s_msg_ready,
    input  logic        s_msg_first,
    input  logic        s_msg_last,
    input  logic [3:0]  s_msg_bytes,
    input  logic [15:0] s_msg_total_len,

    // Decoded order-book command output
    output logic        m_dec_valid,
    input  logic        m_dec_ready,
    output logic [2:0]  m_dec_op,
    output logic [1:0]  m_dec_sym_idx,
    output logic        m_dec_is_buy,
    output logic [63:0] m_dec_ref_a,
    output logic [63:0] m_dec_ref_b,
    output logic [31:0] m_dec_shares,
    output logic [31:0] m_dec_price,
    output logic [47:0] m_dec_timestamp,

    // Telemetry
    output logic [31:0] stat_decoded,
    output logic [31:0] stat_ignored
);

    localparam logic [2:0] OP_ADD     = 3'd1;
    localparam logic [2:0] OP_EXEC    = 3'd2;
    localparam logic [2:0] OP_CANCEL  = 3'd3;
    localparam logic [2:0] OP_DELETE  = 3'd4;
    localparam logic [2:0] OP_REPLACE = 3'd5;

    localparam logic [7:0] ITCH_ADD     = 8'h41; // 'A' (36 bytes)
    localparam logic [7:0] ITCH_EXEC    = 8'h45; // 'E' (31 bytes)
    localparam logic [7:0] ITCH_CANCEL  = 8'h58; // 'X' (23 bytes)
    localparam logic [7:0] ITCH_DELETE  = 8'h44; // 'D' (19 bytes)
    localparam logic [7:0] ITCH_REPLACE = 8'h55; // 'U' (35 bytes)

    logic [2:0]  beat_idx;
    logic [7:0]  msg_type_q;
    logic [47:0] ts_q;
    logic [63:0] ref_a_q;
    logic [63:0] ref_b_q;
    logic [31:0] shares_q;
    logic [31:0] price_q;
    logic        is_buy_q;
    logic        side_valid_q;
    logic        sym_match_q;
    logic [1:0]  sym_idx_q;
    logic        len_ok_q;

    logic        sym_hit_now;
    logic [1:0]  sym_idx_now;
    logic        in_accept;

    // Stall upstream only when holding an unconsumed decoded command
    assign s_msg_ready = !m_dec_valid || m_dec_ready;
    assign in_accept   = s_msg_valid && s_msg_ready;

    // Match 8-byte ASCII symbol against the 4 configured slots
    always_comb begin
        sym_hit_now = 1'b0;
        sym_idx_now = 2'd0;
        if (s_msg_tdata == cfg_sym0) begin
            sym_hit_now = 1'b1;
            sym_idx_now = 2'd0;
        end else if (s_msg_tdata == cfg_sym1) begin
            sym_hit_now = 1'b1;
            sym_idx_now = 2'd1;
        end else if (s_msg_tdata == cfg_sym2) begin
            sym_hit_now = 1'b1;
            sym_idx_now = 2'd2;
        end else if (s_msg_tdata == cfg_sym3) begin
            sym_hit_now = 1'b1;
            sym_idx_now = 2'd3;
        end
    end

    logic unused_bytes;
    assign unused_bytes = &{1'b0, s_msg_bytes};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            beat_idx        <= 3'd0;
            msg_type_q      <= 8'd0;
            ts_q            <= 48'd0;
            ref_a_q         <= 64'd0;
            ref_b_q         <= 64'd0;
            shares_q        <= 32'd0;
            price_q         <= 32'd0;
            is_buy_q        <= 1'b0;
            side_valid_q    <= 1'b0;
            sym_match_q     <= 1'b0;
            sym_idx_q       <= 2'd0;
            len_ok_q        <= 1'b0;
            m_dec_valid     <= 1'b0;
            m_dec_op        <= 3'd0;
            m_dec_sym_idx   <= 2'd0;
            m_dec_is_buy    <= 1'b0;
            m_dec_ref_a     <= 64'd0;
            m_dec_ref_b     <= 64'd0;
            m_dec_shares    <= 32'd0;
            m_dec_price     <= 32'd0;
            m_dec_timestamp <= 48'd0;
            stat_decoded    <= 32'd0;
            stat_ignored    <= 32'd0;
        end else begin
            if (cfg_clear_stats) begin
                stat_decoded <= 32'd0;
                stat_ignored <= 32'd0;
            end

            if (m_dec_valid && m_dec_ready) begin
                m_dec_valid <= 1'b0;
            end

            if (in_accept) begin
                if (s_msg_first) begin
                    msg_type_q   <= s_msg_tdata[63:56];
                    ts_q[47:24]  <= s_msg_tdata[23:0];
                    sym_match_q  <= 1'b0;
                    side_valid_q <= 1'b0;
                    len_ok_q     <= ((s_msg_tdata[63:56] == ITCH_ADD     && s_msg_total_len == 16'd36) ||
                                     (s_msg_tdata[63:56] == ITCH_EXEC    && s_msg_total_len == 16'd31) ||
                                     (s_msg_tdata[63:56] == ITCH_CANCEL  && s_msg_total_len == 16'd23) ||
                                     (s_msg_tdata[63:56] == ITCH_DELETE  && s_msg_total_len == 16'd19) ||
                                     (s_msg_tdata[63:56] == ITCH_REPLACE && s_msg_total_len == 16'd35));

                    if (s_msg_last) begin
                        beat_idx <= 3'd0;
                        if (!cfg_clear_stats) stat_ignored <= stat_ignored + 32'd1;
                    end else begin
                        beat_idx <= 3'd1;
                    end
                end else begin
                    case (beat_idx)
                        3'd1: begin
                            ts_q[23:0]     <= s_msg_tdata[63:40];
                            ref_a_q[63:24] <= s_msg_tdata[39:0];
                        end

                        3'd2: begin
                            ref_a_q[23:0] <= s_msg_tdata[63:40];
                            if (msg_type_q == ITCH_ADD) begin
                                is_buy_q     <= (s_msg_tdata[39:32] == 8'h42); // 'B'
                                side_valid_q <= (s_msg_tdata[39:32] == 8'h42 || s_msg_tdata[39:32] == 8'h53);
                                shares_q     <= s_msg_tdata[31:0];
                            end else if (msg_type_q == ITCH_EXEC || msg_type_q == ITCH_CANCEL) begin
                                shares_q <= s_msg_tdata[39:8];
                            end else if (msg_type_q == ITCH_REPLACE) begin
                                ref_b_q[63:24] <= s_msg_tdata[39:0];
                            end
                        end

                        3'd3: begin
                            if (msg_type_q == ITCH_ADD) begin
                                sym_match_q <= sym_hit_now;
                                sym_idx_q   <= sym_idx_now;
                            end else if (msg_type_q == ITCH_REPLACE) begin
                                ref_b_q[23:0]  <= s_msg_tdata[63:40];
                                shares_q       <= s_msg_tdata[39:8];
                                price_q[31:24] <= s_msg_tdata[7:0];
                            end
                        end

                        default: ;
                    endcase

                    if (s_msg_last) begin
                        beat_idx <= 3'd0;
                        if (len_ok_q && msg_type_q == ITCH_ADD && beat_idx == 3'd4 && sym_match_q && side_valid_q) begin
                            m_dec_valid     <= 1'b1;
                            m_dec_op        <= OP_ADD;
                            m_dec_sym_idx   <= sym_idx_q;
                            m_dec_is_buy    <= is_buy_q;
                            m_dec_ref_a     <= ref_a_q;
                            m_dec_ref_b     <= 64'd0;
                            m_dec_shares    <= shares_q;
                            m_dec_price     <= s_msg_tdata[63:32];
                            m_dec_timestamp <= ts_q;
                            if (!cfg_clear_stats) stat_decoded <= stat_decoded + 32'd1;
                        end else if (len_ok_q && msg_type_q == ITCH_EXEC && beat_idx == 3'd3) begin
                            m_dec_valid     <= 1'b1;
                            m_dec_op        <= OP_EXEC;
                            m_dec_sym_idx   <= 2'd0;
                            m_dec_is_buy    <= 1'b0;
                            m_dec_ref_a     <= ref_a_q;
                            m_dec_ref_b     <= 64'd0;
                            m_dec_shares    <= shares_q;
                            m_dec_price     <= 32'd0;
                            m_dec_timestamp <= ts_q;
                            if (!cfg_clear_stats) stat_decoded <= stat_decoded + 32'd1;
                        end else if (len_ok_q && msg_type_q == ITCH_CANCEL && beat_idx == 3'd2) begin
                            m_dec_valid     <= 1'b1;
                            m_dec_op        <= OP_CANCEL;
                            m_dec_sym_idx   <= 2'd0;
                            m_dec_is_buy    <= 1'b0;
                            m_dec_ref_a     <= {ref_a_q[63:24], s_msg_tdata[63:40]};
                            m_dec_ref_b     <= 64'd0;
                            m_dec_shares    <= s_msg_tdata[39:8];
                            m_dec_price     <= 32'd0;
                            m_dec_timestamp <= ts_q;
                            if (!cfg_clear_stats) stat_decoded <= stat_decoded + 32'd1;
                        end else if (len_ok_q && msg_type_q == ITCH_DELETE && beat_idx == 3'd2) begin
                            m_dec_valid     <= 1'b1;
                            m_dec_op        <= OP_DELETE;
                            m_dec_sym_idx   <= 2'd0;
                            m_dec_is_buy    <= 1'b0;
                            m_dec_ref_a     <= {ref_a_q[63:24], s_msg_tdata[63:40]};
                            m_dec_ref_b     <= 64'd0;
                            m_dec_shares    <= 32'd0;
                            m_dec_price     <= 32'd0;
                            m_dec_timestamp <= ts_q;
                            if (!cfg_clear_stats) stat_decoded <= stat_decoded + 32'd1;
                        end else if (len_ok_q && msg_type_q == ITCH_REPLACE && beat_idx == 3'd4) begin
                            m_dec_valid     <= 1'b1;
                            m_dec_op        <= OP_REPLACE;
                            m_dec_sym_idx   <= 2'd0;
                            m_dec_is_buy    <= 1'b0;
                            m_dec_ref_a     <= ref_a_q;
                            m_dec_ref_b     <= ref_b_q;
                            m_dec_shares    <= shares_q;
                            m_dec_price     <= {price_q[31:24], s_msg_tdata[63:40]};
                            m_dec_timestamp <= ts_q;
                            if (!cfg_clear_stats) stat_decoded <= stat_decoded + 32'd1;
                        end else begin
                            if (!cfg_clear_stats) stat_ignored <= stat_ignored + 32'd1;
                        end
                    end else begin
                        beat_idx <= beat_idx + 3'd1;
                    end
                end
            end
        end
    end

endmodule
