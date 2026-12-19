# Open-source SpaceWire RMAP Target IP Core

A VHDL implementation of a SpaceWire **RMAP target** (Remote Memory Access Protocol,
ECSS-E-ST-50-52C). RMAP commands received over a SpaceWire link are decoded and executed
as Write, Read or Read-Modify-Write accesses on a simple WISHBONE-like bus master
interface. Replies are generated and sent back to the initiator.

Originally developed by Shimafuji Electric Inc., Osaka University and JAXA (core
version 1.22, 2014-02-27) and released under the MIT License.

This repository version is **vendor-independent**. The original release instantiated
Xilinx or Altera IP cores for its buffers and CRC table. These have been replaced with
plain, synthesizable VHDL-93, so the core no longer depends on a particular FPGA family
or toolchain.

## Features

- RMAP target with Write, Read and Read-Modify-Write (all eleven command codes)
- Verify-before-write support (up to 2048 bytes, limited by the write buffer)
- Header and data CRC check and generation, with RMAP CRC revision E or F selectable
- Bus master interface 8, 16 or 32 bits wide, big-endian, single (non-burst) accesses
  with wait states
- User authorization handshake after the header CRC check: the complete decoded
  header (target and initiator logical address, instruction, key, transaction ID,
  extended address, address, length) is presented for accept or reject with a user
  status code
- Verified against ECSS-E-ST-50-52C with a self-checking compliance testbench (8, 16
  and 32-bit bus)
- Status, error-code and one-shot indication outputs; SpaceWire link status, error
  status, time codes and statistics passed through from the CODEC
- Up to 100 Mbit/s SpaceWire, bus clock 50–100 MHz

## Repository layout

```
Documents/
  RMAPTargetIP_ver0.40_EN.pdf           English manual, Ver.0.40 (this core), original layout
  src/RMAPTargetIP_UserManual_EN.tex    LaTeX source of the English PDF (see note below)
VHDL/
  RMAPTargetIPPackage.vhdl            Constants (bus width, CRC revision) and state types
  RMAPTargetIP.vhdl                   Top level: CODEC + decoder + DMA controller
  RMAPTargetIPDecoder.vhdl            RMAP command decoder / reply encoder
  RMAPTargetIPDMAController.vhdl      Buffer <-> bus master transfers
  RMAPTargetIPBufferFIFO8x2k.vhdl     Generic 8 x 2048 synchronous FIFO   (new)
  RMAPTargetIPCRCRom.vhdl             Generic 512 x 8 RMAP CRC table ROM  (new)
  testbench/
    tb_RMAPTargetIPPrimitives.vhdl    Self-checking testbench for the FIFO and CRC ROM
    tb_RMAPTargetIP.vhdl              RMAP protocol compliance testbench (ECSS-E-ST-50-52C)
    tb_RMAPTargetIP_CODEC.vhdl        Integration testbench with the real CODEC over a SpaceWire link
    tb_SpaceWireCODECIP_model.vhdl    Behavioural CODEC FIFO model (simulation only)
```

The manual source crops some figures from the original Japanese manual
(`../RMAPTargetIP_ver0.30_20140228.pdf`), which is no longer in the tree. To rebuild the
PDF, restore it next to `src/` first, e.g.
`git show e6ba863:Documents/RMAPTargetIP_ver0.30_20140228.pdf > Documents/RMAPTargetIP_ver0.30_20140228.pdf`,
then run `pdflatex` 2-3 times in `Documents/src`.

## SpaceWire CODEC IP (separate repository)

The RMAP target sits on top of the *Open-source SpaceWire CODEC IP Core*
(`SpaceWireCODECIP_100MHz`, entity `SpaceWireCODECIP`). The CODEC is **not included
here and is used unmodified**:

- **CODEC alone:** use the `SpaceWireCODECIP_100MHz` repository as it is. Nothing in it
  depends on this repository.
- **CODEC + RMAP target:** add the CODEC sources and the files of this repository to the
  same library, and instantiate `RMAPTargetIP` instead of `SpaceWireCODECIP`.
  `RMAPTargetIP` contains the CODEC and connects its FIFO interface to the RMAP decoder;
  all other CODEC ports (link control and status, time codes, statistics) are brought
  out unchanged. No CODEC package is needed.

`RMAPTargetIP` declares the CODEC component port for port as in `SpaceWireCODECIP_100MHz`
(`dout`/`sout`/`din`/`sin`, `statisticalInformation : std_logic_vector(8*32-1 downto 0)`,
generic `LoopBack`). Its own ports keep the names `spaceWireDataIn`/`Out` and
`spaceWireStrobeIn`/`Out`; its generic `gLoopBack` (default 0) is passed to `LoopBack`.
`statisticalInformation` is the CODEC vector, MSB downto LSB: LinkDownCount,
LinkUpCount, ReceiveByteCount, TransmitByteCount, ReceiveEEPCount, TransmitEEPCount,
ReceiveEOPCount, TransmitEOPCount (32 bits each).

The CODEC's link timers assume a 50 MHz system `clock` (constants in
`SpaceWireCODECIP.vhdl`). Adjust them there if the RMAP bus clock is different.

## Compile order

Compile all files into the `work` library, in this order:

1. SpaceWire CODEC IP sources (`SpaceWireCODECIP_100MHz/VHDL`, see its README for the order)
2. `RMAPTargetIPPackage.vhdl`
3. `RMAPTargetIPBufferFIFO8x2k.vhdl`
4. `RMAPTargetIPCRCRom.vhdl`
5. `RMAPTargetIPDecoder.vhdl`
6. `RMAPTargetIPDMAController.vhdl`
7. `RMAPTargetIP.vhdl`

## Configuration

Set these in `RMAPTargetIPPackage.vhdl`:

| Constant           | Values         | Meaning |
|--------------------|----------------|---------|
| `cBusWidth`        | 8, 16, 32      | Bus master data width. Normally passed to the `gBusWidth` generic of `RMAPTargetIP`. |
| `cRMAPCRCRevision` | `'0'` / `'1'`  | RMAP CRC revision E / F. Use `'1'` (Rev. F, the released ECSS-E-ST-50-52C standard) unless you need to talk to legacy Rev. E equipment. |

The former `cUseDevice` constant (0 = Altera, 1 = Xilinx) has been **removed**.

## Using the core

See the [English user manual](Documents/RMAPTargetIP_ver0.40_EN.pdf) for the full
interface description, bus timing diagrams and the authorization handshake. The manual
(Ver.0.40) describes this revised core, including the new header outputs, the
authorization state and ECSS conformance (section 15); the changes are listed under
[ECSS compliance](#ecss-compliance). In brief:

- **Bus:** for each access the core asserts `busMasterCycleOut`/`busMasterStrobeOut`
  with address, byte enables and write enable (plus data for writes). Your slave
  answers with `busMasterAcknowledgeIn`, or with `busMasterTimeOutErrorIn` to abort
  with an error reply.
- **Authorization:** after the header CRC has been checked and the command found valid,
  `requestAuthorization` goes high with the decoded header on `rmap*Out`
  (`rmapLogicalAddressOut`, `rmapInstructionOut`, `rmapCommandOut`, `rmapKeyOut`,
  `rmapInitiatorLogicalAddressOut`, `rmapTransactionIDOut`, `rmapExtendedAddressOut`,
  `rmapAddressOut`, `rmapDataLengthOut`). The core waits, holding the rest of the
  packet, until you answer with `authorizeIn` (execute) or `rejectIn` (with an error
  code on `replyStatusIn`, e.g. 0x03 invalid key, 0x0A not authorised, 0x0C invalid
  logical address). Keep the answer until `requestAuthorization` falls. The bus address
  is 32 bits: **reject a non-zero `rmapExtendedAddressOut`** unless your design decodes
  it. To accept everything, tie `authorizeIn` high, `rejectIn` low and `replyStatusIn`
  to `x"00"`.
- **Alignment:** with 16- and 32-bit buses, accesses must be naturally aligned and a
  multiple of the bus width (single-byte and aligned half-word accesses are also
  allowed). Other combinations produce an error reply (status 10). The 8-bit bus has
  no restrictions. Data Length 0 is accepted on every width and makes no bus access.

### Clocks and constraints

Three clocks are needed: `clock` (decoder, DMA and bus), `transmitClock` and
`receiveClock` (SpaceWire CODEC). For 100 Mbit/s, use for example 50 MHz / 100 MHz /
166.6 MHz. `receiveClock` should be about 1.5 × the receive bit rate. Declare all three
as asynchronous to each other in your timing constraints (the manual shows a UCF
example; the SDC/XDC equivalent is `set_clock_groups -asynchronous`).

## Vendor independence: what changed

The original core contained exactly two vendor-specific building blocks. Both are now
generic RTL with the same port names, widths and cycle timing:

| Function              | Before                                                          | Now |
|-----------------------|-----------------------------------------------------------------|-----|
| 2 × 8-bit × 2048 buffer FIFO (read buffer, write buffer) | Xilinx `fifo_generator` 9.1 (`.xco`) / Altera `scfifo` | `RMAPTargetIPBufferFIFO8x2k.vhdl` — inferred simple dual-port block RAM |
| 2 × 512 × 8 CRC look-up ROM (command and reply CRC) | Xilinx `blk_mem_gen` 7.1 + `crcData.coe` / Altera `altsyncram` + `crcData.hex` | `RMAPTargetIPCRCRom.vhdl` — table computed at elaboration, no init file |

**Behaviour preserved.** The FIFO is single-clock and standard (not first-word
fall-through): data appears on the clock edge after `readEnable`. It has an
asynchronous reset, ignores writes when full and reads when empty, and its 11-bit
`dataCount` wraps to 0 at 2048 words, like the vendor cores. The ROM keeps the
one-clock address-to-data latency. Its contents are computed by two small functions
for CRC revision E (MSB first, polynomial 0x07) and revision F (reflected). They are
bit-identical to the original `crcData.coe`/`crcData.hex`.

**Decoder changes.** `RMAPTargetIPDecoder.vhdl` now instantiates these two entities
directly instead of selecting vendor wrappers with `if cUseDevice = ... generate`. The
protocol logic was also corrected; see [ECSS compliance](#ecss-compliance).

**Verification.** `VHDL/testbench/tb_RMAPTargetIPPrimitives.vhdl`:

- compares all 512 ROM entries with the original table;
- checks the FIFO cycle by cycle against a reference model, over directed fill/drain
  tests and about 60,000 cycles of random traffic. The run covers full, empty,
  simultaneous read/write and an asynchronous reset in mid-traffic.

It passes in ModelSim (Intel Starter Edition 20.1). Run it from `VHDL/testbench`:

```sh
vlib work
vcom -93 ../RMAPTargetIPCRCRom.vhdl ../RMAPTargetIPBufferFIFO8x2k.vhdl tb_RMAPTargetIPPrimitives.vhdl
vsim -c tb_RMAPTargetIPPrimitives -do "run -all; quit -f"
# expect: "** Note: TEST PASSED"
```

With GHDL: `ghdl -a` the same three files, then `ghdl -r tb_RMAPTargetIPPrimitives`.

### Legacy vendor files

The original Xilinx/Altera wrappers, `.xco`/`.coe`/`.hex` files and `Readme.txt` have
been removed. They are still in the git history (commit `e6ba863`). The generic modules
use the same ports as the wrappers, so you can still substitute a vendor macro if you
need one. Note that the Altera wrappers did not match the entities generated by the
MegaWizard (`clk/din/rst` versus `clock/data/aclr`, and `clka/addra` versus
`clock/address`), so they would not have bound as shipped.

### Remaining portability notes

- The original sources use the Synopsys `std_logic_arith`/`std_logic_unsigned`
  packages. All mainstream tools support them (GHDL needs `-fsynopsys`), but they are
  not IEEE standard. The new files use `numeric_std`.
- The FIFO reset inputs are `reset OR <registered clear>`, used as an asynchronous
  reset, exactly as in the original design. If your design rules forbid
  logic-generated asynchronous resets, change the FIFO `control` process to a
  synchronous reset. The decoder only clears the buffers between packets, but review
  the timing of `iReadBufferClear`/`iWriteBufferClear` if you do.
- Resource figures in the manual (Spartan-6, ISE 14.6) were measured with the vendor
  cores. Expect similar block RAM use, but they have not been re-measured.

## ECSS compliance

`VHDL/testbench/tb_RMAPTargetIP.vhdl` checks the complete RMAP target against
**ECSS-E-ST-50-52C (5 February 2010)**. The real SpaceWire CODEC is replaced by
`tb_SpaceWireCODECIP_model.vhdl`, which drives the CODEC's receive/transmit FIFO
interface directly. The testbench:

- builds every command packet byte by byte with its own CRC (revision F);
- predicts the reply independently from the standard and compares it character by
  character, including Reply SpaceWire Address, CRCs and EOP/EEP;
- compares the whole target memory with a shadow copy after every test;
- adds random bus wait states, transmit FIFO back-pressure, bus time-outs and
  user-application rejections (invalid key, invalid logical address, not authorised);
- after each error case, sends a normal write to check the core still responds. If it
  does not, the core is reset so later tests stay independent.

It covers 130 checks: all valid and invalid command codes, the 5.1.6 Reply Address
mapping, header/data CRC errors, early EOP, EEP, too much data, verify buffer overrun,
unused packet types, authorisation, alignment, RMW masks and lengths, Data Length 0,
memory errors and back-to-back packets.

Run from `VHDL/testbench` (VHDL-2008 for the testbench; the core is VHDL-93). The
model has the same entity name as the real CODEC, so use a library without the CODEC
sources:

```sh
vlib work
vcom -2008 ../RMAPTargetIPPackage.vhdl \
     ../RMAPTargetIPBufferFIFO8x2k.vhdl ../RMAPTargetIPCRCRom.vhdl \
     ../RMAPTargetIPDecoder.vhdl ../RMAPTargetIPDMAController.vhdl \
     tb_SpaceWireCODECIP_model.vhdl ../RMAPTargetIP.vhdl tb_RMAPTargetIP.vhdl
vsim -c -ggBusWidth=32 tb_RMAPTargetIP -do "run -all; quit -f"   # also 16 and 8
```

Each check prints `PASS`, `FAIL` (with the ECSS clause and the expected/received
reply) or `INFO`, followed by a summary. Generics `gTraceFromUs`/`gTraceToUs` print a
state trace for a time window when debugging.

### Results (ModelSim 20.1)

| Bus width | Passed | Failed | Info |
|-----------|--------|--------|------|
| 32 bit    | 130    | 0      | 2    |
| 16 bit    | 130    | 0      | 2    |
| 8 bit     | 130    | 0      | 2    |

### Integration with the real CODEC

`VHDL/testbench/tb_RMAPTargetIP_CODEC.vhdl` connects `RMAPTargetIP`, with the unmodified
CODEC inside, through the Data/Strobe lines to a second unmodified CODEC that acts as
the RMAP initiator. The nodes have unrelated clocks (target 50/100/166 MHz, initiator
50/80/150 MHz), so the link runs at 100 Mbit/s one way and 80 Mbit/s the other. The test
checks:

- link start;
- write, read and RMW over the link, up to 2048 bytes (several times the 64-entry CODEC
  FIFOs, so FCT/credit flow control runs in both directions);
- data CRC errors on verified and unverified writes;
- leading-zero stripping of the reply address;
- time-code pass-through;
- the statistics counters on `statisticalInformation`.

Run from `VHDL/testbench`, with `CODEC` pointing to `SpaceWireCODECIP_100MHz/VHDL`:

```sh
vlib work
vcom -93 $CODEC/SpaceWireCODECIPFIFO9x64.vhdl $CODEC/SpaceWireCODECIPSynchronizeOnePulse.vhdl \
     $CODEC/SpaceWireCODECIPReceiverSynchronize.vhdl $CODEC/SpaceWireCODECIPTransmitter.vhdl \
     $CODEC/SpaceWireCODECIPStateMachine.vhdl $CODEC/SpaceWireCODECIPTimer.vhdl \
     $CODEC/SpaceWireCODECIPTimeCodeControl.vhdl $CODEC/SpaceWireCODECIPStatisticalInformationCount.vhdl \
     $CODEC/SpaceWireCODECIPLinkInterface.vhdl $CODEC/SpaceWireCODECIP.vhdl \
     ../RMAPTargetIPPackage.vhdl ../RMAPTargetIPBufferFIFO8x2k.vhdl ../RMAPTargetIPCRCRom.vhdl \
     ../RMAPTargetIPDecoder.vhdl ../RMAPTargetIPDMAController.vhdl ../RMAPTargetIP.vhdl
vcom -2008 tb_RMAPTargetIP_CODEC.vhdl
vsim -c -ggBusWidth=32 tb_RMAPTargetIP_CODEC -do "run -all; quit -f"   # also 16 and 8
```

Result (ModelSim 20.1): 26 passed, 0 failed at 8, 16 and 32 bit. The CODEC's own
testbenches (`sim/run_tests.do` in its repository) still pass, unchanged.

Behaviour checked includes:

- correct write, read and RMW replies: all command codes, incrementing and single
  address, Data Length 0 to 3000 bytes;
- header CRC error, incomplete header and EEP after the header discarded without a
  reply;
- invalid command codes rejected with status 2;
- key (3), logical address (12) and user rejection (10);
- data CRC (4), early EOP (5), EEP (7), too much data (6) and verify buffer overrun (9);
- RMW length error (11) and read with data characters (6);
- Reply SpaceWire Address mapping;
- read memory error terminated by EEP (5.4.3.10 c.1);
- random user authorisation latency.

**Deviations fixed.** The original v1.22 decoder failed 7 checks (11 on the 8-bit bus).
All of these are fixed in `RMAPTargetIPDecoder.vhdl`:

| # | Original behaviour | Now | ECSS-E-ST-50-52C |
|---|--------------------|-----|------------------|
| 1 | **Corruption/hang:** an unused packet type (0b10/0b11) with command 1010/1011 started the DMA, which was never stopped. The next command's data was written to the rejected packet's address, and the core could hang until reset. | Never executed; answered with status 2 | 5.3.3.4.6 |
| 2 | **Read with Data Length 0** (8-bit bus) read and returned one byte, then hung the core. | No memory access; reply with no data | 5.4.1.12 |
| 3 | A reply address of all zeros sent no address byte. | One 0x00 byte is sent | 5.1.6 d |
| 4 | `requestAuthorization` was raised **before** the header CRC was checked. | Raised only after a good header CRC and a valid command (new state `commandStateAuthorization`) | 5.3.3.4.8, 5.3.3.5.1 |
| 5 | EOP directly after a write/RMW header gave no reply. | Early-EOP reply (status 5); only EEP there is not answered | 5.3.3.6.6, 5.3.3.6.11 |
| 6 | RMW with Data Length 0 gave status 11. | Valid: reply with no data, no memory access | 5.5.1.12 d |
| 7 | Data Length 0: status 5 on 8-bit (CRC taken as data), status 10 on 16/32-bit. | Valid on all widths, no memory access | 5.3.1.12 |
| 8 | Unverified write: a data CRC mismatch (or extra data) aborted the bus transfer, losing bytes not yet written. | All Data Length bytes are written, then the error is reported | 5.3.3.6.10 NOTE 1, 5.3.3.6.12 |
| 9 | Extended Address, Initiator Logical Address, Transaction ID and instruction were not available for authorisation. | New outputs `rmapExtendedAddressOut`, `rmapInitiatorLogicalAddressOut`, `rmapTransactionIDOut`, `rmapInstructionOut` | 5.3.3.4.8 |

Two further robustness changes were made:

- A reply packet (type 0b00) arriving at the target is now discarded **silently**. It
  used to be answered with status 2, which could cause reply loops between nodes.
- A new command is not accepted while a bus transfer of the previous one is still
  running.

**Information** (left open by the standard): unused packet types with the reply bit set
are answered with status 2 (permitted, 5.3.3.4.6 c). A memory error during a read is
reported as a header with status 1 and Data Length 0, terminated by EEP, because the
core buffers the read data before sending the header.

**Simulation fixes in `RMAPTargetIPDMAController.vhdl`.** Two integer counters
overflowed their declared ranges in simulation (RMW of 3 or 4 bytes stopped ModelSim
with a fatal range error). `iReadModifyWriteByteCount` is now `range 0 to 7` (the
out-of-range value was only ever overwritten). `iReadModifyWriteReadDataCount` now wraps
explicitly with `mod 4`, as the 2-bit hardware counter already did. The synthesized
behaviour is unchanged.

## File versions

| File                                 | Version | Date       |
|--------------------------------------|---------|------------|
| RMAPTargetIP.vhdl                    | 1.21 + header information outputs | 2014-02-25 / 2026-12 |
| RMAPTargetIPDecoder.vhdl             | 1.22 + generic primitives + ECSS fixes | 2014-02-27 / 2026-12 |
| RMAPTargetIPDMAController.vhdl       | 1.20 + simulation range fixes | 2013-12-25 / 2026-12 |
| RMAPTargetIPPackage.vhdl             | 1.20, `cUseDevice` removed, `commandStateAuthorization` added | 2013-12-25 / 2026-12 |
| RMAPTargetIPBufferFIFO8x2k.vhdl      | new     | 2026-12    |
| RMAPTargetIPCRCRom.vhdl              | new     | 2026-12    |

## License

MIT License — Copyright (c) 2013 Shimafuji Electric Inc., Osaka University, JAXA.
See the header of each source file for the full text.
