# FMXAudioLib

FMXAudioLib is a standalone audio library for modern Delphi. Its core is independent of
FMX and works in FMX, VCL, and console applications. Native output uses system APIs
on Windows, Android, macOS, iOS, and Linux.

## Getting started

1. After cloning, run `git submodule update --init --recursive` to fetch PCMAudio.
2. Add `Source` and `Dependencies/PCMAudio` to your application's Search Path.
   For optional OS media controls, also add `Source/ui`.
3. Open [the Night demo](Demo/AudioDemo.dproj) or use the [playback examples](#usage).
   Building the runtime package is optional.

> The Git checkout excludes local development files in `Docs`, `Tests`, `Tools`,
> `Demo/Tools`, and `Reference`. References to these paths below apply to the
> development workspace. The library and demo include their own relative search paths.

## Current status

The library uses PCMAudio for output and incorporates the audio code from Player.
All decoders are written in Delphi. The table and notes below describe supported
profiles and known limitations.

| Feature | Status |
| --- | --- |
| In-memory mono/stereo PCM16 | Supported via `TPCMAudioSource` |
| WAV | RIFF/RF64/RIFX, PCM8/16/24/32, IEEE float32/64, G.711 A-law/µ-law, IMA/MS ADPCM, WAVE_FORMAT_EXTENSIBLE, and channel-map-based downmixing |
| MP3 | In-house Pascal MPEG-1/2/2.5 Layer III decoder with CBR/VBR/ABR/free-format, CRC, de-emphasis, channel count and sample rate changes, ID3/APE/Xing, delay, and padding |
| Ogg | Vorbis Floor 0/1, Opus multistream, FLAC, Speex NB/WB/UWB, PCM Draft 1/2, CRC, continued packets, and chained/multiplexed streams |
| FLAC | Native fLaC and Ogg FLAC, 4–32 bits, fixed/LPC/Rice, stereo decorrelation, CRC/MD5, and channel-mask-aware downmixing from up to 8 channels |
| AAC Main / LC / SSR / LTP and HE-AAC v1/v2 in MP4/M4A | In-house Pascal decoder with SBR, parametric stereo, 960/1024 samples, and multichannel downmixing |
| Opus in MP4 and Ogg | Pascal decoder with multistream support, channel mapping, mono/stereo, and multichannel downmixing |
| Files and seekable `TStream` instances | A worker thread handles parsing and decoding |
| Play / Pause / Stop / Seek / Volume | All operations are asynchronous |
| Multiple sounds | Independent `TAudioEngine` instances. No shared software mixer for multiple voices yet |
| WMA / ASF | Separate Delphi decoders for Standard 1/2, Pro, Lossless, and Voice, including the Voice postfilter |
| Smooth playback start, stop, and track changes | `TAudioPlayer.Transitions` supports separate fade-in and fade-out durations and overlapping voices |
| AAC in ADTS (`.aac`) | Main/LC/SSR/LTP and HE-AAC, multichannel PCE, 1–4 raw blocks, ADTS/SBR CRC, accurate reset and seek |
| HTTP/HTTPS and internet radio | MP3/AAC/Ogg/FLAC streaming, ICY, bounded buffers, reconnection, and pause |
| OS media controls and background playback | Optional Windows and Android integration via `TAudioOSPlayer`, including an Android foreground service |

The Ogg reader selects the first recognized audio stream in each link. There is no
API yet for selecting tracks in a multiplexed stream. For links with different codecs,
sample rates, or channel counts, a sinc resampler and downmixer produce mono or stereo
at a common sample rate. Native multichannel output is not yet available.

During a full sequential decode, the FLAC decoder verifies a nonzero STREAMINFO MD5
against the original integer PCM. Seeking via SEEKTABLE disables full MD5 verification
until playback resets to the beginning. Frame CRC checks remain active. The decoder
currently ignores the nonstandard FLAC channel-mask tag.

Speex supports NB/WB/UWB, in-band stereo, and multiple frames per packet. Gapless
trimming accuracy remains unverified for some historical Speex muxers.

Ogg PCM supports all 14 Draft 2 encodings, Draft 1 integer and floating-point formats,
planar audio, and IEC958 LPCM in 32-bit subframes. Additional Draft 2 mapping and
conversion headers support alternative maps, signed Q16 coefficients, UNUSED,
duplicate handling rules, and standard FuMa maps. The stereo downmix for directional
channels is approximate. Unknown logical types require a subsequent recognizable map
or an explicit matrix passed to the `TOggPCMAudioSource` constructor. The historical
Draft 1 specification lacks enough packing details to implement and verify GSM/ADPCM
or three-byte IEC958, so the decoder omits these formats.

Opus supports mapping families 0/1/2/3/255. Ambisonic families 2 and 3 use Q15
demixing and stereo downmixing per RFC 8486 without intermediate PCM16 clipping.
For discrete family 255, stereo output uses the first two logical channels.
When selecting a supported track in a multiplexed stream, the reader skips unknown
Opus mappings.

The library includes all WMA families, with some bitstream modes still unsupported.

- **Lossless** supports 16/24-bit audio and up to 8 channels. Arithmetic entropy
  coding, inverse LPC, and bitstream splicing currently trigger explicit errors.
- **Voice** supports CELP with 10/16 LSPs, excitation, and adaptive postfiltering.
  The decoder rejects hybrid superframes containing WMA Pro. The `wmav_8.wma`
  sample demonstrates this limitation.
- **Pro** supports up to 8 channels and blocks of up to 8192 samples. The decoder
  rejects unknown or reserved transforms and default transform groups of more than
  6 channels without an explicit matrix.
- Encrypted or DRM-protected ASF is unsupported. The reader does not attempt to
  work around corrupt or truncated ASF data.

After a search for public documentation on October 24, 2026, the user agreed to
omit Voice/Pro hybrid mode and Lossless arithmetic entropy coding and inverse LPC.
`Docs/CodecResearch.md` lists the sources and explains why.

Unsupported modes never fall back to silence or a system decoder.
Initial preroll is 120 ms. During playback, the engine keeps about 350 ms of PCM
buffered to absorb scheduling and device delays. Volume changes and envelopes
apply to PCM as the engine prepares it, taking queued audio into account.
Seeking in the newer codecs rebuilds decoder state from the beginning. This keeps
seeks accurate, but latency increases with the target position. When opening WMA,
the worker performs a full decoding pass to determine the exact duration.
A fast seek/preroll index remains a separate optimization.

AAC supports Main/LC/SSR/LTP cores, HE-AAC v1/v2, single-rate SBR, 960/1024 samples,
PCE, and standard channel configurations up to 22.2 with a normalized stereo downmix.
The MP4 reader handles regular and fragmented MP4, including repeats, cuts, and
empty segments in unit-rate edit lists.
The decoder audit (`Docs/DecoderSupportAudit.md`) details the scope of testing.

Additional profiles include ER LC/ER LTP (RVLC/HCR), LD 512/480, and ELD 512/480.
The USAC core supports FD 768/1024, ACELP/TCX, AVQ/LPC, FAC, complex stereo prediction,
and 2:1 SBR with preprocessing and inter-TES. **USAC/xHE-AAC support is partial.**
Harmonic SBR, PVC, MPS212, time-warped MDCT, 8:3/4:1 SBR, and ELD LD-SBR remain
unimplemented. The decoder also rejects ER external EP (`epConfig != 0`).
The audit documents all limitations and numerical results.
Decoders never silently switch to system services.

## Project structure

- `Dependencies/PCMAudio/PCM.Audio*` — PCMAudio dependency for native audio output.
- `Source/FMXAudio.Types`, `Bitstream`, `Transform`, `AAC*`, `Opus*`, `MP4`,
  `Audio.PCM` — audio code ported from Player, excluding video decoders and the renderer.
- `Source/FMXAudio.Sources*` — PCM sources, MP4 adapter, and format registry.
- `Source/FMXAudio.Engine` — audio adaptation of the Player.Engine command worker and clock.
- `Source/FMXAudio.MP3*` — pure Delphi Layer III decoder ported from RetroMul/minimp3.
- `Source/FMXAudio.Codec.*` — ported Pascal Vorbis/FLAC decoders and Ogg reader.
  `FMXAudio.Sources.Compressed` provides engine adapters that deliver PCM16 in 1024-frame blocks.
- `Source/FMXAudio.Player` — track management and crossfades across independent voices.
- `FMXAudioLib.dproj` / `.dpk` — runtime package. No design-time component installation is required.
- `Demo/AudioDemo.dproj` — Night player with TStyleBook, file list, seeking, volume control, and three visualizations.
- `Tests/AudioTests.dproj` — standalone tests without a third-party test framework.
- `Samples/Audio` — 14 downloaded and 6 derived audio samples, their sources, and SHA-256 hashes.
- `Source/FMXAudio.WMA.*`, `ASF`, `Sources.WMA` — four WMA implementations and ASF support.
- `Source/FMXAudio.Speex*`, `Sources.Ogg*`, `Ogg` — Speex and shared Ogg container code.
- `Source/ui` — optional OS media controls, artwork, and Android service integration.
- `Reference` — local upstream sources used during porting.

On Apple platforms, AudioQueue starts with the first nonempty block, even for
very short clips and when restarting playback after the queue drains or after `Clear`.

## Usage

The following snippets illustrate separate operations. Keep the player alive for
the duration of playback. The examples assume an existing stream, a separate
`TAudioEngine` named `Sound`, and an array of interleaved `SmallInt` samples.
`Open` starts playback by default. To track an asynchronous file open, compare
the value returned by `Player.OpenAsync` with `Snapshot.OpenSequence` and check
`Snapshot.Opening` and `Snapshot.Error`.

```pascal
uses
  System.Classes, FMXAudio.Player, FMXAudio.Engine, FMXAudio.Types, FMXAudio.Sources.PCM;

// Create the player at application startup and free it at shutdown.
Player := TAudioPlayer.Create;
Options := TAudioTransitionOptions.Default;
Options.Enabled := True;
Options.FadeInMilliseconds := 200;
Options.FadeOutMilliseconds := 350;
Player.Transitions := Options;
Player.Open('music.mp3');
Player.SetVolume(0.7); // 0..1
Player.Pause;
Player.Seek(10 * PLAYER_TIME_BASE); // microseconds
Player.Play;

// Stream can be any stream that supports Size and random access via Seek.
// True transfers ownership immediately, even if opening the stream fails.
Player.Open(MyStream, True);

// The worker thread also handles loading files into TMemoryStream.
Player.OpenFileAsStream('music.wav');

// New formats use the same commands and worker thread.
Player.Open('music.ogg');
Player.OpenFileAsStream('music.flac');

// With transitions enabled, the new track overlaps the fading previous track.
Player.Open('next.wav');
Player.Stop; // Fade to zero and return to the beginning.

// Short sound with interleaved PCM16. To play another sound at the same time,
// use a separate engine and source instance. Each source has its own cursor.
Sound.Open(TPCMAudioSource.Create(Samples, 44100, 2));

// An FMX timer can poll the snapshot. The engine never accesses the UI.
State := Player.Snapshot;
if State.State = TPlayerState.Failed then
  LabelStatus.Text := State.Error;

Player.Free; // Wait for the worker and shut down native output.
```

Do not access a `TStream` while the worker is using it. With `OwnsStream=False`,
keep the borrowed stream alive until the engine is destroyed because `Close` is
asynchronous. Each `IAudioSource` must also belong to a single engine. The caller
must avoid concurrent access to it.

Pausing clears the device queue. Resuming restores the decoder at the current
position. AAC seeking rebuilds history from the beginning of the track so that
PNS, overlap, and SBR produce exactly the same remaining PCM as sequential decoding.
This can increase seek latency on long recordings. The worker checks for cancellation
between packets to handle Pause, Seek, Close, and shutdown.

The MP3 decoder maintains a frame index and up to about 128 checkpoints covering
decoder state and the bit reservoir. Seeking restores the nearest available prior
checkpoint and decodes up to the requested sample. Until checkpoints are available,
the decoder rebuilds history from the beginning. It skips ID3 data and accounts for
Xing/Info and encoder delay/padding exactly once. It supports free-format streams,
CRC, and 50/15 μs and J.17 de-emphasis. Mono/stereo changes map to a fixed PCM
format, and all sample rates convert to the highest rate in the file.
Recover and Strict modes are available for damaged streams. Seek checkpoints include
de-emphasis history. MPEG Audio Layers I and II remain unsupported.
WAV supports RIFX, IMA ADPCM, and Microsoft ADPCM.
The MP3 audit (`Docs/MP3SupportAudit.md`) describes the MP3 tests.

`Docs/DecoderSupportAudit.md` covers the other
decoders, excluding WMA, and fixes for the MP4 timeline, RF64, FLAC, Speex, and
AAC CRC. MP4 treats an initial empty edit as silence, uses zero-duration packets
to build decoder history, and respects exact sample boundaries. Accurate Opus
seeking in MP4 rebuilds history from the start of the track.

## Threading and smooth transitions

Each `TAudioEngine` represents one voice. Its worker opens files, parses containers,
decodes audio, seeks, prepares PCM, and handles all native audio device calls.
`TAudioPlayer` has a command and coordination thread and independent voices.
Transitions continue without `Snapshot` calls, UI timers, or FMX message processing.
Audio threads never call back into the UI. The demo sends commands and polls a state
snapshot. Even the `OpenFileAsStream` call loads files into `TMemoryStream` off the UI thread.

`Transitions.Enabled` defaults to `False`. When enabled, `FadeInMilliseconds` and
`FadeOutMilliseconds` independently set each fade duration from 0 to 600000 ms.
Both default to 250 ms. The engine computes envelopes per sample, independently of
UI timer ticks. The new track fades in while the previous track fades out. The
player then releases the previous voice. Each voice uses its own system output,
so sample rates and channel counts can differ. During rapid track changes, the
player keeps up to eight fading voices at a time.

With transitions enabled, `Stop` drains the fading tail and then reports Paused
at position 0. Pause takes effect immediately and stops previous voices.
`Close` and destruction release resources immediately. A zero duration makes the
action immediate. Queued PCM adds to the time taken by Stop, typically about
120 ms or about 384 ms at 8 kHz. A short file may end before the fade completes.
The snapshot includes `ActiveVoices` and `Transitioning`. If the next track fails
to open, the player keeps the current track and reports `Error`.

Independently of track fades, the engine decodes about 120 ms ahead, with a minimum
of three blocks of 1024 samples per channel. It combines short packets into full
blocks and sends any remainder at startup and EOF via `IAudioOutputDrain.Flush`.
The worker fills the queue to this level without waiting between packets and
checks for commands between reads. On Windows, it fills the paused queue and
starts playback in one operation. Other backends receive a batch of prepared blocks.
The native PCM adapter always applies a 5 ms ramp after starting or clearing the
queue to prevent clicks from abrupt jumps from zero. This leaves decoder data and
track duration unchanged and works independently of the track transition setting.

Vorbis seeking rebuilds overlap from the start of the stream and skips PCM up to
the exact sample, checking for cancellation between packets. FLAC uses SEEKTABLE
when available and otherwise starts at the first frame. Seeking within a block
is sample-accurate. Memory usage stays independent of track length because the
decoder never loads the entire PCM stream. If the FLAC sample count is unknown,
a preliminary pass determines the duration. The downloaded files include duration
information in STREAMINFO.

## Adding formats

Implement `IAudioSource` (`ReadFrame`, `Seek`, `GetDuration`) and register it with
`TAudioSourceRegistry.RegisterFormat(Name, Probe, Factory)`. `Probe` receives the
first 64 bytes. The factory receives a borrowed stream at position 0. The registry
wrapper keeps the stream alive until the source is released. Packet-based codecs
can use the ported `IAudioDecoder.Configure/Send/Receive/Flush/Reset` interface.

For long prerolls, implement `IAudioSourceCancellation` and check the supplied
function between packets. `EAudioReadCancelled` interrupts the current read and
keeps the source available for the next command.

Sources deliver mono or stereo PCM16 to the engine. `TConvertedAudioSource` handles
sample rate conversion and multichannel downmixing. Effects and a shared voice
mixer are not yet available. Split large PCM arrays into small blocks of, for
example, 1024 frames each.

## Platforms

| Platform | System output |
| --- | --- |
| Windows | WaveOut (`winmm`) and DirectSound (`dsound`) |
| Android | `AudioTrack`, API 23+ |
| macOS / iOS | AudioQueue / AudioToolbox; iOS audio session |
| Linux64 | PulseAudio (`libpulse.so.0`) and ALSA (`libasound.so.2`) |

Install the runtime for the selected Linux backend. The FMX demo also requires
FMX for Linux. The library uses Delphi decoders and does not load FFmpeg, BASS,
VLC, or GStreamer.

### Selecting an output backend

With `PCM.Audio` in your uses clause, call `Player.SetBackend` or `Engine.SetBackend`
with a `TPCMAudioBackendKind`. Use `TPCMAudioBackendKind.Auto` for automatic
selection or `TPCMAudioBackendKind.Null` for silent playback. The demo shows a
backend selector when the target supports more than one native backend.

The player applies changes to the current, pending, and fading voices.
During playback or pause, the engine recreates the output at the current position.
If a live stream has already discarded that position, playback resumes at the next
frame. A custom output factory bypasses backend switching. Check `Snapshot.BackendKind`
and `Snapshot.BackendSelectionError` to detect a fallback to silent output.

## Night demo

Open [AudioDemo.dproj](Demo/AudioDemo.dproj) in RAD Studio after initializing the
submodule. The demo uses `StyleBookNight` embedded in the FMX form, with readable
styles in `Demo/Assets/Night.style`. The window retains its native frame.
Below 760 units of available content width, the player and playlist move to
separate tabs. A mini player appears when a track is selected.

Use `+` to add files and `…` to remove the selected track or clear the playlist.
On Android, the system document picker supports multiple audio and playlist files.
Desktop builds use `TOpenDialog`. The demo also accepts file paths on the command
line. It supports automatic track advance, shuffle, and playlist repeat. Each row
shows the duration once the track opens and uses the filename when tags are missing.

The 1024-sample Hann-windowed FFT and 64 logarithmic bands come from
`RetroMul/source/music/playback/RetroTune.Spectrum.pas`. The bar, line, and
spectrogram history views come from the RetroTune form. The palette matches Night,
and time runs from left to right. The visualization reads an immutable PCM snapshot
at the audible playback position, accounts for volume, and clears on seek or close.
Analysis requires no additional libraries.

## HTTP/HTTPS and internet radio

Add `FMXAudio.Network` to your uses clause for `TAudioNetworkOptions`.

`TAudioEngine.OpenURL` and `TAudioPlayer.OpenURL` open network sources
asynchronously. `Open` also recognizes HTTP/HTTPS URLs. In the demo, choose
“…” → “Add stream URL”. Network entries appear in the list. During playback,
the demo shows the ICY station and title, buffering status, and reconnection
activity. Seeking is disabled for URLs.

```pascal
var Options := TAudioNetworkOptions.Default;
Options.BufferMilliseconds := 1500;
Options.MaxBufferMilliseconds := 10000;
Player.OpenURL('https://example.org/radio.mp3', Options);
// Options.Radio := True forces reconnection even after a normal EOF.
// Otherwise, icy-metaint or a missing Content-Length identifies a radio stream.
var Status := Player.Snapshot;
// Status.IsNetwork, Status.Network.Buffering, BufferedMilliseconds,
// ReconnectCount, StationName, StreamTitle, LastError.
```

The library decodes MP3, AAC/ADTS, Vorbis, Opus, Speex, Ogg PCM, and native/Ogg
FLAC as data arrives, without downloading the entire stream first. Consecutive
Ogg links can change sample rates or codecs. A sinc resampler converts output
to 48 kHz stereo PCM16. MP3 preserves the bit reservoir and synthesis state across
frames and handles Xing/LAME delay and padding and large ID3 tags. For MP4/M4A,
ASF/WMA, and WAV, the library downloads the entire HTTP file within a size limit,
then uses the standard decoder registry. This approach excludes continuous
WAV/ASF/WMA broadcasts.

By default, initial buffering and rebuffering require 1 second of PCM, with a
maximum buffer of 10 seconds. The compressed data queue holds up to 2 MiB and
4096 chunks. Downloads for containers that require seeking are limited to 64 MiB.
The engine also retains up to 1 second of previously delivered PCM for accurate
software pause and a small header prefix. When buffers fill, backpressure stops
the download and preserves audio bytes. Pausing preserves the playback position.
If the server closes the TCP connection during a long pause, recovery starts
after the buffered data runs out. Full DVR functionality is unavailable.

When data runs low, the engine pauses the prepared native queue. On devices
without pause support, it rebuilds the queue from the short PCM history.
Command processing continues while HTTP and decoding run independently.
Stop disconnects the source. The next Play reopens the URL. Calling the public
Seek method on a URL raises `EPlayerUnsupported`. The snapshot reports
`Snapshot.Seekable = False`.

An interrupted HTTP file download resumes only with an exact 206 Content-Range
and a matching strong ETag (Range + If-Range). The engine rejects a 200 response
to a resume request, a weak or changed ETag, or an invalid range to avoid appending
incompatible data. For radio, the engine opens a new connection and resets decoder
state at each connection boundary. Retries use exponential backoff from 0.5 to
5 seconds, with a default limit of 10 retries per period of instability. The retry
count resets after a connection lasts at least 10 seconds and receives at least
64 KiB. `ReconnectCount` tracks all reconnections since the source was opened.

The library uses the built-in `System.Net.HttpClient`. The RTL and OS validate
TLS certificates. Decoding stays in Delphi with no additional binary decoders.
Supported features include chunked HTTP, redirects, interleaved ICY metadata
(UTF-8/Latin-1), M3U/PLS, relative M3U URLs, and HLS audio playlists, with up to
five levels of playlists and redirects. Station directory import is independent
of playback source selection. The legacy `ICY 200 OK` status line, DASH, and
MMS/RTP remain unsupported. Live MP3 excludes free-format and emphasis. Live ADTS
excludes multiple protected raw blocks in one frame. MP3/AAC parameter changes
require a new connection. Ogg can switch to a new link.

## M3U, subscriptions, and HLS

`FMXAudio.Playlists` provides `TAudioPlaylist.Parse(Bytes, Base)`,
`Load(Stream, Base)`, and `Save(Stream)`. The caller retains stream ownership.
M3U8 and UTF-8 files with a BOM are read as UTF-8. Legacy M3U supports an encoding
parameter (Windows-1251 by default) and `#EXTENC`.
The parser supports plain and Extended M3U, `#PLAYLIST`, fractional `#EXTINF`
durations, `#EXTGRP`, `tvg-id`, `tvg-logo`, `group-title`, and additional attributes
and directives. It resolves URIs against the playlist location, including `../`,
root-relative, protocol-relative, and query-only references. The model preserves
order and duplicates. It stores `EXTVLCOPT`/`KODIPROP` as metadata. The engine
neither launches external programs nor applies VLC/Kodi-specific settings.
Limits are 8 MiB of text, 100000 entries, and five nested playlists.
The supplied `top_radio_rock.m3u` test file yielded 5087 entries. The parser
recovered the title separator despite malformed quotes in one `tvg-logo`.

Use `TAudioPlaylistSubscription.Create(URL, RefreshSeconds)` for an automatically
updated directory. Downloads run on a dedicated thread. The UI polls `Snapshot`.
`Revision` changes only after a new version downloads and parses successfully.
HTTP 304 responses and errors preserve the last working list. Subscriptions use
`ETag` and `Last-Modified`, support manual `Refresh`, and cancel pending requests
on destruction. The interval ranges from 5 to 86400 seconds and defaults to 300.
`#EXTUPDATE:seconds`, `#EXTUPD:URL`, and the `refresh`/`url-playlist` header
attributes define automatic updates. These are library-specific M3U extensions.
The library honors a shorter interval specified by the playlist. The HTTP loader
validates the update URL. Treat snapshots as immutable.

In the demo, the add button also opens `.m3u/.m3u8` files. The playlist menu
offers “Subscribe to playlist” and “Refresh subscriptions”. Stations appear by
name. Refreshing adds and removes entries without reopening the playing station.
If the directory drops the current station, it stays in the list until you switch
stations and refresh again. The demo merges identical URLs. Logos and EPG
attributes are available in the model. The demo skips bulk image downloads.

Open HLS with `Player.OpenURL(URL)` or `Engine.OpenURL(URL)`. For local M3U files,
`Open(FileName)` selects the first source. Use the `TAudioPlaylist` model to build
a station browser. HLS requires HTTP/HTTPS. Local `file:` segments are unsupported.

HLS supports VOD/EVENT/live media playlists, master playlists with audio rendition
selection and adaptive variant switching, relative URLs, media sequences, sliding
windows, ENDLIST, playlist reloads, discontinuities with decoder resets, segment
byte ranges, and initialization maps. The loader downloads and validates complete
segments before passing them to the engine's bounded queue. It retries transient
failures after a delay. Missing sequence numbers trigger a decoder discontinuity
to prevent reuse of incompatible state.

Supported HLS audio containers include packed AAC/ADTS and MP3 with the ID3
timestamp prefix removed, MPEG-TS AAC/MP3, and fragmented MP4 AAC with an
initialization map. The Delphi AES-128 CBC implementation supports PKCS#7 and
either an explicit IV or one derived from the media sequence. The library keeps
keys off disk. Encrypted initialization maps require an explicit IV. Fragmented
MP4 accepts AAC configurations representable in ADTS and returns an explicit
error for others.

SAMPLE-AES for AAC/identity supports ADTS/MPEG-TS and `cbcs` fragmented MP4,
including constant and per-sample IVs, subsamples, patterns, `senc`, `saiz/saio`,
and fragment-local `seig` with a clear lead. LL-HLS supports parts, preload hints,
blocking reloads, delta updates, rendition reports, and startup near the live
edge. Parts already played are skipped when the parent segment arrives.
ABR selects a compatible audio variant based on measured throughput, with a
safety margin and hysteresis. Initial and maximum bitrates are configurable.

Configure HLS via `TAudioNetworkOptions.HLS` and read statistics from
`Snapshot.Network.HLS`. The demo shows LL-HLS/HLS, the advertised variant bitrate,
and automatic mode. The loader retries network errors. HTTP 404/410/416 responses
for resources that have left the live window trigger a full playlist refresh
and an explicit decoder discontinuity when skipping ahead.
See `Docs/HLS.md` for settings and support limits.
FairPlay/Widevine and license exchange, AC-3/E-AC-3, fMP4 Opus, SAMPLE-AES-CTR,
and URL seeking remain unsupported. The engine focuses on the audio profiles
listed above.

## OS integration

The optional `Source/ui` layer keeps OS media session management separate from
`TAudioPlayer`. Add `Source/ui` to the Search Path to use `TAudioOSPlayer` from
`FMXAudio.UI.Player`. It borrows the player, so free the wrapper first.

- **Windows 10/11** supports System Media Transport Controls (SMTC), media keys,
  Previous/Play/Pause/Next buttons in the taskbar thumbnail, metadata, artwork,
  and seeking. The demo registers the name “Night Audio Player” and a Fluent app icon.
- **Android** supports metadata and playback position, media button commands,
  audio focus, headphone disconnection, a foreground service, and a persistent
  MediaStyle notification with artwork.
- **Other platforms** use a no-op implementation.

`TAudioOSPlayer` handles commands on a background thread independently of FMX
timers. It automatically extracts embedded PNG/JPEG artwork from local file tags
and publishes it to the media session. Integration is enabled by default.
Set `Media.IntegrationEnabled` to `False` to disable it without stopping playback.
The demo accepts `-silent` to start with OS integration disabled.
OS integration notes (`Docs/OSIntegration.md`) cover the Android AAR and lifecycle.

## Licenses

The original module licenses still apply. PCMAudio uses MIT. The ported AAC,
WMA, and shared FFmpeg-derived algorithms use LGPL-2.1-or-later. Speex uses
BSD-3-Clause. Opus retains its CC0/BSD notices. MP3/minimp3 uses CC0.
Porting the algorithms to Pascal does not change their original licenses.
Audio samples have separate source terms. See the provenance records in
[Samples/Audio](Samples/Audio), including the [upstream index](Samples/Audio/upstream-index.json).
