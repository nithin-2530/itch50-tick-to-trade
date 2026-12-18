module risk_gate_and_csr #(
    parameter int AXI_ADDR_WIDTH = 8
) (
    input  logic                      clk,
    input  logic                      rst_n,

    // AXI4-Lite slave CSR interface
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

    // Config outputs to pipeline
    output logic                      cfg_clear_book,
    output logic [63:0]               cfg_sym0,
    output logic [63:0]               cfg_sym1,
    output logic [63:0]               cfg_sym2,
    output logic [63:0]               cfg_sym3,

    // Telemetry inputs from pipeline
    input  logic [31:0]               stat_packets,
    input  logic [31:0]               stat_seq_gaps,
    input  logic [31:0]               stat_decoded,
    input  logic [31:0]               stat_ignored,
    input  logic [31:0]               sym0_best_bid,
    input  logic [31:0]               sym0_best_ask,

    // Top-of-book input
    input  logic                      tob_valid,
    input  logic [1:0]                tob_sym_idx,
    input  logic                      tob_bid_valid,
    input  logic [31:0]               tob_bid_px,
    input  logic [31:0]               tob_bid_qty,
    input  logic                      tob_ask_valid,
    input  logic [31:0]               tob_ask_px,
    input  logic [31:0]               tob_ask_qty,
    input  logic [47:0]               tob_timestamp,

    // Outbound OUCH order trigger (to output FIFO)
    output logic                      ouch_valid,
    input  logic                      ouch_ready,
    output logic [1:0]                ouch_sym_idx,
    output logic                      ouch_is_buy,
    output logic [31:0]               ouch_qty,
    output logic [31:0]               ouch_price,
    output logic [31:0]               ouch_ref_num,
    output logic [47:0]               ouch_timestamp
);

    // CSR configuration registers
    logic        cfg_engine_enable;
    logic        cfg_kill_switch;
    logic [4:0]  cfg_imbalance_shift;
    logic [31:0] cfg_order_qty;
    logic [31:0] cfg_max_order_qty;
    logic [31:0] cfg_min_price;
    logic [31:0] cfg_max_price;
    logic [31:0] cfg_max_spread;
    logic [31:0] cfg_max_pos_shares;
    logic [15:0] cfg_min_gap_cycles;

    // Risk & execution telemetry
    logic [31:0] stat_orders_sent;
    logic [31:0] stat_risk_rejects;
    logic [4:0]  last_reject_mask;
    logic [31:0] exposure_shares;
    logic [15:0] cooldown_cnt;
    logic [31:0] next_order_ref;

    // Per-symbol duplicate trigger suppression
    logic [3:0]  last_trig_valid;
    logic [3:0]  last_trig_buy;
    logic [31:0] last_trig_px [0:3];

    // AXI4-Lite slave write & read channel latches
    logic                      aw_cap;
    logic [AXI_ADDR_WIDTH-1:0] aw_addr_q;
    logic                      w_cap;
    logic [31:0]               w_data_q;
    logic [3:0]                w_strb_q;

    logic                      axil_wr_fire;
    logic [AXI_ADDR_WIDTH-1:0] axil_wr_addr;
    logic [31:0]               axil_wr_data;
    logic [3:0]                axil_wr_strb;

    assign s_axil_awready = !aw_cap && !s_axil_bvalid;
    assign s_axil_wready  = !w_cap  && !s_axil_bvalid;
    assign s_axil_arready = !s_axil_rvalid;

    assign axil_wr_fire = !s_axil_bvalid &&
                          (aw_cap || (s_axil_awvalid && s_axil_awready)) &&
                          (w_cap  || (s_axil_wvalid  && s_axil_wready));
    assign axil_wr_addr = aw_cap ? aw_addr_q : s_axil_awaddr;
    assign axil_wr_data = w_cap  ? w_data_q  : s_axil_wdata;
    assign axil_wr_strb = w_cap  ? w_strb_q  : s_axil_wstrb;

    function automatic logic [31:0] apply_strb(
        input logic [31:0] old_v,
        input logic [31:0] new_v,
        input logic [3:0]  strb
    );
        logic [31:0] res;
        res = old_v;
        if (strb[0]) res[7:0]   = new_v[7:0];
        if (strb[1]) res[15:8]  = new_v[15:8];
        if (strb[2]) res[23:16] = new_v[23:16];
        if (strb[3]) res[31:24] = new_v[31:24];
        apply_strb = res;
    endfunction

    // Strategy imbalance detection & 5-gate parallel risk evaluation
    logic        book_ok;
    logic        buy_imb;
    logic        sell_imb;
    logic        cand_raw;
    logic        cand_is_buy;
    logic [31:0] cand_px;
    logic [31:0] cand_qty;
    logic        dup_trigger;
    logic        cand_fire;

    logic        chk_enabled;
    logic        chk_qty;
    logic        chk_collar;
    logic        chk_exposure;
    logic        chk_cooldown;
    logic        risk_pass;

    always_comb begin
        book_ok = tob_valid && tob_bid_valid && tob_ask_valid &&
                  (tob_bid_px < tob_ask_px) &&
                  ((tob_ask_px - tob_bid_px) <= cfg_max_spread);

        buy_imb  = book_ok && (tob_ask_qty > 32'd0) && ((tob_bid_qty >> cfg_imbalance_shift) >= tob_ask_qty);
        sell_imb = book_ok && (tob_bid_qty > 32'd0) && ((tob_ask_qty >> cfg_imbalance_shift) >= tob_bid_qty);

        cand_raw    = buy_imb || sell_imb;
        cand_is_buy = buy_imb;
        cand_px     = buy_imb ? tob_ask_px : tob_bid_px;
        if (buy_imb) begin
            cand_qty = (tob_ask_qty < cfg_order_qty) ? tob_ask_qty : cfg_order_qty;
        end else begin
            cand_qty = (tob_bid_qty < cfg_order_qty) ? tob_bid_qty : cfg_order_qty;
        end

        dup_trigger = last_trig_valid[tob_sym_idx] &&
                      (last_trig_buy[tob_sym_idx] == cand_is_buy) &&
                      (last_trig_px[tob_sym_idx]  == cand_px);

        cand_fire = cand_raw && !dup_trigger;

        chk_enabled  = cfg_engine_enable && !cfg_kill_switch;
        chk_qty      = (cand_qty > 32'd0) && (cand_qty <= cfg_max_order_qty);
        chk_collar   = (cand_px >= cfg_min_price) && (cand_px <= cfg_max_price);
        chk_exposure = ({1'b0, exposure_shares} + {1'b0, cand_qty}) <= {1'b0, cfg_max_pos_shares};
        chk_cooldown = (cooldown_cnt == 16'd0);

        risk_pass = chk_enabled && chk_qty && chk_collar && chk_exposure && chk_cooldown;
    end

    // CSR read mux
    logic [31:0] csr_rdata_comb;
    always_comb begin
        csr_rdata_comb = 32'd0;
        case (s_axil_araddr[7:2])
            6'h00: csr_rdata_comb = {29'd0, 1'b0, cfg_kill_switch, cfg_engine_enable};
            6'h01: csr_rdata_comb = {27'd0, cfg_imbalance_shift};
            6'h02: csr_rdata_comb = cfg_order_qty;
            6'h03: csr_rdata_comb = cfg_max_order_qty;
            6'h04: csr_rdata_comb = cfg_min_price;
            6'h05: csr_rdata_comb = cfg_max_price;
            6'h06: csr_rdata_comb = cfg_max_spread;
            6'h07: csr_rdata_comb = cfg_max_pos_shares;
            6'h08: csr_rdata_comb = {16'd0, cfg_min_gap_cycles};
            6'h09: csr_rdata_comb = cfg_sym0[63:32];
            6'h0A: csr_rdata_comb = cfg_sym0[31:0];
            6'h0B: csr_rdata_comb = cfg_sym1[63:32];
            6'h0C: csr_rdata_comb = cfg_sym1[31:0];
            6'h0D: csr_rdata_comb = cfg_sym2[63:32];
            6'h0E: csr_rdata_comb = cfg_sym2[31:0];
            6'h0F: csr_rdata_comb = cfg_sym3[63:32];
            6'h10: csr_rdata_comb = cfg_sym3[31:0];
            6'h11: csr_rdata_comb = stat_packets;
            6'h12: csr_rdata_comb = stat_seq_gaps;
            6'h13: csr_rdata_comb = stat_decoded;
            6'h14: csr_rdata_comb = stat_ignored;
            6'h15: csr_rdata_comb = stat_orders_sent;
            6'h16: csr_rdata_comb = stat_risk_rejects;
            6'h17: csr_rdata_comb = {27'd0, last_reject_mask};
            6'h18: csr_rdata_comb = exposure_shares;
            6'h19: csr_rdata_comb = sym0_best_bid;
            6'h1A: csr_rdata_comb = sym0_best_ask;
            default: csr_rdata_comb = 32'd0;
        endcase
    end

    integer k;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cfg_engine_enable   <= 1'b1;
            cfg_kill_switch     <= 1'b0;
            cfg_clear_book      <= 1'b0;
            cfg_imbalance_shift <= 5'd2;         // 4:1 imbalance threshold
            cfg_order_qty       <= 32'd100;
            cfg_max_order_qty   <= 32'd500;
            cfg_min_price       <= 32'd100_0000; // $100.0000 (1e-4 ticks)
            cfg_max_price       <= 32'd300_0000; // $300.0000
            cfg_max_spread      <= 32'd10_0000;  // $10.0000
            cfg_max_pos_shares  <= 32'd10000;
            cfg_min_gap_cycles  <= 16'd0;
            cfg_sym0            <= "AAPL    ";
            cfg_sym1            <= "NVDA    ";
            cfg_sym2            <= "MSFT    ";
            cfg_sym3            <= "AMD     ";

            aw_cap              <= 1'b0;
            aw_addr_q           <= '0;
            w_cap               <= 1'b0;
            w_data_q            <= 32'd0;
            w_strb_q            <= 4'd0;
            s_axil_bvalid       <= 1'b0;
            s_axil_bresp        <= 2'b00;
            s_axil_rvalid       <= 1'b0;
            s_axil_rdata        <= 32'd0;
            s_axil_rresp        <= 2'b00;

            stat_orders_sent    <= 32'd0;
            stat_risk_rejects   <= 32'd0;
            last_reject_mask    <= 5'd0;
            exposure_shares     <= 32'd0;
            cooldown_cnt        <= 16'd0;
            next_order_ref      <= 32'd1;
            last_trig_valid     <= 4'd0;
            last_trig_buy       <= 4'd0;
            for (k = 0; k < 4; k = k + 1) last_trig_px[k] <= 32'd0;

            ouch_valid          <= 1'b0;
            ouch_sym_idx        <= 2'd0;
            ouch_is_buy         <= 1'b0;
            ouch_qty            <= 32'd0;
            ouch_price          <= 32'd0;
            ouch_ref_num        <= 32'd0;
            ouch_timestamp      <= 48'd0;
        end else begin
            cfg_clear_book <= 1'b0;

            // Default output handshake clear; reassigned below if a new order fires
            if (ouch_valid && ouch_ready) begin
                ouch_valid <= 1'b0;
            end

            if (cooldown_cnt != 16'd0) begin
                cooldown_cnt <= cooldown_cnt - 16'd1;
            end

            // AXI4-Lite write handshaking
            if (s_axil_bvalid && s_axil_bready) begin
                s_axil_bvalid <= 1'b0;
            end
            if (axil_wr_fire) begin
                aw_cap        <= 1'b0;
                w_cap         <= 1'b0;
                s_axil_bvalid <= 1'b1;
                s_axil_bresp  <= 2'b00;

                case (axil_wr_addr[7:2])
                    6'h00: begin
                        if (axil_wr_strb[0]) begin
                            cfg_engine_enable <= axil_wr_data[0];
                            cfg_kill_switch   <= axil_wr_data[1];
                            cfg_clear_book    <= axil_wr_data[2];
                            if (axil_wr_data[2]) begin
                                stat_orders_sent  <= 32'd0;
                                stat_risk_rejects <= 32'd0;
                                last_reject_mask  <= 5'd0;
                                exposure_shares   <= 32'd0;
                                cooldown_cnt      <= 16'd0;
                                next_order_ref    <= 32'd1;
                                last_trig_valid   <= 4'd0;
                            end
                        end
                    end
                    6'h01: if (axil_wr_strb[0]) cfg_imbalance_shift <= axil_wr_data[4:0];
                    6'h02: cfg_order_qty      <= apply_strb(cfg_order_qty,      axil_wr_data, axil_wr_strb);
                    6'h03: cfg_max_order_qty  <= apply_strb(cfg_max_order_qty,  axil_wr_data, axil_wr_strb);
                    6'h04: cfg_min_price      <= apply_strb(cfg_min_price,      axil_wr_data, axil_wr_strb);
                    6'h05: cfg_max_price      <= apply_strb(cfg_max_price,      axil_wr_data, axil_wr_strb);
                    6'h06: cfg_max_spread     <= apply_strb(cfg_max_spread,     axil_wr_data, axil_wr_strb);
                    6'h07: cfg_max_pos_shares <= apply_strb(cfg_max_pos_shares, axil_wr_data, axil_wr_strb);
                    6'h08: begin
                        if (axil_wr_strb[0]) cfg_min_gap_cycles[7:0]  <= axil_wr_data[7:0];
                        if (axil_wr_strb[1]) cfg_min_gap_cycles[15:8] <= axil_wr_data[15:8];
                    end
                    6'h09: cfg_sym0[63:32]    <= apply_strb(cfg_sym0[63:32], axil_wr_data, axil_wr_strb);
                    6'h0A: cfg_sym0[31:0]     <= apply_strb(cfg_sym0[31:0],  axil_wr_data, axil_wr_strb);
                    6'h0B: cfg_sym1[63:32]    <= apply_strb(cfg_sym1[63:32], axil_wr_data, axil_wr_strb);
                    6'h0C: cfg_sym1[31:0]     <= apply_strb(cfg_sym1[31:0],  axil_wr_data, axil_wr_strb);
                    6'h0D: cfg_sym2[63:32]    <= apply_strb(cfg_sym2[63:32], axil_wr_data, axil_wr_strb);
                    6'h0E: cfg_sym2[31:0]     <= apply_strb(cfg_sym2[31:0],  axil_wr_data, axil_wr_strb);
                    6'h0F: cfg_sym3[63:32]    <= apply_strb(cfg_sym3[63:32], axil_wr_data, axil_wr_strb);
                    6'h10: cfg_sym3[31:0]     <= apply_strb(cfg_sym3[31:0],  axil_wr_data, axil_wr_strb);
                    default: ;
                endcase
            end else begin
                if (s_axil_awvalid && s_axil_awready) begin
                    aw_cap    <= 1'b1;
                    aw_addr_q <= s_axil_awaddr;
                end
                if (s_axil_wvalid && s_axil_wready) begin
                    w_cap    <= 1'b1;
                    w_data_q <= s_axil_wdata;
                    w_strb_q <= s_axil_wstrb;
                end
            end

            // AXI4-Lite read handshaking
            if (s_axil_rvalid && s_axil_rready) begin
                s_axil_rvalid <= 1'b0;
            end else if (s_axil_arvalid && s_axil_arready) begin
                s_axil_rvalid <= 1'b1;
                s_axil_rdata  <= csr_rdata_comb;
                s_axil_rresp  <= 2'b00;
            end

            // 1-cycle Risk Gate execution
            if (cand_fire && !(axil_wr_fire && axil_wr_addr[7:2] == 6'h00 && axil_wr_strb[0] && axil_wr_data[2])) begin
                if (risk_pass && (!ouch_valid || ouch_ready)) begin
                    ouch_valid                  <= 1'b1;
                    ouch_sym_idx                <= tob_sym_idx;
                    ouch_is_buy                 <= cand_is_buy;
                    ouch_qty                    <= cand_qty;
                    ouch_price                  <= cand_px;
                    ouch_ref_num                <= next_order_ref;
                    ouch_timestamp              <= tob_timestamp;
                    next_order_ref              <= next_order_ref + 32'd1;
                    exposure_shares             <= exposure_shares + cand_qty;
                    cooldown_cnt                <= cfg_min_gap_cycles;
                    last_trig_valid[tob_sym_idx]<= 1'b1;
                    last_trig_buy[tob_sym_idx]  <= cand_is_buy;
                    last_trig_px[tob_sym_idx]   <= cand_px;
                    stat_orders_sent            <= stat_orders_sent + 32'd1;
                end else if (!risk_pass) begin
                    stat_risk_rejects <= stat_risk_rejects + 32'd1;
                    last_reject_mask  <= {!chk_cooldown, !chk_exposure, !chk_collar, !chk_qty, !chk_enabled};
                end
            end
        end
    end

`ifdef FORMAL
    logic        f_past_valid_rg = 1'b0;
    logic        f_past_rst_n;
    logic        f_past_ouch_valid;
    logic        f_past_ouch_ready;
    logic [31:0] f_past_ouch_ref;
    logic        f_past_enable;
    logic        f_past_kill;
    logic [31:0] f_past_max_qty;
    logic [31:0] f_past_min_px;
    logic [31:0] f_past_max_px;
    logic [31:0] f_past_max_pos;
    logic [15:0] f_past_cooldown;
    logic        f_past_clear_wr;

    always @(posedge clk) begin
        f_past_valid_rg   <= 1'b1;
        f_past_rst_n      <= rst_n;
        f_past_ouch_valid <= ouch_valid;
        f_past_ouch_ready <= ouch_ready;
        f_past_ouch_ref   <= ouch_ref_num;
        f_past_enable     <= cfg_engine_enable;
        f_past_kill       <= cfg_kill_switch;
        f_past_max_qty    <= cfg_max_order_qty;
        f_past_min_px     <= cfg_min_price;
        f_past_max_px     <= cfg_max_price;
        f_past_max_pos    <= cfg_max_pos_shares;
        f_past_cooldown   <= cooldown_cnt;
        f_past_clear_wr   <= (axil_wr_fire && axil_wr_addr[7:2] == 6'h00 && axil_wr_strb[0] && axil_wr_data[2]);

        if (f_past_valid_rg && f_past_rst_n && rst_n) begin
            // Hold output stable when downstream stalls
            if (f_past_ouch_valid && !f_past_ouch_ready) begin
                assert (ouch_valid);
                assert (ouch_ref_num == f_past_ouch_ref);
            end

            // Any newly emitted order must have passed all 5 risk checks on the prior cycle
            if (!f_past_clear_wr && ouch_valid && (!f_past_ouch_valid || (ouch_ref_num != f_past_ouch_ref))) begin
                assert (f_past_enable);
                assert (!f_past_kill);
                assert (ouch_qty > 32'd0);
                assert (ouch_qty <= f_past_max_qty);
                assert (ouch_price >= f_past_min_px);
                assert (ouch_price <= f_past_max_px);
                assert (exposure_shares <= f_past_max_pos);
                assert (f_past_cooldown == 16'd0);
            end
        end
    end
`endif

endmodule
