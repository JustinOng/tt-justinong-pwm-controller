![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# PWM Controller

Single channel PWM controller meant for LED control, built with heavy 6/6.2 Astra/6.1 Sol usage. Designed around tapeout on gf26f on GF180 on a 1x1 tile.

This was built with the support of Vensa/ArtScience Musuem Singapore's `Make Your Own Chip – workshop with Tiny Tapeout` workshop, and was primarily motivated by wanting to tape out something more substantial than a small pile of combinatorial logic (in a week...).

- 1-4MHz input clock
- PLL with x2, x4 or x8 to clock the PWM controller
- Control over mode-0 SPI: one command byte plus a 16-bit payload (24 clocks)
  - Device ID `0x4D39`
  - Fixed 12-bit + 3 fractional duty bits

# Development

- Launch devcontainer from VSC
- Launch harnesss with `docker exec -it -u vscode $(docker ps --format '{{.ID}} {{.Image}}' | awk '$2 ~ /^vsc-tt-justinong-pwm-controller/ {print $1; exit}') omp` (probably only useful with agent multiplexers eg `herdr`)
