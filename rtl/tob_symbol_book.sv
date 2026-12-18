module tob_symbol_book #(
    parameter int NUM_LEVELS = 8
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        clear,

    input  logic        upd_valid,
    input  logic        upd_is_buy,
    input  logic        upd_is_add,
    input  logic [31:0] upd_price,
    input  logic [31:0] upd_delta,

    output logic        best_bid_valid,
    output logic [31:0] best_bid_px,
    output logic [31:0] best_bid_qty,
    output logic        best_ask_valid,
    output logic [31:0] best_ask_px,
    output logic [31:0] best_ask_qty
);

    logic [31:0]           bid_px  [0:NUM_LEVELS-1];
    logic [31:0]           bid_qty [0:NUM_LEVELS-1];
    logic [NUM_LEVELS-1:0] bid_val;

    logic [31:0]           ask_px  [0:NUM_LEVELS-1];
    logic [31:0]           ask_qty [0:NUM_LEVELS-1];
    logic [NUM_LEVELS-1:0] ask_val;

    integer i_scan;
    integer i_ff;
    integer i_bbo;

    // Price-match and slot-allocation helper signals
    logic        bid_hit, bid_has_free;
    logic [2:0]  bid_hit_idx, bid_free_idx, bid_worst_idx;
    logic [31:0] bid_worst_px;

    logic        ask_hit, ask_has_free;
    logic [2:0]  ask_hit_idx, ask_free_idx, ask_worst_idx;
    logic [31:0] ask_worst_px;

    always_comb begin
        bid_hit       = 1'b0;
        bid_hit_idx   = 3'd0;
        bid_has_free  = 1'b0;
        bid_free_idx  = 3'd0;
        bid_worst_idx = 3'd0;
        bid_worst_px  = 32'hFFFF_FFFF;

        ask_hit       = 1'b0;
        ask_hit_idx   = 3'd0;
        ask_has_free  = 1'b0;
        ask_free_idx  = 3'd0;
        ask_worst_idx = 3'd0;
        ask_worst_px  = 32'd0;

        for (i_scan = NUM_LEVELS - 1; i_scan >= 0; i_scan = i_scan - 1) begin
            if (bid_val[i_scan] && (bid_px[i_scan] == upd_price)) begin
                bid_hit     = 1'b1;
                bid_hit_idx = i_scan[2:0];
            end
            if (!bid_val[i_scan]) begin
                bid_has_free = 1'b1;
                bid_free_idx = i_scan[2:0];
            end
            if (bid_val[i_scan] && (bid_px[i_scan] <= bid_worst_px)) begin
                bid_worst_px  = bid_px[i_scan];
                bid_worst_idx = i_scan[2:0];
            end

            if (ask_val[i_scan] && (ask_px[i_scan] == upd_price)) begin
                ask_hit     = 1'b1;
                ask_hit_idx = i_scan[2:0];
            end
            if (!ask_val[i_scan]) begin
                ask_has_free = 1'b1;
                ask_free_idx = i_scan[2:0];
            end
            if (ask_val[i_scan] && (ask_px[i_scan] >= ask_worst_px)) begin
                ask_worst_px  = ask_px[i_scan];
                ask_worst_idx = i_scan[2:0];
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bid_val <= '0;
            ask_val <= '0;
            for (i_ff = 0; i_ff < NUM_LEVELS; i_ff = i_ff + 1) begin
                bid_px[i_ff]  <= 32'd0;
                bid_qty[i_ff] <= 32'd0;
                ask_px[i_ff]  <= 32'd0;
                ask_qty[i_ff] <= 32'd0;
            end
        end else if (clear) begin
            bid_val <= '0;
            ask_val <= '0;
            for (i_ff = 0; i_ff < NUM_LEVELS; i_ff = i_ff + 1) begin
                bid_px[i_ff]  <= 32'd0;
                bid_qty[i_ff] <= 32'd0;
                ask_px[i_ff]  <= 32'd0;
                ask_qty[i_ff] <= 32'd0;
            end
        end else if (upd_valid && (upd_delta != 32'd0)) begin
            if (upd_is_buy) begin
                if (upd_is_add) begin
                    if (bid_hit) begin
                        bid_qty[bid_hit_idx] <= bid_qty[bid_hit_idx] + upd_delta;
                    end else if (bid_has_free) begin
                        bid_val[bid_free_idx] <= 1'b1;
                        bid_px[bid_free_idx]  <= upd_price;
                        bid_qty[bid_free_idx] <= upd_delta;
                    end else if (upd_price > bid_worst_px) begin
                        bid_val[bid_worst_idx] <= 1'b1;
                        bid_px[bid_worst_idx]  <= upd_price;
                        bid_qty[bid_worst_idx] <= upd_delta;
                    end
                end else if (bid_hit) begin
                    if (bid_qty[bid_hit_idx] <= upd_delta) begin
                        bid_val[bid_hit_idx] <= 1'b0;
                        bid_qty[bid_hit_idx] <= 32'd0;
                    end else begin
                        bid_qty[bid_hit_idx] <= bid_qty[bid_hit_idx] - upd_delta;
                    end
                end
            end else begin
                if (upd_is_add) begin
                    if (ask_hit) begin
                        ask_qty[ask_hit_idx] <= ask_qty[ask_hit_idx] + upd_delta;
                    end else if (ask_has_free) begin
                        ask_val[ask_free_idx] <= 1'b1;
                        ask_px[ask_free_idx]  <= upd_price;
                        ask_qty[ask_free_idx] <= upd_delta;
                    end else if (upd_price < ask_worst_px) begin
                        ask_val[ask_worst_idx] <= 1'b1;
                        ask_px[ask_worst_idx]  <= upd_price;
                        ask_qty[ask_worst_idx] <= upd_delta;
                    end
                end else if (ask_hit) begin
                    if (ask_qty[ask_hit_idx] <= upd_delta) begin
                        ask_val[ask_hit_idx] <= 1'b0;
                        ask_qty[ask_hit_idx] <= 32'd0;
                    end else begin
                        ask_qty[ask_hit_idx] <= ask_qty[ask_hit_idx] - upd_delta;
                    end
                end
            end
        end
    end

    // Top-of-book scan across the 8 price levels
    always_comb begin
        best_bid_valid = 1'b0;
        best_bid_px    = 32'd0;
        best_bid_qty   = 32'd0;

        best_ask_valid = 1'b0;
        best_ask_px    = 32'hFFFF_FFFF;
        best_ask_qty   = 32'd0;

        for (i_bbo = 0; i_bbo < NUM_LEVELS; i_bbo = i_bbo + 1) begin
            if (bid_val[i_bbo] && (!best_bid_valid || (bid_px[i_bbo] > best_bid_px))) begin
                best_bid_valid = 1'b1;
                best_bid_px    = bid_px[i_bbo];
                best_bid_qty   = bid_qty[i_bbo];
            end
            if (ask_val[i_bbo] && (!best_ask_valid || (ask_px[i_bbo] < best_ask_px))) begin
                best_ask_valid = 1'b1;
                best_ask_px    = ask_px[i_bbo];
                best_ask_qty   = ask_qty[i_bbo];
            end
        end
        if (!best_ask_valid) begin
            best_ask_px = 32'd0;
        end
    end

endmodule
