unit FMXAudio.Sources.OggSpeex;

interface

uses
  System.SysUtils,
  System.Classes,
  FMXAudio.Types,
  FMXAudio.Sources,
  FMXAudio.Codec.OggPageReader,
  FMXAudio.Speex,
  FMXAudio.Bitstream;

type
  TOggSpeexAudioSource = class(TInterfacedObject, IAudioSource, IAudioSourceCancellation)
  private
    FStream: TStream;
    FStreaming: Boolean;
    FReader: TOggPageReader;
    FDecoder: TSpeexDecoder;
    FRate, FChannels, FMode, FFramesPerPacket, FFrameInPacket: Integer;
    FTotal, FCursor, FTarget: Int64;
    FBits: TBitReader;
    FCancel: TAudioCancelCheck;
    procedure Headers;
  public
    constructor Create(Stream: TStream; LastGranule: Int64);
    destructor Destroy; override;
    function ReadFrame(out Frame: TAudioFrame): Boolean;
    procedure Seek(Time: Int64);
    function GetDuration: Int64;
    procedure SetCancellation(const Check: TAudioCancelCheck);
  end;

implementation

uses
  System.Math,
  FMXAudio.Codec.OggTypes;

function LE(const Data: TBytes; Offset: Integer): Integer;
begin
  if (Offset < 0) or (Offset > Length(Data) - 4) then
    raise EPlayerFormat.Create('Truncated Speex header');
  Result :=
      Integer(
          Cardinal(Data[Offset])
              or (Cardinal(Data[Offset + 1]) shl 8)
              or (Cardinal(Data[Offset + 2]) shl 16)
              or (Cardinal(Data[Offset + 3]) shl 24)
      );
end;

constructor TOggSpeexAudioSource.Create(Stream: TStream; LastGranule: Int64);
begin
  inherited Create;
  FStream := Stream;
  FStreaming := LastGranule < 0;
  FTotal := LastGranule;
  if FStreaming then
    FTotal := Int64(1) shl 50;
  if FTotal < 0 then
    raise EPlayerFormat.Create('Speex duration is missing');
  FReader := TOggPageReader.Create(Stream);
  Headers;
end;

destructor TOggSpeexAudioSource.Destroy;
begin
  FDecoder.Free;
  FReader.Free;
  inherited
end;

procedure TOggSpeexAudioSource.Headers;
var
  Packet: TOggPacket;
  i, Extra: Integer;
const
  MAGIC: AnsiString = 'Speex   ';
begin
  if (FReader.ReadPacket(Packet) <> OrrPacket) or (Packet.Length < 80) then
    raise EPlayerFormat.Create('Missing Speex header');
  for i := 1 to 8 do
    if Packet.Data[i - 1] <> Ord(MAGIC[i]) then
      raise EPlayerFormat.Create('Invalid Speex signature');
  if (LE(Packet.Data, 28) <> 1) or (LE(Packet.Data, 32) < 80) or (LE(Packet.Data, 32) > Packet.Length) then
    raise EPlayerUnsupported.Create('Unsupported Speex header version');
  FMode := LE(Packet.Data, 40);
  FRate := LE(Packet.Data, 36);
  FChannels := LE(Packet.Data, 48);
  if not (FMode in [0..2]) or not (FChannels in [1, 2]) or (FRate <= 0) or (FRate > 655350) then
    raise EPlayerFormat.Create('Invalid Speex configuration');
  if LE(Packet.Data, 44) <> 4 then
    raise EPlayerUnsupported.Create('Unsupported Speex bitstream version');
  if LE(Packet.Data, 56) <> (160 shl FMode) then
    raise EPlayerFormat.Create('Invalid Speex frame size');
  FFramesPerPacket := LE(Packet.Data, 64);
  if FFramesPerPacket = 0 then
    FFramesPerPacket := 1;
  Extra := LE(Packet.Data, 68);
  if (FFramesPerPacket < 1) or (FFramesPerPacket > 1000) or (Extra < 0) or (Extra > 1000000) then
    raise EPlayerFormat.Create('Invalid Speex packet configuration');
  for i := 0 to Extra do
    if FReader.ReadPacket(Packet) <> OrrPacket then
      raise EPlayerFormat.Create('Missing Speex comments/header');
  FreeAndNil(FDecoder);
  FDecoder := TSpeexDecoder.Create(FMode);
  FFrameInPacket := FFramesPerPacket;
end;

function TOggSpeexAudioSource.GetDuration: Int64;
begin
  Result := RescaleTime(FTotal, FRate, PLAYER_TIME_BASE)
end;

procedure TOggSpeexAudioSource.SetCancellation(const Check: TAudioCancelCheck);
begin
  FCancel := Check
end;

procedure TOggSpeexAudioSource.Seek(Time: Int64);
begin
  FTarget := RescaleTime(EnsureRange(Time, Int64(0), GetDuration), PLAYER_TIME_BASE, FRate);
  if Time >= GetDuration then
    FTarget := FTotal;
  FreeAndNil(FReader);
  FStream.Position := 0;
  FReader := TOggPageReader.Create(FStream);
  Headers;
  FCursor := 0;
end;

function TOggSpeexAudioSource.ReadFrame(out Frame: TAudioFrame): Boolean;
var
  Packet: TOggPacket;
  Status: TOggReadResult;
  PCM: TSpeexSamples;
  First, Last, i, Count: Integer;
begin
  Frame := Default(TAudioFrame);
  if (FTarget >= FTotal) or (FCursor >= FTotal) then
    Exit(False);
  repeat
    if FCursor >= FTotal then
      Exit(False);
    if Assigned(FCancel) and FCancel() then
      raise EAudioReadCancelled.Create('Speex read cancelled');
    if FFrameInPacket = FFramesPerPacket then
    begin
      Status := FReader.ReadPacket(Packet);
      if Status = OrrEndOfStream then
      begin
        if FCursor < FTotal then
          raise EPlayerFormat.Create('Truncated Speex audio');
        Exit(False)
      end;
      if Status <> OrrPacket then
        raise EPlayerFormat.Create('Invalid Ogg Speex packet');
      if FStreaming and Packet.IsEOS then
        FTotal := Packet.GranulePos;
      FBits.Init(Packet.Data);
      FFrameInPacket := 0;
    end;
    if not FDecoder.Decode(FBits, PCM) then
      raise EPlayerFormat.Create('Missing Speex frame');
    Inc(FFrameInPacket);
    Count := Length(PCM);
    if FChannels = 2 then
      FDecoder.Stereo(PCM);
    First := EnsureRange(FTarget - FCursor, Int64(0), Int64(Count));
    Last := EnsureRange(FTotal - FCursor, Int64(0), Int64(Count));
    Inc(FCursor, Count);
    if Last <= First then
      Continue;
    Frame.SampleRate := FRate;
    Frame.Channels := FChannels;
    Frame.Frames := Last - First;
    Frame.SamplePosition := FCursor - Count + First;
    Frame.PTS := RescaleTime(Frame.SamplePosition, FRate, PLAYER_TIME_BASE);
    SetLength(Frame.Samples, Frame.Frames * FChannels);
    for i := 0 to High(Frame.Samples) do
    begin
      if IsNan(PCM[First * FChannels + i]) or IsInfinite(PCM[First * FChannels + i]) then
        raise EPlayerFormat.Create('Invalid Speex synthesis');
      Frame.Samples[i] := Round(EnsureRange(PCM[First * FChannels + i], -32768.0, 32767.0));
    end;
    Exit(True);
  until False;
end;

end.
