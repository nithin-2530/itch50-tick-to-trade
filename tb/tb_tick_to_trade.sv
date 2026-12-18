`timescale 1ns/1ps

module tb_tick_to_trade;

    logic        clk = 1'b0;
    logic        rst_n;

    logic [63:0] s_axis_tdata;
    logic [7:0]  s_axis_tkeep;
    logic        s_axis_tvalid;
    logic        s_axis_tready;
    logic        s_axis_tlast;

    logic [7:0]  s_axil_awaddr;
    logic        s_axil_awvalid;
    logic        s_axil_awready;
    logic [31:0] s_axil_wdata;
    logic [3:0]  s_axil_wstrb;
    logic        s_axil_wvalid;
    logic        s_axil_wready;
    logic [1:0]  s_axil_bresp;
    logic        s_axil_bvalid;
    logic        s_axil_bready;
    logic [7:0]  s_axil_araddr;
    logic        s_axil_arvalid;
    logic        s_axil_arready;
    logic [31:0] s_axil_rdata;
    logic [1:0]  s_axil_rresp;
    logic        s_axil_rvalid;
    logic        s_axil_rready;

    logic        m_ouch_valid;
    logic        m_ouch_ready;
    logic [1:0]  m_ouch_sym_idx;
    logic        m_ouch_is_buy;
    logic [31:0] m_ouch_qty;
    logic [31:0] m_ouch_price;
    logic [31:0] m_ouch_ref_num;
    logic [47:0] m_ouch_timestamp;
    logic        seq_gap_pulse;

    // 250 MHz FPGA clock (4 ns period)
    always #2 clk = ~clk;

    itch_tick_to_trade_top dut (
        .clk            (clk),
        .rst_n          (rst_n),
        .s_axis_tdata   (s_axis_tdata),
        .s_axis_tkeep   (s_axis_tkeep),
        .s_axis_tvalid  (s_axis_tvalid),
        .s_axis_tready  (s_axis_tready),
        .s_axis_tlast   (s_axis_tlast),
        .s_axil_awaddr  (s_axil_awaddr),
        .s_axil_awvalid (s_axil_awvalid),
        .s_axil_awready (s_axil_awready),
        .s_axil_wdata   (s_axil_wdata),
        .s_axil_wstrb   (s_axil_wstrb),
        .s_axil_wvalid  (s_axil_wvalid),
        .s_axil_wready  (s_axil_wready),
        .s_axil_bresp   (s_axil_bresp),
        .s_axil_bvalid  (s_axil_bvalid),
        .s_axil_bready  (s_axil_bready),
        .s_axil_araddr  (s_axil_araddr),
        .s_axil_arvalid (s_axil_arvalid),
        .s_axil_arready (s_axil_arready),
        .s_axil_rdata   (s_axil_rdata),
        .s_axil_rresp   (s_axil_rresp),
        .s_axil_rvalid  (s_axil_rvalid),
        .s_axil_rready  (s_axil_rready),
        .m_ouch_valid   (m_ouch_valid),
        .m_ouch_ready   (m_ouch_ready),
        .m_ouch_sym_idx (m_ouch_sym_idx),
        .m_ouch_is_buy  (m_ouch_is_buy),
        .m_ouch_qty     (m_ouch_qty),
        .m_ouch_price   (m_ouch_price),
        .m_ouch_ref_num (m_ouch_ref_num),
        .m_ouch_timestamp(m_ouch_timestamp),
        .seq_gap_pulse  (seq_gap_pulse)
    );

    task automatic axil_write(input logic [7:0] addr, input logic [31:0] data);
        bit aw_done, w_done, b_done;
        begin
            aw_done = 0; w_done = 0; b_done = 0;
            @(negedge clk);
            s_axil_awaddr  = addr;
            s_axil_awvalid = 1'b1;
            s_axil_wdata   = data;
            s_axil_wstrb   = 4'hF;
            s_axil_wvalid  = 1'b1;
            s_axil_bready  = 1'b1;
            while (!b_done) begin
                @(posedge clk);
                if (s_axil_awvalid && s_axil_awready) aw_done = 1;
                if (s_axil_wvalid  && s_axil_wready)  w_done  = 1;
                if (s_axil_bvalid  && s_axil_bready)  b_done  = 1;
                @(negedge clk);
                if (aw_done) s_axil_awvalid = 1'b0;
                if (w_done)  s_axil_wvalid  = 1'b0;
                if (b_done)  s_axil_bready  = 1'b0;
            end
        end
    endtask

    task automatic axil_read(input logic [7:0] addr, output logic [31:0] val);
        bit ar_done, r_done;
        begin
            ar_done = 0; r_done = 0;
            @(negedge clk);
            s_axil_araddr  = addr;
            s_axil_arvalid = 1'b1;
            s_axil_rready  = 1'b1;
            while (!r_done) begin
                @(posedge clk);
                if (s_axil_arvalid && s_axil_arready) ar_done = 1;
                if (s_axil_rvalid  && s_axil_rready) begin
                    r_done = 1;
                    val    = s_axil_rdata;
                end
                @(negedge clk);
                if (ar_done) s_axil_arvalid = 1'b0;
                if (r_done)  s_axil_rready  = 1'b0;
            end
        end
    endtask

    // Loaded golden data
    localparam int MAX_BEATS  = 8192;
    localparam int MAX_ORDERS = 1024;

    int          beat_pkt_idx [0:MAX_BEATS-1];
    int          beat_kill    [0:MAX_BEATS-1];
    logic [7:0]  beat_keep    [0:MAX_BEATS-1];
    logic        beat_last    [0:MAX_BEATS-1];
    logic [63:0] beat_data    [0:MAX_BEATS-1];
    int          num_beats    = 0;

    logic [1:0]  exp_sym      [0:MAX_ORDERS-1];
    logic        exp_buy      [0:MAX_ORDERS-1];
    logic [31:0] exp_qty      [0:MAX_ORDERS-1];
    logic [31:0] exp_px       [0:MAX_ORDERS-1];
    int          num_exp_orders = 0;

    int exp_packets = 0, exp_seq_gaps = 0, exp_decoded = 0, exp_ignored = 0;
    int exp_orders_sent = 0, exp_risk_rejects = 0, exp_exposure = 0;
    int exp_sym0_bid = 0, exp_sym0_ask = 0;

    int errors = 0;
    int got_orders = 0;

    // Latency measurement around packet 155 (latency-probe single-message trigger)
    int          cycle_cnt = 0;
    int          probe_tlast_cycle = -1;
    int          probe_ouch_cycle  = -1;

    always @(posedge clk) begin
        if (rst_n) begin
            cycle_cnt <= cycle_cnt + 1;
            if (m_ouch_valid && m_ouch_ready) begin
                if (probe_tlast_cycle >= 0 && probe_ouch_cycle < 0) begin
                    probe_ouch_cycle = cycle_cnt;
                end
                if (got_orders >= num_exp_orders) begin
                    errors++;
                    $display("[ERR] Extra unexpected OUCH order #%0d: sym=%0d buy=%0d qty=%0d px=%0d",
                             got_orders, m_ouch_sym_idx, m_ouch_is_buy, m_ouch_qty, m_ouch_price);
                end else begin
                    if (m_ouch_sym_idx !== exp_sym[got_orders] ||
                        m_ouch_is_buy  !== exp_buy[got_orders] ||
                        m_ouch_qty     !== exp_qty[got_orders] ||
                        m_ouch_price   !== exp_px[got_orders]) begin
                        errors++;
                        $display("[ERR] Order #%0d mismatch: got(sym=%0d buy=%0d qty=%0d px=%0d) exp(sym=%0d buy=%0d qty=%0d px=%0d)",
                                 got_orders, m_ouch_sym_idx, m_ouch_is_buy, m_ouch_qty, m_ouch_price,
                                 exp_sym[got_orders], exp_buy[got_orders], exp_qty[got_orders], exp_px[got_orders]);
                    end
                end
                got_orders++;
            end
        end
    end

    task automatic load_files();
        int fd, rc;
        int p_idx, k_sw, tk, tl;
        logic [63:0] td;
        int es, eb;
        logic [31:0] eq, ep;
        begin
            fd = $fopen("sim_build/packets.hex", "r");
            if (fd == 0) $fatal(1, "Cannot open sim_build/packets.hex");
            while (!$feof(fd)) begin
                rc = $fscanf(fd, "%x %x %x %x %x\n", p_idx, k_sw, tk, tl, td);
                if (rc == 5) begin
                    beat_pkt_idx[num_beats] = p_idx;
                    beat_kill[num_beats]    = k_sw;
                    beat_keep[num_beats]    = tk[7:0];
                    beat_last[num_beats]    = tl[0];
                    beat_data[num_beats]    = td;
                    num_beats++;
                end
            end
            $fclose(fd);

            fd = $fopen("sim_build/expected_orders.hex", "r");
            if (fd == 0) $fatal(1, "Cannot open sim_build/expected_orders.hex");
            while (!$feof(fd)) begin
                rc = $fscanf(fd, "%x %x %x %x\n", es, eb, eq, ep);
                if (rc == 4) begin
                    exp_sym[num_exp_orders] = es[1:0];
                    exp_buy[num_exp_orders] = eb[0];
                    exp_qty[num_exp_orders] = eq;
                    exp_px[num_exp_orders]  = ep;
                    num_exp_orders++;
                end
            end
            $fclose(fd);

            fd = $fopen("sim_build/expected_stats.txt", "r");
            if (fd == 0) $fatal(1, "Cannot open sim_build/expected_stats.txt");
            rc = $fscanf(fd, "packets=%d\n", exp_packets);
            rc = $fscanf(fd, "seq_gaps=%d\n", exp_seq_gaps);
            rc = $fscanf(fd, "decoded=%d\n", exp_decoded);
            rc = $fscanf(fd, "ignored=%d\n", exp_ignored);
            rc = $fscanf(fd, "orders_sent=%d\n", exp_orders_sent);
            rc = $fscanf(fd, "risk_rejects=%d\n", exp_risk_rejects);
            rc = $fscanf(fd, "exposure=%d\n", exp_exposure);
            rc = $fscanf(fd, "sym0_best_bid=%d\n", exp_sym0_bid);
            rc = $fscanf(fd, "sym0_best_ask=%d\n", exp_sym0_ask);
            $fclose(fd);
        end
    endtask

    int cur_kill = 0;
    int b_idx;
    logic [31:0] r_pkts, r_gaps, r_dec, r_ign, r_sent, r_rej, r_exp, r_bid, r_ask;

    initial begin
        `ifdef DUMP_VCD
            $dumpfile("sim_build/tb_tick_to_trade.vcd");
            $dumpvars(0, tb_tick_to_trade);
        `endif

        load_files();

        rst_n          = 1'b0;
        s_axis_tdata   = 64'd0;
        s_axis_tkeep   = 8'd0;
        s_axis_tvalid  = 1'b0;
        s_axis_tlast   = 1'b0;
        s_axil_awaddr  = 8'd0;
        s_axil_awvalid = 1'b0;
        s_axil_wdata   = 32'd0;
        s_axil_wstrb   = 4'd0;
        s_axil_wvalid  = 1'b0;
        s_axil_bready  = 1'b0;
        s_axil_araddr  = 8'd0;
        s_axil_arvalid = 1'b0;
        s_axil_rready  = 1'b0;
        m_ouch_ready   = 1'b1;

        repeat (5) @(posedge clk);
        @(negedge clk);
        rst_n = 1'b1;
        repeat (3) @(posedge clk);

        // Verify CSR readback & enable engine cleanly over AXI4-Lite
        axil_write(8'h00, 32'h0000_0001);

        // Stream all generated MoldUDP64 packets
        for (b_idx = 0; b_idx < num_beats; b_idx++) begin
            // Flush pipeline cleanly whenever kill-switch state transitions
            if (beat_kill[b_idx] != cur_kill) begin
                @(negedge clk);
                s_axis_tvalid = 1'b0;
                repeat (24) @(posedge clk);
                cur_kill = beat_kill[b_idx];
                axil_write(8'h00, cur_kill ? 32'h0000_0003 : 32'h0000_0001);
                repeat (2) @(posedge clk);
            end

            // Flush briefly before packet 155 so cycle-level latency probe is exact
            if (beat_pkt_idx[b_idx] == 155 && (b_idx == 0 || beat_pkt_idx[b_idx-1] != 155)) begin
                @(negedge clk);
                s_axis_tvalid = 1'b0;
                repeat (24) @(posedge clk);
            end

            @(negedge clk);
            s_axis_tdata  = beat_data[b_idx];
            s_axis_tkeep  = beat_keep[b_idx];
            s_axis_tlast  = beat_last[b_idx];
            s_axis_tvalid = 1'b1;

            do begin
                @(posedge clk);
            end while (!(s_axis_tvalid && s_axis_tready));

            if (beat_pkt_idx[b_idx] == 155 && beat_last[b_idx]) begin
                probe_tlast_cycle = cycle_cnt;
            end
        end

        @(negedge clk);
        s_axis_tvalid = 1'b0;
        s_axis_tlast  = 1'b0;
        repeat (40) @(posedge clk);

        // Read back hardware telemetry CSRs via AXI4-Lite
        axil_read(8'h44, r_pkts);
        axil_read(8'h48, r_gaps);
        axil_read(8'h4C, r_dec);
        axil_read(8'h50, r_ign);
        axil_read(8'h54, r_sent);
        axil_read(8'h58, r_rej);
        axil_read(8'h60, r_exp);
        axil_read(8'h64, r_bid);
        axil_read(8'h68, r_ask);

        if (got_orders !== num_exp_orders) begin
            errors++;
            $display("[ERR] Order count mismatch: got=%0d exp=%0d", got_orders, num_exp_orders);
        end
        if (r_pkts != exp_packets)     begin errors++; $display("[ERR] packets: got=%0d exp=%0d", r_pkts, exp_packets); end
        if (r_gaps != exp_seq_gaps)    begin errors++; $display("[ERR] seq_gaps: got=%0d exp=%0d", r_gaps, exp_seq_gaps); end
        if (r_dec  != exp_decoded)     begin errors++; $display("[ERR] decoded: got=%0d exp=%0d", r_dec, exp_decoded); end
        if (r_ign  != exp_ignored)     begin errors++; $display("[ERR] ignored: got=%0d exp=%0d", r_ign, exp_ignored); end
        if (r_sent != exp_orders_sent) begin errors++; $display("[ERR] orders_sent: got=%0d exp=%0d", r_sent, exp_orders_sent); end
        if (r_rej  != exp_risk_rejects)begin errors++; $display("[ERR] risk_rejects: got=%0d exp=%0d", r_rej, exp_risk_rejects); end
        if (r_exp  != exp_exposure)    begin errors++; $display("[ERR] exposure: got=%0d exp=%0d", r_exp, exp_exposure); end
        if (r_bid  != exp_sym0_bid)    begin errors++; $display("[ERR] sym0_bid: got=%0d exp=%0d", r_bid, exp_sym0_bid); end
        if (r_ask  != exp_sym0_ask)    begin errors++; $display("[ERR] sym0_ask: got=%0d exp=%0d", r_ask, exp_sym0_ask); end

        $display("================================================================");
        $display("Packets=%0d SeqGaps=%0d Decoded=%0d Ignored=%0d", r_pkts, r_gaps, r_dec, r_ign);
        $display("OrdersSent=%0d RiskRejects=%0d Exposure=%0d Sym0_BBO=%0d/%0d",
                 r_sent, r_rej, r_exp, r_bid, r_ask);
        if (probe_tlast_cycle >= 0 && probe_ouch_cycle >= 0) begin
            $display("Tick-to-Trade Latency (tlast -> m_ouch_valid): %0d cycles (%0d ns @ 250MHz)",
                     probe_ouch_cycle - probe_tlast_cycle, (probe_ouch_cycle - probe_tlast_cycle) * 4);
        end else begin
            errors++;
            $display("[ERR] Latency probe packet 155 did not trigger OUCH order!");
        end
        $display("================================================================");

        if (errors == 0) begin
            $display("RESULT: PASS");
            $finish;
        end else begin
            $display("RESULT: FAIL (%0d errors)", errors);
            $fatal(1, "Simulation mismatch detected");
        end
    end

endmodule
