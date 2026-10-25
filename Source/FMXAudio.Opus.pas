unit FMXAudio.Opus;

interface

uses
  System.SysUtils, System.Generics.Collections, FMXAudio.Types,
  FMXAudio.Opus.Packet, FMXAudio.Opus.Core.Stream;

type
  TOpusDecoder = class(TInterfacedObject, IAudioDecoder)
  private
    FConfig: TOpusConfig;
    FStreams: TArray<TOpusStreamDecoder>;
    FOutput: TQueue<TAudioFrame>;
    FGain: Double;
    FStereoAmbisonics, FStereoOutput: Boolean;
    FMatrix: array[0..1, 0..7] of Double;
    procedure BuildStereoMatrix;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Configure(const Track: TTrackInfo);
    procedure Send(const Packet: TMediaPacket);
    function Receive(out Frame: TAudioFrame): Boolean;
    procedure Flush;
    procedure Reset;
    property StereoOutput: Boolean read FStereoOutput write FStereoOutput;
    property StereoAmbisonics: Boolean read FStereoAmbisonics write FStereoAmbisonics;
  end;

implementation

uses
  System.Math;

constructor TOpusDecoder.Create;
begin
  inherited;
  FOutput := TQueue<TAudioFrame>.Create
end;

destructor TOpusDecoder.Destroy;
begin
  for var Stream in FStreams do
    Stream.Free;
  FOutput.Free;
  inherited
end;

procedure TOpusDecoder.Configure(const Track: TTrackInfo);
begin
  if Track.Codec <> 'Opus' then
    raise EPlayerUnsupported.Create('Opus decoder requires an Opus track');
  FConfig := ParseOpusConfig(Track.CodecConfig);
  if (FConfig.MappingFamily = 1) and (FConfig.Channels > 8) then
    raise EPlayerFormat.Create('Invalid Opus Vorbis channel count');
  BuildStereoMatrix;
  FGain := Power(10, FConfig.GainQ8 / (256.0 * 20.0));
  Reset;
end;

procedure TOpusDecoder.BuildStereoMatrix;
var
  Norm, Sum: Double;

  procedure Route(Index: Integer; Left, Right: Double);
  begin
    FMatrix[0, Index] := Left;
    FMatrix[1, Index] := Right;
  end;

begin
  FillChar(FMatrix, SizeOf(FMatrix), 0);
  if (FConfig.Channels <= 2) or (FConfig.MappingFamily <> 1) then
    Exit;
  Route(0, 1, 0);
  if FConfig.Channels = 4 then
  begin
    Route(1, 0, 1);
    Route(2, Sqrt(0.5), 0);
    Route(3, 0, Sqrt(0.5));
  end
  else
  begin
    Route(1, Sqrt(0.5), Sqrt(0.5));
    Route(2, 0, 1);
    if FConfig.Channels >= 5 then
    begin
      Route(3, Sqrt(0.5), 0);
      Route(4, 0, Sqrt(0.5));
    end;
    case FConfig.Channels of
      6:
        Route(5, 0.5, 0.5);
      7:
        begin
          Route(5, 0.5, 0.5);
          Route(6, 0.5, 0.5);
        end;
      8:
        begin
          Route(5, Sqrt(0.5), 0);
          Route(6, 0, Sqrt(0.5));
          Route(7, 0.5, 0.5);
        end;
    end;
  end;
  Norm := 1;
  for var c := 0 to 1 do
  begin
    Sum := 0;
    for var Ch := 0 to FConfig.Channels - 1 do
      Sum := Sum + Abs(FMatrix[c, Ch]);
    Norm := Max(Norm, Sum);
  end;
  for var c := 0 to 1 do
    for var Ch := 0 to FConfig.Channels - 1 do
      FMatrix[c, Ch] := FMatrix[c, Ch] / Norm;
end;

procedure TOpusDecoder.Reset;
begin
  FOutput.Clear;
  for var Stream in FStreams do
    Stream.Free;
  FStreams := nil;
  SetLength(FStreams, FConfig.Streams);
  for var i := 0 to High(FStreams) do
    if i < FConfig.CoupledStreams then
      FStreams[i] := TOpusStreamDecoder.Create(2)
    else
      FStreams[i] := TOpusStreamDecoder.Create(1);
end;

procedure TOpusDecoder.Send(const Packet: TMediaPacket);
var
  PCM, Decoded: TAudioBuffer;
  Frame: TAudioFrame;
  N, i, c, V, s, At, Next, Channel, Frames: Integer;
  Value, W, Y, Scale: Double;
  Render, Downmix: Boolean;
  Data: TBytes;

  function ChannelValue(Index, SampleIndex: Integer): Double;
  var
    Ch: Integer;
  begin
    Result := 0;
    if FConfig.MappingFamily = 3 then
    begin
      for Ch := 0 to High(Decoded) do
        Result := Result + Decoded[Ch][SampleIndex] * FConfig.Demixing[Ch * FConfig.Channels + Index];
      Result := Result / 32768.0;
    end
    else
    begin
      Ch := FConfig.Mapping[Index];
      if Ch <> 255 then
        Result := Decoded[Ch][SampleIndex];
    end;
  end;

begin
  if Length(FStreams) = 0 then
    raise EPlayerError.Create('Opus decoder is not configured');
  At := 0;
  Channel := 0;
  N := 0;
  SetLength(Decoded, FConfig.Streams + FConfig.CoupledStreams);
  for s := 0 to High(FStreams) do
  begin
    Data := ExtractOpusSubpacket(Packet.Data, At, s < High(FStreams), Next);
    At := Next;
    Frames := FStreams[s].DecodePacket(@Data[0], Length(Data), PCM);
    if Frames < 0 then
      raise EPlayerFormat.CreateFmt('Opus packet decoding failed (%d)', [Frames]);
    if s = 0 then
      N := Frames
    else if N <> Frames then
      raise EPlayerFormat.Create('Opus multistream duration mismatch');
    for c := 0 to High(PCM) do
    begin
      Decoded[Channel] := PCM[c];
      Inc(Channel)
    end;
  end;
  Render := FStereoAmbisonics and (FConfig.MappingFamily in [2, 3]) and (FConfig.Channels > 1);
  Downmix := FStereoOutput and (FConfig.Channels > 2);
  Frame := Default(TAudioFrame);
  Frame.SampleRate := 48000;
  Frame.Channels := FConfig.Channels;
  if Render or Downmix then
    Frame.Channels := 2;
  Frame.Frames := N;
  Frame.SamplePosition := RescaleTime(Packet.SourcePTS, Packet.SourceTimeScale, 48000);
  Frame.PTS := RescaleTime(Frame.SamplePosition, 48000, PLAYER_TIME_BASE);
  SetLength(Frame.Samples, N * Frame.Channels);
  for i := 0 to N - 1 do
    for c := 0 to Frame.Channels - 1 do
    begin
      if Render then
      begin
        W := ChannelValue(0, i);
        Y := 0;
        if FConfig.AmbisonicChannels > 1 then
          Y := ChannelValue(1, i);
        Scale := 0.5;
        if FConfig.Channels > FConfig.AmbisonicChannels then
          Scale := 0.25;
        if c = 0 then
          Value := Scale * (W + Y)
        else
          Value := Scale * (W - Y);
        if FConfig.Channels > FConfig.AmbisonicChannels then
          Value := Value + 0.5 * ChannelValue(FConfig.AmbisonicChannels + c, i);
      end
      else if Downmix and (FConfig.MappingFamily = 1) then
      begin
        Value := 0;
        for var Ch := 0 to FConfig.Channels - 1 do
          Value := Value + ChannelValue(Ch, i) * FMatrix[c, Ch];
      end
      else
        Value := ChannelValue(c, i);
      Value := Value * FGain * 32768.0;
      if IsNan(Value) or IsInfinite(Value) then
        raise EPlayerFormat.Create('Invalid Opus PCM sample');
      if Value <= -32768 then
        V := -32768
      else if Value >= 32767 then
        V := 32767
      else
        V := Round(Value);
      Frame.Samples[i * Frame.Channels + c] := V;
    end;
  FOutput.Enqueue(Frame);
end;

function TOpusDecoder.Receive(out Frame: TAudioFrame): Boolean;
begin
  Result := FOutput.Count > 0;
  if Result then
    Frame := FOutput.Dequeue
  else
    Frame := Default(TAudioFrame);
end;

procedure TOpusDecoder.Flush;
begin
end;

end.

