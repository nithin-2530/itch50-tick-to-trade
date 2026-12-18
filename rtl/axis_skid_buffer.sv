module axis_skid_buffer #(
    parameter int DATA_WIDTH = 64
) (
    input  logic                  clk,
    input  logic                  rst_n,

    input  logic                  s_valid,
    output logic                  s_ready,
    input  logic [DATA_WIDTH-1:0] s_data,

    output logic                  m_valid,
    input  logic                  m_ready,
    output logic [DATA_WIDTH-1:0] m_data
);

    logic                  out_valid_q;
    logic [DATA_WIDTH-1:0] out_data_q;
    logic                  skid_valid_q;
    logic [DATA_WIDTH-1:0] skid_data_q;

    logic                  s_accept;
    logic                  m_accept;

    // Registered skid flag keeps s_ready isolated from downstream m_ready
    assign s_ready = !skid_valid_q;
    assign m_valid = out_valid_q;
    assign m_data  = out_data_q;

    assign s_accept = s_valid && s_ready;
    assign m_accept = m_valid && m_ready;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_valid_q  <= 1'b0;
            out_data_q   <= '0;
            skid_valid_q <= 1'b0;
            skid_data_q  <= '0;
        end else begin
            if (!out_valid_q) begin
                if (s_accept) begin
                    out_valid_q <= 1'b1;
                    out_data_q  <= s_data;
                end
            end else if (!skid_valid_q) begin
                if (m_accept && s_accept) begin
                    out_valid_q <= 1'b1;
                    out_data_q  <= s_data;
                end else if (m_accept) begin
                    out_valid_q <= 1'b0;
                end else if (s_accept) begin
                    skid_valid_q <= 1'b1;
                    skid_data_q  <= s_data;
                end
            end else begin
                if (m_accept) begin
                    out_data_q   <= skid_data_q;
                    out_valid_q  <= 1'b1;
                    skid_valid_q <= 1'b0;
                end
            end
        end
    end

`ifdef FORMAL
    logic [1:0]            f_cnt;
    logic [DATA_WIDTH-1:0] f_slot0;
    logic [DATA_WIDTH-1:0] f_slot1;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            f_cnt   <= 2'd0;
            f_slot0 <= '0;
            f_slot1 <= '0;
        end else begin
            case ({s_accept, m_accept})
                2'b10: begin
                    if (f_cnt == 2'd0) f_slot0 <= s_data;
                    else               f_slot1 <= s_data;
                    f_cnt <= f_cnt + 2'd1;
                end
                2'b01: begin
                    f_slot0 <= f_slot1;
                    f_cnt   <= f_cnt - 2'd1;
                end
                2'b11: begin
                    if (f_cnt == 2'd1) begin
                        f_slot0 <= s_data;
                    end else begin
                        f_slot0 <= f_slot1;
                        f_slot1 <= s_data;
                    end
                end
                default: ;
            endcase
        end
    end

    always @(posedge clk) begin
        if (rst_n) begin
            assert (f_cnt != 2'd3);
            assert (out_valid_q == (f_cnt != 2'd0));
            assert (skid_valid_q == (f_cnt == 2'd2));
            if (f_cnt != 2'd0) assert (out_data_q == f_slot0);
            if (f_cnt == 2'd2) assert (skid_data_q == f_slot1);
            if (skid_valid_q)  assert (out_valid_q);
        end
    end
`endif

endmodule
