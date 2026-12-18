module skid_formal (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        s_valid,
    output logic        s_ready,
    input  logic [63:0] s_data,
    output logic        m_valid,
    input  logic        m_ready,
    output logic [63:0] m_data
);

    axis_skid_buffer #(.DATA_WIDTH(64)) dut (
        .clk     (clk),
        .rst_n   (rst_n),
        .s_valid (s_valid),
        .s_ready (s_ready),
        .s_data  (s_data),
        .m_valid (m_valid),
        .m_ready (m_ready),
        .m_data  (m_data)
    );

    logic        f_past_valid = 1'b0;
    logic        past_rst_n;
    logic        past_s_valid;
    logic        past_s_ready;
    logic [63:0] past_s_data;
    logic        past_m_valid;
    logic        past_m_ready;
    logic [63:0] past_m_data;

    always @(*) begin
        if (!f_past_valid) begin
            assume (!rst_n);
        end
    end

    always @(posedge clk) begin
        f_past_valid <= 1'b1;
        past_rst_n   <= rst_n;
        past_s_valid <= s_valid;
        past_s_ready <= s_ready;
        past_s_data  <= s_data;
        past_m_valid <= m_valid;
        past_m_ready <= m_ready;
        past_m_data  <= m_data;

        if (f_past_valid && past_rst_n && rst_n) begin
            // AXI-Stream master stability assumption
            if (past_s_valid && !past_s_ready) begin
                assume (s_valid);
                assume (s_data == past_s_data);
            end
            // Downstream hold assertion
            if (past_m_valid && !past_m_ready) begin
                assert (m_valid);
                assert (m_data == past_m_data);
            end
        end

        if (rst_n) begin
            cover (!s_ready && !m_ready);
            cover (s_ready && past_m_valid && past_m_ready && !m_valid);
        end
    end

endmodule
