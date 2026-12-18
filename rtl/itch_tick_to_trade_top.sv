module itch_tick_to_trade_top #(
    parameter int AXI_ADDR_WIDTH = 8
) (
    input  logic                      clk,
    input  logic                      rst_n,

    // 64-bit network AXI4-Stream input (MoldUDP64 packets)
    input  logic [63:0]               s_axis_tdata,
    input  logic [7:0]                s_axis_tkeep,
    input  logic                      s_axis_tvalid,
    output logic                      s_axis_tready,
    input  logic                      s_axis_tlast,

    // AXI4-Lite slave CSR & telemetry interface
    input  logic [AXI_ADDR_WIDTH-1:0] s_axil_awaddr,
    input  logic                      s_axil_awvalid,
    output logic                      s_axil_awready,
    input  logic [31:0]               s_axil_wdata,
    input  logic [3:0]                s_axil_wstrb,
    input  logic                      s_axil_wvalid,
    output logic                      s_axil_wready,
    output logic [1:0]                s_axil_bresp,
    output logic                      s_axil_bvalid,
    input  logic                      s_axil_bready,
    input  logic [AXI_ADDR_WIDTH-1:0] s_axil_araddr,
    input  logic                      s_axil_arvalid,
    output logic                      s_axil_arready,
    output logic [31:0]               s_axil_rdata,
    output logic [1:0]                s_axil_rresp,
    output logic                      s_axil_rvalid,
    input  logic                      s_axil_rready,

    // Outbound OUCH order trigger stream (FWFT FIFO output)
    output logic                      m_ouch_valid,
    input  logic                      m_ouch_ready,
    output logic [1:0]                m_ouch_sym_idx,
    output logic                      m_ouch_is_buy,
    output logic [31:0]               m_ouch_qty,
    output logic [31:0]               m_ouch_price,
    output logic [31:0]               m_ouch_ref_num,
    output logic [47:0]               m_ouch_timestamp,

    output logic                      seq_gap_pulse
);

    // Config and telemetry wires
    logic        cfg_clear_book;
    logic [63:0] cfg_sym0, cfg_sym1, cfg_sym2, cfg_sym3;
    logic [31:0] stat_packets, stat_seq_gaps, stat_decoded, stat_ignored;
    logic [31:0] stat_ht_collisions;
    logic [31:0] sym0_best_bid, sym0_best_ask;

    // Deframer -> Skid 0 -> Decoder
    logic [63:0] df_tdata;
    logic        df_valid, df_ready, df_first, df_last;
    logic [3:0]  df_bytes;
    logic [15:0] df_total_len;

    localparam int MSG_SKID_W = 64 + 1 + 1 + 4 + 16; // 86 bits
    logic [MSG_SKID_W-1:0] skid0_in, skid0_out;
    logic                  skid0_valid, skid0_ready;

    // Decoder -> Skid 1 -> Hash Table
    logic        dec_valid, dec_ready;
    logic [2:0]  dec_op;
    logic [1:0]  dec_sym_idx;
    logic        dec_is_buy;
    logic [63:0] dec_ref_a, dec_ref_b;
    logic [31:0] dec_shares, dec_price;
    logic [47:0] dec_timestamp;

    localparam int DEC_SKID_W = 3 + 2 + 1 + 64 + 64 + 32 + 32 + 48; // 246 bits
    logic [DEC_SKID_W-1:0] skid1_in, skid1_out;
    logic                  skid1_valid, skid1_ready;

    logic [2:0]  ht_op;
    logic [1:0]  ht_sym_idx;
    logic        ht_is_buy;
    logic [63:0] ht_ref_a, ht_ref_b;
    logic [31:0] ht_shares, ht_price;
    logic [47:0] ht_timestamp;

    // Hash Table -> Top-of-Book Engine
    logic        bk_valid;
    logic [1:0]  bk_sym_idx;
    logic        bk_is_buy;
    logic [31:0] bk_price, bk_delta_qty;
    logic        bk_is_add;
    logic [47:0] bk_timestamp;

    // Top-of-Book Engine -> Risk Gate
    logic        tob_valid;
    logic [1:0]  tob_sym_idx;
    logic        tob_bid_valid, tob_ask_valid;
    logic [31:0] tob_bid_px, tob_bid_qty;
    logic [31:0] tob_ask_px, tob_ask_qty;
    logic [47:0] tob_timestamp;

    // Risk Gate -> FWFT Output FIFO
    logic         rg_ouch_valid, rg_ouch_ready;
    logic [1:0]   rg_ouch_sym_idx;
    logic         rg_ouch_is_buy;
    logic [31:0]  rg_ouch_qty, rg_ouch_price, rg_ouch_ref_num;
    logic [47:0]  rg_ouch_timestamp;

    localparam int OUCH_W = 2 + 1 + 32 + 32 + 32 + 48; // 147 bits
    logic [OUCH_W-1:0] ouch_fifo_in, ouch_fifo_out;
    logic [4:0]        unused_fifo_level;

    moldudp64_deframer u_deframer (
        .clk             (clk),
        .rst_n           (rst_n),
        .cfg_clear_stats (cfg_clear_book),
        .s_axis_tdata    (s_axis_tdata),
        .s_axis_tkeep    (s_axis_tkeep),
        .s_axis_tvalid   (s_axis_tvalid),
        .s_axis_tready   (s_axis_tready),
        .s_axis_tlast    (s_axis_tlast),
        .m_msg_tdata     (df_tdata),
        .m_msg_valid     (df_valid),
        .m_msg_ready     (df_ready),
        .m_msg_first     (df_first),
        .m_msg_last      (df_last),
        .m_msg_bytes     (df_bytes),
        .m_msg_total_len (df_total_len),
        .stat_packets    (stat_packets),
        .stat_seq_gaps   (stat_seq_gaps),
        .seq_gap_pulse   (seq_gap_pulse)
    );

    assign skid0_in = {df_tdata, df_first, df_last, df_bytes, df_total_len};

    axis_skid_buffer #(.DATA_WIDTH(MSG_SKID_W)) u_skid_msg (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (df_valid),
        .s_ready (df_ready),
        .s_data  (skid0_in),
        .m_valid (skid0_valid),
        .m_ready (skid0_ready),
        .m_data  (skid0_out)
    );

    itch50_decoder u_decoder (
        .clk             (clk),
        .rst_n           (rst_n),
        .cfg_clear_stats (cfg_clear_book),
        .cfg_sym0        (cfg_sym0),
        .cfg_sym1        (cfg_sym1),
        .cfg_sym2        (cfg_sym2),
        .cfg_sym3        (cfg_sym3),
        .s_msg_tdata     (skid0_out[85:22]),
        .s_msg_valid     (skid0_valid),
        .s_msg_ready     (skid0_ready),
        .s_msg_first     (skid0_out[21]),
        .s_msg_last      (skid0_out[20]),
        .s_msg_bytes     (skid0_out[19:16]),
        .s_msg_total_len (skid0_out[15:0]),
        .m_dec_valid     (dec_valid),
        .m_dec_ready     (dec_ready),
        .m_dec_op        (dec_op),
        .m_dec_sym_idx   (dec_sym_idx),
        .m_dec_is_buy    (dec_is_buy),
        .m_dec_ref_a     (dec_ref_a),
        .m_dec_ref_b     (dec_ref_b),
        .m_dec_shares    (dec_shares),
        .m_dec_price     (dec_price),
        .m_dec_timestamp (dec_timestamp),
        .stat_decoded    (stat_decoded),
        .stat_ignored    (stat_ignored)
    );

    assign skid1_in = {dec_op, dec_sym_idx, dec_is_buy, dec_ref_a, dec_ref_b,
                       dec_shares, dec_price, dec_timestamp};

    axis_skid_buffer #(.DATA_WIDTH(DEC_SKID_W)) u_skid_dec (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (dec_valid),
        .s_ready (dec_ready),
        .s_data  (skid1_in),
        .m_valid (skid1_valid),
        .m_ready (skid1_ready),
        .m_data  (skid1_out)
    );

    assign {ht_op, ht_sym_idx, ht_is_buy, ht_ref_a, ht_ref_b,
            ht_shares, ht_price, ht_timestamp} = skid1_out;

    order_table_ht u_order_table (
        .clk                (clk),
        .rst_n              (rst_n),
        .cfg_clear_book     (cfg_clear_book),
        .s_dec_valid        (skid1_valid),
        .s_dec_ready        (skid1_ready),
        .s_dec_op           (ht_op),
        .s_dec_sym_idx      (ht_sym_idx),
        .s_dec_is_buy       (ht_is_buy),
        .s_dec_ref_a        (ht_ref_a),
        .s_dec_ref_b        (ht_ref_b),
        .s_dec_shares       (ht_shares),
        .s_dec_price        (ht_price),
        .s_dec_timestamp    (ht_timestamp),
        .bk_valid           (bk_valid),
        .bk_sym_idx         (bk_sym_idx),
        .bk_is_buy          (bk_is_buy),
        .bk_price           (bk_price),
        .bk_delta_qty       (bk_delta_qty),
        .bk_is_add          (bk_is_add),
        .bk_timestamp       (bk_timestamp),
        .stat_ht_collisions (stat_ht_collisions)
    );

    top_of_book_engine #(
        .NUM_SYMBOLS(4),
        .NUM_LEVELS (8)
    ) u_tob (
        .clk            (clk),
        .rst_n          (rst_n),
        .cfg_clear_book (cfg_clear_book),
        .bk_valid       (bk_valid),
        .bk_sym_idx     (bk_sym_idx),
        .bk_is_buy      (bk_is_buy),
        .bk_price       (bk_price),
        .bk_delta_qty   (bk_delta_qty),
        .bk_is_add      (bk_is_add),
        .bk_timestamp   (bk_timestamp),
        .tob_valid      (tob_valid),
        .tob_sym_idx    (tob_sym_idx),
        .tob_bid_valid  (tob_bid_valid),
        .tob_bid_px     (tob_bid_px),
        .tob_bid_qty    (tob_bid_qty),
        .tob_ask_valid  (tob_ask_valid),
        .tob_ask_px     (tob_ask_px),
        .tob_ask_qty    (tob_ask_qty),
        .tob_timestamp  (tob_timestamp),
        .sym0_best_bid  (sym0_best_bid),
        .sym0_best_ask  (sym0_best_ask)
    );

    risk_gate_and_csr #(
        .AXI_ADDR_WIDTH(AXI_ADDR_WIDTH)
    ) u_risk_csr (
        .clk             (clk),
        .rst_n           (rst_n),
        .s_axil_awaddr   (s_axil_awaddr),
        .s_axil_awvalid  (s_axil_awvalid),
        .s_axil_awready  (s_axil_awready),
        .s_axil_wdata    (s_axil_wdata),
        .s_axil_wstrb    (s_axil_wstrb),
        .s_axil_wvalid   (s_axil_wvalid),
        .s_axil_wready   (s_axil_wready),
        .s_axil_bresp    (s_axil_bresp),
        .s_axil_bvalid   (s_axil_bvalid),
        .s_axil_bready   (s_axil_bready),
        .s_axil_araddr   (s_axil_araddr),
        .s_axil_arvalid  (s_axil_arvalid),
        .s_axil_arready  (s_axil_arready),
        .s_axil_rdata    (s_axil_rdata),
        .s_axil_rresp    (s_axil_rresp),
        .s_axil_rvalid   (s_axil_rvalid),
        .s_axil_rready   (s_axil_rready),
        .cfg_clear_book  (cfg_clear_book),
        .cfg_sym0        (cfg_sym0),
        .cfg_sym1        (cfg_sym1),
        .cfg_sym2        (cfg_sym2),
        .cfg_sym3        (cfg_sym3),
        .stat_packets    (stat_packets),
        .stat_seq_gaps   (stat_seq_gaps),
        .stat_decoded    (stat_decoded),
        .stat_ignored    (stat_ignored),
        .sym0_best_bid   (sym0_best_bid),
        .sym0_best_ask   (sym0_best_ask),
        .tob_valid       (tob_valid),
        .tob_sym_idx     (tob_sym_idx),
        .tob_bid_valid   (tob_bid_valid),
        .tob_bid_px      (tob_bid_px),
        .tob_bid_qty     (tob_bid_qty),
        .tob_ask_valid   (tob_ask_valid),
        .tob_ask_px      (tob_ask_px),
        .tob_ask_qty     (tob_ask_qty),
        .tob_timestamp   (tob_timestamp),
        .ouch_valid      (rg_ouch_valid),
        .ouch_ready      (rg_ouch_ready),
        .ouch_sym_idx    (rg_ouch_sym_idx),
        .ouch_is_buy     (rg_ouch_is_buy),
        .ouch_qty        (rg_ouch_qty),
        .ouch_price      (rg_ouch_price),
        .ouch_ref_num    (rg_ouch_ref_num),
        .ouch_timestamp  (rg_ouch_timestamp)
    );

    assign ouch_fifo_in = {rg_ouch_sym_idx, rg_ouch_is_buy, rg_ouch_qty,
                           rg_ouch_price, rg_ouch_ref_num, rg_ouch_timestamp};

    sync_fifo_fwft #(
        .DATA_WIDTH(OUCH_W),
        .ADDR_BITS (4)
    ) u_ouch_fifo (
        .clk      (clk),
        .rst_n    (rst_n),
        .clear    (cfg_clear_book),
        .wr_valid (rg_ouch_valid),
        .wr_ready (rg_ouch_ready),
        .wr_data  (ouch_fifo_in),
        .rd_valid (m_ouch_valid),
        .rd_ready (m_ouch_ready),
        .rd_data  (ouch_fifo_out),
        .level    (unused_fifo_level)
    );

    assign {m_ouch_sym_idx, m_ouch_is_buy, m_ouch_qty,
            m_ouch_price, m_ouch_ref_num, m_ouch_timestamp} = ouch_fifo_out;

endmodule
