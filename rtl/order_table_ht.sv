module order_table_ht (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        cfg_clear_book,

    // Decoded command interface
    input  logic        s_dec_valid,
    output logic        s_dec_ready,
    input  logic [2:0]  s_dec_op,
    input  logic [1:0]  s_dec_sym_idx,
    input  logic        s_dec_is_buy,
    input  logic [63:0] s_dec_ref_a,
    input  logic [63:0] s_dec_ref_b,
    input  logic [31:0] s_dec_shares,
    input  logic [31:0] s_dec_price,
    input  logic [47:0] s_dec_timestamp,

    // Book update delta output
    output logic        bk_valid,
    output logic [1:0]  bk_sym_idx,
    output logic        bk_is_buy,
    output logic [31:0] bk_price,
    output logic [31:0] bk_delta_qty,
    output logic        bk_is_add,
    output logic [47:0] bk_timestamp,

    output logic [31:0] stat_ht_collisions
);

    localparam logic [2:0] OP_ADD     = 3'd1;
    localparam logic [2:0] OP_EXEC    = 3'd2;
    localparam logic [2:0] OP_CANCEL  = 3'd3;
    localparam logic [2:0] OP_DELETE  = 3'd4;
    localparam logic [2:0] OP_REPLACE = 3'd5;
    localparam logic [2:0] OP_REP_INS = 3'd6;

    // Entry layout (131 bits): {order_ref[63:0], price[31:0], qty[31:0], sym_idx[1:0], is_buy}
    localparam int ENTRY_W = 131;

    function automatic logic [7:0] hash8(input logic [63:0] key);
        hash8 = key[7:0]   ^ key[15:8]  ^ key[23:16] ^ key[31:24] ^
                key[39:32] ^ key[47:40] ^ key[55:48] ^ key[63:56];
    endfunction

    // Separate 1D RAM banks without reset so Xilinx synthesis maps them to BRAMs
    logic [ENTRY_W-1:0] mem_w0 [0:255];
    logic [ENTRY_W-1:0] mem_w1 [0:255];
    logic [ENTRY_W-1:0] mem_w2 [0:255];
    logic [ENTRY_W-1:0] mem_w3 [0:255];

    // Valid flags live in FFs for single-cycle reset/clear
    logic [255:0] valid_w0;
    logic [255:0] valid_w1;
    logic [255:0] valid_w2;
    logic [255:0] valid_w3;

    logic [ENTRY_W-1:0] rdata_w0;
    logic [ENTRY_W-1:0] rdata_w1;
    logic [ENTRY_W-1:0] rdata_w2;
    logic [ENTRY_W-1:0] rdata_w3;

    // Stage 1 pipeline registers
    logic        s1_valid;
    logic [2:0]  s1_op;
    logic [1:0]  s1_sym_idx;
    logic        s1_is_buy;
    logic [63:0] s1_ref_a;
    logic [31:0] s1_shares;
    logic [31:0] s1_price;
    logic [47:0] s1_ts;
    logic [7:0]  s1_set;

    // Two-cycle replace controller
    localparam logic [1:0] REP_IDLE   = 2'd0;
    localparam logic [1:0] REP_WAIT_A = 2'd1;
    localparam logic [1:0] REP_INS_S0 = 2'd2;

    logic [1:0]  rep_phase;
    logic [63:0] rep_ref_b_q;
    logic [31:0] rep_shares_q;
    logic [31:0] rep_price_q;
    logic [47:0] rep_ts_q;
    logic [1:0]  rep_sym_q;
    logic        rep_buy_q;

    // 1-cycle RAW forwarding buffer for back-to-back commands hitting the same set
    logic               fwd_valid;
    logic [7:0]         fwd_set;
    logic [1:0]         fwd_way;
    logic [ENTRY_W-1:0] fwd_entry;

    // BRAM port mux signals
    logic [7:0]         raddr;
    logic               we_w0, we_w1, we_w2, we_w3;
    logic [7:0]         waddr;
    logic [ENTRY_W-1:0] wdata;

    // Effective Stage 1 way views after RAW bypass
    logic [ENTRY_W-1:0] eff_w0, eff_w1, eff_w2, eff_w3;
    logic               v0, v1, v2, v3;
    logic [63:0]        ref0, ref1, ref2, ref3;
    logic [31:0]        px0, px1, px2, px3;
    logic [31:0]        qty0, qty1, qty2, qty3;
    logic [1:0]         sym0, sym1, sym2, sym3;
    logic               buy0, buy1, buy2, buy3;

    logic               hit0, hit1, hit2, hit3, any_hit;
    logic [1:0]         hit_way;
    logic [31:0]        hit_px, hit_qty;
    logic [1:0]         hit_sym;
    logic               hit_buy;

    logic               has_free;
    logic [1:0]         free_way;
    logic [31:0]        sub_qty;
    logic               del_entry;
    logic [ENTRY_W-1:0] pack_entry;
    logic [ENTRY_W-1:0] upd_entry;

    assign s_dec_ready = (rep_phase == REP_IDLE);

    // Stage 0 read address selection
    always_comb begin
        if (rep_phase == REP_INS_S0) begin
            raddr = hash8(rep_ref_b_q);
        end else begin
            raddr = hash8(s_dec_ref_a);
        end
    end

    // Dedicated single-port read/write BRAM process per way
    always_ff @(posedge clk) begin
        if (we_w0) mem_w0[waddr] <= wdata;
        rdata_w0 <= mem_w0[raddr];

        if (we_w1) mem_w1[waddr] <= wdata;
        rdata_w1 <= mem_w1[raddr];

        if (we_w2) mem_w2[waddr] <= wdata;
        rdata_w2 <= mem_w2[raddr];

        if (we_w3) mem_w3[waddr] <= wdata;
        rdata_w3 <= mem_w3[raddr];
    end

    // Stage 1 lookup + RAW forwarding
    always_comb begin
        eff_w0 = (fwd_valid && (fwd_set == s1_set) && (fwd_way == 2'd0)) ? fwd_entry : rdata_w0;
        eff_w1 = (fwd_valid && (fwd_set == s1_set) && (fwd_way == 2'd1)) ? fwd_entry : rdata_w1;
        eff_w2 = (fwd_valid && (fwd_set == s1_set) && (fwd_way == 2'd2)) ? fwd_entry : rdata_w2;
        eff_w3 = (fwd_valid && (fwd_set == s1_set) && (fwd_way == 2'd3)) ? fwd_entry : rdata_w3;

        v0 = valid_w0[s1_set];
        v1 = valid_w1[s1_set];
        v2 = valid_w2[s1_set];
        v3 = valid_w3[s1_set];

        ref0 = eff_w0[130:67]; px0 = eff_w0[66:35]; qty0 = eff_w0[34:3]; sym0 = eff_w0[2:1]; buy0 = eff_w0[0];
        ref1 = eff_w1[130:67]; px1 = eff_w1[66:35]; qty1 = eff_w1[34:3]; sym1 = eff_w1[2:1]; buy1 = eff_w1[0];
        ref2 = eff_w2[130:67]; px2 = eff_w2[66:35]; qty2 = eff_w2[34:3]; sym2 = eff_w2[2:1]; buy2 = eff_w2[0];
        ref3 = eff_w3[130:67]; px3 = eff_w3[66:35]; qty3 = eff_w3[34:3]; sym3 = eff_w3[2:1]; buy3 = eff_w3[0];

        hit0 = v0 && (ref0 == s1_ref_a);
        hit1 = v1 && (ref1 == s1_ref_a);
        hit2 = v2 && (ref2 == s1_ref_a);
        hit3 = v3 && (ref3 == s1_ref_a);
        any_hit = hit0 || hit1 || hit2 || hit3;

        hit_way = 2'd0;
        hit_px  = px0;
        hit_qty = qty0;
        hit_sym = sym0;
        hit_buy = buy0;
        if (hit1) begin
            hit_way = 2'd1; hit_px = px1; hit_qty = qty1; hit_sym = sym1; hit_buy = buy1;
        end else if (hit2) begin
            hit_way = 2'd2; hit_px = px2; hit_qty = qty2; hit_sym = sym2; hit_buy = buy2;
        end else if (hit3) begin
            hit_way = 2'd3; hit_px = px3; hit_qty = qty3; hit_sym = sym3; hit_buy = buy3;
        end

        has_free = !v0 || !v1 || !v2 || !v3;
        if      (!v0) free_way = 2'd0;
        else if (!v1) free_way = 2'd1;
        else if (!v2) free_way = 2'd2;
        else          free_way = 2'd3;

        sub_qty   = (s1_shares >= hit_qty) ? hit_qty : s1_shares;
        del_entry = (s1_op == OP_DELETE) || (s1_op == OP_REPLACE) || (s1_shares >= hit_qty);

        pack_entry = {s1_ref_a, s1_price, s1_shares, s1_sym_idx, s1_is_buy};
        upd_entry  = {s1_ref_a, hit_px, hit_qty - sub_qty, hit_sym, hit_buy};

        we_w0 = 1'b0;
        we_w1 = 1'b0;
        we_w2 = 1'b0;
        we_w3 = 1'b0;
        waddr = s1_set;
        wdata = pack_entry;

        if (s1_valid && !cfg_clear_book) begin
            if (s1_op == OP_ADD || s1_op == OP_REP_INS) begin
                if (has_free) begin
                    wdata = pack_entry;
                    case (free_way)
                        2'd0: we_w0 = 1'b1;
                        2'd1: we_w1 = 1'b1;
                        2'd2: we_w2 = 1'b1;
                        2'd3: we_w3 = 1'b1;
                    endcase
                end
            end else if ((s1_op == OP_EXEC || s1_op == OP_CANCEL) && any_hit && !del_entry) begin
                wdata = upd_entry;
                case (hit_way)
                    2'd0: we_w0 = 1'b1;
                    2'd1: we_w1 = 1'b1;
                    2'd2: we_w2 = 1'b1;
                    2'd3: we_w3 = 1'b1;
                endcase
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid_w0           <= 256'd0;
            valid_w1           <= 256'd0;
            valid_w2           <= 256'd0;
            valid_w3           <= 256'd0;
            s1_valid           <= 1'b0;
            s1_op              <= 3'd0;
            s1_sym_idx         <= 2'd0;
            s1_is_buy          <= 1'b0;
            s1_ref_a           <= 64'd0;
            s1_shares          <= 32'd0;
            s1_price           <= 32'd0;
            s1_ts              <= 48'd0;
            s1_set             <= 8'd0;
            rep_phase          <= REP_IDLE;
            rep_ref_b_q        <= 64'd0;
            rep_shares_q       <= 32'd0;
            rep_price_q        <= 32'd0;
            rep_ts_q           <= 48'd0;
            rep_sym_q          <= 2'd0;
            rep_buy_q          <= 1'b0;
            fwd_valid          <= 1'b0;
            fwd_set            <= 8'd0;
            fwd_way            <= 2'd0;
            fwd_entry          <= '0;
            bk_valid           <= 1'b0;
            bk_sym_idx         <= 2'd0;
            bk_is_buy          <= 1'b0;
            bk_price           <= 32'd0;
            bk_delta_qty       <= 32'd0;
            bk_is_add          <= 1'b0;
            bk_timestamp       <= 48'd0;
            stat_ht_collisions <= 32'd0;
        end else if (cfg_clear_book) begin
            valid_w0           <= 256'd0;
            valid_w1           <= 256'd0;
            valid_w2           <= 256'd0;
            valid_w3           <= 256'd0;
            s1_valid           <= 1'b0;
            rep_phase          <= REP_IDLE;
            fwd_valid          <= 1'b0;
            bk_valid           <= 1'b0;
            stat_ht_collisions <= 32'd0;
        end else begin
            bk_valid  <= 1'b0;
            fwd_valid <= 1'b0;

            // Stage 0 launch into Stage 1
            if (rep_phase == REP_INS_S0) begin
                s1_valid   <= 1'b1;
                s1_op      <= OP_REP_INS;
                s1_sym_idx <= rep_sym_q;
                s1_is_buy  <= rep_buy_q;
                s1_ref_a   <= rep_ref_b_q;
                s1_shares  <= rep_shares_q;
                s1_price   <= rep_price_q;
                s1_ts      <= rep_ts_q;
                s1_set     <= hash8(rep_ref_b_q);
                rep_phase  <= REP_IDLE;
            end else if (s_dec_valid && s_dec_ready) begin
                s1_valid   <= 1'b1;
                s1_op      <= s_dec_op;
                s1_sym_idx <= s_dec_sym_idx;
                s1_is_buy  <= s_dec_is_buy;
                s1_ref_a   <= s_dec_ref_a;
                s1_shares  <= s_dec_shares;
                s1_price   <= s_dec_price;
                s1_ts      <= s_dec_timestamp;
                s1_set     <= hash8(s_dec_ref_a);

                if (s_dec_op == OP_REPLACE) begin
                    rep_phase    <= REP_WAIT_A;
                    rep_ref_b_q  <= s_dec_ref_b;
                    rep_shares_q <= s_dec_shares;
                    rep_price_q  <= s_dec_price;
                    rep_ts_q     <= s_dec_timestamp;
                end
            end else begin
                s1_valid <= 1'b0;
            end

            // Stage 1 execution & book delta output
            if (s1_valid) begin
                case (s1_op)
                    OP_ADD, OP_REP_INS: begin
                        if (has_free) begin
                            case (free_way)
                                2'd0: valid_w0[s1_set] <= 1'b1;
                                2'd1: valid_w1[s1_set] <= 1'b1;
                                2'd2: valid_w2[s1_set] <= 1'b1;
                                2'd3: valid_w3[s1_set] <= 1'b1;
                            endcase
                            fwd_valid    <= 1'b1;
                            fwd_set      <= s1_set;
                            fwd_way      <= free_way;
                            fwd_entry    <= pack_entry;
                            bk_valid     <= 1'b1;
                            bk_sym_idx   <= s1_sym_idx;
                            bk_is_buy    <= s1_is_buy;
                            bk_price     <= s1_price;
                            bk_delta_qty <= s1_shares;
                            bk_is_add    <= 1'b1;
                            bk_timestamp <= s1_ts;
                        end else begin
                            stat_ht_collisions <= stat_ht_collisions + 32'd1;
                        end
                    end

                    OP_EXEC, OP_CANCEL, OP_DELETE: begin
                        if (any_hit) begin
                            if (del_entry) begin
                                case (hit_way)
                                    2'd0: valid_w0[s1_set] <= 1'b0;
                                    2'd1: valid_w1[s1_set] <= 1'b0;
                                    2'd2: valid_w2[s1_set] <= 1'b0;
                                    2'd3: valid_w3[s1_set] <= 1'b0;
                                endcase
                            end else begin
                                fwd_valid <= 1'b1;
                                fwd_set   <= s1_set;
                                fwd_way   <= hit_way;
                                fwd_entry <= upd_entry;
                            end
                            bk_valid     <= 1'b1;
                            bk_sym_idx   <= hit_sym;
                            bk_is_buy    <= hit_buy;
                            bk_price     <= hit_px;
                            bk_delta_qty <= (s1_op == OP_DELETE) ? hit_qty : sub_qty;
                            bk_is_add    <= 1'b0;
                            bk_timestamp <= s1_ts;
                        end
                    end

                    OP_REPLACE: begin
                        if (any_hit) begin
                            case (hit_way)
                                2'd0: valid_w0[s1_set] <= 1'b0;
                                2'd1: valid_w1[s1_set] <= 1'b0;
                                2'd2: valid_w2[s1_set] <= 1'b0;
                                2'd3: valid_w3[s1_set] <= 1'b0;
                            endcase
                            bk_valid     <= 1'b1;
                            bk_sym_idx   <= hit_sym;
                            bk_is_buy    <= hit_buy;
                            bk_price     <= hit_px;
                            bk_delta_qty <= hit_qty;
                            bk_is_add    <= 1'b0;
                            bk_timestamp <= s1_ts;
                            rep_sym_q    <= hit_sym;
                            rep_buy_q    <= hit_buy;
                            rep_phase    <= REP_INS_S0;
                        end else begin
                            // Original order wasn't in our watched watchlist
                            rep_phase <= REP_IDLE;
                        end
                    end

                    default: ;
                endcase
            end
        end
    end

endmodule
