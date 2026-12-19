# RT5: A Tiny Language Model Running on the Nexys A7

**CPE 487 Final Project** · Robert Savely, Xiangxi (Mall) Wang, Lenny Yanza

We built a small language model that runs entirely in hand-written SystemVerilog on the Nexys A7, with no processor and no PC doing the math. You type on a laptop, the letters travel over the USB serial cable into the FPGA, and the model writes a story back one character at a time.

### Demo

[![Demo: the board writing stories in the web interface](images/fpga-language-demo.gif)](https://youtu.be/TpKt-Qx8c6c)

**[▶ Watch the demo video on YouTube](https://youtu.be/TpKt-Qx8c6c)**

In the video we type a prompt into the web interface and the board writes the rest, at temperatures 0.6, 1.0 and 0.0. The only controls on the board are the switches and the button: **SW1–SW0** set the temperature, **SW2** picks whether it stops after 200 characters or keeps writing until you type, and **BTNC** is reset. Nothing else visible happens on the board itself, since all the output goes to the PC.

## Contents

1. [Expected behavior](#1-expected-behavior)
2. [How it works](#2-how-it-works)
3. [Inputs and outputs](#3-inputs-and-outputs)
4. [Steps to run](#4-steps-to-run)
5. [Results](#5-results)
6. [Modifications](#6-modifications)
7. [Process](#7-process)
8. [Repository guide](#8-repository-guide)

---

## 1. Expected behavior

The board acts like a tiny chatbot that writes children's stories. Everything you type is sent to the FPGA, echoed back to your screen, and read by the model one character at a time. When you press Enter, the model starts writing: it picks the next character, sends it to your screen, feeds that character back into itself, and repeats.

| What you do | What the board does |
|---|---|
| Type a letter | The letter travels over the USB-UART wire as 10 bits. `uart_rx` turns those bits back into a byte and puts it in a 256-byte queue. The control FSM takes it from the queue, echoes it to your screen through `uart_tx`, and feeds it into the model, which updates its memory of the text so far (steps 0–19, about 5 ms). |
| Press Enter | The model starts writing. The sampler (step 20) picks the next character from 256 scores, `uart_tx` sends it to your screen, and the same character is fed back in as the next input. This repeats until 200 characters are written (SW2 down) or until you type something (SW2 up). |
| Type while it's writing | It stops after the current character, sends a new line, and goes back to reading. What you typed becomes the next part of the conversation. |

### Controls

| Control | Setting | Effect |
|---|---|---|
| SW1–SW0 | `00` | Temperature 0: always picks the most likely character, so the output is the same every time |
| | `01` | Temperature 0.6 |
| | `10` | Temperature 0.8 |
| | `11` | Temperature 1.0: the most random and creative |
| SW2 | down | Write 200 characters per Enter, then stop |
| | up | Keep writing until you type something |
| BTNC | press | Reset: clears the queue, the control FSM and every module |

### Equipment

- **Hardware:** only the Nexys A7-100T and its micro-USB cable, which carries power, programming and the serial link. No Pmods, VGA or speaker.
- **Software:** Vivado to program the board, and Chrome or Edge to open `interface/index.html`. Any serial terminal at 115200 baud, 8 data bits, no parity, 1 stop bit also works.

### Example run

See the [demo video](#demo) for a full run in the web interface at three temperatures.

---

## 2. How it works

![RT5 system block diagram](images/block_diagram.png)
*RT5 system block diagram*

### 2.1 The model

RT5 is a recurrent, byte-level language model: it reads and writes one byte (character) at a time, so its vocabulary is the 256 possible byte values. Each character becomes a vector of 256 numbers. That vector passes through two memory layers (each with 128 complex-number channels that decay, rotate and mix in the new character) and several matrix layers. The result is 256 scores, one for each possible next byte. It was trained on the TinyStories dataset. On the FPGA all values are Q16.16 fixed point (a 32-bit integer equal to the real value × 65536), so the hardware only needs integer adders and multipliers.

### 2.2 The 21-step schedule

For each character, the sequencer runs these steps in order. All five compute units share one vector RAM, so only one runs at a time, and each step writes its result into a RAM slot that the next step reads. `start` runs steps 0–19 for every character, typed or generated. `sample` runs only step 20, so the control FSM decides when a new character gets picked.

| Step | Unit | What it does |
|---|---|---|
| 0 | vec_alu | Look up the input byte's row in the embedding table E, turning the character into 256 numbers (`x`) |
| 1 | vec_alu | Look up the byte's row in a second table, CODE, scaled by 1/7 (`c`), the input that drives memory layer A |
| 2 | layernorm | `z1 = LN_a(x)` |
| 3 | gate_unit | Update memory layer A from `z1` and `c`, and read it out (`s`) |
| 4 | matvec | `p = V · s` (shrink 256 numbers to 128) |
| 5 | matvec | `h = A · p` (grow back to 256) |
| 6 | vec_alu | `h = x + h` (add the original input back in) |
| 7 | layernorm | `z = LN_b(h)` |
| 8 | matvec | `w = V · z1` |
| 9 | vec_alu | `w = p + p · tanh(w)` ("modulate": `w` controls how strongly `p` passes through) |
| 10 | matvec | `pre = D · w` |
| 11 | vec_alu | `pre = x + pre` |
| 12 | layernorm | Normalize `pre` |
| 13 | vec_alu | `pre = tanh(pre)`, the input that drives memory layer B |
| 14 | gate_unit | Update memory layer B from `z` and `pre`, and read it out (`y`) |
| 15 | matvec | `ry = R · y` (shrink to 80 numbers) |
| 16 | matvec | `f = L · ry` (grow back to 256) |
| 17 | vec_alu | `f = h + f` |
| 18 | layernorm | Normalize `f` |
| 19 | matvec | `logits = E · f`, one score for each of the 256 possible next bytes (reuses the step 0 table) |
| 20 | sampler | Pick the next byte from the 256 scores, using the temperature from the switches |

One full pass (steps 0–19) takes about 500,000 clocks, around 5 ms at 100 MHz. The seven matrix steps (4, 5, 8, 10, 15, 16, 19) take most of it.

### 2.3 Lenny's modules

#### uart_rx.sv

Receives one character from the PC over a single wire (115200 baud, 8N1) and outputs it as an 8-bit byte, with a one-clock `valid` pulse. The PC's signal isn't timed to our clock, so it passes through two flip-flops (`rx_meta`, then `rx_sync`) to let any metastability settle. A third flip-flop (`rx_prev`) remembers the last value so we can spot the falling edge of the start bit. One bit lasts 100,000,000 / 115,200 ≈ 868 clocks, so the receiver waits 434 clocks to reach the middle of the start bit, then samples every 868 clocks, in the middle of each bit where the wire is stable.

| State | What happens | Moves on when |
|---|---|---|
| IDLE | The wire rests at 1; counters stay at 0 | `falling_edge` = 1 → START |
| START | Counts up to the middle of the start bit (count 433) | Wire is 1 again → IDLE (noise). Still 0 → DATA |
| DATA | Every 868 clocks, shift the wire's value into the shift register and add 1 to `bit_count` | After the 8th bit (`bit_count` = 7) → STOP |
| STOP | Waits one more bit time for the stop bit. If the wire is 1, copy the shift register to `data` and pulse `valid`. If it is 0, the frame was bad and the byte is dropped | Always → IDLE |

Key equations:

```
falling_edge = rx_prev AND NOT rx_sync
half_bit_end = (clk_count == 433)
bit_end      = (clk_count == 867)
DATA:  shift_reg = {rx_sync, shift_reg[7:1]}
STOP:  valid     = bit_end AND rx_sync
```

![uart_rx synchronizer, edge detector and state machine](images/uart_rx_fsm.png)
*uart_rx synchronizer, edge detector and state machine*

![The letter "A" on the serial wire](images/uart_frame_A.png)
*The letter "A" on the serial wire*

#### uart_tx.sv

Sends one byte to the PC in the same 8N1 format and tells the rest of the design when it's busy and when it's done. On `start`, the whole frame is loaded at once into a 10-bit shift register, `{1 (stop), data[7:0], 0 (start)}`. The wire is always bit 0 of that register, so the start bit goes out first. Every 868 clocks the register shifts right by one and a 1 enters from the left, so after 10 bits the wire rests at 1 (idle).

| State | What happens | Moves on when |
|---|---|---|
| IDLE | The register holds all 1s, so the wire idles at 1; `busy` = 0 | `start` → load `{1, data, 0}` and go to SEND |
| SEND | `busy` = 1. On each `bit_end`, shift right, reset the counter and add 1 to the bit count | `frame_end` → pulse `done`, go to IDLE |

```
tx        = shift_reg[0]
busy      = (state == SEND)
bit_end   = (clk_count == 867)
frame_end = bit_end AND (bit_count == 9)
on bit_end: shift_reg = {1, shift_reg[9:1]}
```

![uart_tx state machine and shift register](images/uart_tx_fsm.png)
*uart_tx state machine and shift register*

#### sequencer.sv

The conductor of the model. For each character it runs the fixed 21-step schedule: start one compute unit with the right settings (which weights, which RAM addresses, sizes), wait until it's done, then move on to the next step. It waits for each unit's `done` instead of using a timer, because the units take very different amounts of time. The sequencer never touches the data itself; it only tells each unit what to do and when.

| State | What happens | Moves on when |
|---|---|---|
| IDLE | No unit is selected (`sel` = NONE). On `start`, save the byte and set `step` = 0. On `sample`, set `step` = 20 | `start` or `sample` → ISSUE |
| ISSUE | Lasts exactly one clock. The start pulse of this step's unit is 1, and the step's settings are on the wires | Always → WAIT |
| WAIT | Stays while the unit works | Unit's `done`: last step → pulse `done`, go to IDLE. Otherwise `step + 1`, go to ISSUE |

```
last_step = (step == 19) OR (step == 20)
mv_start  = (state == ISSUE) AND (unit == SEL_MV)     (same for ln_start, gu_start, va_start, sp_start)
sel       = (state == IDLE) ? SEL_NONE : unit
unit_done = 5-to-1 mux of the current unit's done
row_addr  = table_base + {byte_reg, 8'b0}              (steps 0 and 1)
```

Steps 0 and 1 look up the input byte's row in a weight table. Each row is 256 weights long, so the row starts at byte × 256, which is just the byte with eight 0s added on the right. No multiplier is needed.

![Sequencer state machine](images/sequencer_fsm.png)
*Sequencer state machine*

#### rt5_core.sv

Wires the model together: the sequencer, the five compute units (matvec, layernorm, gate_unit, vec_alu, sampler), the shared vector RAM and the weight ROM. Each unit has its own read address, write address, write data and write enable. A `case (sel)` connects only the selected unit's four signals to the RAM (`sel` 1 = matvec, 2 = layernorm, 3 = gate_unit, 4 = vec_alu, 5 = sampler). The RAM's read data goes to all five, but only the active one uses it. Only matvec and vec_alu read weights, so the ROM address is a 2-way choice. When nobody is selected, every RAM input defaults to 0, including write enable, so the model's memory can't be overwritten by accident.

```
w_addr = (sel == SEL_VA) ? va_w_addr : mv_w_addr
```

![rt5_core shared-RAM multiplexer](images/rt5_core_mux.png)
*rt5_core shared-RAM multiplexer*

### 2.4 Robert's modules

#### gate_unit.sv (the memory)

The gated rotating memory. For each of the 128 channels `j` it updates one complex number `(re, im)` and writes a readout. It loads 6 VRAM words (`u`, `v`, `d_re`, `d_im`, `re`, `im`) and 7 parameters, runs 5 nonlinear functions one after another, then rotates the old memory, mixes in the new input and writes 4 words.

The main equations:

```
r      = sigmoid(gate · u + decay)            how much of the old memory to keep
t      = tanh(tgain · v)
ph     = theta + t / 2                        rotation angle (in turns)
new_re = r·cos(ph)·re − r·sin(ph)·im + (1 − r)·d_re
new_im = r·sin(ph)·re + r·cos(ph)·im + (1 − r)·d_im
q      = 2·sigmoid(ru1 · u + ru2 · v + rc)
out    = q · (new_re, new_im)
```

The two drawings below show which states each calculation happens in and how the states connect. Part 1 covers loading the inputs, the PREP sums and the five nonlin calls. Part 2 covers mixing in `r`, the six products, the update and the four writes.

<table>
<tr>
<td><img src="images/gate_unit_fsm_1.jpg" alt="gate_unit state machine and datapath, part 1"></td>
<td><img src="images/gate_unit_fsm_2.jpg" alt="gate_unit state machine and datapath, part 2"></td>
</tr>
<tr>
<td><em>Part 1: load, prep and nonlin</em></td>
<td><em>Part 2: mix, products, update and write</em></td>
</tr>
</table>

#### rt5_top.sv (control FSM and FIFO)

The top level for the board. It connects the model (`rt5_core`) to the PC over UART, turns the switches into a temperature, and runs the control FSM that decides when a byte is echoed, fed to the model, or generated. Bytes arrive from the PC about every 87 µs, but the model needs about 5 ms per byte, so received bytes wait in a 256-slot FIFO. `wr_ptr` is where the next byte goes and `rd_ptr` is the oldest byte not yet taken. Both are 8 bits, so 255 + 1 wraps back to 0 by itself and the FIFO works like a circle.

The FSM has two loops that share ECHO → FEED → FEED_WAIT:

- **Catch-up loop (before Enter):** WAIT → ECHO → FEED → FEED_WAIT → WAIT. The model reads the prompt one byte at a time. Its predictions aren't used yet, because the next byte is already known.
- **Writing loop (after Enter):** SAMPLE → SAMP_WAIT → ECHO → FEED → FEED_WAIT → SAMPLE. The byte the model picks is sent to the PC and then fed back in as its next input.

![rt5_top control FSM](images/rt5_top_fsm.jpg)
*rt5_top control FSM*

#### layernorm.sv

LayerNorm over the 256 words of one VRAM slot. It reads the same 256 words three times, and each READ state is there because VRAM and the parameter ROM return data one clock after the address goes out.

The main computations:

```
mean    = (x[0] + x[1] + ... + x[255]) / 256          pass 1
var     = ((x[j] − mean)² summed over j) / 256 + 1    pass 2
std     = isqrt(var << 16)                            isqrt
inv_std = 2^32 / std                                  udiv
out[j]  = (x[j] − mean) · inv_std · γ[j] + β[j]       pass 3
```

The state machine below shows which states do each computation. Each pass is one row with a loop that runs 256 times, and isqrt and udiv run in between passes 2 and 3.

![layernorm state machine](images/layernorm_fsm.jpg)
*layernorm state machine*

#### The 4 helper modules: nonlin, q_mul, isqrt and udiv

**nonlin.sv:** table lookup for the 5 nonlinear functions the model needs. A new input can go in every clock and the answer comes out 2 clocks later: one clock for the table ROM and one for the output register.

| op | Function | How |
|---|---|---|
| `NL_TANH` | `tanh(x)` | `tanh.mem`, 4096 entries covering −8 to 8. Inputs past that are clamped to ±1 |
| `NL_SIG` | `sigmoid(x)` | `(1 + tanh(x/2)) / 2`, same tanh table |
| `NL_2SIG` | `2·sigmoid(x)` | `1 + tanh(x/2)`, same tanh table |
| `NL_COS` | `cos(x)` | `cos.mem`, 4096 entries for one full turn (`x` is an angle in turns) |
| `NL_SIN` | `sin(x)` | the cos table read a quarter turn earlier, since `sin(x) = cos(x − 1/4 turn)` |

**q_mul.sv:** Q16.16 multiply. Two Q16.16 numbers multiply into a 64-bit product with 32 fraction bits, so `y = (a × b) >>> 16` brings it back to Q16.16. It's combinational, so the answer is ready in the same clock.

**isqrt.sv:** unsigned integer square root, `root = ⌊√radicand⌋`, one result bit per clock (32 clocks). Each clock it brings down the next 2 bits of the radicand, checks if `root·4 + 1` fits in the remainder, and shifts a 1 or 0 into the root.

**udiv.sv:** unsigned long division, `quotient = ⌊dividend / divisor⌋`, one quotient bit per clock (33 clocks). Each clock it brings down the next bit of the dividend, checks if the divisor fits in the remainder, and shifts a 1 or 0 into the quotient.

### 2.5 Mall's modules

#### matvec.sv

Multiplies a weight matrix by a vector. The 4-bit signed weights come from the weight ROM and the vector comes from VRAM in Q16.16. Each row's sum is multiplied by that matrix's scale and written back to VRAM. Every dense layer in the model uses it.

| State | What happens |
|---|---|
| IDLE | Waits for `start`. On `start` it sets `i = j = 0`, points the weight address at `w_base` and clears `acc` |
| READ | The weight address and the VRAM address of `x[j]` are on the bus. At the same time it multiplies the weight and value it grabbed last time, and adds the product before that into `acc` (a small pipeline) |
| MUL | Grabs the weight and `x[j]` that came back, and moves the weight address on by one. On the last column → LAST; otherwise `j + 1` and back to READ |
| LAST / LAST2 | Empty the pipeline: LAST makes the last product and LAST2 adds it into `acc` |
| SCALE | Multiplies the finished row sum by the matrix's scale |
| WRITE | Writes `y[i]` to `dst + i` and clears `acc`. On the last row it raises `done` and goes to IDLE; otherwise `i + 1` and back to READ |

```
acc      = acc + w × x          (for every column, 48-bit accumulator)
y[i]     = (acc × scale) >>> 16
last_col = (j == cols − 1)
last_row = (i == rows − 1)
vram_we  = (state == WRITE)
done     = (state == WRITE) AND last_row
```

![Matrix-vector multiply state machine](images/matvec_fsm.png)
*Matrix-vector multiply state machine*

#### vec_alu.sv

Does element-by-element work on vectors in VRAM. For each element `j` it reads `a[j]` (and `b[j]` when needed), works out the result and writes it to `dst[j]`, until it has done `len` elements.

| Operation | Result |
|---|---|
| OP_EMBED | `dst[j] = w[j] × mult`: the input byte's row of embedding weights, scaled into Q16.16. This is how a character becomes a vector |
| OP_ADD | `dst[j] = a[j] + b[j]`: the residual adds |
| OP_TANH | `dst[j] = tanh(a[j])`, using nonlin |
| OP_MOD | `dst[j] = a[j] + mul(a[j], tanh(b[j]))`: `b` decides how much of `a` gets added back on top of itself |

| State | What happens |
|---|---|
| IDLE | Waits for `start`, then `j` = 0 |
| READ_A / READ_B / GET_B | The VRAM has one read port, so `a[j]` and `b[j]` are read one after the other. ADD and EMBED then go to WRITE; TANH and MOD go to NL_WAIT1 |
| NL_WAIT1 / NL_WAIT2 | Wait two clocks for the tanh from nonlin |
| MUL | Saves tanh, and `a × tanh` for OP_MOD |
| WRITE | Writes the result to `dst + j`. On the last element it raises `done`; otherwise `j + 1` and back to READ_A |

![Vector ALU state machine](images/vec_alu_fsm.png)
*Vector ALU state machine*

#### sampler.sv

Picks the next byte from the model's 256 scores (logits) in VRAM. It adds random noise to each score, `score = logit + temp × g`, and keeps the best one so far. With `temp` = 0 the noise is zero, so the highest logit always wins. With a bigger `temp`, lower-ranked bytes win more often. The noise comes from a 32-bit xorshift generator (`s ^= s << 13; s ^= s >> 17; s ^= s << 5`, seeded with `0x12345678`), whose top 10 bits pick one of 1024 precomputed Gumbel values `−ln(−ln(u))` in `gumbel.mem`. Picking the largest `logit + Gumbel noise` is the same as sampling from the softmax (the "Gumbel-max trick"), so no exp or divide is needed in hardware.

| State | What happens |
|---|---|
| IDLE | Waits for `start`, then `k` = 0 |
| READ | Puts out the VRAM address of logit `k` and steps the random generator (only if `temp ≠ 0`) |
| LOOKUP / GET_G | Grabs logit `k` while the random number addresses the Gumbel ROM, then grabs the Gumbel value one clock later |
| MUL | `noise = temp × g` |
| COMPARE | `score = logit + noise`. If `k` = 0 or `score > best`, keep `score` as `best` and `k` as `byte_out`. If `k` = 255 → FINISH; otherwise `k + 1` and back to READ |
| FINISH | Raises `done` for one clock with `byte_out` ready |

```
byte_out = the k with the largest logit[k] + temp × g[k]
```

![Byte sampler state machine](images/sampler_fsm.png)
*Byte sampler state machine*

---

## 3. Inputs and outputs

All pins are set in `nexys.xdc` and are ports of `rt5_top.sv`.

| Port | Direction | Pin | What it does |
|---|---|---|---|
| `clk_100MHz` | in | E3 | The system clock. Every module runs on this one 10 ns clock |
| `btnC` | in | N17 | Reset. Goes through two flip-flops first, then resets every state machine and empties the input queue |
| `sw[0]`, `sw[1]` | in | J15, L16 | Temperature for the sampler: 0, 0.6, 0.8 or 1.0. Can be changed while the board is running |
| `sw[2]` | in | M13 | Length. Down = 200 bytes per Enter. Up = keep writing until you type something |
| `uart_txd_in` | in | C4 | Serial data from the PC into the FPGA (to `uart_rx`). Carries the prompt you type |
| `uart_rxd_out` | out | D4 | Serial data from the FPGA to the PC (from `uart_tx`). Carries the echo and the generated text |

The serial link is 115200 baud, 8 data bits, no parity, 1 stop bit (8N1), which is 868 clocks per bit at 100 MHz. The UART names look backwards because they come from the PC's side of the USB-UART chip: `uart_txd_in` is the line the PC transmits on, which is an input to the FPGA, and `uart_rxd_out` is the line the PC receives on, which is an output from the FPGA.

**Added I/O:** the USB-UART is the main added input and output. It was not part of our class labs, and it lets the PC send a prompt and get the story back over the same USB cable that powers and programs the board. The three switches were added so the temperature and length can be changed live without rebuilding. Nothing is shown on the board itself; all output goes to the PC over the UART.

```
set_property -dict {PACKAGE_PIN E3  IOSTANDARD LVCMOS33} [get_ports clk_100MHz]
create_clock -add -name sys_clk_pin -period 10.00 -waveform {0 5} [get_ports clk_100MHz]
set_property -dict {PACKAGE_PIN N17 IOSTANDARD LVCMOS33} [get_ports btnC]
set_property -dict {PACKAGE_PIN J15 IOSTANDARD LVCMOS33} [get_ports {sw[0]}]
set_property -dict {PACKAGE_PIN L16 IOSTANDARD LVCMOS33} [get_ports {sw[1]}]
set_property -dict {PACKAGE_PIN M13 IOSTANDARD LVCMOS33} [get_ports {sw[2]}]
set_property -dict {PACKAGE_PIN C4  IOSTANDARD LVCMOS33} [get_ports uart_txd_in]
set_property -dict {PACKAGE_PIN D4  IOSTANDARD LVCMOS33} [get_ports uart_rxd_out]
```

---

## 4. Steps to run

1. **Download the repository** (Code → Download ZIP, or `git clone`) and unzip it.
2. **Open `language.xpr` in Vivado.** All the source, `.mem` and `.xdc` files are already in the project, with `rt5_top` as the top module.
3. **Connect the Nexys A7** to your computer with the micro-USB cable and turn it on.
4. **Program the board**, in either of two ways:
   - **Build it yourself:** click Generate Bitstream (it runs synthesis and implementation first), then open the Hardware Manager and program the board.
   - **Or use the ready-made bitstream:** open the Hardware Manager, connect to the board, choose Program Device and select `release/rt5_top.bit`. This skips the build.
5. **Open `interface/index.html`** in a browser that supports Web Serial (Chrome or Edge), click **Connect board** and pick the board's serial port.
6. **Type a prompt and press Enter.** Your text is echoed back, and then the model writes its reply.

---

## 5. Results

**Speed:** about 5 ms per character (about 500,000 clocks), so roughly 200 characters per second. We measured it on the board by sending "Once upon a time" and Enter over the serial port and timing the reply: 1,166 bytes came back in about 6 seconds. Most of that time is the seven matrix steps, because one matvec unit does every multiply-add one after another.

We focused on getting the full model working correctly on the board, not on squeezing the design into the fewest resources or the fastest clock, so there is still room to optimize both.

**Temperature:** in the demo we tested 0.6, 1.0 and 0.0 with the same kind of prompt.

| Temperature | What we saw |
|---|---|
| 0.6 | The most coherent of the three, although it still isn't great |
| 1.0 | Less consistent words and a worse story |
| 0.0 | Always picks the likeliest character, so it quickly starts repeating itself |

---

## 6. Modifications

**Built from scratch.** No lab was used as starter code. Every module was written for this project.

### Robert

**What I wrote:** `nonlin`, `q_mul`, `isqrt`, `udiv`, `layernorm`, `gate_unit` and `rt5_top` (the FIFO and the control FSM).

**Where the model came from:** the research behind RT5 was mainly driven by my interest in AI/ML-driven research: taking ideas from academic papers, trying them in new settings and connecting them. My approach is to start from an idea for a model, or an existing idea in a new context, and work with AI models that are given the research papers I find relevant as context. They help run tests and expand the approach based on the results. RT5 came out of that process as a recurrent model small enough that every part of it fits on the FPGA, and I am continuing this research on the model beyond the course.

**Files and sections that used AI and reference code:** the standard building blocks were based on online examples and tutorials that ChatGPT pointed us to, and on AI help. These are well-known patterns, close to what we covered in class. In `uart_rx.sv` and `uart_tx.sv`, the 2 flip-flop synchronizer, sampling in the middle of each bit, and the 10-bit shift register frame came from reference examples. The block RAM modules, `rom.sv` and `vram.sv`, follow the usual example of loading a `.mem` file and reading by address, with the data coming back one clock later. In `nonlin.sv`, AI helped with how the tanh and cos tables are stored in memory and how the `.mem` files are formatted. For the fixed-point math in `q_mul.sv`, `isqrt.sv` and `udiv.sv` (the Q16.16 multiply and the bit-at-a-time square root and long division), we checked our approach against reference examples to make sure it was right, but the code was adapted by hand to our bit widths and number format. The 2 flip-flop reset synchronizer at the top of `rt5_top.sv` is also based on a reference example. We used AI to keep the names and syntax in `rt5_constants.svh` consistent across everyone's files, to build the web interface in `interface/index.html`, and to debug why the full design first missed 100 MHz, which led to the extra hold states.

**Built from scratch for this architecture:** everything that turns the RT5 model into hardware was written by us, to fit the model we were studying. It follows the style we used in class (enum state types, `case` state machines, `always_comb` vs `always_ff`, counters and `localparam` constants), but no example covered it:

- **`gate_unit` FSM:** loads 13 values per channel, runs the 5 nonlin calls in series, then rotates and mixes the memory with the multiplies factored so `UPDATE` is only additions, and writes 4 words, for all 128 channels
- **`layernorm` FSM:** three passes over the same 256 words, with isqrt and udiv started and waited on in between, and a READ state before each use to cover the one-clock memory delay
- **`rt5_top` control FSM and FIFO:** the circular FIFO, the catch-up loop that feeds the prompt, the writing loop that samples and feeds back each new byte, and the stop conditions
- **`nonlin` table indexing:** sharing one tanh table between tanh and both sigmoids, clamping past ±8, and reading sin from the cos table a quarter turn back
- **The whole system:** splitting the model into the 21-step schedule, and the start/done handshake between every FSM (control FSM, sequencer, matvec, vec_alu, sampler, layernorm and gate_unit)

Building the state machines took a lot of coordination across all our files, because every unit has to agree on the start/done handshake, the shared vector RAM, the memory addresses and the number format. We kept all of those in one shared file, `rt5_constants.svh`, so each of us could write our units in parallel. Once we understood the architecture well enough, putting it together took much less trouble than we expected.

### Mall

I wrote matrix-vector multiply (`matvec.sv`), the vector ALU (`vec_alu.sv`), the byte sampler (`sampler.sv`) and the pin file (`nexys.xdc`). None of these came from the labs. I used AI to help write and debug `matvec.sv`, `vec_alu.sv` and `sampler.sv`, and to help write this section. New to me: pipelining a multiply-accumulate around the one-clock delay of the ROM and RAM, Q16.16 fixed-point math with signed 4-bit weights and wide accumulators, sharing one RAM read port, and picking a random byte from a probability distribution in hardware without exp or divide (the Gumbel-max trick with a xorshift random generator).

**How my modules were tested:** before integration, each part passed its testbench in the Vivado simulator with 0 mismatches.

| Testbench | What it checked |
|---|---|
| `matvec_tb` | All seven matrix steps of the model (V twice, A, D, R, L, E) with the real weight ROM on known-good vectors for the first 4 characters: 5,440 checked outputs. Run again after the LAST2 timing fix |
| `vec_alu_tb` | All four operations (EMBED, ADD, MOD, TANH), used the way the sequencer uses them, for 37 characters: 52,096 checked outputs |
| `sampler_tb` | Temperature 0 must pick the highest score and must not step the random generator; temperature 0.8 must match the expected random picks: 74 checked bytes |

### Lenny

I wrote the serial link in both directions (`uart_rx.sv`, `uart_tx.sv`), the sequencer that runs the model's 21-step schedule (`sequencer.sv`), and the core wiring with the shared-RAM multiplexer (`rt5_core.sv`). None of these came from the labs. New to me: asynchronous serial timing (finding the middle of each bit without a shared clock), synchronizing an outside signal safely, start/done handshakes between modules, and letting several units share one memory.

**How my modules were tested:** before integration, each part passed its testbench in the Vivado simulator.

| Testbench | What it checked |
|---|---|
| `uart_tb` | `uart_tx` wired into `uart_rx`: 32 bytes sent and received correctly |
| `sequencer_tb` | 3 forward passes and 3 sample commands, with every unit call compared to the schedule |
| `core_tb` | The `rt5_core` wiring and schedule: 37 checked bytes and 24 generated bytes, first run with simulation stand-ins for the compute units |

### Credits and references

| Source | Used for |
|---|---|
| [TinyStories dataset](https://huggingface.co/datasets/roneneldan/TinyStories) (Eldan and Li, 2023, [paper](https://arxiv.org/abs/2305.07759)) | Training data for the model |
| [Digilent Nexys A7 master XDC](https://github.com/Digilent/digilent-xdc) | Pin names and locations in `nexys.xdc` |
| [Web Serial API](https://developer.mozilla.org/en-US/docs/Web/API/Web_Serial_API) | How `interface/index.html` talks to the board from Chrome or Edge |
| Vivado 2026.1 | Synthesis, implementation and programming |

### AI usage

- We used AI to help debug the timing issues we ran into when the full design first didn't meet 100 MHz.
- We used AI on `rt5_constants.svh` to keep our syntax and naming consistent across everyone's files, which made signals easier to trace.
- We used AI to build the web interface (`interface/index.html`) where you interact with the model.
- We used AI to help format the repository: organizing the files, setting up the `.gitignore`, and laying out this README.
- As described in [Modifications](#6-modifications), the standard building blocks were based on examples and tutorials ChatGPT pointed us to, and the model research used AI models given relevant papers as context.

---

## 7. Process

### Who did what

| Person | GitHub | Responsible for |
|---|---|---|
| Robert Savely | [robertsavely](https://github.com/robertsavely) | `nonlin`, `isqrt`, `udiv`, `q_mul`, `layernorm`, `gate_unit`, `rt5_top` |
| Xiangxi (Mall) Wang | [Xiangxi-Wang-1](https://github.com/Xiangxi-Wang-1) | `matvec`, `vec_alu`, `sampler`, `nexys.xdc` |
| Lenny Yanza | [lennyyanza](https://github.com/lennyyanza) | `uart_rx`, `uart_tx`, `sequencer`, `rt5_core` |
| Shared | | `rom`, `vram`, `rt5_constants.svh` and the .mem tables, the web interface, and the trained model |

### Timeline

| When | What |
|---|---|
| Late November 2026 | Project idea picked: run a neural network on the FPGA |
| Nov 24 – Dec 10, 2026 | Research: how networks map to hardware (multiply-accumulate units, fixed-point numbers, block RAM), a team discussion of speed-up methods in class on Dec 3, and a comparison of KAN and MLP networks on Dec 8–10 |
| Early December 2026 | Structure talks and high-level code organization: splitting the model into separate units, deciding who writes which files, and agreeing on the shared contract (`rt5_constants.svh`): the start/done handshake, the shared vector RAM layout and the Q16.16 number format |
| Dec 10 – 16, 2026 | Code development: starting around Dec 10, each of us wrote and tested our own units against the shared contract, then committed them on Dec 16: Robert's math units, Mall's matvec/vec_alu/sampler and pin file, and Lenny's UART, sequencer and core. Robert built `rt5_top` (the FIFO and control FSM) on Dec 16 |
| Dec 17, 2026 | Integration: the web page and the trained model were added, and the full design was built and run on the board |
| Dec 17, 2026 | Presented and demonstrated in class |

### Difficulties

| Person | Problem, cause and fix |
|---|---|
| Robert | (1) The first full build didn't meet 100 MHz, because some states did a multiply and an add in the same clock. We fixed it by splitting those into extra states that save the product first (for example the hold states in layernorm and gate_unit, and the LAST2 stage in matvec). (2) While writing, the model can repeat itself forever, which made the web page hard to use. We added a way to stop it: typing anything, or the interface's Stop button, makes FEED_WAIT end the turn, and SW2 down caps each reply at 200 characters. |
| Mall | (1) The hardest part of `matvec` was making it work like matrix multiplication by hand: walk across a row, multiply each weight by the matching vector entry and keep a running total in the accumulator, then write it out and move to the next row. Because the ROM and VRAM return data one clock late, each column is split into READ and MUL, and LAST/LAST2 finish the last product before the row is written. (2) ADD and EMBED are more straightforward, but the nonlinear operations TANH and MOD were much harder, since tanh comes from the `nonlin` table two clocks after its input, so the FSM waits in NL_WAIT1 and NL_WAIT2. MOD, a + a·tanh(b), also needs two inputs through a single VRAM read port, so a[j] and b[j] are read one after the other and held while the tanh is computed. (3) For controlled randomness, sampling straight from a softmax would need exp and divide for all 256 scores, so the Gumbel-max trick came out on top: add temp × Gumbel noise to each score and keep the largest, which gives the same result with only a multiply, an add and a compare. The noise is read from a small table picked by a xorshift generator, and the temperature sets how much it matters, from none at 0 to more varied output at higher settings. |
| Lenny | (1) No shared clock with the PC, so the receiver times everything from the start bit and samples mid-bit. (2) Noise on the line, so a start bit is re-checked at its middle and a frame only counts if its stop bit is 1. (3) Units that take different amounts of time, so the sequencer uses a start/done handshake instead of fixed delays. (4) Five units on one RAM, so a `sel`-controlled multiplexer gives one unit the RAM at a time and write-enable is 0 when nobody owns it. |

### Limitations and future work

The main next step is making the design a better fit for the FPGA:

- **Use more lookup tables.** Block RAM is cheap on this board, so more of the math could become table lookups. For example, a reciprocal square root table could replace the isqrt and udiv steps in layernorm, which take about 65 clocks every time it runs.
- **Do more multiply-adds at once.** matvec does one multiply-add at a time, and the matrix steps are most of the 5 ms per character. Several matvec lanes running in parallel would make it much faster.
- **Look into more papers** on models designed for hardware, such as very low-bit weights and other recurrent designs, to find a model that fits the FPGA even better.

---

## 8. Repository guide

| File | What it is | Made by |
|---|---|---|
| `language.xpr` | The Vivado project file (Vivado 2026.1, part xc7a100tcsg324-1) | Generated by Vivado |
| `rt5_top.sv` | Top level for the board: switches, reset, the input FIFO and the control FSM | Robert |
| `uart_rx.sv`, `uart_tx.sv` | Serial receiver and transmitter, 115200 baud 8N1 | Lenny |
| `rt5_core.sv`, `sequencer.sv` | Wires all the units to the shared VRAM through a multiplexer; runs the 21-step schedule for each byte | Lenny |
| `matvec.sv`, `vec_alu.sv`, `sampler.sv` | Matrix-vector multiply, element-wise vector operations, and picking the next byte | Mall |
| `layernorm.sv`, `gate_unit.sv`, `nonlin.sv` | Layer normalization, the recurrent memory, and the table-lookup functions | Robert |
| `q_mul.sv`, `isqrt.sv`, `udiv.sv`, `rom.sv`, `vram.sv` | Shared helpers: Q16.16 multiply, square root, divider, and block-RAM ROM and RAM with a one-clock read | Robert |
| `rt5_constants.svh` | Shared sizes, memory addresses, scales and op codes that every module includes | Robert |
| `weights.mem`, `params.mem` | The trained model, exported for the ROMs | Generated by Python |
| `tanh.mem`, `cos.mem`, `gumbel.mem` | Lookup tables for tanh, cosine and Gumbel noise | Generated by Python |
| `nexys.xdc` | Pin and clock constraints for the Nexys A7-100T | Mall |
| `interface/index.html` | Web page that talks to the board over the serial port from Chrome or Edge | Robert |
| `release/rt5_top.bit` | The ready-made bitstream, so the board can be programmed without building | Generated by Vivado |
| `images/` | Pictures and diagrams used in this README | Everyone |

All `.sv`, `.svh`, `.mem` and `.xdc` files are in `language.srcs/sources_1/new/`.
