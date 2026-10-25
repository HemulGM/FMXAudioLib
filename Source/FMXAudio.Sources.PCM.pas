unit FMXAudio.Sources.PCM;

interface

uses
  FMXAudio.Types, FMXAudio.Sources;

type
  // An immutable PCM16 clip. Separate source instances can play concurrently.
  TPCMAudioSource = class(TInterfacedObject, IAudioSource)
  private
    FSamples: TArray<SmallInt>;
    FRate, FChannels, FCursor: Integer;
  public
    constructor Create(const Samples: array of SmallInt; SampleRate, Channels: Integer);
    function ReadFrame(out Frame: TAudioFrame): Boolean;
    procedure Seek(Time: Int64);
    function GetDuration: Int64;
  end;

implementation

uses
  System.SysUtils, System.Math;

constructor TPCMAudioSource.Create(const Samples: array of SmallInt; SampleRate, Channels: Integer);
begin
  inherited Create;
  if (SampleRate <= 0) or (Channels < 1) or (Channels > 2) then
    raise EArgumentException.Create('PCM needs a positive sample rate and one or two channels');
  if Length(Samples) mod Channels <> 0 then
    raise EArgumentException.Create('Incomplete PCM frame');
  FRate := SampleRate;
  FChannels := Channels;
  SetLength(FSamples, Length(Samples));
  if Length(Samples) > 0 then
    Move(Samples[0], FSamples[0], Length(Samples) * SizeOf(SmallInt));
end;

function TPCMAudioSource.GetDuration: Int64;
begin
  Result := RescaleTime(Length(FSamples) div FChannels, FRate, PLAYER_TIME_BASE)
end;

procedure TPCMAudioSource.Seek(Time: Int64);
begin
  FCursor :=
    Min(
    Int64(Length(FSamples) div FChannels),
    RescaleTime(EnsureRange(Time, Int64(0), GetDuration), PLAYER_TIME_BASE, FRate)
  );
  if Time >= GetDuration then
    FCursor := Length(FSamples) div FChannels;
end;

function TPCMAudioSource.ReadFrame(out Frame: TAudioFrame): Boolean;
begin
  Frame := Default(TAudioFrame);
  Frame.Frames := Min(1024, Length(FSamples) div FChannels - FCursor);
  Result := Frame.Frames > 0;
  if not Result then
    Exit;
  Frame.SampleRate := FRate;
  Frame.Channels := FChannels;
  Frame.SamplePosition := FCursor;
  Frame.PTS := RescaleTime(FCursor, FRate, PLAYER_TIME_BASE);
  Frame.Samples := Copy(FSamples, FCursor * FChannels, Frame.Frames * FChannels);
  Inc(FCursor, Frame.Frames);
end;

end.

