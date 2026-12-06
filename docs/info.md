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
and read settling. Worst setup slack was **1.331 ns** and worst hold slack was
**0.208 ns**. Across both refresh transitions and all 15 corners, the
largest difference in rising strobe arrival time among the 128 storage
clock pins was **0.468 ns**.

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

## ETR demo board

Use the onboard RP2350 as the SPI0 host in mode 0. Drive CS_N as a GPIO so
it stays low across the command, address and data bytes.

| Signal | ASIC pin | RP2350 pin and role |
| --- | --- | --- |
| CS_N | `ui[0]` | GPIO17, output, initially high |
| SCK | `ui[1]` | GPIO18, SPI0 SCK |
| MOSI | `ui[2]` | GPIO19, SPI0 TX |
| MISO | `uo[3]` | GPIO36, SPI0 RX |
| CLEAR_A | `ui[3]` | GPIO20 and SW1 position 4 |
| CLEAR_B | `ui[4]` | GPIO21 and SW1 position 5 |
| TIMEOUT | `uo[1]` | GPIO34, input |
| WRITE_PENDING | `uo[2]` | GPIO35, input |

Leave SW1 positions 1–3 OFF while the RP2350 drives SPI. Configure each
clear input independently:

| Signal | MCU-controlled erase | Switch-controlled erase |
| --- | --- | --- |
| CLEAR_A | Leave SW1 position 4 OFF. Drive GPIO20 low and pulse it high to erase. | Set GPIO20 to input with pull-down. Switch 4 ON holds erase active. |
| CLEAR_B | Leave SW1 position 5 OFF. Drive GPIO21 low and pulse it high to erase. | Set GPIO21 to input with pull-down. Switch 5 ON holds erase active. |

Return a manual erase switch to OFF to release that source. The MCU can
read the switch state on its GPIO in input mode. Both clear sources must
be inactive for the bank to resume operation.

For automatic refresh, drive the dedicated project clock at 1 Hz on GPIO16.
For manual stepping, stop automatic clocking and configure GPIO16 as an
input. SW3 (Project Clock) drives the same signal. A press and release
provide two refresh edges.

This MicroPython example sets up MCU-controlled CLEAR_A and switch-controlled
CLEAR_B after project selection.

```python
from machine import Pin, SPI

cs_n = Pin(17, Pin.OUT, value=1)
clear_a = Pin(20, Pin.OUT, value=0)
clear_b = Pin(21, Pin.IN, Pin.PULL_DOWN)
spi = SPI(0, baudrate=1_000_000, polarity=0, phase=0,
          sck=Pin(18), mosi=Pin(19), miso=Pin(36))
```

[ETR demo-board schematic and GPIO map](https://github.com/TinyTapeout/tt-demo-pcb#rp2-pinout)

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
corners, the 128 bank bits reached their erase image within **13.26 ns**.
The bank, FIFO and SPI data were all erased within **27.76 ns** of assertion
at either macro input, using 3 ns input transitions. The interface stays
in reset until the refresh release sequence completes. Tie unused tamper
inputs low.

Only the two CLEAR inputs load the bank image. Address `0x00` holds
`0x01`, address `0x01` holds `0x02`, and so on through `0x0F`, which
holds `0x10`. An active CLEAR also holds the internal refresh phase low.

Driving `rst_n` low resets the SPI controller and scrubs the write FIFO.
For a controlled warm reset, drain any writes you want to keep, park
refresh at a stable level, and assert reset before restarting refresh.
Keep CS_N high during recovery. After releasing all reset and clear
inputs, allow six refresh edge intervals before starting SPI.

For normal startup, pulse either CLEAR input to initialize the bytes.
To observe power-up contents, leave both CLEAR inputs low throughout
selection, park refresh low, and reset the SPI controller with `rst_n`.
Release reset and run three full refresh cycles before reading the bank
at low phase. With no CLEAR pulse, the power-up bytes are unspecified.

## How to test

Pulse either CLEAR input and allow six refresh edges. Pull CS_N low and
send `03 00 00` to read from address `0x00`. Clock 17 more bytes and check MISO. The first 16 bytes should be
`01 02 03 04 05 06 07 08 09 0A 0B 0C 0D 0E 0F 10`. The seventeenth
should be `00` for the first unmapped address. Raise CS_N to finish.
