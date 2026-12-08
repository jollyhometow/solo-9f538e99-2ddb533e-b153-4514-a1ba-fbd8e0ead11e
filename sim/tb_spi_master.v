//==============================================================================
// tb_spi_master.v
//
// Icarus Verilog testbench for spi_master.
//
// Attached device: SPI SRAM-style slave. MOSI bytes are shifted in at the
// rising SCLK edge (MSB first); after an opcode 0x03 plus an address byte,
// the slave streams sram_mem[addr..] back on MISO, updated at the falling
// SCLK edge. A CS high->low resets the per-frame command channel.
//
// Scenarios (the project's SRAM consecutive-read use cases):
//   1. back-to-back frames with 1-byte and 8-byte counts
//   2. explicit 1-byte / 8-byte frame length and Mode-0 protocol checks
//   3. cross-frame backlog: reader stalls, SCLK stops between bytes with
//      CS low / SCLK low, then resumes and finishes the current frame
//   4. mid-frame reset: abort, flush RX buffer, CS high, SCLK low
//
// Outputs:
//   - VCD (when +VCD), default results/wave.vcd
//   - cycle-by-cycle text trace, path from +TRACE_FILE=...
//   - pass/fail summary, path from +SUMMARY_FILE=...
//==============================================================================

`timescale 1ns/1ps

module tb_spi_master;

    localparam integer CLK_PERIOD = 10;     // 100 MHz
    localparam integer CLK_DIV    = 4;      // SCLK half-period = 40 ns

    reg         clk = 1'b0;
    reg         rst_n = 1'b0;

    // Request channel
    reg         req_valid = 1'b0;
    wire        req_ready;
    reg  [63:0] req_data = 64'd0;
    reg  [3:0]  req_len = 4'd0;

    // SPI bus
    wire        spi_cs_n;
    wire        spi_sclk;
    wire        spi_mosi;
    wire        spi_miso;

    // RX stream
    wire        rx_valid;
    wire [7:0]  rx_data;
    reg         rx_ready = 1'b0;

    integer     trace_fd = 0;
    integer     summary_fd = 0;
    integer     cycle = 0;
    integer     errors = 0;
    integer     checks = 0;
    integer     sclk_edges = 0;
    integer     cs_fall_count = 0;
    reg         prev_cs = 1'b1;

    // ------------------------------------------------------------------
    // DUT
    // ------------------------------------------------------------------
    spi_master #(.CLK_DIV(CLK_DIV)) dut (
        .clk       (clk),
        .rst_n     (rst_n),
        .req_valid (req_valid),
        .req_ready (req_ready),
        .req_data  (req_data),
        .req_len   (req_len),
        .spi_cs_n  (spi_cs_n),
        .spi_sclk  (spi_sclk),
        .spi_mosi  (spi_mosi),
        .spi_miso  (spi_miso),
        .rx_valid  (rx_valid),
        .rx_data   (rx_data),
        .rx_ready  (rx_ready)
    );

    // ------------------------------------------------------------------
    // SPI SRAM-style slave
    // ------------------------------------------------------------------
    reg [7:0] sram_mem [0:255];
    reg [7:0] slv_mosi_shift;
    reg [7:0] slv_miso_shift;
    reg [3:0] slv_bit_cnt;      // 0..8 rising edges handled in the byte
    reg [7:0] slv_byte_cnt;     // bytes completed in the current CS window
    reg [7:0] slv_addr;
    reg       slv_read_mode;
    reg       slv_boundary_f;   // pulse: next falling SCLK is a byte boundary

    integer k;
    initial begin
        for (k = 0; k < 256; k = k + 1)
            sram_mem[k] = k[7:0];   // mem[i] = i, easy expected data
    end

    // CS edge: reset the per-frame command channel
    always @(negedge spi_cs_n) begin
        slv_bit_cnt    <= 4'd0;
        slv_byte_cnt   <= 8'd0;
        slv_read_mode  <= 1'b0;
        slv_addr       <= 8'd0;
        slv_miso_shift <= 8'h00;
        slv_boundary_f <= 1'b0;
    end

    // Rising SCLK: sample MOSI, MSB first. At the 8th edge the byte is
    // complete: decode the channel, advance the address, and raise a pulse
    // so the immediately following falling edge loads the next MISO byte
    // without shifting it. NBA keeps MISO stable for the master's sampling.
    always @(posedge spi_sclk) begin
        slv_boundary_f <= 1'b0;
        slv_mosi_shift <= {slv_mosi_shift[6:0], spi_mosi};
        slv_bit_cnt    <= slv_bit_cnt + 4'd1;
        if (slv_bit_cnt == 4'd7) begin
            slv_bit_cnt    <= 4'd0;
            slv_byte_cnt   <= slv_byte_cnt + 8'd1;
            slv_boundary_f <= 1'b1;
            if (slv_byte_cnt == 8'd0) begin
                if ({slv_mosi_shift[6:0], spi_mosi} == 8'h03)
                    slv_read_mode <= 1'b1;              // read opcode
            end else if (slv_byte_cnt == 8'd1) begin
                slv_addr <= {slv_mosi_shift[6:0], spi_mosi};
                // First MISO data byte is loaded at the boundary falling
                // edge (see below), not here.
            end else if (slv_read_mode) begin
                // Completed one data byte: point at the next address
                slv_addr <= slv_addr + 8'd1;
            end else begin
                // Write channel (not used by read tests)
                sram_mem[slv_addr] <= {slv_mosi_shift[6:0], spi_mosi};
            end
        end
    end

    // Falling SCLK: at a byte boundary in a read frame, load the memory
    // byte that will be driven next (no shift); otherwise shift the current
    // MISO byte left, MSB first. The boundary after the address byte loads
    // the first data byte; later boundaries load subsequent bytes.
    always @(negedge spi_sclk) begin
        if (slv_boundary_f && slv_read_mode &&
            (slv_byte_cnt >= 8'd1))
            slv_miso_shift <= sram_mem[slv_addr];
        else
            slv_miso_shift <= {slv_miso_shift[6:0], 1'b0};
    end

    assign spi_miso = spi_cs_n ? 1'b0 : slv_miso_shift[7];

    // ------------------------------------------------------------------
    // Clock / counters
    // ------------------------------------------------------------------
    always #(CLK_PERIOD/2) clk = ~clk;

    always @(posedge spi_sclk) sclk_edges = sclk_edges + 1;
    always @(negedge spi_cs_n) cs_fall_count = cs_fall_count + 1;

    // ------------------------------------------------------------------
    // Cycle-by-cycle trace of bus and handshake signals
    // ------------------------------------------------------------------
    reg prev_sclk, prev_rxv;

    task automatic log_trace;
        begin
            if (trace_fd != 0) begin
            $fdisplay(trace_fd,
                "t=%05t cyc=%04d cs=%b sclk=%b mosi=%b miso=%b | reqv=%b reqrdy=%b rxv=%b rxd=0x%02h rxrdy=%b fcnt=%0d state=%0d",
                $time, cycle, spi_cs_n, spi_sclk, spi_mosi, spi_miso,
                req_valid, req_ready, rx_valid, rx_data, rx_ready,
                dut.fifo_count, dut.state);
            if (spi_cs_n !== prev_cs)
                $fdisplay(trace_fd, "  >> CS edge -> %b at t=%0t", spi_cs_n, $time);
            if (spi_sclk !== prev_sclk)
                $fdisplay(trace_fd, "  >> SCLK edge -> %b at t=%0t", spi_sclk, $time);
            if (rx_valid !== prev_rxv)
                $fdisplay(trace_fd, "  >> rx_valid -> %b (data 0x%02h) at t=%0t",
                          rx_valid, rx_data, $time);
            end
        end
    endtask

    // ------------------------------------------------------------------
    // Independent RX monitor: records every delivered byte at the exact
    // ready/valid handshake edge, in delivery order.
    // ------------------------------------------------------------------
    reg [7:0] rx_log [0:63];
    integer   rx_log_len = 0;
    always @(posedge clk) begin
        if (!rst_n) begin
            rx_log_len <= 0;
        end else if (rx_valid && rx_ready) begin
            rx_log[rx_log_len] <= rx_data;
            rx_log_len <= rx_log_len + 1;
            $display("    >> handshake byte[%0d] = 0x%02h at t=%0t",
                     rx_log_len, rx_data, $time);
        end
    end

    task automatic clear_rx_log;
        begin
            rx_log_len = 0;
        end
    endtask

    // ------------------------------------------------------------------
    // Check helper
    // ------------------------------------------------------------------
    task automatic check;
        input cond;
        input [255:0] msg;
        begin
            checks = checks + 1;
            if (!cond) begin
                errors = errors + 1;
                $display("  [FAIL] %0s", msg);
            end else begin
                $display("  [ OK ] %0s", msg);
            end
        end
    endtask

    // Present a frame request and keep it stable until the DUT accepts it.
    // May be called while the previous frame is still finishing: the request
    // waits in place and is taken at the next IDLE handshake.
    task automatic send_frame;
        input [63:0] data;
        input [3:0]  len;
        integer guard;
        begin
            @(posedge clk);
            req_data  <= data;
            req_len   <= len;
            req_valid <= 1'b1;
            guard = 0;
            while (!req_ready) begin
                @(posedge clk);
                guard = guard + 1;
                if (guard > 5000) begin
                    check(1'b0, "send_frame: req_ready timeout");
                    disable send_frame;
                end
            end
            @(posedge clk);                 // handshake cycle
            req_valid <= 1'b0;
            req_len   <= 4'd0;
        end
    endtask

    task automatic wait_cs_high;
        integer guard;
        begin
            guard = 0;
            while (spi_cs_n !== 1'b1) begin
                @(posedge clk);
                guard = guard + 1;
                if (guard > 5000) begin
                    check(1'b0, "wait_cs_high timeout");
                    disable wait_cs_high;
                end
            end
            @(posedge clk);
        end
    endtask

    // ------------------------------------------------------------------
    // Main stimulus
    // ------------------------------------------------------------------
    integer edges_before;
    reg [255:0] trace_name;
    reg [255:0] summary_name;
    reg [255:0] vcd_name;

    initial begin
        if (!$value$plusargs("TRACE_FILE=%s", trace_name))
            trace_name = "trace.txt";
        if (!$value$plusargs("SUMMARY_FILE=%s", summary_name))
            summary_name = "summary.txt";
        if (!$value$plusargs("VCD_FILE=%s", vcd_name))
            vcd_name = "wave.vcd";

        trace_fd = $fopen(trace_name, "w");
        if (trace_fd == 0) begin
            $display("Cannot open trace file %0s", trace_name);
            $finish;
        end
        $fdisplay(trace_fd, "# time cyc cs sclk mosi miso | reqv reqrdy rxv rxd rxrdy fcnt state");

        if ($test$plusargs("VCD"))
            $dumpfile(vcd_name);
        if ($test$plusargs("VCD"))
            $dumpvars(0, tb_spi_master);

        // ---------------- reset ----------------
        rst_n    <= 1'b0;
        rx_ready <= 1'b0;
        repeat (6) @(posedge clk);
        check(spi_cs_n === 1'b1, "reset: CS high");
        check(spi_sclk === 1'b0, "reset: SCLK low");
        check(rx_valid === 1'b0, "reset: rx_valid low");
        rst_n <= 1'b1;
        repeat (3) @(posedge clk);

        // ==================================================================
        // Scenario 1/2: back-to-back frames, 1 byte then 8 bytes,
        // reader always ready; Mode-0 protocol and count checks
        // ==================================================================
        $display("Scenario 1/2: back-to-back frames (1B, 8B)");
        clear_rx_log;
        rx_ready <= 1'b1;

        edges_before = sclk_edges;
        // Frame A: 1 byte, opcode only (no data phase -> MISO byte = 0x00)
        send_frame({8'h03, 56'h0}, 4'd1);
        wait_cs_high;
        check(sclk_edges - edges_before === 8, "1-byte frame: exactly 8 SCLK edges");
        check(cs_fall_count === 1, "1-byte frame: one CS assertion");

        edges_before = sclk_edges;
        // Frame B: 8 bytes, read from address 0x10; data phase is the last
        // 6 bytes and must return 0x10..0x15 in order.
        send_frame({8'h03, 8'h10, 48'h0}, 4'd8);
        wait_cs_high;
        check(sclk_edges - edges_before === 64, "8-byte frame: exactly 64 SCLK edges");
        check(cs_fall_count === 2, "back-to-back: second CS assertion seen");
        check(spi_cs_n === 1'b1, "frame B: CS back high between frames");
        check(spi_sclk === 1'b0, "frame B: SCLK idle low");

        repeat (4) @(posedge clk);
        // 8 bytes delivered for frame A/B in total; the six data bytes of
        // frame B are the final six and must equal 0x10..0x15 in order.
        check(rx_log_len === 9, "scenario 1/2: 1+8 handshake bytes delivered");
        begin : order_check
            integer j;
            for (j = 0; j < 6; j = j + 1)
                check(rx_log[3 + j] === (8'h10 + j[7:0]),
                      "frame B data bytes 0x10..0x15 in order");
        end

        // ==================================================================
        // Scenario 3: cross-frame backlog, stall then resume.
        // Frame 1 fills the 8-byte buffer with the reader off and ends.
        // Frame 2's request is held off at the request channel; once one
        // byte is drained it starts, immediately re-fills the buffer and
        // parks BETWEEN bytes (CS low, SCLK low) in S_WAIT. The reader then
        // recovers and the parked frame is finished in order.
        // ==================================================================
        $display("Scenario 3: backlog stall / resume");
        clear_rx_log;
        rx_ready <= 1'b0;

        // --- frame 1: reader never drains, buffer fills to 8 --------------
        send_frame({8'h03, 8'h20, 48'h0}, 4'd8);
        wait_cs_high;
        check(dut.fifo_count === 4'd8, "frame 1: buffer holds max 8 pending bytes");
        check(rx_valid === 1'b1, "frame 1: oldest byte presented on stream");
        check(spi_sclk === 1'b0, "frame 1: SCLK idle low at frame end");

        // --- frame 2 request must be back-pressured -----------------------
        req_data  <= {8'h03, 8'h40, 48'h0};
        req_len   <= 4'd8;
        req_valid <= 1'b1;
        repeat (8) @(posedge clk);
        check(req_ready === 1'b0, "backlog: frame 2 request held off while full");
        check(spi_cs_n === 1'b1, "backlog: no new CS while request is held off");

        // --- drain one byte: frame 2 starts, then parks in S_WAIT --------
        @(posedge clk);
        rx_ready <= 1'b1;
        @(posedge clk);
        rx_ready <= 1'b0;
        while (dut.state != dut.S_WAIT) @(posedge clk);

        check(dut.fifo_count === 4'd8, "stall: buffer full again after one push");
        check(spi_cs_n === 1'b0, "stall: CS stays low inside frame");
        check(spi_sclk === 1'b0, "stall: SCLK held low between bytes");
        edges_before = sclk_edges;
        repeat (30) @(posedge clk);
        check(sclk_edges === edges_before, "stall: no SCLK edge while parked");
        check(spi_sclk === 1'b0, "stall: SCLK still low after parked wait");
        check(spi_cs_n === 1'b0, "stall: CS still low after parked wait");
        check(dut.state === dut.S_WAIT, "stall: stays in WAIT until drained");
        check(rx_log_len === 1, "stall: exactly one handshake so far");

        // --- reader recovers: parked frame resumes and finishes -----------
        rx_ready <= 1'b1;
        while (cs_fall_count !== 4) @(posedge clk);   // frame 2 has started
        req_valid <= 1'b0;                              // request was latched
        req_len   <= 4'd0;
        wait_cs_high;                                  // ... and now ends
        check(spi_sclk === 1'b0, "resume: SCLK low at frame end");
        check(dut.fifo_count <= 4'd8, "resume: buffer never exceeds depth 8");

        // Drain the remaining buffered bytes
        while (dut.fifo_count !== 0) @(posedge clk);
        rx_ready <= 1'b0;
        @(posedge clk);
        check(cs_fall_count === 4, "backlog: exactly four frames in total");
        check(rx_log_len === 16, "backlog: all 16 bytes handed over in order");

        // Ordering across the backlog:
        // frame1 (addr 0x20): data phase 0x20..0x25 at log positions 2..7
        // frame2 (addr 0x40): data phase 0x40..0x45 at log positions 10..15
        begin : backlog_order
            integer j;
            for (j = 0; j < 6; j = j + 1)
                check(rx_log[2 + j] === (8'h20 + j[7:0]),
                      "frame 1 backlog data in order");
            for (j = 0; j < 6; j = j + 1)
                check(rx_log[10 + j] === (8'h40 + j[7:0]),
                      "frame 2 backlog data in order");
        end

        // ==================================================================
        // Scenario 4: mid-frame reset
        // ==================================================================
        $display("Scenario 4: mid-frame reset");
        clear_rx_log;
        rx_ready <= 1'b0;
        send_frame({8'h03, 8'h30, 48'h0}, 4'd8);
        repeat (CLK_DIV*10) @(posedge clk);   // partway through the frame
        check(spi_cs_n === 1'b0, "pre-reset: frame in progress (CS low)");
        edges_before = sclk_edges;
        rst_n <= 1'b0;                          // sampled synchronously
        repeat (4) @(posedge clk);
        check(spi_cs_n === 1'b1, "reset in frame: CS returns high");
        check(spi_sclk === 1'b0, "reset in frame: SCLK returns low");
        check(rx_valid === 1'b0, "reset in frame: buffered bytes flushed");
        check(dut.fifo_count === 4'd0, "reset in frame: FIFO count zero");
        check(dut.state === dut.S_IDLE, "reset in frame: FSM back to IDLE");
        check(sclk_edges === edges_before, "reset in frame: no further SCLK edges");
        check(rx_log_len === 0, "reset in frame: no stale handshakes after flush");
        req_valid <= 1'b0;
        repeat (3) @(posedge clk);
        rst_n <= 1'b1;
        repeat (4) @(posedge clk);

        // Fresh frame after reset works
        clear_rx_log;
        rx_ready <= 1'b1;
        edges_before = sclk_edges;
        send_frame({8'hA5, 56'h0}, 4'd1);
        wait_cs_high;
        check(sclk_edges - edges_before === 8, "post-reset: fresh frame has 8 edges");
        repeat (10) @(posedge clk);
        check(spi_cs_n === 1'b1, "post-reset: CS high after fresh frame");
        check(dut.fifo_count === 4'd0, "post-reset: stream drained");
        check(rx_log_len === 1, "post-reset: one fresh byte delivered");

        // ---------------- summary ----------------
        $display("============================================");
        $display("checks=%0d errors=%0d", checks, errors);
        summary_fd = $fopen(summary_name, "w");
        $fdisplay(summary_fd, "checks=%0d errors=%0d", checks, errors);
        $fclose(summary_fd);
        // trace_fd is left open on purpose: $finish may schedule one more
        // clocked trace write; the OS reclaims it when the process exits.
        sim_running = 1'b0;
        if (errors == 0) $display("RESULT: PASS");
        else             $display("RESULT: FAIL");
        $finish;
    end

    // Global safety timeout
    reg sim_running = 1'b1;
    initial begin
        #500000;
        $display("RESULT: TIMEOUT");
        sim_running = 1'b0;
        if (trace_fd != 0) $fclose(trace_fd);
        $finish;
    end

    // Per-cycle trace
    always @(posedge clk) begin
        if (sim_running) begin
            cycle = cycle + 1;
            log_trace;
            prev_cs   <= spi_cs_n;
            prev_sclk <= spi_sclk;
            prev_rxv  <= rx_valid;
        end
    end

    // Protocol watchdog: SCLK must never be high while CS is high
    always @(posedge clk) begin
        if (spi_cs_n === 1'b1 && spi_sclk === 1'b1) begin
            $display("  [FAIL] protocol: SCLK high while CS high at t=%0t", $time);
            errors = errors + 1;
        end
    end

endmodule
