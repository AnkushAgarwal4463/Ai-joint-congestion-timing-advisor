module fir_filter #(
    parameter integer DATA_WIDTH  = 8,
    parameter integer COEFF_WIDTH = 8,
    parameter integer TAPS        = 8,
    parameter integer ACC_WIDTH   = 24
)(
    input  wire                         clk,
    input  wire                         rst,
    input  wire                         valid_in,
    input  wire signed [DATA_WIDTH-1:0]  sample_in,

    output reg                          valid_out,
    output reg signed [ACC_WIDTH-1:0]   sample_out
);

    // ========================================================
    // 1. Parameter validation (simulation only)
    //
    // Yosys cannot evaluate $error inside an initial block, so the
    // checks are hidden from synthesis. The flow scripts
    // (scripts/run_fir_flow.sh) validate the same parameters before
    // synthesis, and simulation still runs these checks.
    // ========================================================

`ifndef SYNTHESIS
    initial begin
        if (DATA_WIDTH < 2)
            $error("DATA_WIDTH must be at least 2.");

        if (COEFF_WIDTH < 2)
            $error("COEFF_WIDTH must be at least 2.");

        if (TAPS < 4 || TAPS > 32 || (TAPS % 4) != 0)
            $error("TAPS must be a multiple of 4 between 4 and 32.");

        if (ACC_WIDTH < DATA_WIDTH + COEFF_WIDTH + $clog2(TAPS))
            $error("ACC_WIDTH is too small for this FIR configuration.");
    end
`endif

    // ========================================================
    // 2. Coefficient definition
    //
    // Every tap from 0 to 31 has a fixed, NON-ZERO coefficient.
    // A zero coefficient lets synthesis delete that tap, so a
    // larger TAPS value would silently produce the same netlist.
    // Coefficients 0-11 are unchanged from the earlier version, so
    // TAPS = 4, 8 and 12 synthesize exactly as before.
    // ========================================================

    function signed [COEFF_WIDTH-1:0] get_coeff;

        input integer index;

        begin
            case (index)

                0:  get_coeff =  3;
                1:  get_coeff = -2;
                2:  get_coeff =  5;
                3:  get_coeff =  1;
                4:  get_coeff = -4;
                5:  get_coeff =  6;
                6:  get_coeff =  2;
                7:  get_coeff = -1;
                8:  get_coeff =  1;
                9:  get_coeff = -3;
                10: get_coeff =  4;
                11: get_coeff = -2;

                12: get_coeff =  5;
                13: get_coeff = -3;
                14: get_coeff =  2;
                15: get_coeff =  4;
                16: get_coeff = -6;
                17: get_coeff =  3;
                18: get_coeff = -1;
                19: get_coeff =  2;
                20: get_coeff = -5;
                21: get_coeff =  1;
                22: get_coeff =  6;
                23: get_coeff = -2;
                24: get_coeff =  3;
                25: get_coeff = -4;
                26: get_coeff =  5;
                27: get_coeff =  1;
                28: get_coeff = -3;
                29: get_coeff =  2;
                30: get_coeff = -6;
                31: get_coeff =  4;

                default: get_coeff = 0;

            endcase
        end

    endfunction

    // ========================================================
    // 3. Delay line
    // ========================================================

    reg signed [DATA_WIDTH-1:0] delay_line [0:TAPS-1];

    integer i;

    // ========================================================
    // 4. Multiplication and accumulation
    // ========================================================

    localparam integer PRODUCT_WIDTH =
        DATA_WIDTH + COEFF_WIDTH;

    reg signed [PRODUCT_WIDTH-1:0] product;

    reg signed [ACC_WIDTH-1:0] sum_comb;

    integer k;

    always @(*) begin

        sum_comb = {ACC_WIDTH{1'b0}};

        for (k = 0; k < TAPS; k = k + 1) begin

            product =
                delay_line[k] * get_coeff(k);

            sum_comb =
                sum_comb +
                {{(ACC_WIDTH-PRODUCT_WIDTH){product[PRODUCT_WIDTH-1]}},
                  product};

        end

    end

    // ========================================================
    // 5. Sequential FIR operation
    // ========================================================

    always @(posedge clk) begin

        if (rst) begin

            for (i = 0; i < TAPS; i = i + 1)
                delay_line[i] <= {DATA_WIDTH{1'b0}};

            sample_out <= {ACC_WIDTH{1'b0}};
            valid_out  <= 1'b0;

        end

        else begin

            valid_out <= valid_in;

            if (valid_in) begin

                // Shift input samples through delay line.

                for (i = TAPS-1; i > 0; i = i - 1)
                    delay_line[i] <= delay_line[i-1];

                delay_line[0] <= sample_in;

                // Register current FIR accumulation.

                sample_out <= sum_comb;

            end

        end

    end

endmodule
