# Sanser Mobile 2.3.35

## Higher video bitrate

- **New choices:** Settings → "Bitrate video tối đa" adds 16, 20, 25 and
  30 Mbps. The highest choice used to be 12 Mbps. The default stays 6 Mbps,
  and a saved choice is kept.
- **Where it helps:** pictures stay sharper when the screen changes a lot,
  such as scrolling or video, on strong Wi‑Fi.
- **Weak networks:** the computer still lowers the rate when the network
  slows down.
- **What you get:** the rate is limited by the lower of the phone's ceiling
  and the computer's own bitrate setting.
- **Mobile data:** 30 Mbps uses about 13 GB an hour, so keep a lower ceiling
  on mobile data.

## New: "Độ trễ cực thấp" (ultra-low latency)

- **What it is:** a new switch in Settings, under the bitrate choice. It uses
  the same engine profile as **Competitive** on the desktop app.
- **What changes:** the phone stops waiting for late video packets, and it
  retries keyframe and input requests sooner. Controls and games respond
  faster.
- **Weak Wi‑Fi:** the picture can stutter more. A connection that goes
  silent is dropped after 5 seconds instead of 15.
- **Default:** off. It applies from the next session.
- **With "Chế độ Mượt":** turn that off, because it adds 1–2 frames of
  delay.
- **Engine:** the native engine gets `sanser_mobile_create_ex` with an
  `ultra_low_latency` flag. `sanser_mobile_create` stays as before.

## Checks

These pass:

- `flutter analyze`
- 175 Flutter tests
- 6 native mobile engine tests (`ctest`). The control pass of the contract
  test now runs with ultra-low latency on.

Neither change has been tried on a real phone yet.
