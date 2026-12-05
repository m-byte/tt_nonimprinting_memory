`timescale 1ns/1ps
module gate_tb;
    localparam BANK_BYTES = 16;
    reg clk = 0, rst_n = 0, cs_n = 1, sck = 0, mosi = 0;
    reg [1:0] clear = 0;
    wire [7:0] outputs;
    supply1 power;
    supply0 ground;
    tt_um_m_byte_nonimprinting dut (
        .clk(clk), .rst_n(rst_n), .ena(1'b1), .VPWR(power), .VGND(ground),
        .ui_in({3'b0, clear, mosi, sck, cs_n}), .uo_out(outputs),
        .uio_in(8'b0), .uio_out(), .uio_oe()
    );
    reg run_refresh = 1;
    always #500ms if (run_refresh) clk = ~clk;

    task automatic transfer(input reg [7:0] data, expected);
        reg [7:0] reply;
        for (int i = 7; i >= 0; i--) begin
            mosi = data[i];
            #181ns;
            reply[i] = outputs[3];
            sck = 1;
            #181ns;
            sck = 0;
        end
        if (reply !== expected)
            $fatal(1, "SPI returned %h, expected %h at %t", reply, expected, $time);
    endtask
    task automatic start_frame(input reg [7:0] command, address);
        cs_n = 0;
        #181ns;
        transfer(command, 0);
        transfer(address, 0);
        if (command == 3) transfer(0, 0);
    endtask
    task automatic end_frame;
        #181ns;
        cs_n = 1;
        #181ns;
    endtask
    task automatic check_reset_image;
        start_frame(3, 0);
        for (int i = 1; i <= BANK_BYTES; i++) transfer(0, i);
        transfer(0, 0);
        end_frame();
    endtask
    initial begin
        #200ns;
        clear[0] = 1;
        #200ns;
        clear[0] = 0;
        repeat (6) @(negedge clk);
        #2us;
        rst_n = 1;
        repeat (5) @(negedge clk);
        #2us;
        check_reset_image();
        start_frame(2, BANK_BYTES - 2);
        transfer(8'ha7, 1);
        transfer(8'h5c, 1);
        transfer(8'haa, 3);
        end_frame();
        if (outputs[2] !== 1'b1) $fatal(1, "Missing pending write");
        wait (outputs[2] === 1'b0);
        #2us;
        start_frame(3, BANK_BYTES - 2);
        transfer(0, 8'ha7);
        transfer(0, 8'h5c);
        transfer(0, 0);
        end_frame();
        // A warm controller reset discards the queued byte but preserves
        // every committed row across subsequent refresh edges.
        for (int row = 0; row < BANK_BYTES; row += 2) begin
            start_frame(2, row);
            transfer(8'hc3 ^ row[7:0], 1);
            transfer(8'hc3 ^ (row[7:0] + 8'd1), 1);
            end_frame();
            wait (outputs[2] === 1'b0);
            #2us;
        end
        @(negedge clk);
        run_refresh = 0;
        #2us;
        start_frame(2, 0);
        transfer(8'h77, 1);
        rst_n = 0;
        #2us;
        end_frame();
        if (outputs[2] !== 0) $fatal(1, "Reset kept a queued write");
        rst_n = 1;
        run_refresh = 1;
        repeat (6) @(clk);
        #2us;
        start_frame(3, 0);
        for (int row = 0; row < BANK_BYTES; row++) transfer(0, 8'hc3 ^ row[7:0]);
        end_frame();
        for (int pin = 0; pin < 3; pin++) begin
            for (int level = 0; level < 2; level++) begin
                start_frame(2, 0);
                transfer(8'ha5, 1);
                end_frame();
                wait (outputs[2] === 1'b0);
                if (level) @(posedge clk); else @(negedge clk);
                run_refresh = 0;
                #2us;
                start_frame(3, 0);
                transfer(0, 8'ha5);
                end_frame();
                start_frame(2, 1);
                transfer(8'h96, 1);
                if (outputs[2] !== 1) $fatal(1, "Missing queued write");
                if (pin == 2) rst_n = 0; else clear[pin] = 1;
                if (pin != 2) begin
                    #10ns;
                    clear[pin] = 0;
                end
                #2us;
                if (outputs[3:1] !== 0) $fatal(1, "Clear required a clock");
                // Releasing CLEAR at high refresh re-encodes the erased
                // image in the live phase, even before the interface reopens.
                if (dut.\memory[0].physical[2]  !== ((pin == 2) ^ level[0]) ||
                    dut.\memory[0].physical[0]  !== !level[0])
                    $fatal(1, "Parked source %0d, phase %0d, physical bits %b%b",
                        pin, level, dut.\memory[0].physical[2] , dut.\memory[0].physical[0] );
                end_frame();
                if (pin != 2) clear[pin] = 1;
                #181ns;
                // Hand off to another source while reset is already asserted.
                clear[(pin+1)%2] = 1;
                if (pin == 2) rst_n = 1; else clear[pin] = 0;
                run_refresh = 1;
                repeat (6) @(clk);
                #2us;
                start_frame(3, 0);
                transfer(0, 0);
                end_frame();
                clear = 0;
                repeat (6) @(clk);
                #2us;
                check_reset_image();
            end
        end
        $display("PASS: %0d routed bytes, sequential SPI, FIFO and external resets", BANK_BYTES);
        $finish;
    end
    initial #120s $fatal(1, "Gate-level simulation timed out");
endmodule
