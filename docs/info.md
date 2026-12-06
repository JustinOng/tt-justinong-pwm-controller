# How it works

SPI PWM controller clocked either directly by the reference clock, or reference clock x2, x4 or x8 through a PLL.

## Pins

| Pins           | Function                                                                                    |
| -------------- | ------------------------------------------------------------------------------------------- |
| `rst_n`, `ena` | Active-low reset, project enable                                                            |
| `clk`          | Reference clock, 1-4 MHz                                                                    |
| `ui_in[0]`     | `PLL_FORCE_BYPASS`, active-high hardware bypass override, takes precedence over SPI control |
| `uo_out[0]`    | `PWM0`, PWM channel 0                                                                       |
| `uo_out[1]`    | `PLL_LOCKED`, PLL lock qualified                                                            |
| `uo_out[2]`    | `PLL_FAULT`, PLL fault                                                                      |
| `uo_out[3]`    | `CLK_MON`, PWM clock monitor, outputs counter clock if enabled through SPI                  |
| `uio[0]`       | `SPI_CS_N`, active-low chip-select input                                                    |
| `uio[1]`       | `SPI_MOSI`, controller data input                                                           |
| `uio[2]`       | `SPI_MISO`, controller data output                                                          |
| `uio[3]`       | `SPI_SCLK`, serial clock input                                                              |

## SPI

Operates in mode 0, max `SCLK` frequency of `clk`/16 (250 kHz at 4 MHz), MSB first.

Transactions comprise of a address byte and two data bytes, with the most-significant bit of the address byte indicating read (1) or write (0).

## Register map

| Address | Register    | Access | Reset value |
| ------- | ----------- | ------ | ----------- |
| `0x00`  | `DEVICE_ID` | RO     | `0x4D39`    |
| `0x01`  | `STATUS`    | RO     | -           |
| `0x02`  | `CMD`       | WO     | -           |
| `0x03`  | `CONFIG`    | RW     | `0x0000`    |
| `0x04`  | `PERIOD`    | RW     | 255         |
| `0x10`  | `DUTY`      | RW     | 0           |

### Status (0x01)

|  Bit | Name            | Description                                    |
| ---: | --------------- | ---------------------------------------------- |
|    0 | `RUNNING`       | PWM running                                    |
|    1 | `PLL_LOCKED`    | PLL lock qualified                             |
|    2 | `BYPASS_ACTIVE` | Reference clock selected                       |
|    3 | Reserved        |                                                |
|    4 | `PLL_FAULT`     | PLL failure                                    |
|    5 | Reserved        |                                                |
|    6 | `CLOCK_BUSY`    | Clock transition or acquisition                |
|    7 | `FORCE_BYPASS`  | Hardware bypass status from `PLL_FORCE_BYPASS` |
| 15:8 | Reserved        |                                                |

### Command (0x02)

|  Bit | Name           | Description              |
| ---: | -------------- | ------------------------ |
|    0 | `CLEAR_ERRORS` | Clear errors (PLL fault) |
| 15:1 | Reserved       |                          |

### Config (0x03)

| Bits | Name             | Description                                                              |
| ---- | ---------------- | ------------------------------------------------------------------------ |
| 0    | `EN`             | Write 1 for start, write 0 for stop                                      |
| 1    | `CLK_MONITOR_EN` | Enable clock monitor output                                              |
| 3:2  | `CLK_SEL`        | `00`: reference clock<br/>`01`: PLL ×2<br/>`10`: PLL ×4<br/>`11`: PLL ×8 |
| 15:4 | Reserved         |                                                                          |

### Period (0x04)

This register is only writable when `EN=0`

| Bits  | Name     | Description        |
| ----- | -------- | ------------------ |
| 11:0  | `PERIOD` | Max counter period |
| 15:12 | Reserved |                    |

### Duty (0x10)

| Bits | Name        | Description           |
| ---- | ----------- | --------------------- |
| 2:0  | `FRAC_DUTY` | Fractional duty count |
| 14:3 | `INT_DUTY`  | Integer duty count    |
| 15   | Reserved    |                       |

# How to test

## Lowest speed

1. Assert and release `rst_n`
2. Provide 1 MHz reference clock
3. Write config: `spi_write(0x03, (1 << 1) | (0b00 << 2))`
   - `CLK_MONITOR_EN=1 | CLK_SEL=00 (ref clk)`
4. Wait 5ms
5. Write period to max: `spi_write(0x04, 0xFFF)`
6. Write en: `spi_write(0x03, spi_read(0x03) | (1 << 0) )`
   - `EN=1`
7. Write integer duty to half, fractional duty to 0: `spi_write(0x10, (0x7FF << 3))`
8. Measure:
   - `out[0]`: f=`1 MHz / 0xFFF = 244Hz`, duty=50%
   - `out[3]`: f=`1 MHz`

## With PLL

1. Assert and release `rst_n`
2. Provide 1 MHz reference clock
3. Write config: `spi_write(0x03, (1 << 1) | (0b01 << 2))`
   - `CLK_MONITOR_EN=1 | CLK_SEL=01 (PLL x2)`
4. Wait 5ms
5. Read status: `spi_read(0x01)`, assert `bit 1 == 1` (PLL locked) and `bit 4 == 0` (no PLL fault)
6. Write period to max: `spi_write(0x04, 0xFFF)`
7. Write en: `spi_write(0x03, spi_read(0x03) | (1 << 0) )`
   - `EN=1`
8. Write integer duty to half, fractional duty to 0: `spi_write(0x10, (0x7FF << 3))`

9. Measure:
   - `out[0]`: f=`1 MHz * 2 / 0xFFF = 488Hz`, duty=50%
   - `out[3]`: f=`2 MHz`
