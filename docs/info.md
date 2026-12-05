## How it works

The chip provides 16 bytes of nonimprinting flip-flop memory at addresses
`0x00` through `0x0F`. Drive the main clock pin with a continuous 1 Hz
refresh clock. On each rising and falling edge, the bank commits one queued
write if one is ready. Every other row inverts its physical bits and keeps
the same logical value. Reads and writes use the current level of the
filtered refresh clock to decode and encode data.

The refresh clock and active-low `rst_n` each pass through a majority filter
that samples three points along a delay chain. A longer delay tap defines
the guard interval around each refresh edge while the read data settles.

The supply design target is 1.8–3.3 V. The routed 1×1 design passed setup,
hold, fanout, capacitance and 3 ns transition checks across 15 timing
corners. These combine three interconnect models with five process,
voltage and temperature models, including typical silicon at 1.8 V and
25 °C. Both refresh edges were checked for bank capture, reset release
and read settling.

## Clock frequencies

| Clock | Minimum | Nominal | Maximum timing target (50% duty cycle) |
| --- | --- | --- | --- |
| SPI SCK (`ui[1]`) | Frame-dependent (see below) | Host-selected | 2.76 MHz (362 ns period) |
| Refresh (`clk`) | Any positive rate for digital operation | 1 Hz | 100 kHz in routed static timing (10 µs period) |

For a frame that can start at any refresh phase, budget **less than half a
refresh period** from CS_N falling to the last SCK edge. For a frame of
*N* SCK cycles at constant speed, this requires
`f_SCK > 2 × N × f_refresh`. Count the command, address, dummy bytes,
data and retries. Allow extra time for CS_N setup and pauses between bytes.

For example, reading all 16 bytes takes 19 bytes (152 SCK cycles) on the
first attempt. At 1 Hz refresh, use SCK above 304 Hz plus margin. At
2.76 MHz SCK, the same frame requires refresh below about 9.08 kHz, with additional
margin for pauses. A stopped refresh clock pauses inversion, queued writes,
reset release and the frame deadline. The 1 Hz nominal rate describes
the intended inversion cadence.

## SPI

Use SPI mode 0, MSB first. Pull CS_N low to start a frame
and raise it to finish. MISO is low while CS_N is high.

| Operation | Send on MOSI | Receive on MISO |
| --- | --- | --- |
| Read (`0x03`) | Command, start address, one dummy byte, then one byte per byte requested | Zero through the dummy byte, then data |
| Write (`0x02`) | Command, start address, then data bytes | Zero through the address, then a status byte for each data byte |

Sequential reads and accepted writes advance the address by one, wrapping
from `0xFF` to `0x00`. Unmapped addresses read as zero and discard writes.

### Reads

During the dummy byte and subsequent data bytes, the chip samples the
addressed byte on the third and seventh rising SCK edges. It transmits
the first sample when both values agree and at least one sample falls
outside the refresh guard. The four SCK periods between samples allow the
read data to settle.

If the samples fail this check, MISO returns `00 FF` over two byte times
and the chip retries the same address. Stored data can contain the same
two-byte sequence.

### Writes

The write FIFO holds two entries. Before each data byte, the chip reserves
a free slot and returns its status while the host sends the byte.

| Status | Meaning |
| --- | --- |
| `00` | Inactive. |
| `01` | Slot reserved. Completing the byte queues it and advances the address. |
| `03` | FIFO full. Resend this byte at the same address. |
| `FF` | Frame expired. If expiry occurs mid-byte, the leading bits carry the earlier status. |

Retry a full FIFO in the same frame, or start a new frame at the first
unaccepted address. Accepted writes stay queued across CS_N release and
frame expiry. Once the bank acknowledges a write and the reservation ends,
the slot automatically clears its address and data, even with SCK stopped.
Before reading back a write, wait for WRITE_PENDING (`uo[2]`) to go low.
This signal is asynchronous to SCK.

## Frame deadline

A frame expires once it spans both a rising and a falling filtered refresh
edge. If refresh is low when CS_N falls, the deadline is the next falling
refresh edge. If refresh is high, it is the next rising edge. At 1 Hz and
50% duty cycle this gives approximately 0.5–1 second per frame, independent
of SCK activity. Allow margin when starting a frame near a refresh edge,
where that edge may count toward the deadline.

At expiry, the chip discards a partial write, clears its SPI shift registers
and prefetched byte, and asserts TIMEOUT (`uo[1]`) until CS_N rises. MISO
goes low for an expired read and high for an expired write. Raising CS_N
also clears the shift registers and prefetched byte.

## Clear and startup

Drive CLEAR_A or CLEAR_B high to erase the bank, both FIFO slots and the
SPI registers. Either input works with both clocks stopped. Hold the pulse
high for **at least 10 ns at the macro input**. Across all 15 routed timing
corners, every data-bearing flip-flop reached its erased state **within
24.23 ns of assertion** at either macro input, using 3 ns input transitions.
The internal wipe stays active after a captured pulse ends. Tie unused
tamper inputs low.

Driving `rst_n` low triggers the same erase through its majority filter.
All three inputs abort the active frame and restore the bank to its reset
image. Address `0x00` holds `0x01`, address `0x01` holds `0x02`, and so on
through `0x0F`, which holds `0x10`.

For startup or recovery, hold CS_N high, drive both CLEAR pins low and
release `rst_n` high. Allow six refresh edge intervals before starting
SPI. Two filtered rising edges arm release, and the following delayed
falling edge releases the bank. With refresh parked, the bank stays in reset.

## How to test

After startup, pull CS_N low and send `03 00 00` to read from address
`0x00`. Clock 17 more bytes and check MISO. The first 16 bytes should be
`01 02 03 04 05 06 07 08 09 0A 0B 0C 0D 0E 0F 10`. The seventeenth
should be `00` for the first unmapped address. Raise CS_N to finish.
