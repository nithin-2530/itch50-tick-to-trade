module moldudp64_deframer (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        cfg_clear_stats,

    // 64-bit network AXI4-Stream input (big-endian bytes, MSB-first TKEEP)
    input  logic [63:0] s_axis_tdata,
    input  logic [7:0]  s_axis_tkeep,
    input  logic        s_axis_tvalid,
    output logic        s_axis_tready,
    input  logic        s_axis_tlast,

    // Message-aligned 64-bit output stream
    output logic [63:0] m_msg_tdata,
    output logic        m_msg_valid,
    input  logic        m_msg_ready,
    output logic        m_msg_first,
    output logic        m_msg_last,
    output logic [3:0]  m_msg_bytes,
    output logic [15:0] m_msg_total_len,

    // Telemetry
    output logic [31:0] stat_packets,
    output logic [31:0] stat_seq_gaps,
    output logic        seq_gap_pulse
);

    localparam logic [2:0] ST_HDR_SESS0 = 3'd0;
    localparam logic [2:0] ST_HDR_SESS1 = 3'd1;
    localparam logic [2:0] ST_HDR_SEQ   = 3'd2;
    localparam logic [2:0] ST_HDR_CNT   = 3'd3;
    localparam logic [2:0] ST_MSG_LEN   = 3'd4;
    localparam logic [2:0] ST_MSG_DATA  = 3'd5;
    localparam logic [2:0] ST_DRAIN_EOF = 3'd6;

    logic [2:0]   state;

    // 16-byte sliding window: oldest byte always sits at acc_data[127:120]
    logic [127:0] acc_data;
    logic [4:0]   acc_bytes;
    logic         acc_eof;

    logic [63:0]  pkt_seq;
    logic [63:0]  expected_seq;
    logic         seq_initialized;

    logic [15:0]  msgs_left;
    logic [15:0]  msg_rem_len;
    logic [15:0]  msg_total_len;
    logic         msg_is_first;

    logic [3:0]   in_bytes;
    logic [63:0]  in_masked;
    logic         take_in;

    logic [3:0]   consume_n;
    logic [3:0]   beat_bytes;
    logic         is_last_beat;
    logic         clear_acc;

    logic [2:0]   next_state;
    logic [127:0] shifted_data;
    logic [4:0]   rem_bytes;
    logic [127:0] clean_mask;

    // Keep s_axis_tready independent of downstream m_msg_ready
    assign s_axis_tready = !acc_eof && (acc_bytes <= 5'd8);
    assign take_in       = s_axis_tvalid && s_axis_tready;

    always_comb begin
        in_bytes = {3'd0, s_axis_tkeep[7]} + {3'd0, s_axis_tkeep[6]} +
                   {3'd0, s_axis_tkeep[5]} + {3'd0, s_axis_tkeep[4]} +
                   {3'd0, s_axis_tkeep[3]} + {3'd0, s_axis_tkeep[2]} +
                   {3'd0, s_axis_tkeep[1]} + {3'd0, s_axis_tkeep[0]};

        in_masked[63:56] = s_axis_tkeep[7] ? s_axis_tdata[63:56] : 8'd0;
        in_masked[55:48] = s_axis_tkeep[6] ? s_axis_tdata[55:48] : 8'd0;
        in_masked[47:40] = s_axis_tkeep[5] ? s_axis_tdata[47:40] : 8'd0;
        in_masked[39:32] = s_axis_tkeep[4] ? s_axis_tdata[39:32] : 8'd0;
        in_masked[31:24] = s_axis_tkeep[3] ? s_axis_tdata[31:24] : 8'd0;
        in_masked[23:16] = s_axis_tkeep[2] ? s_axis_tdata[23:16] : 8'd0;
        in_masked[15:8]  = s_axis_tkeep[1] ? s_axis_tdata[15:8]  : 8'd0;
        in_masked[7:0]   = s_axis_tkeep[0] ? s_axis_tdata[7:0]   : 8'd0;
    end

    always_comb begin
        beat_bytes   = (msg_rem_len >= 16'd8) ? 4'd8 : msg_rem_len[3:0];
        is_last_beat = (msg_rem_len <= 16'd8);

        m_msg_valid     = (state == ST_MSG_DATA) && (acc_bytes >= {1'b0, beat_bytes});
        m_msg_tdata     = acc_data[127:64];
        m_msg_first     = msg_is_first;
        m_msg_last      = is_last_beat;
        m_msg_bytes     = beat_bytes;
        m_msg_total_len = msg_total_len;

        consume_n  = 4'd0;
        clear_acc  = 1'b0;
        next_state = state;

        case (state)
            ST_HDR_SESS0: begin
                if (acc_bytes >= 5'd8) begin
                    consume_n  = 4'd8;
                    next_state = ST_HDR_SESS1;
                end else if (acc_eof) begin
                    clear_acc = 1'b1;
                end
            end

            ST_HDR_SESS1: begin
                if (acc_bytes >= 5'd2) begin
                    consume_n  = 4'd2;
                    next_state = ST_HDR_SEQ;
                end else if (acc_eof) begin
                    clear_acc  = 1'b1;
                    next_state = ST_HDR_SESS0;
                end
            end

            ST_HDR_SEQ: begin
                if (acc_bytes >= 5'd8) begin
                    consume_n  = 4'd8;
                    next_state = ST_HDR_CNT;
                end else if (acc_eof) begin
                    clear_acc  = 1'b1;
                    next_state = ST_HDR_SESS0;
                end
            end

            ST_HDR_CNT: begin
                if (acc_bytes >= 5'd2) begin
                    consume_n = 4'd2;
                    if (acc_data[127:112] == 16'd0 || acc_data[127:112] == 16'hFFFF) begin
                        next_state = ST_DRAIN_EOF;
                    end else begin
                        next_state = ST_MSG_LEN;
                    end
                end else if (acc_eof) begin
                    clear_acc  = 1'b1;
                    next_state = ST_HDR_SESS0;
                end
            end

            ST_MSG_LEN: begin
                if (acc_bytes >= 5'd2) begin
                    consume_n = 4'd2;
                    if (acc_data[127:112] == 16'd0) begin
                        if (msgs_left <= 16'd1) begin
                            next_state = ST_DRAIN_EOF;
                        end
                    end else begin
                        next_state = ST_MSG_DATA;
                    end
                end else if (acc_eof) begin
                    next_state = ST_DRAIN_EOF;
                end
            end

            ST_MSG_DATA: begin
                if (m_msg_valid && m_msg_ready) begin
                    consume_n = beat_bytes;
                    if (is_last_beat) begin
                        if (msgs_left <= 16'd1) begin
                            next_state = ST_DRAIN_EOF;
                        end else begin
                            next_state = ST_MSG_LEN;
                        end
                    end
                end else if (acc_eof && (acc_bytes < {1'b0, beat_bytes})) begin
                    next_state = ST_DRAIN_EOF;
                end
            end

            ST_DRAIN_EOF: begin
                if (acc_eof) begin
                    clear_acc  = 1'b1;
                    next_state = ST_HDR_SESS0;
                end else if (acc_bytes != 5'd0) begin
                    consume_n = (acc_bytes >= 5'd8) ? 4'd8 : acc_bytes[3:0];
                end
            end

            default: begin
                clear_acc  = 1'b1;
                next_state = ST_HDR_SESS0;
            end
        endcase
    end

    // Shift out consumed head bytes and append incoming beat cleanly
    always_comb begin
        shifted_data = acc_data << ({3'd0, consume_n} * 8);
        rem_bytes    = acc_bytes - {1'b0, consume_n};
        if (rem_bytes == 5'd0) begin
            clean_mask = 128'd0;
        end else begin
            clean_mask = 128'hFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF << ((5'd16 - rem_bytes) * 8);
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state           <= ST_HDR_SESS0;
            acc_data        <= 128'd0;
            acc_bytes       <= 5'd0;
            acc_eof         <= 1'b0;
            pkt_seq         <= 64'd0;
            expected_seq    <= 64'd0;
            seq_initialized <= 1'b0;
            msgs_left       <= 16'd0;
            msg_rem_len     <= 16'd0;
            msg_total_len   <= 16'd0;
            msg_is_first    <= 1'b0;
            stat_packets    <= 32'd0;
            stat_seq_gaps   <= 32'd0;
            seq_gap_pulse   <= 1'b0;
        end else begin
            seq_gap_pulse <= 1'b0;
            state         <= next_state;

            if (cfg_clear_stats) begin
                stat_packets    <= 32'd0;
                stat_seq_gaps   <= 32'd0;
                seq_initialized <= 1'b0;
                expected_seq    <= 64'd0;
            end

            if (clear_acc) begin
                acc_data  <= 128'd0;
                acc_bytes <= 5'd0;
                acc_eof   <= 1'b0;
            end else begin
                if (take_in) begin
                    acc_data  <= (shifted_data & clean_mask) | ({in_masked, 64'd0} >> (rem_bytes * 8));
                    acc_bytes <= rem_bytes + {1'b0, in_bytes};
                    if (s_axis_tlast) begin
                        acc_eof <= 1'b1;
                    end
                end else begin
                    acc_data  <= shifted_data & clean_mask;
                    acc_bytes <= rem_bytes;
                end
            end

            case (state)
                ST_HDR_SEQ: begin
                    if (acc_bytes >= 5'd8) begin
                        pkt_seq <= acc_data[127:64];
                    end
                end

                ST_HDR_CNT: begin
                    if (acc_bytes >= 5'd2) begin
                        msgs_left <= acc_data[127:112];
                        if (acc_data[127:112] != 16'hFFFF) begin
                            if (!cfg_clear_stats) begin
                                stat_packets <= stat_packets + 32'd1;
                            end
                            if (seq_initialized && (pkt_seq != expected_seq)) begin
                                if (!cfg_clear_stats) begin
                                    stat_seq_gaps <= stat_seq_gaps + 32'd1;
                                end
                                seq_gap_pulse <= 1'b1;
                            end
                            if (!cfg_clear_stats) begin
                                seq_initialized <= 1'b1;
                                expected_seq    <= pkt_seq + {48'd0, acc_data[127:112]};
                            end
                        end
                    end
                end

                ST_MSG_LEN: begin
                    if (acc_bytes >= 5'd2) begin
                        if (acc_data[127:112] == 16'd0) begin
                            if (msgs_left > 16'd1) begin
                                msgs_left <= msgs_left - 16'd1;
                            end
                        end else begin
                            msg_rem_len   <= acc_data[127:112];
                            msg_total_len <= acc_data[127:112];
                            msg_is_first  <= 1'b1;
                        end
                    end
                end

                ST_MSG_DATA: begin
                    if (m_msg_valid && m_msg_ready) begin
                        msg_is_first <= 1'b0;
                        if (is_last_beat) begin
                            if (msgs_left > 16'd1) begin
                                msgs_left <= msgs_left - 16'd1;
                            end
                        end else begin
                            msg_rem_len <= msg_rem_len - {12'd0, beat_bytes};
                        end
                    end
                end

                default: ;
            endcase
        end
    end

endmodule
