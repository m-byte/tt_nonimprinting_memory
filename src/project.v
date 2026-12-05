// SPDX-License-Identifier: Apache-2.0
`ifdef RTL_SIM
`timescale 1ns/1ps
`endif
`default_nettype none

// Match the powered GF180 cell view used by lint and netlist integration.
`ifdef USE_POWER_PINS
`define TT_NIM_CELL_POWER .VDD(VPWR), .VNW(VPWR), .VSS(VGND), .VPW(VGND),
`else
`define TT_NIM_CELL_POWER
`endif

module tt_um_m_byte_nonimprinting (
`ifdef USE_POWER_PINS
    inout wire VPWR, VGND,
`endif
    input  wire [7:0] ui_in,
    output wire [7:0] uo_out,
    input  wire [7:0] uio_in,
    output wire [7:0] uio_out,
    output wire [7:0] uio_oe,
    input  wire       ena,
    input  wire       clk,
    input  wire       rst_n
);
    parameter integer BYTE_COUNT = 16;  // 1 to 256

    wire phase;
    wire [112:0] tap;
    assign tap[0] = phase;

    // Each tap used by an XOR matches the polarity of its undelayed input.
    genvar i;
    generate
        for (i = 1; i <= 112; i = i + 1) begin : delay_chain
`ifdef RTL_SIM
            assign #1 tap[i] = ~tap[i-1];
`else
            (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__inv_1 delay_cell (
                `TT_NIM_CELL_POWER .I(tap[i-1]), .ZN(tap[i])
            );
`endif
        end
    endgenerate

    // Assert asynchronously. Each stage also sees the external request so
    // even a short valid pulse starts the full release delay at every stage.
    wire tamper = ui_in[3] || ui_in[4];
    wire [32:0] erase_delay;
    assign erase_delay[0] = tamper;
    for (genvar n = 1; n <= 32; n = n+1) begin : erase_stretch
`ifdef RTL_SIM
        assign #1 erase_delay[n] = tamper | erase_delay[n-1];
`else
        (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__or2_1 stage (
            `TT_NIM_CELL_POWER .A1(tamper), .A2(erase_delay[n-1]), .Z(erase_delay[n])
        );
`endif
    end
    wire storage_erase = tamper || erase_delay[32];
    tt_um_m_byte_nonimprinting_majority_filter clock_filter (
`ifdef USE_POWER_PINS
        .VPWR(VPWR), .VGND(VGND),
`endif
        .raw(clk && !storage_erase), .filtered(phase)
    );

    (* keep = 1 *) wire refresh_pulse;
`ifdef RTL_SIM
    assign refresh_pulse = tap[16] ^ tap[32];
`else
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__xor2_4 strobe_xor (
        `TT_NIM_CELL_POWER .A1(tap[16]), .A2(tap[32]), .Z(refresh_pulse)
    );
`endif
    (* keep = 1 *) wire read_guard = phase ^ tap[112];

    wire sck = ui_in[1];
    wire cs_n = ui_in[0];

    wire filtered_reset;
    tt_um_m_byte_nonimprinting_majority_filter reset_filter (
`ifdef USE_POWER_PINS
        .VPWR(VPWR), .VGND(VGND),
`endif
        .raw(!rst_n), .filtered(filtered_reset)
    );
    // A tamper assertion bypasses the glitch filter and both clocks.
    wire clear_request = storage_erase || filtered_reset;
    // Assert even with clk parked. Synchronize release to the rising phase
    // before allowing the delayed falling edge to re-enable the interface.
    (* async_reg = "true" *) reg release_meta, release_armed;
    reg interface_reset_n;
    always @(posedge phase or posedge clear_request) begin
        if (clear_request) begin
            release_meta <= 0;
            release_armed <= 0;
        end else begin
            release_meta <= 1;
            release_armed <= release_meta;
        end
    end
    wire wipe = !interface_reset_n;
    always @(negedge tap[96] or negedge release_armed) begin
        if (!release_armed) interface_reset_n <= 0;
        else interface_reset_n <= 1;
    end
    wire command_clear = cs_n || wipe;
    reg first_edge, expired;
    always @(posedge refresh_pulse or posedge command_clear) begin
        if (command_clear) begin
            first_edge <= 0;
            expired <= 0;
        end else begin
            first_edge <= 1;
            expired <= first_edge;
        end
    end

    wire frame_stop = command_clear || expired;

    localparam [2:0] COMMAND = 0, ADDRESS = 1, READ_DUMMY = 2,
                     READ = 3, WRITE = 4, DONE = 5;
    reg [2:0] state, bit_index;
    reg [6:0] shift_in;
    wire [7:0] address_code;
    reg [7:0] shift_out;
    reg read_advance;
    reg write_command;
    wire [7:0] incoming = {shift_in, ui_in[2]};
    wire read_active = (state == READ_DUMMY || state == READ);

    // Each two-bit twisted-ring shift register represents one base-four digit:
    // 00, 01, 11, 10. The next digit shifts when all lower digits wrap.
    function [7:0] encode_address(input [7:0] binary_address);
        encode_address = binary_address ^ ((binary_address & 8'haa) >> 1);
    endfunction

    // Keep an unmapped code for out-of-range addresses, including queued writes.
    localparam ADDR_WIDTH = BYTE_COUNT == 256 ? 8 : $clog2(BYTE_COUNT + 1);
    localparam [7:0] UNMAPPED_CODE = encode_address(BYTE_COUNT[7:0]);
    wire [ADDR_WIDTH-1:0] bank_address = (address_code >> ADDR_WIDTH) != 0
        ? UNMAPPED_CODE[ADDR_WIDTH-1:0] : address_code[ADDR_WIDTH-1:0];

    // The two FIFO slots alternate. Each side owns its index and request bits.
    // A slot's payload stays stable until the refresh side completes its write.
    reg write_index, drain_index;
    reg [1:0] offered, drained;
    (* async_reg = "true" *) reg [1:0] offered_meta, offered_sync;
    (* async_reg = "true" *) reg [1:0] drained_meta, drained_sync;
    reg reserved, reserved_index;
    wire slot_available = offered[write_index] == drained_sync[write_index];
    wire enqueue = !frame_stop && state == WRITE && bit_index == 3'd7 && reserved;
    wire [ADDR_WIDTH+7:0] write_slot [0:1];
    wire [ADDR_WIDTH+7:0] drain_data = write_slot[drain_index];
    wire drain_ready;
`ifdef RTL_SIM
    assign drain_ready = offered_sync[drain_index] != drained[drain_index];
`else
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__xor2_4 ready_xor (
        `TT_NIM_CELL_POWER .A1(offered_sync[drain_index]), .A2(drained[drain_index]), .Z(drain_ready)
    );
`endif
    wire write_pending = |(offered ^ drained);

    wire load_address = state == ADDRESS && bit_index == 3'd7;
    wire [7:0] start_code = encode_address(incoming);
    wire advance_address = enqueue || (state == READ && bit_index == 0 && read_advance);
    genvar digit;
    generate
        for (digit = 0; digit < 4; digit = digit + 1) begin : burst_address
            reg [1:0] position;
            localparam [7:0] LOWER_MASK = (1 << (2*digit)) - 1;
            wire advance = advance_address && (address_code & LOWER_MASK) == (8'haa & LOWER_MASK);
            always @(posedge sck or posedge frame_stop) begin
                if (frame_stop) position <= 2'b00;
                else if (load_address) position <= start_code[2*digit +: 2];
                else if (advance) position <= {position[0], !position[1]};
            end
            assign address_code[2*digit +: 2] = position;
        end
    endgenerate

    always @(posedge sck or posedge wipe) begin
        if (wipe) begin
            offered <= 0;
            write_index <= 0;
            drained_meta <= 0;
            drained_sync <= 0;
        end else begin
            drained_meta <= drained;
            drained_sync <= drained_meta;
            if (enqueue) begin
                offered[write_index] <= !offered[write_index];
                write_index <= !write_index;
            end
        end
    end

    genvar slot;
    generate
        for (slot = 0; slot < 2; slot = slot + 1) begin : write_fifo
            localparam SLOT = (slot != 0);
            wire in_use = offered[slot] != drained[slot];
            wire slot_reserved = reserved && reserved_index == SLOT;
            // The reservation releases clear before the last bit's enqueue edge.
            wire scrub = wipe || (!slot_reserved && !in_use);
            reg [ADDR_WIDTH+7:0] payload;
            always @(posedge sck or posedge scrub) begin
                if (scrub)
                    payload <= 0;
                else if (enqueue && write_index == SLOT)
                    payload <= {bank_address, incoming};
            end
            assign write_slot[slot] = payload;
        end
    endgenerate

    wire [ADDR_WIDTH-1:0] write_address = drain_data[ADDR_WIDTH+7:8];
    // The filtered input level is the encoding for the upcoming capture.
    // The strobe follows it through the delay taps on both clock edges.
    wire [7:0] physical_write, read_phase;
`ifdef RTL_SIM
    assign physical_write = drain_data[7:0] ^ {8{phase}};
    assign read_phase = {8{phase}};
`else
    wire io_phase;
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__buf_8 phase_driver (`TT_NIM_CELL_POWER .I(phase), .Z(io_phase));
    for (genvar g = 0; g < 2; g = g+1) begin : phase_group
        wire write_level, read_level;
        (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__buf_4 write_driver (`TT_NIM_CELL_POWER .I(io_phase), .Z(write_level));
        (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__buf_4 read_driver (`TT_NIM_CELL_POWER .I(io_phase), .Z(read_level));
        for (genvar b = 0; b < 4; b = b+1) begin : write_bit
            (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__xor2_4 encode (
                `TT_NIM_CELL_POWER .A1(write_level), .A2(drain_data[4*g+b]), .Z(physical_write[4*g+b])
            );
        end
        assign read_phase[4*g+:4] = {4{read_level}};
    end
`endif

    always @(posedge refresh_pulse or posedge wipe) begin
        if (wipe) begin
            offered_meta <= 0;
            offered_sync <= 0;
        end else begin
            offered_meta <= offered;
            offered_sync <= offered_meta;
        end
    end

    always @(posedge refresh_pulse or posedge wipe) begin
        if (wipe) begin
            drained <= 0;
            drain_index <= 0;
        end else if (drain_ready) begin
            drained[drain_index] <= !drained[drain_index];
            drain_index <= !drain_index;
        end
    end

    wire [BYTE_COUNT-1:0] selected;
    wire [BYTE_COUNT-1:0] read_term [0:7];
    wire [7:0] physical_byte;
    `ifndef RTL_SIM
    // Each branch drives at most four row enables. The FIFO acknowledgement
    // takes its signal directly from drain_ready.
    localparam integer READY_GROUPS = BYTE_COUNT < 5 ? BYTE_COUNT : 5;
    wire ready_trunk;
    wire [READY_GROUPS-1:0] group_ready;
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__buf_8 ready_root (
        `TT_NIM_CELL_POWER .I(drain_ready), .Z(ready_trunk)
    );
    for (genvar g = 0; g < READY_GROUPS; g = g+1) begin : ready_group
        (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__buf_8 branch (
            `TT_NIM_CELL_POWER .I(ready_trunk), .Z(group_ready[g])
        );
    end
    wire [(BYTE_COUNT+3)/4-1:0] local_reset_n;
    for (genvar g = 0; g < (BYTE_COUNT+3)/4; g = g+1) begin : reset_group
        (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__buf_8 branch (`TT_NIM_CELL_POWER .I(!storage_erase), .Z(local_reset_n[g]));
    end
    wire [7:0] local_data [0:(BYTE_COUNT+5)/6-1];
    for (genvar g = 0; g < (BYTE_COUNT+5)/6; g = g+1) begin : data_group
        for (genvar b = 0; b < 8; b = b+1) begin : bit_driver
            (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__buf_4 branch (`TT_NIM_CELL_POWER .I(physical_write[b]), .Z(local_data[g][b]));
        end
    end
    `endif
    genvar row, bit_number;
    generate
        for (row = 0; row < BYTE_COUNT; row = row + 1) begin : memory
            localparam [7:0] ROW_ADDRESS = row[7:0];
            localparam [7:0] ROW_CODE = encode_address(ROW_ADDRESS);
            assign selected[row] = bank_address == ROW_CODE[ADDR_WIDTH-1:0];
            localparam [7:0] RESET_BYTE = ROW_ADDRESS + 8'd1;
`ifdef RTL_SIM
            wire write_row = drain_ready && write_address == ROW_CODE[ADDR_WIDTH-1:0];
            reg [7:0] physical;
            always @(posedge refresh_pulse or posedge storage_erase) begin
                if (storage_erase) physical <= RESET_BYTE;
                else physical <= write_row ? physical_write : ~physical;
            end

`else
            wire [7:0] physical;
            wire local_select;
            (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__and2_4 select_driver (
                `TT_NIM_CELL_POWER .A1(group_ready[(row * READY_GROUPS) / BYTE_COUNT]), .A2(write_address == ROW_CODE[ADDR_WIDTH-1:0]), .Z(local_select)
            );
            // Each GF180 scan flip-flop includes the normal/write data mux.
            for (genvar b = 0; b < 8; b = b + 1) begin : storage
                if (RESET_BYTE[b]) begin : preset
                    gf180mcu_fd_sc_mcu7t5v0__sdffsnq_2 ff (
                        `TT_NIM_CELL_POWER .CLK(refresh_pulse), .SETN(local_reset_n[row/4]), .D(~physical[b]),
                        .SE(local_select), .SI(local_data[row/6][b]), .Q(physical[b])
                    );
                end else begin : clear_bit
                    gf180mcu_fd_sc_mcu7t5v0__sdffrnq_2 ff (
                        `TT_NIM_CELL_POWER .CLK(refresh_pulse), .RN(local_reset_n[row/4]), .D(~physical[b]),
                        .SE(local_select), .SI(local_data[row/6][b]), .Q(physical[b])
                    );
                end
            end
`endif
            for (bit_number = 0; bit_number < 8; bit_number = bit_number + 1) begin : read_bit
                assign read_term[bit_number][row] = physical[bit_number] & selected[row];
            end
        end
        for (bit_number = 0; bit_number < 8; bit_number = bit_number + 1) begin : read_column
            assign physical_byte[bit_number] = |read_term[bit_number];
        end
    endgenerate

    wire [7:0] decoded;
    wire address_valid = |selected;
    for (genvar b = 0; b < 8; b = b+1) begin : read_decode
        wire logical_bit;
`ifdef RTL_SIM
        assign logical_bit = physical_byte[b] ^ read_phase[b];
`else
        (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__xor2_2 read_xor (
            `TT_NIM_CELL_POWER .A1(physical_byte[b]), .A2(read_phase[b]), .Z(logical_bit)
        );
`endif
        assign decoded[b] = address_valid && logical_bit;
    end
    // Take two observations four SCK periods apart. Only the first byte
    // feeds the transmitter. A refresh during either observation can cause
    // a retry; matching observations are required before advancing.
    reg [7:0] prefetched;
    reg first_unguarded, prefetch_hit;
    always @(posedge sck or posedge frame_stop) begin
        if (frame_stop) begin
            prefetched <= 0;
            first_unguarded <= 0;
            prefetch_hit <= 0;
        end else if (read_active) begin
            if (bit_index == 3'd2) begin
                prefetched <= decoded;
                first_unguarded <= !read_guard;
                prefetch_hit <= 0;
            end else if (bit_index == 3'd6) begin
                prefetch_hit <= (first_unguarded || !read_guard) && prefetched == decoded;
            end
        end
    end

    // Retain the command through expiry for the write-timeout status.
    always @(posedge sck or posedge command_clear) begin
        if (command_clear) write_command <= 0;
        else if (!expired && state == COMMAND && bit_index == 3'd7)
            write_command <= incoming == 8'h02;
    end

    always @(posedge sck or posedge frame_stop) begin
        if (frame_stop) begin
            state <= COMMAND;
            bit_index <= 0;
            shift_in <= 0;
        end else begin
            bit_index <= bit_index + 1'b1;
            shift_in <= bit_index == 3'd7 || read_active ? 7'b0 : incoming[6:0];
            if (bit_index == 3'd7) begin
                case (state)
                    COMMAND: begin
                        state <= (incoming == 8'h02 || incoming == 8'h03) ? ADDRESS : DONE;
                    end
                    ADDRESS: begin
                        state <= write_command ? WRITE : READ_DUMMY;
                    end
                    READ_DUMMY: state <= READ;
                    default: begin end
                endcase
            end
        end
    end

    // Reserve the write slot when its status byte starts shifting out.
    reg wait_suffix;
    always @(negedge sck or posedge frame_stop) begin
        if (frame_stop) begin
            shift_out <= 0;
            read_advance <= 0;
            wait_suffix <= 0;
            reserved <= 0;
            reserved_index <= 0;
        end else if (bit_index == 0) begin
            read_advance <= state == READ && !wait_suffix && prefetch_hit;
            reserved <= state == WRITE && slot_available;
            reserved_index <= write_index;
            case (state)
                READ: begin
                    if (wait_suffix) begin
                        shift_out <= 8'hff;
                        wait_suffix <= 0;
                    end else if (prefetch_hit) begin
                        shift_out <= prefetched;
                    end else begin
                        shift_out <= 0;
                        wait_suffix <= 1;
                    end
                end
                WRITE: shift_out <= slot_available ? 8'h01 : 8'h03;
                default: shift_out <= 0;
            endcase
        end else begin
            shift_out <= {shift_out[6:0], 1'b0};
        end
    end

    wire miso = !cs_n && !wipe && (expired ? write_command : shift_out[7]);
    assign uo_out = {4'b0, miso, write_pending, (!cs_n && expired), 1'b0};
    assign uio_out = 0;
    assign uio_oe = 0;
    wire _unused = &{ena, uio_in, ui_in[7:5], 1'b0};
endmodule

module tt_um_m_byte_nonimprinting_majority_filter (
`ifdef USE_POWER_PINS
    inout wire VPWR, VGND,
`endif
    input  wire raw,
    output wire filtered
);
    wire [16:0] tap;
    assign tap[0] = raw;

    genvar i;
    generate
        for (i = 1; i <= 16; i = i + 1) begin : filter_delay
`ifdef RTL_SIM
            assign #1 tap[i] = ~tap[i-1];
`else
            (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__inv_1 delay_cell (
                `TT_NIM_CELL_POWER .I(tap[i-1]), .ZN(tap[i])
            );
`endif
        end
    endgenerate

    // The filter output changes when at least two taps agree on the new level.
`ifdef RTL_SIM
    assign filtered = (tap[0] & tap[8]) | (tap[0] & tap[16]) | (tap[8] & tap[16]);
`else
    wire early_pair_n, outer_pair_n, late_pair_n;
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__nand2_1 early_pair (
        `TT_NIM_CELL_POWER .A1(tap[0]), .A2(tap[8]), .ZN(early_pair_n)
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__nand2_1 outer_pair (
        `TT_NIM_CELL_POWER .A1(tap[0]), .A2(tap[16]), .ZN(outer_pair_n)
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__nand2_1 late_pair (
        `TT_NIM_CELL_POWER .A1(tap[8]), .A2(tap[16]), .ZN(late_pair_n)
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__nand3_4 majority (
        `TT_NIM_CELL_POWER .A1(early_pair_n), .A2(outer_pair_n), .A3(late_pair_n), .ZN(filtered)
    );
`endif
endmodule

`undef TT_NIM_CELL_POWER
`default_nettype wire
