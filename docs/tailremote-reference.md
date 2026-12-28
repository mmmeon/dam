# TailRemote: take the dropped-frame retry, skip the app

*As of 2026-12-26. Compares DAM's `main` (67ff6a6) with
[LewisOrton/tailremote](https://github.com/LewisOrton/tailremote) at aeb64bb (dated
2026-12-27 in its author's time zone).*

AGPL-3.0; DAM is MIT, so this takes ideas, not code. Last release v2.5.1, 2026-12-26. The
repository was created on 2026-12-02 and has one contributor, 677 commits, about 17,500
stars and 52 open issues. Outside pull requests are closed automatically.

**Read:** the macOS host's HTTP server, direct-mode sign-in, API routes, root input daemon,
updater, capture, encoder and virtual display; in `tailrtc/`, the SCTP receive path, the DTLS
handshake and the Mbed TLS configuration; CI, `SECURITY.md`, `SKILL.md`.
**Not read:** the Windows host, most of the Linux host, the SRTP, SDP and bandwidth code, most
of the web client. Nothing was built or run.

## Summary

TailRemote streams a Mac, Windows PC or Wayland desktop to any browser over WebRTC, with
input, clipboard and files. It is more carefully written than its age suggests, but it is
under a month old, carries its own WebRTC stack, and in its default mode lets every device
the tailnet admits control the machine. It replaces nothing in DAM, which already does
better on access control and most of the browser page.

Three things are worth taking. The first is a gap in DAM found by comparing the encoders.

## What changes here

| Finding | Where in DAM | Change |
|---|---|---|
| When the encoder drops a frame, TailRemote gives it the last picture again about 30 ms later (`noteFrameDropped` in `Media/MediaCapture.swift`) | `MoonlightVideoEncoder.submit` counts a dropped frame as no longer pending, so `nudge` does nothing. If it was the last frame before the screen went still, the client shows the one before it until `startRepeating` in `MoonlightStream.swift` sends the picture again, 0.5–1 s later | Nudge after `.frameDropped` too |
| After movement stops, TailRemote re-encodes the still picture nine times in about 0.6 s, so it sharpens quickly (`settleIntervalsMs`) | `startRepeating` repeats every 0.5 s | Measure first; perhaps a few quicker repeats after movement |
| Tailnet addresses are their own class of peer (`tailrtc_is_tailscale_sockaddr`) | `WebStreamReach` offers the Mac's networks or Anywhere. A Tailscale interface normally has a /32 address, so tailnet peers probably don't match `LocalNetwork` and need Anywhere | A "This Mac's Networks and Tailscale" choice |

## How it works

The Swift host listens on 127.0.0.1, and Tailscale Serve puts HTTPS on port 7443 in front of
it. Direct mode adds a plain HTTP listener on 0.0.0.0:7444. A browser loads the page and
posts an SDP offer; `handleOffer` (`HostControllerRoutes.swift`) wakes the display, finds the
viewer's address and answers. `MediaCapture` takes frames from ScreenCaptureKit,
`TailRTCBackend+Video.swift` encodes them with VideoToolbox, and `tailrtc/` (C11) packetizes,
encrypts and paces them over UDP. Input comes back over an SCTP data channel. An optional root
daemon posts input at the lock screen.

## Security and quality

**Good:**

- The root daemon checks each client's audit token against its own designated requirement and
  that the user is at the console, and cuts clients off when the console user changes.
- The loopback listener doesn't trust forwarded headers alone: it checks that the process
  connecting is Tailscale's (`TailscaleProxyPeer.swift`).
- DTLS fails closed when the peer's certificate doesn't match the SDP fingerprint.
- I found no memory error in the SCTP receive path; lengths are checked before use. CI runs
  the C tests under ASan and UBSan. I found no coverage-guided fuzzing of the parsers.

**Concerns:**

1. **The tailnet is the only gate by default.** Any device or shared user that the tailnet's
   ACLs let reach port 7443 gets screen, input, clipboard and files, with no prompt or
   pairing. `SECURITY.md` says this is intended.
2. **Direct mode is weak off a trusted LAN.** One six-character code is shared by all devices
   and is itself the cookie, kept for a year and sent over plain HTTP. One device can't be
   revoked alone. `SECURITY.md` promises "exponential backoff"; the macOS and Linux code has
   a fixed limit of five failures a minute.
3. **Old Mbed TLS.** `build_mbedtls_min.sh` pins 3.6.4 (June 2025). Four later 3.6 releases
   carry security fixes. Many are for features this build leaves out (TLS 1.3, RSA); whether
   any of the rest reach it wasn't established. The 3.6 branch ends in March 2027.
4. **The updater's identity check looks weaker than the daemon's.** It runs
   `codesign --verify` without a requirement and compares the Team ID as text
   (`UpdaterInstall.swift`); the checksum comes from the same manifest as the download URL.
   A requirement anchored to Apple would be stronger. Not tested, and it would take a
   compromised update server to matter.

**Claims:**

- *Fastest:* the author's own benchmark. The tool and recordings are public, but by its own
  README it doesn't measure input-to-photon delay.
- *96% smaller than libwebrtc:* compares a compressed installer with an uncompressed
  framework, as its table says.
- *Faster than libwebrtc:* the author's loopback figures, not checked. At 1440p120 TailRTC used
  more CPU (36.4% against 27.0%), which `tailrtc/README.md` shows and the main README omits.

## Compared with DAM

| | TailRemote | DAM |
|---|---|---|
| Browser stream | WebRTC, with input, clipboard and files | Fragmented MP4 over HTTP(S), view only |
| Bitrate | Follows the network's delay and loss | Moonlight follows loss; the browser stream is fixed |
| Browser access | The tailnet, or one shared code | A token for each device, pairing, each revocable |
| HTTPS without Tailscale | None | Own or imported certificates |
| Intel Macs | Build from source; releases are arm64 only | Supported |
| Virtual displays | One | One for each client, placed and restored |
| Login window | Lock screen only, by a root daemon | A LoginWindow agent |

## Take

1. **Nudge after a dropped frame.** A few lines in `MoonlightVideoEncoder.swift` and a test.
   Low-latency encoding is on by default for Moonlight clients, and that is the mode in which
   TailRemote expects drops. Check that it happens first: DAM logs a drop as `encode: 0`, so
   look for that line after a stream with fast scrolling.

   **Written 2026-12-26** (`EncoderPictures`), with unit tests of when a picture is given
   again; not yet built or tried on a Mac. Drops are now logged as "the encoder left out a
   frame".
2. **Quicker repeats after movement.** Small, but only worth it if a still picture is visibly
   soft for its first half second. Compare with `tools/streamtest`.
3. **A Tailscale reach.** Small to medium. Accept 100.64.0.0/10 and fd7a:115c:a1e0::/48 only
   while the Mac has such an address on a `utun` interface, since carriers use the IPv4 range
   too. Keep HTTPS required. Check the interface's netmask on a Mac first.

## Leave

- **TailRTC:** AGPL, and a whole network stack to own.
- **HEVC and HDR settings, capture interval, virtual display code:** DAM has its own equivalents.
- **Page watchdog, wake lock, reconnecting:** already in DAM's page.
- **The root input daemon:** DAM's login window agent avoids a standing root process.
- **A remote-sessions profile for TailRemote:** only if it is used here. Its virtual display
  outlives its viewers (their issue #290), so DAM's display detector would never see a session
  end; it would have to poll `tailremote status`.

## Open questions

- Does the Intel test Mac's low-latency encoder ever drop a frame?
- Should the browser stream take input? That, not speed, is what TailRemote has and DAM lacks.
