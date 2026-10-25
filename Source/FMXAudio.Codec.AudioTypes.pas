unit FMXAudio.Codec.AudioTypes;

{
  FMXAudio.Codec.AudioTypes.pas - Shared types for the delphi-libraries audio codec stack

  This unit defines the canonical types used by all audio libraries in this
  repository: wav-codec, flac-codec, ogg-container, vorbis-decoder,
  opus-decoder, mp3-encoder, and audio-codec.

  License: CC0 1.0 Universal (Public Domain)
  https://creativecommons.org/publicdomain/zero/1.0/
}

{$POINTERMATH ON}

interface

type
  TAudioFormat = (
    AfUnknown, // Not detected or unsupported
    AfWAV, // RIFF WAVE (PCM, IEEE float, extensible)
    AfMP3, // MPEG-1/2 Layer III
    AfFLAC, // Free Lossless Audio Codec
    AfVorbis, // Ogg Vorbis
    AfOpus // Opus (RFC 6716)
  );

type
  TAudioInfo = record
    Format: TAudioFormat;
    SampleRate: Cardinal; // Hz, e.g. 44100, 48000
    Channels: Byte; // 1 = mono, 2 = stereo, up to 8
    BitDepth: Byte; // Bits per sample in source file; 0 for lossy formats
    IsFloat: Boolean; // True if source is IEEE float PCM
    DurationMs: Int64; // Total duration in milliseconds; -1 if unknown
    Bitrate: Cardinal; // Encoded bitrate in kbps; 0 if unknown/lossless
  end;

type
  TAudioBuffer = array of TArray<Single>;

type
  TAudioDecodeResult = (
    AdrOK, // One frame/block decoded successfully
    AdrEndOfStream, // No more data; stream finished cleanly
    AdrNeedMoreData, // Input buffer exhausted; feed more bytes and retry
    AdrCorrupted, // Sync or CRC error; caller may try to recover
    AdrError // Unrecoverable error (bad header, unsupported feature)
  );

  TAudioEncodeResult = (
    AerOK, // Samples accepted and encoded
    AerNeedFlush, // Internal buffer partially full; call Flush to drain
    AerError // Unrecoverable encoding error
  );

type
  TBitOrder = (
    BoMSBFirst, // Most-significant bit first  (FLAC, Ogg, Vorbis, Opus, MP3)
    BoLSBFirst // Least-significant bit first (used by some container fields)
  );

type
  TAudioBitReader = record
    Buf: PByte; // Pointer to start of input buffer
    Pos: Integer; // Current bit position (0 = first bit of Buf^)
    Limit: Integer; // Total number of valid bits in buffer
    BitOrder: TBitOrder;
  end;

// Create an empty buffer (channel arrays have zero length).
function AudioBufferCreate(Channels: Integer): TAudioBuffer; overload;

// Create a buffer with all channel arrays pre-allocated to Samples length.
function AudioBufferCreate(Channels: Integer; Samples: Integer): TAudioBuffer; overload;

// Helper: resize all channel arrays to SampleCount
procedure AudioBufferResize(var Buf: TAudioBuffer; SampleCount: Integer);

// Helper: total sample frames (assuming all channels have the same length)
function AudioBufferFrameCount(const Buf: TAudioBuffer): Integer;

implementation

function AudioBufferCreate(Channels: Integer): TAudioBuffer;
begin
  SetLength(Result, Channels);
end;

function AudioBufferCreate(Channels: Integer; Samples: Integer): TAudioBuffer;
var
  Ch: Integer;
begin
  SetLength(Result, Channels);
  for Ch := 0 to Channels - 1 do
    SetLength(Result[Ch], Samples);
end;

procedure AudioBufferResize(var Buf: TAudioBuffer; SampleCount: Integer);
var
  Ch: Integer;
begin
  for Ch := 0 to High(Buf) do
    SetLength(Buf[Ch], SampleCount);
end;

function AudioBufferFrameCount(const Buf: TAudioBuffer): Integer;
begin
  if Length(Buf) = 0 then
    Result := 0
  else
    Result := Length(Buf[0]);
end;

end.

