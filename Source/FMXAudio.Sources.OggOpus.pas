unit FMXAudio.Sources.OggOpus;

interface

uses
  System.SysUtils,
  System.Classes,
  FMXAudio.Types,
  FMXAudio.Sources,
  FMXAudio.Codec.OggPageReader;

type
  TOggOpusAudioSource = class(TInterfacedObject, IAudioSource, IAudioSourceCancellation)
  private
    FStream: TStream;
    FStreaming: Boolean;
    FReader: TOggPageReader;
    FDecoder: IAudioDecoder;
    FTotal, FTarget, FRawCursor: Int64;
    FPreSkip, FStreams, FMappingFamily: Integer;
    FCancel: TAudioCancelCheck;
    procedure ScanTimeline(LastGranule: Int64);
    procedure Headers(Configure: Boolean);
  public
    constructor Create(Stream: TStream; LastGranule: Int64);
    destructor Destroy; override;
    function ReadFrame(out Frame: TAudioFrame): Boolean;
    procedure Seek(Time: Int64);
    function GetDuration: Int64;
    property MappingFamily: Integer read FMappingFamily;
    procedure SetCancellation(const Check: TAudioCancelCheck);
  end;

implementation

uses
  System.Math,
  FMXAudio.Opus,
  FMXAudio.Opus.Packet,
  FMXAudio.Codec.OggTypes;

function Signature(const Data: TBytes; const Value: AnsiString): Boolean;
var
  i: Integer;
begin
  Result := Length(Data) >= Length(Value);
  if Result then
    for i := 1 to Length(Value) do
      if Data[i - 1] <> Ord(Value[i]) then
        Exit(False);
end;

constructor TOggOpusAudioSource.Create(Stream: TStream; LastGranule: Int64);
var
  Decoder: TOpusDecoder;
begin
  inherited Create;
  FStream := Stream;
  FReader := TOggPageReader.Create(Stream);
  Decoder := TOpusDecoder.Create;
  Decoder.StereoAmbisonics := True;
  FDecoder := Decoder;
  Headers(True);
  FStreaming := LastGranule < 0;
  if FStreaming then
  begin
    FTotal := Int64(1) shl 50;
    Exit
  end;
  if LastGranule < FPreSkip then
    raise EPlayerFormat.Create('Invalid Opus final granule');
  ScanTimeline(LastGranule);
end;

destructor TOggOpusAudioSource.Destroy;
begin
  FDecoder := nil;
  FReader.Free;
  inherited
end;

procedure TOggOpusAudioSource.Headers(Configure: Boolean);
var
  P: TOggPacket;
  Track: TTrackInfo;
  H: TBytes;
  i, N: Integer;
begin
  if (FReader.ReadPacket(P) <> OrrPacket) or not Signature(P.Data, 'OpusHead') or (P.Length < 19) then
    raise EPlayerFormat.Create('Missing OpusHead');
  H := P.Data;
  FMappingFamily := H[18];
  if H[8] > 15 then
    raise EPlayerUnsupported.Create('Unsupported Ogg Opus header version');
  FPreSkip := H[10] or (H[11] shl 8);
  FStreams := 1;
  if H[18] <> 0 then
  begin
    if Length(H) < 21 then
      raise EPlayerFormat.Create('Truncated Opus stream mapping');
    FStreams := H[19]
  end;
  if Configure then
  begin
    Track := Default(TTrackInfo);
    Track.Codec := 'Opus';
    Track.Kind := TTrackKind.Audio;
    N := 11;
    if H[18] <> 0 then
    begin
      N := Length(H) - 8; // Family 3 carries a matrix instead of one-byte channel indices.
    end
    else if Length(H) <> 19 then
      raise EPlayerFormat.Create('Invalid OpusHead size');
    SetLength(Track.CodecConfig, N);
    Track.CodecConfig[0] := 0;
    Track.CodecConfig[1] := H[9];
    Track.CodecConfig[2] := H[11];
    Track.CodecConfig[3] := H[10];
    for i := 0 to 3 do
      Track.CodecConfig[4 + i] := H[15 - i];
    Track.CodecConfig[8] := H[17];
    Track.CodecConfig[9] := H[16];
    Track.CodecConfig[10] := H[18];
    if N > 11 then
      Move(H[19], Track.CodecConfig[11], N - 11);
    FDecoder.Configure(Track);
  end;
  if (FReader.ReadPacket(P) <> OrrPacket) or not Signature(P.Data, 'OpusTags') then
    raise EPlayerFormat.Create('Missing OpusTags');
end;

procedure TOggOpusAudioSource.ScanTimeline(LastGranule: Int64);
var
  P: TOggPacket;
  Status: TOggReadResult;
  Data: TBytes;
  Next: Integer;
  Raw, Offset: Int64;
  Anchored: Boolean;
  Info: TOpusPacket;
begin
  Raw := 0;
  Offset := 0;
  Anchored := False;
  repeat
    Status := FReader.ReadPacket(P);
    if Status = OrrEndOfStream then
      Break;
    if Status <> OrrPacket then
      raise EPlayerFormat.Create('Invalid Ogg Opus packet');
    Data := ExtractOpusSubpacket(P.Data, 0, FStreams > 1, Next);
    Info := ParseOpusPacket(Data);
    Inc(Raw, Info.TotalSamples);
    if not Anchored and (P.GranulePos >= 0) and not P.IsEOS then
    begin
      Offset := Max(Int64(0), P.GranulePos - Raw);
      Anchored := True
    end;
  until False;
  if not Anchored then
    Offset := Max(Int64(0), LastGranule - Raw);
  FTotal := LastGranule - Offset - FPreSkip;
  if (FTotal < 0) or (Raw < FTotal + FPreSkip) then
    raise EPlayerFormat.Create('Invalid Opus granule timeline');
  FreeAndNil(FReader);
  FStream.Position := 0;
  FReader := TOggPageReader.Create(FStream);
  Headers(False);
end;

procedure TOggOpusAudioSource.Seek(Time: Int64);
begin
  FTarget := RescaleTime(EnsureRange(Time, Int64(0), GetDuration), PLAYER_TIME_BASE, 48000);
  if Time >= GetDuration then
    FTarget := FTotal;
  FreeAndNil(FReader);
  FStream.Position := 0;
  FReader := TOggPageReader.Create(FStream);
  Headers(False);
  FDecoder.Reset;
  FRawCursor := 0;
end;

function TOggOpusAudioSource.GetDuration: Int64;
begin
  Result := RescaleTime(FTotal, 48000, PLAYER_TIME_BASE)
end;

procedure TOggOpusAudioSource.SetCancellation(const Check: TAudioCancelCheck);
begin
  FCancel := Check
end;

function TOggOpusAudioSource.ReadFrame(out Frame: TAudioFrame): Boolean;
var
  P: TOggPacket;
  Packet: TMediaPacket;
  R: TOggReadResult;
  First, Last: Integer;
begin
  Frame := Default(TAudioFrame);
  if FTarget >= FTotal then
    Exit(False);
  repeat
    if Assigned(FCancel) and FCancel() then
      raise EAudioReadCancelled.Create('Opus read cancelled');
    if FDecoder.Receive(Frame) then
    begin
      Inc(FRawCursor, Frame.Frames);
      Dec(Frame.SamplePosition, FPreSkip);
      First := EnsureRange(FTarget - Frame.SamplePosition, Int64(0), Int64(Frame.Frames));
      Last := EnsureRange(FTotal - Frame.SamplePosition, Int64(0), Int64(Frame.Frames));
      if Last <= First then
        Continue;
      Frame.Samples := Copy(Frame.Samples, First * Frame.Channels, (Last - First) * Frame.Channels);
      Inc(Frame.SamplePosition, First);
      Frame.Frames := Last - First;
      Frame.PTS := RescaleTime(Frame.SamplePosition, 48000, PLAYER_TIME_BASE);
      Exit(True);
    end;
    R := FReader.ReadPacket(P);
    if R = OrrEndOfStream then
      Exit(False);
    if R <> OrrPacket then
      raise EPlayerFormat.Create('Invalid Ogg Opus packet');
    if FStreaming and P.IsEOS then
      FTotal := P.GranulePos - FPreSkip;
    Packet := Default(TMediaPacket);
    Packet.Data := P.Data;
    Packet.SourcePTS := FRawCursor;
    Packet.SourceTimeScale := 48000;
    Packet.PTS := RescaleTime(FRawCursor, 48000, PLAYER_TIME_BASE);
    FDecoder.Send(Packet);
  until False;
end;

end.
