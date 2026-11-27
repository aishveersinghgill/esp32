# WalkAid ESP32 + Flutter

This workspace contains:

- `src/` and `platformio.ini` — ESP32 DevKit V1 A2DP speaker and BLE sensor peripheral
- `app/` — Android Flutter companion app
- `ASSEMBLY.md` — component IDs, pin-to-pin wiring, power, and first-boot checklist

## Bluetooth stack note

The original request specified NimBLE together with Classic A2DP. The standard
ESP32 Arduino NimBLE host initializes the controller in BLE-only mode, while
ESP32-A2DP requires Classic Bluetooth. They cannot be combined as a normal
Arduino sketch. This implementation uses the ESP32 Arduino **Bluedroid BLE
GATT** stack alongside Bluedroid A2DP so both services can share the ESP32
BTDM controller. The app still uses BLE GATT notifications; it does not depend
on the ESP32 NimBLE host.

## DevKit firmware

### Build and flash

1. Install PlatformIO Core / the VS Code PlatformIO extension.
2. Connect an ESP32 DevKit V1 and run `pio run -t upload` from the workspace
   root.
3. Use `pio device monitor` at 115200 baud.
4. The PlatformIO environment is pinned to ESP32-A2DP 1.8.12 and uses the
   `huge_app` partition layout. The board's serial monitor is only for setup
   and debugging; the DevKit firmware never enables Wi-Fi.

The AI Thinker camera uses its own PlatformIO project in `camera/`; build and
flash it separately with `pio run -d camera -t upload`.

### Bluetooth behavior

- Pair the phone with **WalkAid-Speaker** in Android Bluetooth settings.
- The ESP32-A2DP library stores the last connection and is started with
  auto-reconnect enabled.
- Stereo A2DP PCM is mixed sample-by-sample with obstacle tones in the stream
  callback. The mixed frames are buffered and paced to the internal DAC.
- GPIO25 is left and GPIO26 is right. Left/right alerts are channel-local;
  the down sensor uses a distinct tone on both channels. The alert interval
  shortens as measured distance drops. DANGER beeps reduce the corresponding
  music channel to 25% of its configured level while the beep is active.
- The audio task continues generating obstacle tones when the phone is
  disconnected or not playing audio.
- The BLE peripheral advertises as `WalkAid-Sensor`. It notifies JSON in this
  form: `{"left":42.0,"right":-1.0,"down":75.0,"state":"warning"}`.
  `-1` means no echo / out of range. The volume GATT characteristic accepts
  integer percentages from 0 to 60; the firmware enforces that cap.

### Sensor assumption and pins

The example firmware assumes three HC-SR04-compatible ultrasonic modules.
Change the pin constants in `src/main.cpp` if your sensor modules differ.

| Sensor | TRIG | ECHO |
|---|---:|---:|
| Left | GPIO18 | GPIO34 |
| Right | GPIO19 | GPIO35 |
| Down-diagonal | GPIO21 | GPIO36 |

Power the ultrasonic modules as required by their datasheets. **Do not connect
a 5 V ECHO output directly to an ESP32 GPIO.** Use a resistor divider or
3.3 V level shifter on each ECHO line. Share ground with the DevKit.

## DAC and PAM8403 wiring

- GPIO25 (left DAC) → 1–10 µF coupling capacitor → 10 kΩ audio-taper trim
  potentiometer → PAM8403 #1 `L-IN`.
- GPIO26 (right DAC) → 1–10 µF coupling capacitor → 10 kΩ audio-taper trim
  potentiometer → PAM8403 #2 `L-IN` (or use each board's designated input).
- For electrolytic coupling capacitors, connect the positive side toward the
  ESP32 DAC pin. A non-polar capacitor is also suitable.
- Connect the potentiometer low side to common ground and the wiper to the
  amplifier input. Start with the trim at minimum and raise it carefully.
- Power both PAM8403 boards from a separate regulated 5 V supply sized for
  the amplifiers (about 2 A for two small boards is a reasonable starting
  point). Join the amplifier supply ground, ESP32 ground, and audio-input
  ground. Do not feed the amplifier 5 V rail into an ESP32 GPIO.
- Connect each speaker only across its own PAM8403 bridged output pair.
  PAM8403 speaker outputs are bridge-tied; do not connect either speaker
  terminal to ground or combine amplifier outputs.

The software volume limit is 60%; the coupling trim potentiometers provide
an additional analog level limit. Confirm safe listening levels with the
actual speaker/amplifier before use.

## Camera network

Flash the separate AI Thinker camera firmware from `camera/` with
`pio run -d camera -t upload`. It serves JPEG snapshots at `/capture`, a
health check at `/health`, and registers `esp32cam.local` using mDNS when
connected to a Wi-Fi network. The app requests a new image every three
seconds; OCR and face recognition run locally on the phone.

On first boot, connect to the temporary **WalkAid-CAM-Setup** Wi-Fi network
(password `WalkAidCam`) and open `http://192.168.4.1/`. Enter the shared
hotspot/router SSID and password. The ESP32-CAM stores them in NVS and then
joins that network. The setup AP closes when it switches to station mode.
For mDNS or Wi-Fi changes, use the displayed IP or re-enter the camera URL in
the app.

Preferred: connect the camera and app phone to a shared hotspot/router while
keeping the phone's mobile data enabled. Phone hotspot and mDNS behavior varies
by Android device; some phones cannot conveniently join their own hotspot or
block multicast/local peer access. If that happens, use a second phone as the
hotspot, a shared router, or the camera's IP address. Keep Wi-Fi on the
ESP32-CAM only; the DevKit does not join any Wi-Fi network.

The alternative is to put both the phone and camera on the same external
hotspot/router and use the same mDNS name. Avoid joining the ESP32-CAM's own
access point for normal use: in AP mode the camera is typically reachable at
`192.168.4.1`, but Android may mark that network as having no internet and Maps
can lose its expected route. Use the camera AP only for setup/troubleshooting.
The DevKit does not join any Wi-Fi network.

## Android app

From `app/`, run `flutter pub get`, then `flutter run`.

1. Pair **WalkAid-Speaker** in Bluetooth settings and tap **Verify A2DP
   route** in the app. Android's active output must include a Bluetooth A2DP
   device.
2. Tap **Connect sensor over BLE** and approve `BLUETOOTH_SCAN`,
   `BLUETOOTH_CONNECT`, and notification permissions. Android 12+ uses the
   Nearby devices Bluetooth permissions; older Android versions use location
   permission for BLE scans.
3. Keep the app's foreground sensor notification active while using the BLE
   sensor with the screen off. Android battery-management policies may still
   require allowing the app to run unrestricted in the background.
4. In Google Maps, open **Settings > Navigation > Play voice over Bluetooth**,
   enable it, and keep the navigation voice level on.
5. Flutter TTS is configured with navigation audio attributes and Android
   audio focus. In Navigation mode the app queues only short, high-priority
   safety alerts; it does not speak routine OCR/face/sensor messages over
   Maps. Keep alerts concise and test with your phone's navigation audio.
6. Start **Live reading** in the ESP32-CAM section. The phone polls images for
   OCR and matches faces against people enrolled in the app. Enter a person's
   name and tap **Enroll person** while their face is visible. Delete an
   enrollment from the enrolled-people list. Use **Read detected text** when
   navigation mode is off; live OCR/face announcements are muted during Maps
   navigation.

The app's BLE volume slider writes the capped firmware volume. TTS speech is
generated on the phone and reaches the speaker through the phone's A2DP route;
the ESP32 does not synthesize speech.

OCR uses the Latin script recognizer by default. Face templates are stored in
the phone's app-private local database; frames are sent over local HTTP from
the camera and are not uploaded to a cloud service. Face matching can produce
false matches or misses, is not liveness/spoof protected, and must not be used
for security or as a substitute for obstacle alerts. Enroll only people who
have consented. Verify the face model/package license and recognition
performance on the target phone before distributing the APK.

The Android BLE library is pinned to FlutterBluePlus 1.35.5. Its Android
subproject declares API 33, so the Gradle build raises that subproject's
compile SDK to 36 to satisfy its AndroidX dependencies; the app's target SDK
and runtime permission behavior remain unchanged.

On-device recognition uses the pinned `offline_face_recognition` package and
its bundled MobileFaceNet model. `tflite_flutter` is overridden to 0.12.1 for
the current Android toolchain/runtime compatibility.

## Audio limits and optional upgrade

The ESP32 internal DAC is 8-bit and can sound noisy. A2DP buffering adds
roughly 100–250 ms of latency, depending on the phone and Bluetooth stack.
For cleaner sound, replace the internal DAC output with an I2S PCM5102A DAC,
then feed its left/right line outputs through the input coupling/level trim
into the PAM8403 amplifiers. That upgrade requires adapting the A2DP output
path and I2S pins; GPIO25/26 will no longer be the audio outputs.
