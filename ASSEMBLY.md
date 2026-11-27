# WalkAid Assembly Guide

Use this guide to assemble the sensor/speaker unit and the separate camera.
Component IDs (such as **U1** and **SPK1**) are labels used throughout this
guide. Mark them on your parts before wiring.

> **GPIO numbers are not physical header positions.** Board layouts vary by
> manufacturer. Find the header pad with the printed GPIO label; do not count
> pins from the end of the board.

## 1. Gather the components

### Main boards and modules

- **U1** — ESP32 DevKit V1
- **U2** — AI Thinker ESP32-CAM (camera module is already attached)
- **U3** — Left HC-SR04-compatible ultrasonic sensor
- **U4** — Right HC-SR04-compatible ultrasonic sensor
- **U5** — Down-diagonal HC-SR04-compatible ultrasonic sensor
- **U6** — PAM8403 amplifier board for the left speaker
- **U7** — PAM8403 amplifier board for the right speaker
- **SPK1**, **SPK2** — Speakers supported by the amplifier boards, typically
  4–8 ohms
- **BT1** — Android phone running the WalkAid app

### Power and small parts

- **PS1** — Regulated 5 V supply for both PAM8403 boards; about 2 A is a
  reasonable starting point.
- **PS2** — Stable regulated 5 V supply for U2; use a supply rated for at
  least 1 A.
- **PS3** — Optional regulated 5 V supply for U3–U5. Use this if U1's 5 V/VIN
  rail cannot safely power all three sensors.
- **C1**, **C2** — 1–10 µF audio coupling capacitors. Non-polar capacitors are
  suitable; for electrolytic capacitors, observe polarity.
- **RV1**, **RV2** — 10 kΩ audio-taper trim potentiometers for setting safe
  audio levels.
- **R1–R6** — Six resistors for the sensor echo dividers: three 1 kΩ and
  three 2 kΩ.
- Jumper wire, breadboard or soldered connections, and suitable wire for the
  amplifier power supply.

## 2. Wire the three distance sensors to U1

The sensors use the same four connections. Follow the pin labels printed on
each sensor: `VCC`, `TRIG`, `ECHO`, and `GND`.

### U3 — Left sensor

1. `VCC` → regulated **+5 V** from PS3, or U1's 5 V/VIN rail if it can safely
   power all three sensors.
2. `GND` → **U1 GND**.
3. `TRIG` → **U1 GPIO18**.
4. `ECHO` → **U1 GPIO34**, through the divider below:
   - **R1 (1 kΩ):** sensor `ECHO` to GPIO34.
   - **R2 (2 kΩ):** GPIO34 to GND.

### U4 — Right sensor

1. `VCC` → the same regulated **+5 V sensor rail** as U3.
2. `GND` → **U1 GND**.
3. `TRIG` → **U1 GPIO19**.
4. `ECHO` → **U1 GPIO35**, through the divider below:
   - **R3 (1 kΩ):** sensor `ECHO` to GPIO35.
   - **R4 (2 kΩ):** GPIO35 to GND.

### U5 — Down-diagonal sensor

1. `VCC` → the same regulated **+5 V sensor rail**.
2. `GND` → **U1 GND**.
3. `TRIG` → **U1 GPIO21**.
4. `ECHO` → **U1 GPIO36**, through the divider below:
   - **R5 (1 kΩ):** sensor `ECHO` to GPIO36.
   - **R6 (2 kΩ):** GPIO36 to GND.

> **Important:** Never connect a 5 V `ECHO` output directly to an ESP32 GPIO.
> The 1 kΩ / 2 kΩ divider reduces it to about 3.3 V. GPIO34, GPIO35, and
> GPIO36 are input-only pins, which is suitable for the echo signals.

If PS3 powers the sensors, connect PS3 negative to U1 GND. Do not connect
separate 5 V outputs together unless their supplies are designed for parallel
operation.

## 3. Wire U1 audio to the amplifiers and speakers

U1's **GPIO25 / DAC1** is left audio; **GPIO26 / DAC2** is right audio. Each
channel passes through a coupling capacitor and trim potentiometer before
reaching its amplifier input.

### Left channel — U1, C1, RV1, U6, SPK1

1. **U1 GPIO25 / DAC1** → **C1 positive terminal** (if polarized).
2. **C1 other terminal** → **RV1 terminal 1** (signal input).
3. **RV1 wiper** → **U6 `L-IN`**.
4. **RV1 terminal 3** → **U1 GND**.
5. **PS1 +5 V** → **U6 `VCC` / `+5V`**.
6. **PS1 negative** → **U6 `GND`**.
7. **U6 `L+` and `L-`** → the two terminals of **SPK1**.

### Right channel — U1, C2, RV2, U7, SPK2

1. **U1 GPIO26 / DAC2** → **C2 positive terminal** (if polarized).
2. **C2 other terminal** → **RV2 terminal 1** (signal input).
3. **RV2 wiper** → **U7 `L-IN`**.
4. **RV2 terminal 3** → **U1 GND**.
5. **PS1 +5 V** → **U7 `VCC` / `+5V`**.
6. **PS1 negative** → **U7 `GND`**.
7. **U7 `L+` and `L-`** → the two terminals of **SPK2**.

U7 is dedicated to the right speaker, so its `L-IN` receives the right audio
signal. PAM8403 board labels can vary; follow the labels and pinout printed on
your board.

> **Speaker and power safety:** PAM8403 outputs are bridge-tied. Keep each
> speaker connected only across its own amplifier's `L+` and `L-`; do not
> connect either speaker terminal to GND or join the two amplifiers' outputs.
> Power U6 and U7 from PS1, never from an ESP32 GPIO or the 3.3 V rail.

Before powering the speakers, set **RV1 and RV2 to minimum** and turn the
phone volume down. Raise both gradually during a low-volume test. Connect PS1
negative, U1 GND, and the amplifier/audio grounds together.

## 4. Power and flash U2, the ESP32-CAM

For normal operation, connect:

- **PS2 +5 V** → U2 header pin labelled `5V`.
- **PS2 negative** → U2 header pin labelled `GND`.
- Leave **U2 GPIO0 / IO0** disconnected from GND for normal boot.

Use the labels printed on your particular board; ESP32-CAM header positions
vary. Do not power U2 from U1's 3.3 V pin. A weak supply can cause camera
resets.

To flash U2 with a USB-to-serial adapter:

1. Adapter **TX** → U2 **U0R / RX**.
2. Adapter **RX** → U2 **U0T / TX**.
3. Adapter **GND** → U2 **GND**.
4. Supply a suitable regulated **5 V** to U2 `5V`.
5. Pull **IO0 to GND** while resetting U2 to enter download mode.
6. After flashing, remove the IO0-to-GND connection and reset U2 to run.

Check the adapter's logic levels and power capability before connecting it.
Do not connect two 5 V supply outputs together.

### U2 camera signal mapping

These are onboard connections between the camera module and ESP32-CAM, not
extra jumper wires. The firmware uses this AI Thinker mapping:

| Camera signal | GPIO |
|---|---:|
| D0 | 5 |
| D1 | 18 |
| D2 | 19 |
| D3 | 21 |
| D4 | 36 |
| D5 | 39 |
| D6 | 34 |
| D7 | 35 |
| XCLK | 0 |
| PCLK | 22 |
| VSYNC | 25 |
| HREF | 23 |
| SCCB SDA | 26 |
| SCCB SCL | 27 |
| PWDN | 32 |
| RESET | Not connected (`-1` in firmware) |

## 5. Check power and how the units communicate

Before power-up, confirm:

- U1 uses its own USB power source.
- U2 uses PS2, a stable regulated 5 V supply.
- U6 and U7 use PS1, the separate amplifier supply.
- Sensor grounds share U1 GND; PS3 negative also connects to U1 GND when PS3
  is used.
- PS1 negative, U1 GND, and the audio input grounds are connected.
- Separate 5 V supply outputs are **not** connected together.
- No 5 V signal reaches an ESP32 GPIO.

There is **no direct wire between U1 and U2**:

- **U1 ↔ BT1:** sensor data over BLE and phone audio over Bluetooth A2DP.
- **U2 ↔ BT1:** camera images over Wi-Fi; the phone performs OCR and face
  recognition.

## 6. First power-up

1. Inspect wiring and polarity. Keep the speaker trims at minimum and phone
   volume low.
2. Power U1. Confirm it advertises **WalkAid-Speaker** and
   **WalkAid-Sensor**.
3. Pair BT1 with WalkAid-Speaker and connect the app to WalkAid-Sensor.
4. Test U3, U4, and U5 individually. Confirm their left, right, and
   down-diagonal directions match how they are mounted.
5. Power U2 and provision its Wi-Fi using [README.md](./README.md). Check its
   `/health` and `/capture` endpoints.
6. Test the speakers at low volume before wearing or relying on the device.

This is a prototype, not a certified mobility or safety device. Test obstacle
detection and audio levels in a controlled environment.
