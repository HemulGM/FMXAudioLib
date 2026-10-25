unit FMXAudio.Sources.Ogg;

interface

uses
  System.SysUtils, System.Classes, FMXAudio.Types, FMXAudio.Sources,
  FMXAudio.Ogg;

type
  TOggAudioSource = class(TInterfacedObject, IAudioSource, IAudioSourceCancellation)
  private
    type
      TLink = record
        Logical: TOggLogicalStream;
        Rate, Channels: Integer;
        InputFrames, OutputFrames, Start: Int64;
        ChannelMask: Int64;
      end;
  private
    FIndex: TOggAudioIndex;
    FLinks: TArray<TLink>;
    FCurrent: IAudioSource;
    FView: TStream;
    FLink, FRate, FChannels: Integer;
    FFrames, FTarget, FExpected: Int64;
    FCancel: TAudioCancelCheck;
    function CreateSingle(Logical: TOggLogicalStream; out View: TStream): IAudioSource;
    procedure CloseCurrent;
    procedure OpenCurrent;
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
  System.Math, FMXAudio.Sources.Compressed, FMXAudio.Sources.OggOpus,
  FMXAudio.Sources.Convert, FMXAudio.Sources.OggPCM, FMXAudio.Sources.OggSpeex;

function TOggAudioSource.CreateSingle(Logical: TOggLogicalStream; out View: TStream): IAudioSource;
begin
  View := nil;
  try
    if Logical.Codec = TOggAudioCodec.FLAC then
      View := FIndex.FLACView(Logical)
    else
      View := FIndex.PageView(Logical);
    case Logical.Codec of
      TOggAudioCodec.Vorbis:
        Result := TVorbisAudioSource.Create(View, True);
      TOggAudioCodec.FLAC:
        Result := TFLACAudioSource.Create(View, True, Logical.LastGranule);
      TOggAudioCodec.Opus:
        Result := TOggOpusAudioSource.Create(View, Logical.LastGranule);
      TOggAudioCodec.Speex:
        Result := TOggSpeexAudioSource.Create(View, Logical.LastGranule);
      TOggAudioCodec.PCM:
        Result := TOggPCMAudioSource.Create(View, Logical.LastGranule);
    else
      raise EPlayerUnsupported.Create('Ogg codec is not implemented yet')
    end;
  except
    View.Free;
    View := nil;
    raise
  end;
end;

constructor TOggAudioSource.Create(Stream: TStream);
var
  Chain, i: Integer;
  Logical: TOggLogicalStream;
  Link: TLink;
  Probe: IAudioSource;
  View: TStream;
  Frame: TAudioFrame;
  Exact: Double;
  Boundary: Int64;
  FoundAudio: Boolean;
begin
  inherited Create;
  FIndex := TOggAudioIndex.Create(Stream);
  FoundAudio := False;
  for Chain := 0 to FIndex.ChainCount - 1 do
  begin
    Logical := FIndex.SelectAudio(Chain);
    if Logical = nil then
      Continue;
    FoundAudio := True;
    Probe := CreateSingle(Logical, View);
    try
      if not Probe.ReadFrame(Frame) then
        Continue;
      Link := Default(TLink);
      Link.ChannelMask := -1;
      if Probe is TFLACAudioSource then
        Link.ChannelMask := TFLACAudioSource(Probe).ChannelMask;
      Link.Logical := Logical;
      Link.Rate := Frame.SampleRate;
      Link.Channels := Frame.Channels;
      Link.InputFrames := RescaleTime(Probe.Duration + 1, PLAYER_TIME_BASE, Frame.SampleRate);
      FRate := Max(FRate, Link.Rate);
      FChannels := Max(FChannels, Min(Link.Channels, 2));
      FLinks := FLinks + [Link];
    finally
      Probe := nil;
      View.Free
    end;
  end;
  if not FoundAudio then
    raise EPlayerUnsupported.Create('Ogg contains no supported audio stream');
  if FRate = 0 then
  begin
    FRate := 48000;
    FChannels := 2
  end;
  Exact := 0;
  for i := 0 to High(FLinks) do
  begin
    FLinks[i].Start := FFrames;
    Exact := Exact + FLinks[i].InputFrames * Double(FRate) / FLinks[i].Rate;
    Boundary := Round(Exact);
    FLinks[i].OutputFrames := Boundary - FFrames;
    FFrames := Boundary;
  end;
  Seek(0);
end;

destructor TOggAudioSource.Destroy;
begin
  CloseCurrent;
  FIndex.Free;
  inherited
end;

procedure TOggAudioSource.CloseCurrent;
var
  Control: IAudioSourceCancellation;
begin
  if Supports(FCurrent, IAudioSourceCancellation, Control) then
    Control.SetCancellation(nil);
  Control := nil;
  FCurrent := nil;
  FreeAndNil(FView);
end;

procedure TOggAudioSource.OpenCurrent;
var
  Raw: IAudioSource;
  Order: TAudioChannelOrder;
  LocalTime, LocalFrame: Int64;
begin
  if FLink >= Length(FLinks) then
    Exit;
  Raw := CreateSingle(FLinks[FLink].Logical, FView);
  if (FLinks[FLink].Rate <> FRate) or (FLinks[FLink].Channels <> FChannels) or (FLinks[FLink].ChannelMask >= 0) then
  begin
    Order := TAudioChannelOrder.Wave;
    if FLinks[FLink].Logical.Codec in [TOggAudioCodec.Vorbis, TOggAudioCodec.Opus] then
      Order := TAudioChannelOrder.Vorbis;
    if (Raw is TOggOpusAudioSource) and (TOggOpusAudioSource(Raw).MappingFamily = 255) then
      Order := TAudioChannelOrder.Discrete;
    FCurrent :=
      TConvertedAudioSource.Create(
      Raw,
      FLinks[FLink].Rate,
      FLinks[FLink].Channels,
      FLinks[FLink].InputFrames,
      FRate,
      FChannels,
      FLinks[FLink].OutputFrames,
      Order,
      FLinks[FLink].ChannelMask
    );
  end
  else
    FCurrent := Raw;
  Raw := nil;
  SetCancellation(FCancel);
  LocalFrame := Max(Int64(0), FTarget - FLinks[FLink].Start);
  LocalTime := (LocalFrame * PLAYER_TIME_BASE + FRate - 1) div FRate;
  FCurrent.Seek(LocalTime);
end;

function TOggAudioSource.GetDuration: Int64;
begin
  Result := RescaleTime(FFrames, FRate, PLAYER_TIME_BASE)
end;

procedure TOggAudioSource.Seek(Time: Int64);
begin
  CloseCurrent;
  FTarget := RescaleTime(EnsureRange(Time, Int64(0), GetDuration), PLAYER_TIME_BASE, FRate);
  if Time >= GetDuration then
    FTarget := FFrames;
  FExpected := FTarget;
  FLink := 0;
  while (FLink < Length(FLinks)) and (FTarget >= FLinks[FLink].Start + FLinks[FLink].OutputFrames) do
    Inc(FLink);
end;

procedure TOggAudioSource.SetCancellation(const Check: TAudioCancelCheck);
var
  Control: IAudioSourceCancellation;
begin
  FCancel := Check;
  if Supports(FCurrent, IAudioSourceCancellation, Control) then
    Control.SetCancellation(Check)
end;

function TOggAudioSource.ReadFrame(out Frame: TAudioFrame): Boolean;
begin
  Frame := Default(TAudioFrame);
  while FLink < Length(FLinks) do
  begin
    if Assigned(FCancel) and FCancel() then
      raise EAudioReadCancelled.Create('Ogg read cancelled');
    if FCurrent = nil then
      OpenCurrent;
    if FCurrent.ReadFrame(Frame) then
    begin
      Inc(Frame.SamplePosition, FLinks[FLink].Start);
      if Frame.SamplePosition <> FExpected then
        raise EPlayerFormat.Create('Discontinuous Ogg PCM');
      Frame.PTS := RescaleTime(Frame.SamplePosition, FRate, PLAYER_TIME_BASE);
      Inc(FExpected, Frame.Frames);
      Exit(True);
    end;
    if FExpected <> FLinks[FLink].Start + FLinks[FLink].OutputFrames then
      raise EPlayerFormat.Create('Truncated Ogg audio link');
    CloseCurrent;
    Inc(FLink);
    FTarget := FExpected;
  end;
  Result := False;
end;

initialization
  TAudioSourceRegistry.RegisterFormat(
    'Ogg audio',
    function(const Header: TBytes): Boolean
    begin
      Result :=
        (Length(Header) >= 4)
        and (Header[0] = $4F)
        and (Header[1] = $67)
        and (Header[2] = $67)
        and (Header[3] = $53)
    end,
    function(Stream: TStream): IAudioSource
    begin
      Result := TOggAudioSource.Create(Stream)
    end);

end.

