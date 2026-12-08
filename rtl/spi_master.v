//==============================================================================
// spi_master.v
//
// SPI master (Mode 0: CPOL=0, CPHA=0), 8 bits per byte, MSB first.
//
// Frame:
//   - one frame carries 1..8 bytes (req_len, 1..8)
//   - spi_cs_n stays low for the whole frame, returns high between frames
//   - SCLK idles low; MOSI is updated on the SCLK falling edge and MISO is
//     sampled on the SCLK rising edge
//
// RX path:
//   - received bytes are delivered in order through a ready/valid stream
//   - an 8-deep buffer holds at most 8 not-yet-accepted bytes across frames
//   - valid and rx_data stay stable until the rx_ready/rx_valid handshake
//
// Back-pressure:
//   - when the buffer has no free slot, SCLK pauses between bytes with
//     CS still low and SCLK low; the frame resumes once the reader drains
//     at least one byte. SCLK is never stopped in the middle of a byte.
//
// Reset (synchronous, active low rst_n):
//   - aborts any frame in progress, flushes the buffered bytes,
//     returns CS high and SCLK low.
//
// All sequential logic lives in clocked always blocks with a reset branch
// for every register, and every combinational block assigns its outputs on
// all paths, so the design contains no inferred latches.
//==============================================================================

module spi_master #(
    parameter integer CLK_DIV = 4  // system clocks per SCLK half-period (>=1)
) (
    input  wire        clk,
    input  wire        rst_n,      // active low, sampled synchronously

    // Frame request stream (one request = one frame)
    input  wire        req_valid,
    output reg         req_ready,
    input  wire [63:0] req_data,   // up to 8 TX bytes; first byte in bits 63:56
    input  wire [3:0]  req_len,    // number of bytes in the frame, 1..8

    // SPI bus
    output reg         spi_cs_n,
    output reg         spi_sclk,
    output reg         spi_mosi,
    input  wire        spi_miso,

    // Received byte stream, in order, across frames
    output reg         rx_valid,
    output reg  [7:0]  rx_data,
    input  wire        rx_ready
);

    localparam [2:0] S_IDLE = 3'd0,
                     S_LEAD = 3'd1,  // CS low, SCLK low, first bit on MOSI
                     S_HIGH = 3'd2,  // SCLK high half-period (sample MISO)
                     S_LOW  = 3'd3,  // SCLK low half-period (shift MOSI)
                     S_WAIT = 3'd4,  // buffer full: hold CS low, SCLK low
                     S_GAP  = 3'd5;  // frame done: CS high, inter-frame gap

    // FSM / timing registers
    reg [2:0]  state;
    reg [15:0] half_cnt;          // clocks elapsed inside one SCLK half-period
    reg [3:0]  bit_cnt;           // rising SCLK edges done in the byte (0..8)
    reg [3:0]  byte_cnt;          // bytes fully shifted in the current frame
    reg [3:0]  frame_len;         // latched length of the current frame
    reg [63:0] tx_shift;          // MOSI shift register
    reg [7:0]  rx_shift;          // MISO shift register

    // 8-deep circular RX buffer (explicit register file, no latch inference)
    reg [7:0]  mem [0:7];
    reg [2:0]  wr_ptr;
    reg [2:0]  rd_ptr;
    reg [3:0]  fifo_count;        // 0..8

    wire       rst = ~rst_n;
    wire       fifo_empty = (fifo_count == 4'd0);
    wire       rx_fire    = rx_valid & rx_ready;
    // A frame/byte may start only when at least one buffer slot is free,
    // so a push can never overflow the 8-deep buffer.
    wire       slot_free  = (fifo_count <= 4'd7);

    // A received byte completes on the 8th rising SCLK edge of that byte.
    // On the following cycle rx_shift already holds the fully assembled
    // byte (8 NBA shifts), so the buffer simply registers it.
    wire       byte_push   = (state == S_HIGH) && (half_cnt == 16'd0) &&
                             (bit_cnt == 4'd8);
    wire [3:0] next_count  = fifo_count + (byte_push ? 4'd1 : 4'd0)
                                       - (rx_fire   ? 4'd1 : 4'd0);
    wire [2:0] next_wr_ptr = wr_ptr + (byte_push ? 3'd1 : 3'd0);
    wire [2:0] next_rd_ptr = rd_ptr + (rx_fire   ? 3'd1 : 3'd0);

    integer i;

    always @(posedge clk) begin
        if (rst) begin
            state      <= S_IDLE;
            half_cnt   <= 16'd0;
            bit_cnt    <= 4'd0;
            byte_cnt   <= 4'd0;
            frame_len  <= 4'd0;
            tx_shift   <= 64'd0;
            rx_shift   <= 8'd0;
            wr_ptr     <= 3'd0;
            rd_ptr     <= 3'd0;
            fifo_count <= 4'd0;
            spi_cs_n   <= 1'b1;
            spi_sclk   <= 1'b0;
            spi_mosi   <= 1'b0;
            for (i = 0; i < 8; i = i + 1)
                mem[i] <= 8'd0;
        end else begin
            // ------------------------------------------------------------------
            // Buffer bookkeeping: push on completed byte, pop on handshake.
            // ------------------------------------------------------------------
            fifo_count <= next_count;
            wr_ptr     <= next_wr_ptr;
            rd_ptr     <= next_rd_ptr;
            if (byte_push)
                mem[wr_ptr] <= rx_shift;   // fully assembled byte (see note)

            case (state)
            // ----------------------------------------------------------------
            S_IDLE: begin
                spi_sclk <= 1'b0;
                half_cnt <= 16'd0;
                bit_cnt  <= 4'd0;
                byte_cnt <= 4'd0;
                if (req_valid && (req_len >= 4'd1) && (req_len <= 4'd8)
                    && slot_free) begin
                    // Latch the whole frame and start it
                    frame_len <= req_len;
                    tx_shift  <= req_data;
                    spi_mosi  <= req_data[63];      // first bit, MSB first
                    spi_cs_n  <= 1'b0;              // frame starts
                    state     <= S_LEAD;
                end
            end

            // ----------------------------------------------------------------
            // CS asserted, SCLK still low: one quiet half-period so the
            // first MOSI bit is settled, then produce the first rising edge.
            // ----------------------------------------------------------------
            S_LEAD: begin
                spi_sclk <= 1'b0;
                if (half_cnt == CLK_DIV - 1) begin
                    half_cnt <= 16'd0;
                    spi_sclk <= 1'b1;
                    rx_shift <= {rx_shift[6:0], spi_miso};  // sample bit 1
                    bit_cnt  <= 4'd1;
                    state    <= S_HIGH;
                end else begin
                    half_cnt <= half_cnt + 16'd1;
                end
            end

            // ----------------------------------------------------------------
            // SCLK high half-period: MISO was sampled on entry (rising edge).
            // ----------------------------------------------------------------
            S_HIGH: begin
                if (half_cnt == CLK_DIV - 1) begin
                    half_cnt <= 16'd0;
                    spi_sclk <= 1'b0;              // falling edge
                    if (bit_cnt == 4'd8) begin
                        // Byte finished on the rising edge just past;
                        // byte_push stores the assembled byte this cycle.
                        // On this same falling edge, present the next
                        // byte's MSB (still zero SCLK edges into it).
                        bit_cnt  <= 4'd0;
                        byte_cnt <= byte_cnt + 4'd1;
                        tx_shift <= {tx_shift[62:0], 1'b0};
                        spi_mosi <= tx_shift[62];
                        if (byte_cnt + 4'd1 == frame_len) begin
                            state <= S_GAP;        // whole frame complete
                        end else if (next_count == 4'd8) begin
                            // No free slot: stop between bytes. CS stays low,
                            // SCLK stays low until the reader drains a byte.
                            state <= S_WAIT;
                        end else begin
                            state <= S_LOW;        // continue with next byte
                        end
                    end else begin
                        // Falling edge of an in-progress bit: shift next MOSI
                        tx_shift <= {tx_shift[62:0], 1'b0};
                        spi_mosi <= tx_shift[62];
                        state    <= S_LOW;
                    end
                end else begin
                    half_cnt <= half_cnt + 16'd1;
                end
            end

            // ----------------------------------------------------------------
            // SCLK low half-period (active transfer): produce rising edge.
            // ----------------------------------------------------------------
            S_LOW: begin
                if (half_cnt == CLK_DIV - 1) begin
                    half_cnt <= 16'd0;
                    spi_sclk <= 1'b1;              // rising edge
                    rx_shift <= {rx_shift[6:0], spi_miso};  // sample next bit
                    bit_cnt  <= bit_cnt + 4'd1;
                    state    <= S_HIGH;
                end else begin
                    half_cnt <= half_cnt + 16'd1;
                end
            end

            // ----------------------------------------------------------------
            // Back-pressure: frame paused between bytes until a buffer slot
            // frees up. SCLK stays low, CS stays low the whole time.
            // ----------------------------------------------------------------
            S_WAIT: begin
                spi_sclk <= 1'b0;
                half_cnt <= 16'd0;
                if (fifo_count <= 4'd7) begin
                    // Resume: the next byte's MSB is already on MOSI (it was
                    // presented at the boundary falling edge). Run the low
                    // half-period of its first bit without shifting again.
                    state <= S_LOW;
                end
            end

            // ----------------------------------------------------------------
            // Inter-frame gap: CS high, SCLK low before the next frame.
            // ----------------------------------------------------------------
            S_GAP: begin
                spi_cs_n <= 1'b1;
                spi_sclk <= 1'b0;
                if (half_cnt == CLK_DIV - 1) begin
                    half_cnt <= 16'd0;
                    state    <= S_IDLE;
                end else begin
                    half_cnt <= half_cnt + 16'd1;
                end
            end

            default: begin
                state    <= S_IDLE;
                spi_cs_n <= 1'b1;
                spi_sclk <= 1'b0;
            end
            endcase
        end
    end

    // -------------------------------------------------------------------------
    // Frame request handshake: a request is taken exactly once, when idle.
    // Pure combinational with a complete default assignment (no latch).
    // -------------------------------------------------------------------------
    always @(*) begin
        req_ready = 1'b0;
        if (state == S_IDLE)
            req_ready = req_valid && (req_len >= 4'd1) && (req_len <= 4'd8)
                        && slot_free;
    end

    // -------------------------------------------------------------------------
    // RX stream outputs. The buffer front is read combinationally so that
    // valid/data stay stable until the handshake; the pop takes effect on the
    // clock edge of the handshake. Empty buffer drives valid low.
    // -------------------------------------------------------------------------
    always @(*) begin
        rx_valid = ~fifo_empty;
        rx_data  = mem[rd_ptr];
    end

endmodule
