# Li-Fi: phone-to-phone data through light (Flutter)

One app with three screens:
- **Send**: blinks your message with the **flashlight** (or the **screen**)
- **Receive**: reads the blinking with the **camera** and shows the text
- **Two-way chat**: both phones send *and* receive, and every message is confirmed by the other phone blinking back (✓✓)

No Wi-Fi, Bluetooth or internet is used. Nepali and other Unicode text works.

## 1. Set up (one time)

1. Install Flutter: https://docs.flutter.dev/get-started/install. Then run `flutter doctor` and fix anything it lists for Android (and Xcode on a Mac if you want iPhone).
2. In this folder, generate the platform folders. Your `lib/` files are not overwritten:
   ```
   flutter create --project-name lifi_app --platforms android,ios .
   flutter pub get
   ```
3. **Android**: open `android/app/src/main/AndroidManifest.xml` and add this line above `<application`:
   ```xml
   <uses-permission android:name="android.permission.CAMERA" />
   ```
4. **iPhone** (needs a Mac): open `ios/Runner/Info.plist` and add these keys inside `<dict>`:
   ```xml
   <key>NSCameraUsageDescription</key>
   <string>The camera reads the blinking light to receive messages.</string>
   <key>NSMicrophoneUsageDescription</key>
   <string>Not used. Required by the camera plugin.</string>
   ```

## 2. Run

- Plug in a phone (with USB debugging on for Android) and run `flutter run`.
- To put it on the second phone, run `flutter build apk --release`, then copy
  `build/app/outputs/flutter-apk/app-release.apk` to the phone and install it.
- Run the protocol tests: `flutter test`

## 3. Use

1. **Phone B** opens **Receive** and points its camera at Phone A's flashlight. Hold them 10–50 cm apart, with the light inside the green box.
2. Wait about 1 second for the exposure to lock (the lock icon at the top).
3. **Phone A** opens **Send**, types a message and taps **Send with light**.
4. Phone B's chart shows a square wave, then "Receiving… x/y bytes", then the message.

### Two-way chat
1. Both phones open **Two-way chat**, pick the **same setup**, and tap **Start**:
   - **Back to back**: flashlight + back camera. Hold the backs of the phones toward each other, 10–30 cm apart, with the cameras lined up so each phone sees the other's flashlight in the green box.
   - **Face to face**: screen + selfie camera. Hold the screens toward each other with brightness at maximum. This works on any phone, including iPhones.
2. Wait for the lock icon (exposure locked).
3. Type a message on either phone and tap send. You'll see:
   `Sending → Waiting for ✓ → Delivered ✓✓`. If no confirmation comes back, the phone retries up to 4 times. Tap a failed message to try again.

You can type on both phones. Messages queue up, and the phones take turns automatically.

**Tips**
- Start at **200 ms per bit**. Once it works reliably, try going faster.
- Dim the room and hold both phones steady. A phone stand helps a lot.
- If you get "Checksum mismatch" or "Framing error", move closer, slow down, and send again.
- Screen mode works on any phone, including iPhones without flashlight access. Set the brightness to maximum.

## How it works

```
idle OFF | 16 x ON, 3 x OFF (preamble) | LENGTH | DATA bytes | CHECKSUM | OFF
each byte = [start ON][8 bits, LSB first][stop OFF]
```
- The preamble tells the receiver a message is starting and lets it measure the sender's speed, so you only set the speed on the sender.
- The receiver puts its ON/OFF threshold halfway between the brightest and darkest values of the last 5 seconds, so it adapts to room light.
- Each light change is timed precisely by interpolating between camera frames. Bits are then decoded by snapping each change to the nearest bit boundary.
- It also measures how much slower the flashlight turns on than off, and corrects for it.
- A checksum rejects corrupted messages.

At 200 ms/bit, each character takes about 2 s, and a 10-letter message takes about 28 s including the preamble.

### Two-way protocol (lib/link_controller.dart)
Packets ride inside normal messages. The first byte is `11111 TT S`: TT = DATA/ACK/NAK, S = sequence bit.
Bytes 0xF8–0xFF never appear in UTF-8 text, so chat packets can't be mistaken for plain text.

```
A: DATA(seq=0, "Hi")  ───light──▶  B shows "Hi"
A  ◀──light──  ACK(0)              B confirms (≈10 s at 200 ms/bit)
```
- **Half-duplex.** Only one phone blinks at a time. While a phone blinks, it ignores its own camera. Afterwards it resets its threshold, because its own reflection would confuse it.
- **Listen before talk.** Before sending, a phone stays dark for 0.8 s and listens. If the other phone starts talking, it backs off.
- **Retries.** If no ACK arrives in time, the phone resends after a random pause of 0–6 s, so two phones that collided don't collide again. It gives up after 4 tries.
- **NAK.** A phone that receives a damaged packet answers NAK, and the sender resends immediately.
- **Duplicates.** If an ACK gets lost and the message is resent, the receiver recognises it by the sequence bit and text. It doesn't show it twice and simply confirms again.
- **Fair turns.** After a phone sends an ACK, it waits about 2.7 s before sending its own messages, so the other phone gets the next turn.
- **Speed.** Replies use the speed the other phone used, which the receiver detects from the preamble.

A delivered message costs one DATA packet plus a roughly 10 s ACK (at 200 ms/bit).

## Files

| File | What it does |
|---|---|
| `lib/lifi_protocol.dart` | Encoder, adaptive threshold and decoder. This is the core of the project. |
| `lib/sender_page.dart` | Send screen: flashlight or screen blinking with drift-free timing |
| `lib/receiver_page.dart` | Receive screen: camera stream, brightness measurement, results |
| `lib/signal_chart.dart` | Live brightness chart |
| `lib/transmitter.dart` | Drift-free blinking, shared by Send and Two-way chat |
| `lib/camera_view.dart` | Opening the camera, measuring brightness, preview with aiming box |
| `lib/link_packet.dart` | Two-way packet format (DATA / ACK / NAK) |
| `lib/link_controller.dart` | Two-way logic: turn-taking, ACKs, retries, duplicates |
| `lib/link_page.dart` | Two-way chat screen |
| `test/lifi_protocol_test.dart` | Simulated flashlight + camera tests |
| `test/link_controller_test.dart` | Two simulated phones chatting with fake time |
| `tools/lifi_sim.py`, `tools/link_sim.py` | Python versions with simulations, for experimenting (`python3 tools/link_sim.py`) |

## Ideas for version 2
- **Faster**: the rolling-shutter trick (blinking at hundreds of Hz, read as stripes in one frame) can reach kbps.
- **Error correction** (Hamming code) instead of only detecting errors.
- **Send files or images**: split them into numbered packets.
