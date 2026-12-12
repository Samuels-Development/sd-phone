# Data and privacy for server owners

sd-phone runs entirely on your server and stores its data in your database. A few
features, though, send data to third parties, and some of that data is personal data
about your players.

This page exists so you know what those are. Rockstar's Creator Platform License
Agreement makes the person running the server responsible for this, not the resource
author:

> **Section 4** - "you are responsible for... ensuring that the Custom Server complies
> with all applicable laws, rules, and regulations, including without limitation, those
> related to the processing, protection, and privacy of personal data."

Several of these are **on by default**: the text-to-speech relay, the GitHub version check,
the public STUN servers and the map tile CDN. Each row says how to turn it off.

## What leaves your server

These calls are made by the server itself.

| Service | What is sent | When | Turn it off |
|---|---|---|---|
| **Fivemanage** | Photos, camera videos, voice memos and message attachments created by your players | Whenever a player takes a photo, records a memo, or attaches media | Leave `FivemanageMedia` unset in `configs/server/apikeys.lua`. Uploads then fail and the feature is unavailable. |
| **Giphy** | The GIF search text a player types, plus your API key | Player searches GIFs in Messages | Leave the Giphy key unset in `configs/server/apikeys.lua` |
| **Cloudflare Realtime** | Nothing about players. Provisions short-lived TURN credentials | Resource start and credential refresh | `configs/phone.lua` -> `Turn.Provider = 'none'` |
| **TikTok-TTS relay** (`tiktok-tts.weilnet.workers.dev`, a free community relay) | The text a player types for a Clout voiceover (up to 300 characters) and the chosen voice code, plus your server's IP | Each time a player previews or posts a Clout video with text to speech | `configs/vibez.lua` -> `TTS.Enabled = false`, or point `TTS.Endpoint` at a relay you host |
| **GitHub** (`api.github.com`) | Your server's outbound IP and a `User-Agent: sd-phone` header, as part of a version check | Every resource start, and when a player opens Settings -> Software Update (cached for an hour) | No config key. Remove the `version.latest(UPDATE_REPO)` calls in `server/boot.lua` and `server/settings/init.lua` |

Player media uploaded to Fivemanage is stored on **their** infrastructure, and your
database keeps only the returned URL. Deleting a photo in sd-phone removes your row. It
does not delete the file from Fivemanage. If you need that, use their dashboard or API.

## What leaves each player's game client

These are requests made by the phone UI, from the player's own machine, so the player's
IP address is visible to the service.

| Service | What is sent | When | Turn it off |
|---|---|---|---|
| **Cloudflare TURN relay** | The player's **microphone audio**, and their IP | Recording a camera video or going Live while nearby voice capture is on | `configs/voice.lua` -> `RecordNearbyVoices = false` |
| **Google STUN** (`stun.l.google.com`, `stun1.l.google.com`) | The player's IP | Video calls, camera videos and Live with nearby voice | `configs/phone.lua` -> replace `StunServers` with a STUN server you run. Emptying the list is not enough for video calls: with no ICE servers the phone UI falls back to `stun.l.google.com` (`web/src/apps/phone/calls/webrtc.ts`) |
| **Map tile CDN** (`sd-maptiles.pages.dev`, Cloudflare Pages) | The player's IP and the tiles they view | Opening the Maps app | No config key. Self-host the tiles in `maptiles/` and change `CDN` in `web/src/apps/maps/data.ts`, then rebuild the UI (see `web/src/apps/maps/HIGH_RES_TILES.md`) |
| **YouTube** | The player's IP and the video id | Only if you set `AllowYouTube` or `AllowedVideos` | `configs/music.lua`, both off by default |

## The microphone one deserves attention

If `RecordNearbyVoices` is on, recording a video or going Live captures the microphones
of **other players standing near you**, not just your own, and mixes them into the
recording. Those players are not asked, and by default they are only captured while
actually transmitting in game (`TransmitGated = true`).

Voice is personal data in most jurisdictions, and in some it is treated more sensitively
than the rest. If you operate in the EU or UK, or your players are there, you should
either tell your players clearly that this happens, or set `RecordNearbyVoices = false`.

## What sd-phone stores about your players

All of this lives in your own database, under tables prefixed `phone_`:

- Phone numbers, contacts, call history
- Message, mail and social content, including anything players write
- Photos and media URLs, and the albums they are in
- App account logins. Passwords are stored as a hash rather than as plain text, but these
  are roleplay logins for in-game apps. Tell your players not to reuse a real password.
- Per-character settings: wallpaper, tones, passcode, Face Unlock preference

Retention is yours to decide. The admin panel can wipe a character's phone data, which is
usually what you need to answer a deletion request.

## Things worth knowing

**Third-party providers can be prohibited at short notice.** PLA section 5.2 lets Rockstar
designate a third-party service an "Unauthorized Service Provider", effective thirty days
after posting. If that ever happened to a service listed above, you would need to disable
the feature. That is a reason to know which ones you have switched on.

**Sharing music is distribution.** If you enable any part of the Music app's YouTube
support, remember that AirShare passes tracks to nearby players. See `configs/music.lua`
for the licensing side of that.

**API keys stay server side.** Fivemanage and Giphy keys are read in
`configs/server/apikeys.lua`, which is deliberately excluded from `fxmanifest.lua`'s
`files{}` block so it is never served to a client. Do not move those keys into a config
that clients can read.
