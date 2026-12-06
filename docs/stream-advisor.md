# Stream settings advisor

Settings → Quality → **Suggest settings**. The app sends the server what it
knows: this computer (platform, CPU cores, screen size, measured refresh rate,
decoders), the chosen host (platform, GPU, codecs), the network (last route
used, host latency, Network check UDP result and server round trip). The
server answers resolution, FPS, bitrate, codec and network mode plus 1–3
reasons. **Use these settings** saves them as the Custom profile.

## Fixed in 2.3.41

Before 2.3.41, Suggest settings read the chosen host's *outgoing* sessions
(the host connecting elsewhere), so the route was almost always "unknown".
It now reads the sessions into the host.

## Who uses the settings

The host computer encodes the picture, so the values must reach it. When
this computer connects on the Custom profile, the request carries
`requestedStream` (resolution, FPS, bitrate). The server checks the values
(resolution `auto`/`720p`/`1080p`/`1440p`/`2160p`, 30–120 FPS, 1–200 Mb/s)
and passes them to the host, which encodes with them instead of its own
Custom values. Presets (Auto, Competitive, Balanced, Quality) send nothing.
A viewer older than 2.3.41 sends nothing either, and the host then keeps
its own Custom values, as before.

A goal (balanced, smooth and stable, sharp and stable, fastest response,
maximum) leans the answer one way: more FPS, more resolution, smaller frames
with H.264, or everything the route proved it carries.

## Ultra low latency is a switch

Ultra low latency (show the newest frame, skip late ones, recover quickly)
used to exist only as the Ultra Low Latency preset at 25 Mb/s. It is now
also a switch under Settings → Quality that works with any profile, for
example Custom at 720p and 6 Mb/s on a slow network. The preset keeps it on.

- The viewer sends `ultraLowLatency: true` when it connects and with
  `POST /api/v2/sessions/{id}/stream` when the switch changes during a
  session. The server stores it (migration 0023) and the host turns on
  latest-frame pacing for that session.
- The advisor suggests it for the fastest-response goal on any route but
  the relay, where jitter would make skipped frames look choppy. The rules
  decide it; a language model answer cannot turn it on. An older server
  says nothing, and the app then keeps the switch as it was.

**Maximum** sends native resolution and the highest frame rate both screens
show (120, 90 or 60). On a Direct route the bitrate starts from 50 Mb/s;
on the relay it stays at 15 Mb/s. When the last session proved a lower
limit, that limit wins. The host's rate control still lowers the rate when
the link slows.

## Learning from real sessions

The server speed test and its round trip go through the Sanser server, so
they describe the relay, not a Direct route. Every session therefore
reports what it actually achieved:

- When an engine run of at least 20 seconds ends, the desktop app posts
  `POST /api/v2/sessions/{id}/quality`, accepted until an hour after the
  session ends. The numbers come from the native connection report
  (`session_quality.rs`); all are medians.
  - The viewer sends its control round trip over the real route
    (`SNV2_CONTROL_TIMING`) and frames completed per second.
  - The host sends what reached the viewer, where its rate control settled
    (`SNV2_TRANSPORT_HEALTH`) and its ceiling.
  The server keeps only each side's own fields. Guest and friend sessions
  report nothing.
- Legacy Windows hosts with a Mac viewer report too: the viewer sends its
  round trip (`SNINPUT_TIMING`), the host its rate (`SNV1_ADAPT`). Legacy
  frame counts follow screen changes, so their FPS is not used.
- The phone app sends its median round trip and received frame rate when a
  session of at least 20 seconds ends on its own account.
- The account history returns them as `quality`. Suggest settings reads the
  chosen host's incoming sessions and sends the newest one on the same route
  as `network.lastSession`.

The rules then use it:

| What the last session showed | Suggested bitrate |
| --- | --- |
| Rate control held at least 90% of the ceiling | 1.5 × the ceiling, at least the ceiling + 5 |
| Rate control settled lower | 1.1 × where it settled; no goal goes past this |
| Only delivery known | at least 1.25 × delivery |

These outrank the speed test. On a Direct route the round trip comes only
from the last session. It no longer comes from the server, which hid
120 FPS (it needs 30 ms or less) behind the 60–100 ms round trip to
Singapore.

## Live measurement

**Suggest** first measures for a few seconds (`/api/v2/advisor/probes`, memory
only, 10 per account per 10 minutes):

1. The viewer opens a probe for one of its own online hosts.
2. The host, polling every 2 s while online, claims it, measures its round
   trip to the server and uploads 256 KiB chunks for 2.5 s, then reports its
   upload Mb/s plus CPU, memory, GPU, main screen and refresh rate (read with
   `sysctl`/`system_profiler` on macOS, CIM on Windows). A host in a session
   reports its machine only, so the session keeps its bandwidth.
3. The viewer measures its own round trip and downloads chunks for 2.5 s.

The relay runs on the server, so viewer→server plus server→host is the relay
path; a direct path is usually at least as good. The rules then budget 60% of
the slower of the two speeds (goals never go past 80%), and pick resolution
and FPS from that budget.

When the last session between the two computers went **Direct** and UDP is
not blocked, that test measures the wrong path: Direct traffic never touches
the server. The budget then starts from at least 25 Mb/s (15 Mb/s when the
round trip is above 80 ms), and the 80% cap does not pull it below that. A
faster test result still wins. The host's engine lowers the rate by itself
when the link slows, so this is a starting point, not a fixed rate. A model
answer is never lower than the rules on a Direct link. Without an answer from the host (offline, older
Sanser or older server) the app says so and the latency rules answer.

## LM Studio behind the server

The language model is reached only by the Sanser server, never directly by
the apps, so it is not open to the internet. Set on the server (Render →
Environment):

| Variable | Example |
| --- | --- |
| `ADVISOR_LLM_URL` | `https://lm.example.com` (https; http only for localhost) |
| `ADVISOR_LLM_MODEL` | `qwen2.5-3b-instruct` (default) |
| `ADVISOR_LLM_API_KEY` | optional bearer token if the tunnel/proxy needs one |

LM Studio: load a small instruct model (Qwen2.5 1.5B/3B Instruct or Llama 3.2
3B Instruct are enough), Developer → Start server (port 1234), then publish it
over HTTPS with a tunnel (Cloudflare Tunnel, ngrok…) protected by a token or
access rule. The server calls `POST {ADVISOR_LLM_URL}/v1/chat/completions`
with a JSON schema response format, an 11 s timeout and 10 requests per
account per 10 minutes.

The rules' answer is sent to the model as a starting point. The model's
bitrate may move at most half of it either way, and reasons that are not full
sentences are replaced by the rules' reasons, so a small 3B model stays useful
(tested with `qwen2.5-vl-3b-instruct` at a 2048 context: about 6 s per answer).

Every model answer is also clamped by the same rules as the fallback (relay ≤ 15
Mb/s, HEVC only when both sides decode it, FPS ≤ both refresh rates,
resolution ≤ the viewer screen). Without a model, or when it is slow or
answers nonsense, the built-in rules answer and the app says so.
