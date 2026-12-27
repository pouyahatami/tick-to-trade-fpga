# Instructions for coding agents

Read this file before changing the repository.

## Project

This repository implements a low-latency NASDAQ ITCH 5.0 tick-to-trade pipeline on an AMD Kria KR260 board. It receives market data over 10 Gb/s Ethernet, keeps an order book, and sends an order packet back out. The Ethernet PCS and MAC come from the taxi library; the blocks after the MAC are this project's RTL.

The architecture in `ARCHITECTURE.md` is a draft and not final.

## Source priority

When information conflicts, use this order:

1. Official protocol specifications (NASDAQ ITCH 5.0, MoldUDP64, IEEE 802.3, IPv4, UDP), AMD device and board documentation, and the checked-out taxi source.
2. RTL, tests, formal properties, constraints, and build configuration in this repository.
3. Accepted specifications: `ARCHITECTURE.md` and the module documents, which are kept outside this repository.
4. Proposals, estimates, and old notes.

Flag conflicts and update the lower-priority source.

## Non-negotiable rules

- Do not change the top-level module name or port list without an explicit interface decision and matching updates to the constraints (`.xdc`), the testbench, and documentation.
- Write every document as a Markdown (`.md`) file.
- Do not commit or push module documents, the `.md` files that explain one block, such as `pkt_filter.md`, or their diagrams. They crowd the repository. Keep them in the planning folder outside it. `ARCHITECTURE.md` and its diagrams stay in the repository.
- Add or update tests with behavioral changes.
- Specify cycle timing, clock domain, stalls, reset behavior, FIFO boundaries, and pin direction for externally visible behavior.
- Never present an estimate as a synthesis, timing, formal, or on-board result, including latency.
- Do not commit generated build products, such as Vivado run directories, bitstreams, simulator builds, and waveforms.

## Diagrams

- Ask the user before generating any diagram. Say what it will show, and wait for approval.
- Make diagrams in documents as images in the Excalidraw hand-drawn style: the Excalidraw font,
  thin black lines, and a white background. Do not use ASCII or Mermaid diagrams.
- Keep the diagrams of committed documents under `docs/images/`. Commit the `.png` that the document shows and the
  `.excalidraw` source with the same name, so the diagram can be edited later.

## RTL style

- Keep synthesizable design files under `rtl/`.
- Use `default_nettype none` and restore `default_nettype wire` at the end of compilation units. Write
  the ports of a design file as `input var logic` and `output var logic`, because Vivado and Questa
  reject plain `logic` inputs under it.
- Use explicit widths and avoid implicit nets.
- Declare signals and ports as `logic`. Use `wire` only for a net with more than one driver.
- Connect instance ports with `.*` when the connected signals have the same names as the ports.
  Name only the ports that differ, for example `.*, .tx_word(boot_tx_word)`. Use `.port(signal)`
  for every port only when no signal names match.
- Keep clocked and combinational logic clearly separated.
- Cross clock domains only through a named synchronizer module. Never sample a signal from another
  clock domain with a bare flop.
- Use nonblocking assignments in sequential logic.
- Use the same file header in every source file.
- Keep the module comment to one line that states what the module does. Put the explanation,
  such as address decoding, latency, and key constraints, in the module document,
  not in the source file.
- Avoid multi-line comments. Use one only when a short comment cannot capture a non-obvious
  constraint, such as a timing hazard, and move any longer explanation to the module document.
- Give comments full sentences and explain intent or constraints, not obvious syntax.
- Do not end a code comment with a period. Periods between sentences inside a comment stay.
- Prefer lines at or below 100 characters.
- Use LF line endings and end every text file with a newline.

## Verification

Run the smallest relevant test first, then the complete available regression. Verification is expected to grow through directed simulation, protocol conformance, differential model checking, constrained-random testing, formal properties, timing closure, and on-board tests.

A feature is incomplete until intended timing and failure behavior are tested.

Do not report a test as passed unless it ran to completion. Read the simulator log, not just the
exit code. If a tool is missing or a flow cannot run, report that and the exact command attempted.

For a bug fix, first show the test failing on the unfixed RTL. When the RTL and the Python model
disagree, fix the RTL unless the model is shown to be wrong; in that case fix the model and say why.

Keep testbenches under `tb/`. Name each testbench after the module it tests with a `_tb` suffix,
for example `pkt_filter_tb.sv` for `pkt_filter`.

Give testbench tasks, functions, and their arguments clear names that state what they do or
hold, for example `expected_match` or `test_name`. Do not use vague or abbreviated names such as
`what`, `exp`, or `tmp`.

Do not use banner comments in a testbench, such as a label between two lines of dashes
(`// ----`). Separate sections with a blank line.

Group a testbench's checks into numbered tests:

- Start each test with a one-line comment and a matching `$display` header that number the test
  and name the protocol or feature it covers, for example `Ethernet`, `IPv4`, `UDP`, or
  `register control` for behavior not tied to a protocol:

  ```systemverilog
  // Test 2, IPv4: a fragment addressed to the feed is dropped
  $display("Test 2: IPv4, fragment addressed to the feed is dropped");
  ```

- Let each test set its own configuration, so it can be read, moved, or removed alone. When a
  test depends on state that the previous test leaves, say so in its comment.
- Do every check in a check task that prints an indented `pass` or `FAIL` line with the check
  name, the actual values, and on failure the expected values. Do not check with inline `if`
  blocks.
- End with one summary line that reports `PASS` or `FAIL` and the number of failed checks.

In a testbench, drive the design's inputs on the falling edge of the clock and check its outputs
on the rising edge. Do not use `#` delays to move stimulus away from a clock edge.

## Current commands

Add commands here only when the flow is checked into the repository and verified. Run these from
the repository root in PowerShell. Their output goes under `build/`.

`pkt_filter`, Python model tests and test vectors:

```powershell
.venv\Scripts\python.exe -m pytest tb/pkt_filter
.venv\Scripts\python.exe tb/pkt_filter/make_test_vectors.py
```

`pkt_filter`, lint. Verilator is installed in WSL only:

```powershell
wsl verilator --lint-only -Wall --top-module pkt_filter rtl/pkt_filter.sv
```

`pkt_filter`, simulation. Write the test vectors first, and read the last lines of the log:

```powershell
if (-not (Test-Path build/questa/pkt_filter)) { vlib build/questa/pkt_filter }
vlog -sv -timescale 1ns/1ps -work build/questa/pkt_filter rtl/pkt_filter.sv tb/pkt_filter_tb.sv
vsim -c -lib build/questa/pkt_filter pkt_filter_tb -l build/questa/pkt_filter.log -do "run -all; quit -f"
```

- Stop if `vlog` reports an error. `vsim` would then run the last build that worked.
- The Questa Starter license runs one simulation at a time, so do not run simulations in parallel.

Models of the blocks after `pkt_filter`, and the packet program, tests:

```powershell
.venv\Scripts\python.exe -m pytest tb/models tools
```

Packets from a NASDAQ day file. The first two commands need `g++` in WSL and write to `build/`:

```powershell
wsl g++ -O2 -Wall -Wextra -o build/extract_stock tools/extract_stock.cpp
wsl bash -c "gzip -dc /mnt/c/Projects/HFT/data/12302019.NASDAQ_ITCH50.gz | build/extract_stock SPY > build/day/spy_20191230.itch"
.venv\Scripts\python.exe tools/day_to_packets.py build/day/spy_20191230.itch build/day/spy_open.pcap --end 09:31
```
