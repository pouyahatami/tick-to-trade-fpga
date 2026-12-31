# Architecture

**What this document answers:** how the FPGA turns an incoming NASDAQ market-data packet into an outgoing order, block by block, and why each block is built the way it is.

**What it leaves out:** scope, hardware, budget, schedule and the survey of other projects. Those are in `HFT low-latency FPGA portfolio project plan.md`. 

Market statistics come from running `tools/itch_study.cpp` on NASDAQ files from 2019-12-30 and 2025-11-28. Numbers marked *(est.)* are arithmetic, not yet seen on hardware. Terms are defined in the [glossary](#glossary) at the end.

Draft 2, 2026-12-21.

## 1. What the design does

The FPGA sits on one 10 Gb/s Ethernet link, the KR260's SFP+ port. It receives NASDAQ ITCH market data, keeps an order book for one stock (SPY), and sends an order packet back out when a trigger fires. The trigger is a placeholder strategy: someone posts a new best bid of at least 100 shares.

Estimated latency, from the last bit of the price arriving to the first bit of the order leaving: **about 155 ns** without speculation, 6 to 19 ns less with it *(est.)*.

A parser and a book are common in projects like this. Two features make this one worth building:

1. **Speculative send.** Start sending the order before the price has finished arriving. Pick the destination IP at the last moment: the exchange if the price confirms the trade, a discard address if not. A wrong guess costs one harmless, well-formed packet.
2. **Book rollback, formally proven.** Update the book as each message arrives, before the frame's checksum is known. If the checksum fails, undo those updates. A formal proof shows the result is exactly as if the bad frame had never arrived.

Both come from CPU design:

| CPU | This design |
| --- | --- |
| Branch prediction | Start the order once side and shares are known |
| Branch resolution | Compare the price with the best bid |
| Squash | Send to the discard address instead |
| Precise exception | A frame arrives with a bad checksum |
| Reorder-buffer rollback | Undo log of old book values |
| Checking against Spike | Checking against a Python book that only sees good frames |

## 2. Blocks

![Block diagram: market data enters through SFP+ and passes through PCS/MAC RX, pkt_filter, mold_rx, realign and itch_decode. itch_decode feeds op_fifo and trigger. op_fifo feeds order_book, which exchanges old values with undo_log and sends the best bid to trigger. trigger crosses to the TX clock with go and commit into order_tx, then PCS/MAC TX and SFP+ out](docs/images/architecture_blocks.png)

| Block | What it does |
| --- | --- |
| PCS/MAC RX and TX | taxi's open-source 10G Ethernet core. RX turns the serial line into 8 bytes per clock and flags a bad frame checksum on the last word. TX does the reverse. |
| `pkt_filter` | Marks frames that are not our feed (wrong destination IP or UDP port), so the next block ignores them. |
| `mold_rx` | Checks the feed's sequence numbers and flags a gap, which means a packet was lost. |
| `realign` | Shifts each ITCH message so it starts at byte 0. |
| `itch_decode` | Extracts fields, sending each one on as soon as it arrives instead of waiting for the whole message. |
| `op_fifo` | 64-entry queue of book operations. Absorbs bursts, and the pause while the book is rolled back. |
| `order_book` | Every live SPY order, the total shares at each price, and the best bid and ask. |
| `undo_log` | The old value of every book write in the current frame, to restore if the frame was bad. |
| `trigger` | Raises `go` early, and `commit` once the price confirms the trade. |
| `order_tx` | Sends a pre-built order frame and fills in the destination IP at the last moment. |
| Control (slow clock) | Registers, counters, latency histograms, kill switch. |

## 3. Receive path

**No backpressure.** taxi's RX delivers one 64-bit word per cycle at 161.13 MHz on AXI-Stream, and nothing downstream may stall it: `tready` is tied high. Every block must accept a word every cycle, like a CPU pipeline with no stall signal.

**The checksum comes last.** A frame's FCS is its last 4 bytes, so the MAC reports a bad frame on `tuser` with the final word (`tlast`). By then every message in the frame has been parsed. Sections 4 and 6 deal with the consequences.

**`pkt_filter`** keeps a frame only if it is IPv4 UDP sent to the feed's destination IP and port.
Every frame still flows out, 1 cycle later, and a match signal tells `mold_rx` which ones to ignore.
The hardware needs a word counter, some comparators, one bit that remembers whether a VLAN tag was
seen, and one bit that remembers whether every check so far has passed. A frame that ends before
its port arrives never matches.

**The test data is recorded, not live.** Our own PC replays it over the cable, in two forms:

1. **Captured NASDAQ packets** (`.pcap`), sent exactly as recorded, headers included.
2. **NASDAQ's full-day files**, which hold messages without headers. Our program adds the headers.

Captured ITCH 5.0 packets carry a VLAN tag, so `pkt_filter` accepts two header layouts:

| Layout | Ethernet | IPv4 | UDP | Total | Port checked in |
| --- | --- | --- | --- | --- | --- |
| Untagged | 14 | 20 | 8 | 42 bytes | Word 4 |
| One VLAN tag | 18 | 20 | 8 | 46 bytes | Word 5 |

- **One VLAN tag (0x8100 at bytes 12 to 13) is accepted.** Every later field is then 4 bytes
  further on. The tag number is ignored. A frame with two tags is dropped.
- **IP options are not accepted.** The byte that holds the IP version and header length must be
  0x45, which means a 20-byte header. Longer headers are legal, but no captured NASDAQ packet we
  measured had one.

The MoldUDP64 header starts in word 5 in both layouts, at byte 42 or byte 46. `pkt_filter` passes
one bit along with the frame so that `mold_rx` knows which.

**`mold_rx`** reads the MoldUDP64 header, which carries a sequence number and a message count. A jump in the sequence number means a lost packet, and the book cannot be trusted until the missing messages are recovered.

**`realign`** exists because ITCH messages have different lengths and are packed back to back, so a message can start at any of the 8 byte positions in a word. It is the same problem as unaligned loads.

**`itch_decode`** sends the early fields (message type, stock, order reference, side, shares) as soon as they arrive, and the price separately. That split is what makes the speculative send possible.

## 4. Speculative send

### The problem

Price is the last field of an Add Order. For an Add Order that is the only message in its packet, the fields arrive here:

| Incoming word (8 bytes each) | Bytes | Field |
| --- | --- | --- |
| 8 | 64 to 66 | Message type, stock |
| 10 | 83 to 87 | Side, shares |
| 12 | 96 to 99 | Price |

These positions are for an untagged packet. With a VLAN tag every field is 4 bytes later, so the shares finish in word 11 while the price is still in word 12. Starting on shares would then save one word less. The timing below has not been reworked for tagged packets.

Without speculation, the order cannot start until word 12 has arrived and the price has been compared.

### The idea

The first three words of the order frame are constant. The destination IP doesn't start until word 3:

| Order word | Bytes | Contents |
| --- | --- | --- |
| 0 to 2 | 0 to 23 | Ethernet header and start of IP header, all constant |
| **3** | 24 to 31 | IP checksum, source IP, **first half of destination IP** |
| 4 | 32 to 39 | Rest of destination IP, UDP ports |
| 5 on | 40 on | Price, shares, sequence number |

So the trigger works in two steps:

- **`go`**: side and shares look right. Start the order frame.
- **`commit`**: the price beats the best bid, the book is settled, and every risk check passes. It must reach `order_tx` before word 3 goes out, and it picks the destination.

The deadline is hard. Once a frame starts, taxi's TX must receive one word every cycle, and a gap is an underflow error (`taxi_axis_baser_tx_64.sv`). So `order_tx` cannot wait: `commit` has 3 TX cycles after `go`.

**The default is discard.** If `commit` is late, missing or false, the order goes to the discard address. The design fails safe with no extra logic.

**The two addresses have the same ones'-complement sum**, so the IP checksum is identical for both and only the 4 destination bytes change. Eurex assigns its discard addresses this way. Example: 192.168.10.2 and 172.16.30.154 (C0A8 + 0A02 = AC10 + 1E9A = CAAA).

### Why a discard address, not a corrupted checksum

The usual way to cancel a wrong guess is to corrupt the frame's FCS so the receiver drops it. CME and Cboe Futures prohibit that ([CME 2020 filing](https://cftc.gov/filings/orgrules/rule072420cmedcm003.pdf), Q23; [Cboe Futures 2021 filing](https://cftc.gov/filings/orgrules/rule031521cfedcm003.pdf)).

Eurex instead provides discard addresses for exactly this purpose, and packets sent there must be well formed ([Circular 010/20](https://www.eurex.com/ex-en/find/circulars/circular-1752276); [T7 slides, September 2026](https://www.eurex.com/resource/blob/48918/4f724c9415d2731cfb27295db6269c9c/data/presentation-insights-into-trading-system-dynamics.pdf), slides 8 to 12). Since 2026-04-20 Eurex also counts every started frame against the rate limit, so aborting a frame no longer avoids the limit ([Circular 116/25](https://www.eurex.com/ex-en/find/circulars/circular-4841076)).

This is Eurex's rule applied to NASDAQ data; no NASDAQ rule either way was found. The README must say so.

### How early to start

Three start points, selectable by register in one bitstream. "Frames per real order" counts every frame sent, discarded or not, for each real trigger, measured on SPY after the open:

| Start point | Saves *(est.)* | Frames per real order, 2019 / 2025 |
| --- | --- | --- |
| Wait for price (no speculation) | 0 | 1 / 1 |
| Start on shares (**default**) | 1 to 2 words, 6 to 12 ns | 15.5 / 4.2 |
| Start on stock | 2 to 3 words, 12 to 19 ns | 33.0 / 23.0 |

The saving is modest: about 4 to 12% of the 155 ns path. The result worth publishing is the trade-off curve, nanoseconds saved against frames wasted.

Every frame counts against the exchange's rate limit. The busiest single-stock rate in the data was about 6,700 frames per second (start on stock, MSFT), against Eurex's 2020 limit of 25,000 per second. Check the current limit before quoting it.

### A bad frame after the order has started

- **One-message packet:** the FCS verdict arrives in the same word as the price, so `commit` includes it. A bad frame never produces an order.
- **Longer packets:** the verdict arrives at the end of the packet, possibly after the order has left. If the order is still being sent, abort it with TX `tuser`. If it has already gone, count it in `escaped`, and publish that count.

## 5. Order book

### Why only SPY

In the first 10 to 14 minutes after the open, SPY peaked at 1,749 live orders (2019), against 20,000 to 48,000 for AAPL and MSFT. It is among the busiest stocks in book updates but has by far the fewest live orders, so its book fits easily in block RAM. Four stocks would need 256K entries, which is all 64 UltraRAMs on the K26.

### Order table: finding an order by its reference number

Execute, Cancel and Delete messages carry only the order reference, so the book must look up the order's side, price and shares.

- 8K entries: two banks, each with 2,048 rows of 2 orders. A new order goes into the emptier of its two possible rows.
- Index with an XOR hash of the reference, not its low bits: about 76% of reference numbers are odd.
- A 16-entry overflow CAM catches the rest. In a replay of SPY's full day on 2019-12-30 through the Python model, at most 2 entries were in use at once.

### Level table: total shares at each price

- 4,096 price ticks per side, centred on the 09:30 midpoint, with 32-bit share totals: 8 block RAMs.
- Orders outside the window stay in the order table with a `far` flag and never touch the level table.

### Best bid and ask

An occupancy bitmap, one bit per level, searched with a two-level find-first-set over 64 words of 64 bits. When the best level empties (2 to 5% of operations), the next one was never more than 45 ticks away.

### Throughput: one operation every 2 cycles

The densest possible traffic is all Replace messages: 37 bytes for 2 book operations, or 2.3 words per operation. The link cannot deliver operations faster than that, so one every 2 cycles keeps up.

That allows a simple pipeline: read in cycle 1, modify and write in cycle 2. The next read always sees the new value, so the level table needs no forwarding, even though 11 to 33% of operations hit the same level as the one before.

The order table has a longer read latency, so it needs one bypass: an Add followed at once by an Execute or Delete of the same order. This is the same idea as store-to-load forwarding.

### When the book stops trading

`settled` is low while any operation is in flight or being undone, and `trigger` cannot commit while it is low.

The book is marked **stale** and trading stops if:

- the overflow CAM fills,
- the best price comes within 64 ticks of the edge of the level window,
- a sequence gap is found, or (stage 1 only) a frame has a bad checksum.

## 6. Rollback after a bad frame

### Why it's needed

The book is updated as each message arrives, but the frame checksum only arrives at the end, and a packet can hold up to 78 book operations. Waiting for the checksum before touching the book would delay every message by up to a whole packet. So the book updates immediately and is repaired if the frame turns out bad, just as a CPU executes past an instruction that might still fault.

### Stage 1, built first: stop trading

A bad frame or a sequence gap marks the book stale. Route every book write through one port anyway, so stage 2 can be added later.

### Stage 2: undo log

- Every book write already reads the old value, so push {address, old value} into a 128-entry log. The worst case is 78 operations per packet (39 Replaces); the most seen in the data was 62.
- **Frame good:** clear the log.
- **Frame bad:** pop the log in reverse, one entry per cycle, while `op_fifo` holds the next frame's operations. Worst case: 78 cycles, with about 34 operations queued *(est.)*.
- The book is then exact as of the last good sequence number. Apply the retransmitted or B-feed copy of the lost packet, and trading resumes.

## 7. Clocks

There are two clock domains, both nominally 161.13 MHz:

- **RX** runs on the clock recovered from the incoming signal, which is the sender's clock.
- **TX** runs on a clock derived from the board's 156.25 MHz reference.

They differ by a few parts per million, so the order path must cross between them. The plan's 139 ns budget left this out.

- Only two 1-bit signals cross, `go` and `commit`, through 2-flop synchronisers. Price and shares cross as a held bus that `order_tx` doesn't read until word 5, by which time it is stable.
- The crossing costs 2 to 3 TX cycles, or 12 to 19 ns, which brings the estimate to about 155 ns without speculation *(est.; the PHY part uses AMD's figures, not taxi's)*.
- Each crossing has 1 cycle of uncertainty. With start on shares, `commit` arrives at most 3 TX cycles after `go`. That meets the deadline, with no slack in the worst case.
- With start on stock, the price is 4 to 5 words behind, so `go` is held back about 2 cycles. The savings table already includes that.
- The RX stream pauses 1 cycle in 33 (the 64b/66b gearbox, as in Aurora). A few commits will be late and go to discard. Count them in `late_commit`, and if that exceeds about 1%, delay `go` by one cycle.

**Timestamps.** Latency timestamps taken within one domain are exact to a cycle. Anything spanning RX to TX has ±1 cycle of uncertainty; say so next to the plots.

## 8. Verification and measurement

### What is proven

With SymbiYosys, on a small configuration such as 4 orders and 8 levels:

1. **Rollback is invisible.** For any sequence of good and bad frames, once the undo log is empty, the book equals a reference book that only received the good frames. This is the CPU statement "speculation is architecturally invisible".
2. **No unauthorised orders.** An order never goes to the exchange address unless `commit` was set and every risk check passed.
3. **Timing and capacity.** The destination is always chosen by word 3, and nothing overflows.

### Test layers

| Layer | What it checks |
| --- | --- |
| Python golden model | Book and orders over a full NASDAQ day |
| cocotb | Every message at all 8 byte alignments, random gaps, random bad frames |
| Formal | The three properties above |
| Hardware | An injector after the MAC flips a payload bit and forces the bad-frame flag |

### Headline experiment

From one bitstream:

1. Latency histograms for each start point, at least 100,000 samples each.
2. Nanoseconds saved against discarded frames per real order.
3. `late_commit` and `escaped` counts.
4. Book mismatches against the model with injected bad frames. Target: 0.

Measure first in transceiver loopback, for precision. Then measure against a real NIC: that proves the link works with real equipment, and a packet capture shows exchange and discard traffic arriving separately.

### Report two latencies

With speculation, the frame starts before the decision is made, so "first bit out" no longer tells the whole story. Report both:

- last price bit in, to first bit of the order frame out
- last price bit in, to first bit of the destination IP out

## 9. Differences from the project plan

| Plan says | Now | Why |
| --- | --- | --- |
| 1 to 4 stocks, 16K direct-mapped order table indexed by low bits | SPY only, hashed two-choice table | The planned table overflowed by 41,918 entries in 2019 and 114,174 in 2025 |
| 1,024-tick price window | 4,096 ticks | Cheap with one stock |
| Book takes one message per cycle, with forwarding | One operation per 2 cycles, one bypass | The link cannot deliver more |
| One RX clock, 139 ns | RX-to-TX crossing, about 155 ns | TX has its own clock |
| Neural net as the optional July stage | Undo log and its proof | Builds on CPU and formal experience; start only if the June hardware gate passes |
| "Few students have shown a KR260" | Don't claim this | Others have since built 10G designs on the KR260 |

## 10. Open questions

- **Peak live orders over a full day.** The sizes above come from the first minutes after the open, and 2025-11-28 was a shortened session. Rerun `tools/itch_study.cpp` on a full day.
- **Real packet framing.** NASDAQ's full-day files contain messages, not packets, so packet sizes are assumed when we build them. The 36 consecutive captured packets we have (2023-08-22, 09:30) carry 1 to 3 messages each, which is too few to generalise from.
- **Timing at 161 MHz on the K26.** Not tried yet: the local Vivado 2026.1 has no Zynq UltraScale+ device support installed.
- **How Eurex treats a frame aborted with a corrupted FCS.** Circular 116/25 doesn't say.
- **How the board sets the feed address and port.** `pkt_filter` keeps a packet only when its
  destination IP and UDP port equal two config inputs, so those inputs must hold what the sender
  uses. Either fix them in the top-level design, which means a rebuild to change feeds, or have
  the K26's ARM processor write them to registers at startup. `pkt_filter` assumes they don't
  change while traffic flows, so a register write must happen while the link is idle. Decide
  when the top level is built.

## Glossary

| Term | Meaning |
| --- | --- |
| FCS | Frame check sequence: the 4-byte CRC at the end of every Ethernet frame. |
| EtherType | The 2 bytes at bytes 12 to 13 of an Ethernet frame that say what comes next: 0x0800 means IPv4. |
| VLAN tag | Optional 4 bytes after the MAC addresses that put a frame on one virtual network. A tagged frame has 0x8100 where the EtherType would be. |
| IP options | Optional extra fields at the end of the IPv4 header. Byte 14 gives the IP version and header length: 0x45 means version 4 with no options. |
| PCS, MAC | The Ethernet layers above the transceiver. The PCS does 64b/66b encoding, as in Aurora. The MAC handles frames and the FCS. |
| GTH, SFP+ | The FPGA's serial transceiver, and the pluggable cage the cable plugs into. |
| taxi | Open-source FPGA Ethernet library (successor to verilog-ethernet) that supplies the PCS and MAC. |
| ITCH 5.0 | NASDAQ's market-data format, with messages such as Add Order, Execute, Cancel, Delete and Replace. |
| MoldUDP64 | NASDAQ's wrapper that packs ITCH messages into UDP packets with a sequence number. |
| Stock locate | 2-byte number in every message that says which stock it is about. |
| Order reference | 8-byte ID of one order, used by the later messages that change it. |
| Price level, tick | All orders at one price, whose shares the book totals. A tick is the smallest price step. |
| Best bid, best ask | The highest price anyone will buy at, and the lowest price anyone will sell at. |
| Sequence gap | A missing sequence number, meaning a lost packet. |
| A/B feed, retransmission | Two identical copies of the feed on separate paths, and a server that resends lost packets. Either can fill a gap. |
| Discard address | An exchange IP address that accepts packets and drops them, provided for speculative sends. |
| Risk checks | Maximum shares, a price collar around the best bid and ask, an order-rate limit, and a kill switch (plan, Scope 3+). |
| NIC | The network card in the test PC. |
| UltraRAM | 288 Kb RAM block on UltraScale+ devices. |
