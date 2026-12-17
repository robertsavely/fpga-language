# RT5 TinyStories on Nexys A7-100T

This is width-256 RT5 trained on TinyStories, checkpoint S2-47. The weight ROM, parameter ROM, fixed-point scales, and lookup tables are included.

## Rebuild

Open `language.xpr` in Vivado 2026.1 with Artix-7 support. The target part is `xc7a100tcsg324-1`. Reset any old synthesis run, then run synthesis, implementation, and Generate Bitstream. Check the routed timing at 100 MHz.

After bitstream generation succeeds, run these commands from the repository root to publish the bitstream you just built.

```powershell
New-Item -ItemType Directory -Path release -Force | Out-Null
Copy-Item -LiteralPath language.runs/impl_1/rt5_top.bit -Destination release/rt5_top.bit
git add -A
git diff --cached --name-status
```

Review the staged files, then commit and push them.

## Run

Connect the board via USB. In Vivado Hardware Manager, program the FPGA with `release/rt5_top.bit` or your freshly generated bitstream. In Chrome or Edge, open [interface/index.html](interface/index.html), click **Connect board**, and select the board?s serial port. If you use a serial terminal, set **115200 baud, 8 data bits, no parity, 1 stop bit**. Type `Once upon a time` and send Enter (carriage return).

- SW1 and SW0 select temperature. Use `01` for 0.6. The other settings are `00` for greedy decoding, `10` for 0.8, and `11` for 1.0.
- SW2 down limits generation to 200 bytes. SW2 up lets generation continue until you type.
- The center button resets the controller.
