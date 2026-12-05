// SPDX-License-Identifier: Apache-2.0
`timescale 1ns/1ps
`default_nettype none

module tb;
    localparam time REFRESH_HALF = time'(500ms);
    localparam time SPI_HALF = time'(181ns);
    reg clk = 0, refresh_glitch = 0, rst_n = 1;
    reg cs_n = 1, sck = 0, mosi = 0;
    reg clear_a = 0, clear_b = 0;
    wire [7:0] uo_out, uio_out, uio_oe;
    wire [7:0] ui_in = {3'b0, clear_b, clear_a, mosi, sck, cs_n};
    wire miso = uo_out[3], timeout = uo_out[1], pending = uo_out[2];

    reg check_filtered_clock = 0, expected_phase = 0;
    reg check_filtered_reset = 0;

    reg run_refresh = 1;
    always #REFRESH_HALF if (run_refresh) clk = !clk;

    always @(dut.phase) begin
        if (check_filtered_clock && dut.phase !== expected_phase)
            $fatal(1, "An isolated glitch reached the qualified clock");
    end

    always @(dut.filtered_reset) begin
        if (check_filtered_reset && dut.filtered_reset !== 1'b0)
            $fatal(1, "An isolated glitch reached a qualified reset");
    end

    tt_um_m_byte_nonimprinting dut (
        .ui_in(ui_in), .uo_out(uo_out), .uio_in(8'b0), .uio_out(uio_out),
        .uio_oe(uio_oe), .ena(1'b1), .clk(clk ^ refresh_glitch), .rst_n(rst_n)
    );

    always @(posedge dut.storage_erase or posedge dut.refresh_pulse) begin
        #1ns;
        if (dut.storage_erase && dut.memory[0].physical !== 8'h01)
            $fatal(1, "First row lost its physical reset value");
    end

    wire [7:0] physical_rows [0:15];
    for (genvar row = 0; row < 16; row++) begin : check_capture
        assign physical_rows[row] = dut.memory[row].physical;
        // Model one possible power-up pattern before resetting the interface.
        initial begin
            #150ns;
            dut.memory[row].physical = 8'ha5 ^ row[7:0];
        end
        logic [7:0] expected;
        always @(posedge dut.refresh_pulse) begin
            if (!dut.wipe) begin
                expected = dut.drain_ready && 8'(dut.write_address) == dut.memory[row].ROW_CODE
                    ? dut.drain_data[7:0] ^ {8{dut.phase}}
                    : ~dut.memory[row].physical;
                #1ns;
                if (!dut.wipe && dut.memory[row].physical !== expected)
                    $fatal(1, "Row %0d missed its refresh capture", row);
            end
        end
    end

    for (genvar slot = 0; slot < 2; slot++) begin : check_scrub
        always @(posedge dut.write_fifo[slot].scrub) begin
            #1ns;
            if (dut.write_slot[slot] !== '0)
                $fatal(1, "FIFO slot %0d retained its address or data after clear", slot);
        end
    end

    always @(negedge dut.wipe) begin
        if (dut.phase || dut.refresh_pulse)
            $fatal(1, "Storage reset released outside the stable low phase");
    end

    task automatic spi_begin;
        cs_n = 0;
        #SPI_HALF;
    endtask

    task automatic spi_end;
        cs_n = 1;
        #SPI_HALF;
        if (miso || timeout) $fatal(1, "Outputs remained active after CS rose");
    endtask

    task automatic transfer(input logic [7:0] value, output logic [7:0] reply);
        for (int n = 7; n >= 0; n--) begin
            mosi = value[n];
            #SPI_HALF;
            reply[n] = miso;
            sck = 1;
            #SPI_HALF;
            sck = 0;
        end
    endtask

    task automatic expect_transfer(input logic [7:0] value, expected);
        logic [7:0] reply;
        transfer(value, reply);
        if (reply !== expected)
            $fatal(1, "At %t sent %02x and got %02x, expected %02x", $time, value, reply, expected);
    endtask

    task automatic read_start(input logic [7:0] address);
        spi_begin();
        expect_transfer(8'h03, 8'h00);
        expect_transfer(address, 8'h00);
        expect_transfer(8'h00, 8'h00);
    endtask

    task automatic write_start(input logic [7:0] address);
        spi_begin();
        expect_transfer(8'h02, 8'h00);
        expect_transfer(address, 8'h00);
    endtask

    task automatic wait_drained;
        for (int edges = 0; edges < 5 && pending; edges++) begin
            @(clk);
            #200ns;
        end
        if (pending) $fatal(1, "Write FIFO did not drain");
    endtask

    task automatic check_timeout(input bit start_high);
        if (start_high) @(posedge clk);
        else @(negedge clk);
        #350ns;
        read_start(8'h00);
        expect_transfer(8'h00, 8'h12);
        if (timeout) $fatal(1, "Timeout before either refresh edge");
        @(clk);
        #200ns;
        if (timeout) $fatal(1, "Timeout after only one refresh edge");
        @(clk);
        #200ns;
        if (!timeout || miso) $fatal(1, "Missing expiry on second refresh edge");
        if (dut.prefetched !== 8'h00 || dut.shift_out !== 8'h00)
            $fatal(1, "Decoded read storage survived timeout");
        expect_transfer(8'h00, 8'h00);
        spi_end();
    endtask

    task automatic parked_clear(input int source, input bit level);
        logic [7:0] before_reset [0:15];
        write_start(0);
        expect_transfer(8'ha5, 1);
        spi_end();
        wait_drained();
        if (level) @(posedge clk); else @(negedge clk);
        run_refresh = 0;
        #2us;
        if (physical_rows[0] !== (level ? ~8'ha5 : 8'ha5))
            $fatal(1, "Missing dirty row before parked clear");
        write_start(1);
        expect_transfer(8'h96, 1);
        expect_transfer(8'h69, 1);
        if (!pending) $fatal(1, "Missing queued writes before parked clear");
        for (int i = 0; i < dut.BYTE_COUNT; i++) before_reset[i] = physical_rows[i];
        case (source)
            0: clear_a = 1;
            1: clear_b = 1;
            2: rst_n = 0;
        endcase
        // The behavioral filter delays rst_n. Tamper assertions bypass it.
        if (source == 2) #40ns; else #10ns;
        if (!dut.wipe || pending || miso || timeout ||
            dut.write_slot[0] !== '0 || dut.write_slot[1] !== '0)
            $fatal(1, "Parked clear failed to erase the FIFO or abort SPI");
        for (int i = 0; i < dut.BYTE_COUNT; i++)
            if (physical_rows[i] !== (source == 2 ? before_reset[i] : 8'(i+1)))
                $fatal(1, "Parked source %0d corrupted row %0d", source, i);
        clear_a = 0;
        clear_b = 0;
        rst_n = 1;
        #(REFRESH_HALF + 2us);
        if (clk !== level || !dut.wipe) $fatal(1, "Reset released with refresh parked");
        spi_end();
        run_refresh = 1;
        repeat (6) @(clk);
        #2us;
        if (dut.wipe) $fatal(1, "Reset failed to release");
        read_start(0);
        for (int i = 0; i < dut.BYTE_COUNT; i++)
            expect_transfer(0, source == 2 ? before_reset[i] ^ {8{level}} : 8'(i+1));
        spi_end();
    endtask

    initial begin
        #200ns;
        cs_n = 0;
        rst_n = 0;
        #200ns;
        cs_n = 1;
        repeat (4) @(negedge clk);
        rst_n = 1;
        repeat (3) @(negedge clk);
        #1us;

        read_start(0);
        for (int row = 0; row < dut.BYTE_COUNT; row++)
            expect_transfer(0, 8'ha5 ^ row[7:0]);
        spi_end();
        clear_a = 1;
        #10ns;
        clear_a = 0;
        repeat (6) @(clk);
        #2us;
        read_start(8'h00);
        for (int row = 0; row < dut.BYTE_COUNT; row++)
            expect_transfer(8'h00, row[7:0] + 8'd1);
        spi_end();

        // A nonzero start exercises the initial decode, all carries and wrap.
        read_start(8'h17);
        for (int step = 0; step < 257; step++) begin
            logic [7:0] addr;
            addr = 8'h17 + 8'(step);
            expect_transfer(0, int'(addr) < dut.BYTE_COUNT ? addr + 8'd1 : 8'd0);
        end
        spi_end();

        // A queued unmapped write must not alias row zero.
        write_start(8'h80);
        expect_transfer(8'h55, 8'h01);
        spi_end();
        wait_drained();
        read_start(0);
        expect_transfer(0, 1);
        spi_end();

        // A disagreement between the two SPI samples retries the same row.
        spi_begin();
        expect_transfer(8'h03, 0);
        expect_transfer(8'h02, 0);
        fork
            begin
                repeat (2) @(negedge sck);
                force dut.decoded = 8'ha5;
                @(negedge sck);
                release dut.decoded;
            end
            expect_transfer(0, 0);
        join
        expect_transfer(0, 0);
        expect_transfer(0, 8'hff);
        expect_transfer(0, 8'h03);
        expect_transfer(0, 8'h04);
        spi_end();

        // Block prefetch before the dummy byte. Hold it closed across two retries.
        force dut.read_guard = 1'b1;
        read_start(8'h00);
        repeat (2) begin
            expect_transfer(8'h00, 8'h00);
            expect_transfer(8'h00, 8'hff);
        end
        #1ns;
        release dut.read_guard;
        expect_transfer(8'h00, 8'h00);
        expect_transfer(8'h00, 8'hff);
        // Close the guard with address zero cached while its byte shifts out.
        force dut.read_guard = 1'b1;
        expect_transfer(8'h00, 8'h01);
        expect_transfer(8'h00, 8'h00);
        release dut.read_guard;
        expect_transfer(8'h00, 8'hff);
        expect_transfer(8'h00, 8'h02);
        expect_transfer(8'h00, 8'h03);
        spi_end();

        write_start(8'h00);
        expect_transfer(8'h12, 8'h01);
        expect_transfer(8'h34, 8'h01);
        expect_transfer(8'h56, 8'h03);
        if (!pending) $fatal(1, "Write pending did not assert");
        spi_end();

        // Begin a fresh frame before either slot drains. The reservation stays
        // fixed for a byte even when a slot becomes available mid-frame.
        repeat (2) @(clk);
        #200ns;
        write_start(8'h02);
        expect_transfer(8'hff, 8'h03);
        @(clk);
        #200ns;
        expect_transfer(8'hff, 8'h03);
        expect_transfer(8'hff, 8'h01);
        spi_end();
        wait_drained();
        if (dut.write_slot[0] !== '0 || dut.write_slot[1] !== '0)
            $fatal(1, "Committed FIFO slots retained decoded data");

        @(posedge clk);
        #155ns;
        if (dut.memory[0].physical !== ~8'h12)
            $fatal(1, "Storage did not complement in high phase");
        expected_phase = 1;
        check_filtered_clock = 1;
        refresh_glitch = 1;
        #2ns;
        refresh_glitch = 0;
        #40ns;
        check_filtered_clock = 0;
        @(negedge clk);
        #155ns;
        if (dut.memory[0].physical !== 8'h12)
            $fatal(1, "Storage did not restore in low phase");
        expected_phase = 0;
        check_filtered_clock = 1;
        refresh_glitch = 1;
        #2ns;
        refresh_glitch = 0;
        #40ns;
        check_filtered_clock = 0;
        if (dut.phase !== 1'b0 || dut.memory[0].physical !== 8'h12)
            $fatal(1, "A refresh glitch altered the storage");

        check_filtered_reset = 1;
        rst_n = 0;
        #2ns;
        rst_n = 1;
        #40ns;
        check_filtered_reset = 0;

        // Start in the stable low phase and continue the burst across refresh.
        @(negedge clk);
        #(REFRESH_HALF - 10100ns);
        read_start(8'h00);
        expect_transfer(8'h00, 8'h12);
        expect_transfer(8'h00, 8'h34);
        expect_transfer(8'h00, 8'hff);
        expect_transfer(8'h00, 8'h04);
        spi_end();
        if (dut.prefetched !== 8'h00 || dut.shift_out !== 8'h00)
            $fatal(1, "Decoded read storage survived CS release");

        check_timeout(1'b0);
        check_timeout(1'b1);

        // Expiry drops a partial incoming byte and preserves complete writes.
        @(negedge clk);
        #350ns;
        write_start(8'h03);
        expect_transfer(8'h7c, 8'h01);
        mosi = 1;
        #SPI_HALF;
        sck = 1;
        #SPI_HALF;
        sck = 0;
        repeat (2) @(clk);
        #200ns;
        if (!timeout || !miso || dut.shift_in !== 7'h00)
            $fatal(1, "Write timeout failed to clear partial byte");
        spi_end();
        wait_drained();
        #1us;
        read_start(8'h03);
        expect_transfer(8'h00, 8'h7c);
        expect_transfer(8'h00, 8'h05);
        spi_end();

        @(posedge clk);
        #200ns;
        clear_a = 1;
        repeat (5) @(clk);
        #200ns;
        clear_a = 0;
        repeat (5) @(clk);
        #200ns;
        read_start(8'h00);
        for (int row = 0; row < dut.BYTE_COUNT; row++)
            expect_transfer(8'h00, row[7:0] + 8'd1);
        spi_end();

        write_start(8'(dut.BYTE_COUNT - 1));
        expect_transfer(8'h5a, 8'h01);
        spi_end();
        wait_drained();
        @(negedge clk);
        #200ns;
        clear_b = 1;
        repeat (5) @(clk);
        #200ns;
        clear_b = 0;
        repeat (5) @(clk);
        #200ns;
        read_start(8'(dut.BYTE_COUNT - 1));
        expect_transfer(8'h00, 8'(dut.BYTE_COUNT));
        expect_transfer(8'h00, 8'h00);
        spi_end();

        // Write a distinct value to each row, then read the whole bank in one burst.
        for (int row = 0; row < dut.BYTE_COUNT; row += 2) begin
            write_start(row[7:0]);
            expect_transfer(row[7:0] ^ 8'ha5, 8'h01);
            expect_transfer((row[7:0] + 8'd1) ^ 8'ha5, 8'h01);
            spi_end();
            wait_drained();
        end
        read_start(8'h00);
        for (int row = 0; row < dut.BYTE_COUNT; row++)
            expect_transfer(8'h00, row[7:0] ^ 8'ha5);
        expect_transfer(8'h00, 8'h00);
        spi_end();

        for (int source = 2; source >= 0; source--) begin
            parked_clear(source, 0);
            parked_clear(source, 1);
        end
        $display("PASS: %0d addresses, 1 Hz refresh, majority filters, FIFO retry, guard, scrub, and deadlines", dut.BYTE_COUNT);
        $finish;
    end

    initial begin
        #(512 * REFRESH_HALF);
        $fatal(1, "Watchdog expired");
    end
endmodule

`default_nettype wire
