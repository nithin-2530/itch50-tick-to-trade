module sync_fifo_fwft #(
    parameter int DATA_WIDTH = 128,
    parameter int ADDR_BITS  = 4
) (
    input  logic                  clk,
    input  logic                  rst_n,
    input  logic                  clear,

    input  logic                  wr_valid,
    output logic                  wr_ready,
    input  logic [DATA_WIDTH-1:0] wr_data,

    output logic                  rd_valid,
    input  logic                  rd_ready,
    output logic [DATA_WIDTH-1:0] rd_data,

    output logic [ADDR_BITS:0]    level
);

    localparam int DEPTH = (1 << ADDR_BITS);

    logic [DATA_WIDTH-1:0] mem [0:DEPTH-1];
    logic [ADDR_BITS-1:0]  wptr;
    logic [ADDR_BITS-1:0]  rptr;
    logic [ADDR_BITS:0]    count;

    logic do_write;
    logic do_read;

    assign wr_ready = (count < DEPTH[ADDR_BITS:0]);
    assign rd_valid = (count != '0);
    assign rd_data  = mem[rptr];
    assign level    = count;

    assign do_write = wr_valid && wr_ready;
    assign do_read  = rd_valid && rd_ready;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wptr  <= '0;
            rptr  <= '0;
            count <= '0;
        end else if (clear) begin
            wptr  <= '0;
            rptr  <= '0;
            count <= '0;
        end else begin
            if (do_write) begin
                mem[wptr] <= wr_data;
                wptr      <= wptr + 1'b1;
            end
            if (do_read) begin
                rptr <= rptr + 1'b1;
            end
            case ({do_write, do_read})
                2'b10: count <= count + 1'b1;
                2'b01: count <= count - 1'b1;
                default: ;
            endcase
        end
    end

endmodule
