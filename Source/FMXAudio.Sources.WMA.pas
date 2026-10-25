unit FMXAudio.Sources.WMA;

interface

uses
  System.SysUtils, System.Classes, FMXAudio.Types, FMXAudio.Sources,
  FMXAudio.ASF;

type
  TWMAAudioSource = class(TInterfacedObject, IAudioSource, IAudioSourceCancellation)
  private
    FReader: TASFReader;
    FDecoder: IAudioDecoder;
    FCursor, FSubOffset, FBlockAlign, FRate, FChannels: Integer;
    FTotal, FTarget: Int64;
    FFlushed: Boolean;
    FPacket: TMediaPacket;
    FCancel: TAudioCancelCheck;
    function Feed: Boolean;
    procedure CountSamples;
  public
    constructor Create(Stream: TStream);
    destructor Destroy; override;
    function ReadFrame(out Frame: TAudioFrame): Boolean;
    procedure Seek(Time: Int64);
    function GetDuration: Int64;
    procedure SetCancellation(const Check: TAudioCancelCheck);
  end;

implementation

uses
  System.Math, FMXAudio.WMA.Standard, FMXAudio.WMA.Lossless, FMXAudio.WMA.Pro,
  FMXAudio.WMA.Voice, FMXAudio.Sources.Convert;

constructor TWMAAudioSource.Create(Stream: TStream);
var
  Track: TTrackInfo;
  Tag: Integer;
begin
  inherited Create;
  FReader := TASFReader.Create(Stream);
  Track := Default(TTrackInfo);
  Track.Kind := TTrackKind.Audio;
  Track.CodecConfig := FReader.WaveFormat;
  Tag := Track.CodecConfig[0] or (Track.CodecConfig[1] shl 8);
  if (Tag = $160) or (Tag = $161) then
    FDecoder := TWMAStandardDecoder.Create
  else if Tag = $0a then
    FDecoder := TWMAVoiceDecoder.Create
  else if Tag = $162 then
    FDecoder := TWMAProDecoder.Create
  else if Tag = $163 then
    FDecoder := TWMALosslessDecoder.Create
  else
    raise EPlayerUnsupported.CreateFmt('WMA variant $%.4x is not implemented yet', [Tag]);
  FChannels := Track.CodecConfig[2] or (Track.CodecConfig[3] shl 8);
  FBlockAlign := Track.CodecConfig[12] or (Track.CodecConfig[13] shl 8);
  FRate :=
    Track.CodecConfig[4]
    or (Track.CodecConfig[5] shl 8)
    or (Track.CodecConfig[6] shl 16)
    or (Track.CodecConfig[7] shl 24);
  FDecoder.Configure(Track);
  CountSamples;
  Seek(0);
end;

destructor TWMAAudioSource.Destroy;
begin
  FDecoder := nil;
  FReader.Free;
  inherited
end;

function TWMAAudioSource.GetDuration: Int64;
begin
  Result := RescaleTime(FTotal, FRate, PLAYER_TIME_BASE)
end;

procedure TWMAAudioSource.Seek(Time: Int64);
begin
  FTarget := RescaleTime(EnsureRange(Time, Int64(0), GetDuration), PLAYER_TIME_BASE, FRate);
  if Time >= GetDuration then
    FTarget := FTotal;
  FCursor := 0;
  FSubOffset := 0;
  FFlushed := False;
  FPacket := Default(TMediaPacket);
  FDecoder.Reset;
end;

procedure TWMAAudioSource.SetCancellation(const Check: TAudioCancelCheck);
begin
  FCancel := Check
end;

function TWMAAudioSource.Feed: Boolean;
var
  Packet: TMediaPacket;
begin
  if FCursor >= FReader.PacketCount then
  begin
    if FFlushed then
      Exit(False);
    FFlushed := True;
    FDecoder.Flush;
    Exit(True);
  end;
  if FSubOffset = 0 then
  begin
    FPacket := FReader.ReadPacket(FCursor);
    if Length(FPacket.Data) mod FBlockAlign <> 0 then
      raise EPlayerFormat.Create('Invalid WMA media object size');
  end;
  Packet := FPacket;
  Packet.Data := Copy(FPacket.Data, FSubOffset, FBlockAlign);
  FDecoder.Send(Packet);
  Inc(FSubOffset, FBlockAlign);
  if FSubOffset = Length(FPacket.Data) then
  begin
    Inc(FCursor);
    FSubOffset := 0
  end;
  Result := True;
end;

procedure TWMAAudioSource.CountSamples;
var
  Frame: TAudioFrame;
begin
  FTotal := 0;
  repeat
    while FDecoder.Receive(Frame) do
      if Frame.SamplePosition >= 0 then
        FTotal := Max(FTotal, Frame.SamplePosition + Frame.Frames);
  until not Feed;
end;

function TWMAAudioSource.ReadFrame(out Frame: TAudioFrame): Boolean;
var
  First: Integer;
begin
  Frame := Default(TAudioFrame);
  if FTarget >= FTotal then
    Exit(False);
  repeat
    if Assigned(FCancel) and FCancel() then
      raise EAudioReadCancelled.Create('WMA read cancelled');
    if FDecoder.Receive(Frame) then
    begin
      First := EnsureRange(FTarget - Frame.SamplePosition, Int64(0), Int64(Frame.Frames));
      if First = Frame.Frames then
        Continue;
      Frame.Samples := Copy(Frame.Samples, First * Frame.Channels, (Frame.Frames - First) * Frame.Channels);
      Inc(Frame.SamplePosition, First);
      Dec(Frame.Frames, First);
      Frame.PTS := RescaleTime(Frame.SamplePosition, Frame.SampleRate, PLAYER_TIME_BASE);
      Exit(True);
    end;
    if not Feed then
      Exit(False);
  until False;
end;

initialization
  TAudioSourceRegistry.RegisterFormat(
    'ASF/WMA',
    function(const Header: TBytes): Boolean
    const
      MAGIC: array[0..15] of Byte = ($30, $26, $B2, $75, $8E, $66, $CF, $11, $A6, $D9, $00, $AA, $00, $62, $CE, $6C);
    var
      i: Integer;
    begin
      Result := Length(Header) >= 16;
      if Result then
        for i := 0 to 15 do
          if Header[i] <> MAGIC[i] then
            Exit(False)
    end,
    function(Stream: TStream): IAudioSource
    var
      Raw: TWMAAudioSource;
      Source: IAudioSource;
    begin
      Raw := TWMAAudioSource.Create(Stream);
      Source := Raw;
      if Raw.FChannels <= 2 then
        Result := Source
      else
        Result :=
          TConvertedAudioSource.Create(
          Source,
          Raw.FRate,
          Raw.FChannels,
          Raw.FTotal,
          Raw.FRate,
          2,
          Raw.FTotal,
          TAudioChannelOrder.Wave
        );
    end);

end.

