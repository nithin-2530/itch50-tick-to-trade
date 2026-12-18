module risk_gate_formal (
    input  logic        clk,
    input  logic        rst_n,

    input  logic [7:0]  s_axil_awaddr,
    input  logic        s_axil_awvalid,
    output logic        s_axil_awready,
    input  logic [31:0] s_axil_wdata,
    input  logic [3:0]  s_axil_wstrb,
    input  logic        s_axil_wvalid,
    output logic        s_axil_wready,
    output logic [1:0]  s_axil_bresp,
    output logic        s_axil_bvalid,
    input  logic        s_axil_bready,
    input  logic [7:0]  s_axil_araddr,
    input  logic        s_axil_arvalid,
    output logic        s_axil_arready,
    output logic [31:0] s_axil_rdata,
    output logic [1:0]  s_axil_rresp,
    output logic        s_axil_rvalid,
    input  logic        s_axil_rready,

    input  logic        tob_valid,
    input  logic [1:0]  tob_sym_idx,
    input  logic        tob_bid_valid,
    input  logic [31:0] tob_bid_px,
    input  logic [31:0] tob_bid_qty,
    input  logic        tob_ask_valid,
    input  logic [31:0] tob_ask_px,
    input  logic [31:0] tob_ask_qty,
    input  logic [47:0] tob_timestamp,

    output logic        ouch_valid,
    input  logic        ouch_ready,
    output logic [1:0]  ouch_sym_idx,
    output logic        ouch_is_buy,
    output logic [31:0] ouch_qty,
    output logic [31:0] ouch_price,
    output logic [31:0] ouch_ref_num,
    output logic [47:0] ouch_timestamp
);

    logic        cfg_clear_book;
    logic [63:0] cfg_sym0, cfg_sym1, cfg_sym2, cfg_sym3;

    risk_gate_and_csr #(.AXI_ADDR_WIDTH(8)) dut (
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
        .stat_packets    (32'd0),
        .stat_seq_gaps   (32'd0),
        .stat_decoded    (32'd0),
        .stat_ignored    (32'd0),
        .sym0_best_bid   (32'd0),
        .sym0_best_ask   (32'd0),
        .tob_valid       (tob_valid),
        .tob_sym_idx     (tob_sym_idx),
        .tob_bid_valid   (tob_bid_valid),
        .tob_bid_px      (tob_bid_px),
        .tob_bid_qty     (tob_bid_qty),
        .tob_ask_valid   (tob_ask_valid),
        .tob_ask_px      (tob_ask_px),
        .tob_ask_qty     (tob_ask_qty),
        .tob_timestamp   (tob_timestamp),
        .ouch_valid      (ouch_valid),
        .ouch_ready      (ouch_ready),
        .ouch_sym_idx    (ouch_sym_idx),
        .ouch_is_buy     (ouch_is_buy),
        .ouch_qty        (ouch_qty),
        .ouch_price      (ouch_price),
        .ouch_ref_num    (ouch_ref_num),
        .ouch_timestamp  (ouch_timestamp)
    );

    logic f_past_valid = 1'b0;
    logic past_rst_n;
    logic past_awvalid, past_awready;
    logic [7:0] past_awaddr;
    logic past_wvalid, past_wready;
    logic [31:0] past_wdata;
    logic [3:0] past_wstrb;
    logic past_arvalid, past_arready;
    logic [7:0] past_araddr;
    logic past_bvalid, past_bready;
    logic past_rvalid, past_rready;

    always @(*) begin
        if (!f_past_valid) assume (!rst_n);
    end

    always @(posedge clk) begin
        f_past_valid <= 1'b1;
        past_rst_n   <= rst_n;
        past_awvalid <= s_axil_awvalid;
        past_awready <= s_axil_awready;
        past_awaddr  <= s_axil_awaddr;
        past_wvalid  <= s_axil_wvalid;
        past_wready  <= s_axil_wready;
        past_wdata   <= s_axil_wdata;
        past_wstrb   <= s_axil_wstrb;
        past_arvalid <= s_axil_arvalid;
        past_arready <= s_axil_arready;
        past_araddr  <= s_axil_araddr;
        past_bvalid  <= s_axil_bvalid;
        past_bready  <= s_axil_bready;
        past_rvalid  <= s_axil_rvalid;
        past_rready  <= s_axil_rready;

        if (f_past_valid && past_rst_n && rst_n) begin
            if (past_awvalid && !past_awready) begin
                assume (s_axil_awvalid && s_axil_awaddr == past_awaddr);
            end
            if (past_wvalid && !past_wready) begin
                assume (s_axil_wvalid && s_axil_wdata == past_wdata && s_axil_wstrb == past_wstrb);
            end
            if (past_arvalid && !past_arready) begin
                assume (s_axil_arvalid && s_axil_araddr == past_araddr);
            end
            if (past_bvalid && !past_bready) assert (s_axil_bvalid);
            if (past_rvalid && !past_rready) assert (s_axil_rvalid);
        end

        if (rst_n) begin
            cover (ouch_valid && ouch_is_buy && ouch_ready);
            cover (ouch_valid && !ouch_is_buy && ouch_ready);
        end
    end

endmodule
