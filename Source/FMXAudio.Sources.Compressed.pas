unit FMXAudio.Sources.Compressed;

// Planar decoder adapters. Compressed input stays on the audio worker; the
// engine receives bounded PCM16 packets independent of codec block sizes.

interface

uses
  System.SysUtils,
  System.Classes,
  FMXAudio.Types,
  FMXAudio.Sources,
  FMXAudio.Codec.AudioTypes,
  FMXAudio.Codec.FLACStreamDecoder,
  FMXAudio.Codec.VorbisDecoder,
  FMXAudio.Codec.OggPageReader;

type
  TPlanarAudioSource = class abstract(TInterfacedObject, IAudioSource, IAudioSourceCancellation)
  protected
    FStream: TStream;
    FRate, FChannels: Integer;
    FTotal, FDecodedPosition, FBlockStart, FTarget: Int64;
    FBuffer: TAudioBuffer;
    FOffset: Integer;
    FCancel: TAudioCancelCheck;
    FLossless, FStreaming: Boolean;
    procedure CheckCancelled;
    function DecodeBlock(out Buffer: TAudioBuffer): Boolean; virtual; abstract;
    procedure ResetDecoder(Target: Int64); virtual; abstract;
  public
    function ReadFrame(out Frame: TAudioFrame): Boolean;
    procedure Seek(Time: Int64);
    function GetDuration: Int64;
    procedure SetCancellation(const Check: TAudioCancelCheck);
  end;

  TFLACAudioSource = class(TPlanarAudioSource)
  private
    FDecoder: TFLACStreamDecoder;
    function GetChannelMask: Int64;
  protected
    function DecodeBlock(out Buffer: TAudioBuffer): Boolean; override;
    procedure ResetDecoder(Target: Int64); override;
  public
    constructor Create(
        Stream: TStream;
        AllowMultichannel: Boolean = False;
        TotalHint: Int64 = -1;
        Streaming: Boolean = False
    );
    destructor Destroy; override;
    property ChannelMask: Int64 read GetChannelMask;
  end;

  TVorbisAudioSource = class(TPlanarAudioSource)
  private
    FDecoder: TVorbisDecoder;
    FReader: TOggPageReader;
    FOrigin: Int64;
    procedure ScanTimeline;
    procedure ScanPages;
    procedure ReadHeaders(Configure: Boolean);
  protected
    function DecodeBlock(out Buffer: TAudioBuffer): Boolean; override;
    procedure ResetDecoder(Target: Int64); override;
  public
    constructor Create(
        Stream: TStream;
        AllowMultichannel: Boolean = False;
        TotalHint: Int64 = -1;
        Streaming: Boolean = False
    );
    destructor Destroy; override;
  end;

implementation

uses
  System.Math,
  FMXAudio.Codec.OggTypes,
  FMXAudio.Codec.VorbisTypes,
  FMXAudio.Codec.AudioBitReader,
  FMXAudio.Sources.Convert;

function TFLACAudioSource.GetChannelMask: Int64;
begin
  Result := -1;
  if FDecoder.HasChannelMask then
    Result := FDecoder.ChannelMask;
end;

procedure TPlanarAudioSource.CheckCancelled;
begin
  if Assigned(FCancel) and FCancel() then
    raise EAudioReadCancelled.Create('Audio read cancelled');
end;

procedure TPlanarAudioSource.SetCancellation(const Check: TAudioCancelCheck);
begin
  FCancel := Check
end;

function TPlanarAudioSource.GetDuration: Int64;
begin
  Result := RescaleTime(FTotal, FRate, PLAYER_TIME_BASE)
end;

procedure TPlanarAudioSource.Seek(Time: Int64);
var
  Target: Int64;
begin
  Target := RescaleTime(EnsureRange(Time, Int64(0), GetDuration), PLAYER_TIME_BASE, FRate);
  if Time >= GetDuration then
    Target := FTotal;
  // Reset first: cancellation must never leave half-applied buffered PCM.
  ResetDecoder(Target);
  FBuffer := nil;
  FOffset := 0;
  FTarget := Target;
end;

function TPlanarAudioSource.ReadFrame(out Frame: TAudioFrame): Boolean;
var
  Count, Skip, i, Ch, Value: Integer;
  Sample: Double;
begin
  Frame := Default(TAudioFrame);
  Result := False;
  if FTarget >= FTotal then
    Exit;
  while True do
  begin
    CheckCancelled;
    if (Length(FBuffer) = 0) or (FOffset >= Length(FBuffer[0])) then
    begin
      FBuffer := nil;
      FOffset := 0;
      if not DecodeBlock(FBuffer) then
      begin
        if FStreaming then
          FTotal := FDecodedPosition
        else if FDecodedPosition < FTotal then
          raise EPlayerFormat.Create('Truncated compressed audio');
        Exit;
      end;
      if (Length(FBuffer) <> FChannels) then
        raise EPlayerFormat.Create('Invalid decoder channel count');
      Count := Length(FBuffer[0]);
      for Ch := 1 to FChannels - 1 do
        if Length(FBuffer[Ch]) <> Count then
          raise EPlayerFormat.Create('Invalid planar PCM');
      FBlockStart := FDecodedPosition;
      Inc(FDecodedPosition, Count);
      if FBlockStart >= FTotal then
        Exit;
    end;
    Skip := Min(Int64(Length(FBuffer[0]) - FOffset), Max(Int64(0), FTarget - (FBlockStart + FOffset)));
    Inc(FOffset, Skip);
    if FOffset >= Length(FBuffer[0]) then
      Continue;
    Count := Min(Int64(Min(1024, Length(FBuffer[0]) - FOffset)), FTotal - (FBlockStart + FOffset));
    if Count <= 0 then
      Exit;
    Frame.SampleRate := FRate;
    Frame.Channels := FChannels;
    Frame.SamplePosition := FBlockStart + FOffset;
    Frame.PTS := RescaleTime(Frame.SamplePosition, FRate, PLAYER_TIME_BASE);
    Frame.Frames := Count;
    SetLength(Frame.Samples, Count * FChannels);
    for i := 0 to Count - 1 do
      for Ch := 0 to FChannels - 1 do
      begin
        Sample := FBuffer[Ch][FOffset + i] * 32768.0;
        if IsNan(Sample) or IsInfinite(Sample) then
          raise EPlayerFormat.Create('Invalid decoded PCM');
        Sample := EnsureRange(Sample, -32768.0, 32767.0);
        if FLossless then
          Value := Floor(Sample)
        else
          Value := Round(Sample);
        Frame.Samples[i * FChannels + Ch] := Value;
      end;
    Inc(FOffset, Count);
    FTarget := Frame.SamplePosition + Count;
    Exit(True);
  end;
end;

constructor TFLACAudioSource.Create(Stream: TStream; AllowMultichannel: Boolean; TotalHint: Int64; Streaming: Boolean);
var
  Buffer: TAudioBuffer;
begin
  inherited Create;
  FStream := Stream;
  FLossless := True;
  FStreaming := Streaming;
  FDecoder := TFLACStreamDecoder.Create;
  if not FDecoder.Open(Stream, False) then
    raise EPlayerFormat.Create('Invalid FLAC metadata');
  FRate := FDecoder.StreamInfo.SampleRate;
  FChannels := FDecoder.StreamInfo.Channels;
  if (FRate <= 0) or (FRate > 1048575) then
    raise EPlayerFormat.Create('Invalid FLAC sample rate');
  if (FChannels > 2) and not AllowMultichannel then
    raise EPlayerUnsupported.Create('FLAC output supports mono/stereo');
  if not (FDecoder.StreamInfo.BitsPerSample in [4..32]) then
    raise EPlayerUnsupported.Create('FLAC supports 4..32 bits per sample');
  FTotal := FDecoder.StreamInfo.TotalSamples;
  if (FTotal = 0) and (TotalHint >= 0) then
    FTotal := TotalHint;
  if FTotal = 0 then
  begin
    while DecodeBlock(Buffer) do
      Inc(FTotal, Length(Buffer[0]));
  end;
  if not Streaming then
    Seek(0);
end;

destructor TFLACAudioSource.Destroy;
begin
  FDecoder.Free;
  inherited
end;

function TFLACAudioSource.DecodeBlock(out Buffer: TAudioBuffer): Boolean;
var
  Status: TAudioDecodeResult;
begin
  CheckCancelled;
  Status := FDecoder.Decode(Buffer);
  Result := Status = AdrOK;
  if not Result and (Status <> AdrEndOfStream) then
    raise EPlayerFormat.Create('Corrupt FLAC frame');
end;

procedure TFLACAudioSource.ResetDecoder(Target: Int64);
begin
  if not FDecoder.SeekToSample(Target) then
    raise EPlayerFormat.Create('Cannot seek FLAC stream');
  FDecodedPosition := FDecoder.SamplesDecoded;
end;

constructor TVorbisAudioSource.Create(
    Stream: TStream;
    AllowMultichannel: Boolean;
    TotalHint: Int64;
    Streaming: Boolean
);
begin
  inherited Create;
  FStream := Stream;
  FStreaming := Streaming;
  if Streaming then
    FTotal := Int64(1) shl 50
  else
  begin
    ScanPages;
    FStream.Position := 0
  end;
  FDecoder := TVorbisDecoder.Create;
  FReader := TOggPageReader.Create(Stream);
  ReadHeaders(True);
  FRate := FDecoder.SampleRate;
  FChannels := FDecoder.Channels;
  if (FRate <= 0) or (FRate > 655350) then
    raise EPlayerFormat.Create('Invalid Vorbis sample rate');
  if (FChannels > 2) and not AllowMultichannel then
    raise EPlayerUnsupported.Create('Vorbis output supports mono/stereo');
  if not Streaming then
  begin
    ScanTimeline;
    ResetDecoder(0)
  end;
end;

destructor TVorbisAudioSource.Destroy;
begin
  FReader.Free;
  FDecoder.Free;
  inherited
end;

procedure TVorbisAudioSource.ScanTimeline;
var
  Packet: TOggPacket;
  Status: TOggReadResult;
  Bits: TAudioBitReader;
  Raw, Offset: Int64;
  Mode, N, N0, Left, Right, Previous, Next: Integer;
  Setup: TVorbisSetup;
  First, Anchored, LongBlock: Boolean;
begin
  Setup := FDecoder.VSetup;
  First := True;
  Anchored := False;
  Raw := 0;
  Offset := 0;
  N0 := Setup.Ident.BlockSize0;
  repeat
    Status := FReader.ReadPacket(Packet);
    if Status = OrrEndOfStream then
      Break;
    if (Status <> OrrPacket) or (Packet.Length = 0) then
      raise EPlayerFormat.Create('Invalid Vorbis audio packet');
    BrInit(Bits, @Packet.Data[0], Packet.Length, BoLSBFirst);
    if BrRead(Bits, 1) <> 0 then
      raise EPlayerFormat.Create('Unexpected Vorbis header in audio');
    Mode := BrRead(Bits, VorbisILog(Setup.ModeCount - 1));
    if Mode >= Setup.ModeCount then
      raise EPlayerFormat.Create('Invalid Vorbis mode');
    LongBlock := Setup.Modes[Mode].BlockFlag;
    N := N0;
    Previous := 0;
    Next := 0;
    if LongBlock then
    begin
      N := Setup.Ident.BlockSize1;
      Previous := BrRead(Bits, 1);
      Next := BrRead(Bits, 1)
    end;
    Left := 0;
    if LongBlock and (Previous = 0) then
      Left := (N - N0) div 4;
    Right := N div 2;
    if LongBlock and (Next = 0) then
      Right := (N * 3 - N0) div 4;
    if not First then
      Inc(Raw, Right - Left);
    First := False;
    if not Anchored and (Raw > 0) and (Packet.GranulePos >= 0) and not Packet.IsEOS then
    begin
      Offset := Packet.GranulePos - Raw;
      Anchored := True
    end;
  until False;
  if not Anchored then
    Offset := Max(Int64(0), FTotal - Raw);
  FOrigin := Min(Int64(0), Offset);
  Dec(FTotal, Max(Int64(0), Offset));
  if (FTotal < 0) or (Raw + FOrigin < FTotal) then
    raise EPlayerFormat.Create('Invalid Vorbis granule timeline');
end;

procedure TVorbisAudioSource.ScanPages;
var
  Reader: TOggPageReader;
  Page: TOggPage;
  Serial, Sequence: Cardinal;
  First, Ended, Continued: Boolean;
  i: Integer;
begin
  FStream.Position := 0;
  Reader := TOggPageReader.Create(FStream);
  try
    First := True;
    Ended := False;
    Continued := False;
    Sequence := 0;
    Serial := 0;
    while FStream.Position < FStream.Size do
    begin
      if Reader.ReadPage(Page) <> OrrPage then
        raise EPlayerFormat.Create('Invalid Ogg page/CRC');
      if Ended then
        raise EPlayerUnsupported.Create('Chained Ogg streams are not supported');
      if First then
      begin
        if not Page.IsBOS or Page.IsContinued then
          raise EPlayerFormat.Create('Missing Ogg BOS');
        Serial := Page.Header.SerialNumber;
        Sequence := Page.Header.SequenceNumber;
        First := False;
      end
      else if Page.IsBOS or (Page.Header.SerialNumber <> Serial) then
        raise EPlayerUnsupported.Create('Multiplexed Ogg streams are not supported');
      if (Page.Header.SequenceNumber <> Sequence) or (Page.IsContinued <> Continued) then
        raise EPlayerFormat.Create('Discontinuous Ogg pages');
      Sequence := Cardinal((UInt64(Sequence) + 1) and $FFFFFFFF);
      for i := 0 to Page.Header.SegmentCount - 1 do
        Continued := Page.Header.SegmentTable[i] = 255;
      Ended := Page.IsEOS;
      if Ended then
      begin
        if Continued or (Page.Header.GranulePosition < 0) then
          raise EPlayerFormat.Create('Invalid Ogg EOS');
        FTotal := Page.Header.GranulePosition;
      end;
    end;
    if First or not Ended then
      raise EPlayerFormat.Create('Truncated Ogg stream');
  finally
    Reader.Free
  end;
end;

procedure TVorbisAudioSource.ReadHeaders(Configure: Boolean);
var
  i, Samples: Integer;
  Packet: TOggPacket;
  Buffer: TAudioBuffer;
begin
  for i := 0 to 2 do
  begin
    if (FReader.ReadPacket(Packet) <> OrrPacket) or (Packet.Length = 0) then
      raise EPlayerFormat.Create('Missing Vorbis header');
    if Configure and (FDecoder.DecodePacket(@Packet.Data[0], Packet.Length, Buffer, Samples) <> VdrHeader) then
      raise EPlayerFormat.Create('Invalid/unsupported Vorbis setup');
  end;
end;

procedure TVorbisAudioSource.ResetDecoder(Target: Int64);
begin
  FreeAndNil(FReader);
  FStream.Position := 0;
  FReader := TOggPageReader.Create(FStream);
  FDecoder.Reset;
  ReadHeaders(False);
  FDecodedPosition := FOrigin;
end;

function TVorbisAudioSource.DecodeBlock(out Buffer: TAudioBuffer): Boolean;
var
  Packet: TOggPacket;
  Status: TOggReadResult;
  Samples: Integer;
begin
  repeat
    CheckCancelled;
    Status := FReader.ReadPacket(Packet);
    if Status = OrrEndOfStream then
      Exit(False);
    if (Status <> OrrPacket) or (Packet.Length = 0) then
      raise EPlayerFormat.Create('Invalid Ogg packet');
    if FDecoder.DecodePacket(@Packet.Data[0], Packet.Length, Buffer, Samples) <> VdrOK then
      raise EPlayerFormat.Create('Corrupt/unsupported Vorbis audio packet');
    if FStreaming and Packet.IsEOS then
      FTotal := Min(FDecodedPosition + Samples, Max(Int64(0), Packet.GranulePos));
  until Samples > 0;
  Result := True;
end;

initialization
  TAudioSourceRegistry.RegisterFormat(
      'FLAC',
      function(const Header: TBytes): Boolean
      begin
        Result :=
            (Length(Header) >= 4)
                and (Header[0] = $66)
                and (Header[1] = $4C)
                and (Header[2] = $61)
                and (Header[3] = $43)
      end,
      function(Stream: TStream): IAudioSource
      var
        Raw: TFLACAudioSource;
      begin
        Raw := TFLACAudioSource.Create(Stream, True);
        Result := Raw;
        if (Raw.FChannels > 2) or (Raw.ChannelMask >= 0) then
          Result :=
              TConvertedAudioSource.Create(
                  Result,
                  Raw.FRate,
                  Raw.FChannels,
                  Raw.FTotal,
                  Raw.FRate,
                  Min(2, Raw.FChannels),
                  Raw.FTotal,
                  TAudioChannelOrder.Wave,
                  Raw.ChannelMask
              );
      end
  );

end.
