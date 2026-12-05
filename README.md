# Nonimprinting SPI memory

A 16-byte nonimprinting flip-flop memory for the Tiny Tapeout GF26e shuttle.
Each edge of the nominal 1 Hz refresh clock inverts the physical storage
bits while preserving the logical data.

- Read or write sequential bytes over mode 0 SPI using `0x03` (read) or `0x02` (write).
- Assert either `CLEAR_A` or `CLEAR_B` to erase the bank and buffered data, even with both clocks stopped. The bank resets to `0x01` through `0x10`.
- Pulse `rst_n` to reset SPI and scrub queued writes while preserving the memory bank.

See the [project datasheet](docs/info.md) for pins, timing, startup, and SPI examples.

The design and its documentation are licensed under the [Apache License, Version 2.0](LICENSE).
