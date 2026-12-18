module top_of_book_engine #(
    parameter int NUM_SYMBOLS = 4,
    parameter int NUM_LEVELS  = 8
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        cfg_clear_book,

    // Order book delta from order_table_ht
    input  logic        bk_valid,
    input  logic [1:0]  bk_sym_idx,
    input  logic        bk_is_buy,
    input  logic [31:0] bk_price,
    input  logic [31:0] bk_delta_qty,
    input  logic        bk_is_add,
    input  logic [47:0] bk_timestamp,

    // Registered Top-of-Book snapshot for the updated symbol
    output logic        tob_valid,
    output logic [1:0]  tob_sym_idx,
    output logic        tob_bid_valid,
    output logic [31:0] tob_bid_px,
    output logic [31:0] tob_bid_qty,
    output logic        tob_ask_valid,
    output logic [31:0] tob_ask_px,
    output logic [31:0] tob_ask_qty,
    output logic [47:0] tob_timestamp,

    // Continuous symbol 0 readback for CSR telemetry
    output logic [31:0] sym0_best_bid,
    output logic [31:0] sym0_best_ask
);

    logic [NUM_SYMBOLS-1:0] sym_bid_valid;
    logic [31:0]            sym_bid_px  [0:NUM_SYMBOLS-1];
    logic [31:0]            sym_bid_qty [0:NUM_SYMBOLS-1];
    logic [NUM_SYMBOLS-1:0] sym_ask_valid;
    logic [31:0]            sym_ask_px  [0:NUM_SYMBOLS-1];
    logic [31:0]            sym_ask_qty [0:NUM_SYMBOLS-1];

    genvar s;
    generate
        for (s = 0; s < NUM_SYMBOLS; s = s + 1) begin : gen_books
            tob_symbol_book #(
                .NUM_LEVELS(NUM_LEVELS)
            ) u_sym_book (
                .clk            (clk),
                .rst_n          (rst_n),
                .clear          (cfg_clear_book),
                .upd_valid      (bk_valid && (bk_sym_idx == s[1:0])),
                .upd_is_buy     (bk_is_buy),
                .upd_is_add     (bk_is_add),
                .upd_price      (bk_price),
                .upd_delta      (bk_delta_qty),
                .best_bid_valid (sym_bid_valid[s]),
                .best_bid_px    (sym_bid_px[s]),
                .best_bid_qty   (sym_bid_qty[s]),
                .best_ask_valid (sym_ask_valid[s]),
                .best_ask_px    (sym_ask_px[s]),
                .best_ask_qty   (sym_ask_qty[s])
            );
        end
    endgenerate

    assign sym0_best_bid = sym_bid_px[0];
    assign sym0_best_ask = sym_ask_px[0];

    // Delay by 1 cycle so symbol book updates settle before sampling BBO
    logic        d1_valid;
    logic [1:0]  d1_sym;
    logic [47:0] d1_ts;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            d1_valid      <= 1'b0;
            d1_sym        <= 2'd0;
            d1_ts         <= 48'd0;
            tob_valid     <= 1'b0;
            tob_sym_idx   <= 2'd0;
            tob_bid_valid <= 1'b0;
            tob_bid_px    <= 32'd0;
            tob_bid_qty   <= 32'd0;
            tob_ask_valid <= 1'b0;
            tob_ask_px    <= 32'd0;
            tob_ask_qty   <= 32'd0;
            tob_timestamp <= 48'd0;
        end else if (cfg_clear_book) begin
            d1_valid  <= 1'b0;
            tob_valid <= 1'b0;
        end else begin
            d1_valid <= bk_valid;
            d1_sym   <= bk_sym_idx;
            d1_ts    <= bk_timestamp;

            tob_valid     <= d1_valid;
            tob_sym_idx   <= d1_sym;
            tob_timestamp <= d1_ts;
            tob_bid_valid <= sym_bid_valid[d1_sym];
            tob_bid_px    <= sym_bid_px[d1_sym];
            tob_bid_qty   <= sym_bid_qty[d1_sym];
            tob_ask_valid <= sym_ask_valid[d1_sym];
            tob_ask_px    <= sym_ask_px[d1_sym];
            tob_ask_qty   <= sym_ask_qty[d1_sym];
        end
    end

endmodule
