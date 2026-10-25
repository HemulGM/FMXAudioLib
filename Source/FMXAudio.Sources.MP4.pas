unit FMXAudio.Sources.MP4;

interface

uses
  System.Classes, FMXAudio.Types, FMXAudio.Sources, FMXAudio.MP4;

type
  // Audio-only adapter for the imported Player demuxer and Pascal decoders.
  TMP4AudioSource = class(TInterfacedObject, IAudioSource, IAudioSourceCancellation)
  private
    FReader: TMP4Reader;
    FDecoder: IAudioDecoder;
    FTrack, FCursor: Integer;
    FTarget: Int64;
    FFlushed, FPriming, FHavePending, FPositionKnown: Boolean;
    FPending: TAudioFrame;
    FReadPosition: Int64;
    FLastRate, FLastChannels: Integer;
    FPacket: TMediaPacket;
    FCancel: TAudioCancelCheck;
    function EmitPending(out Frame: TAudioFrame): Boolean;
    function Trim(var Frame: TAudioFrame): Boolean;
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
  System.SysUtils, System.Math, FMXAudio.AAC, FMXAudio.Opus;

constructor TMP4AudioSource.Create(Stream: TStream);
var
  i: Integer;
  Track: TTrackInfo;
begin
  inherited Create;
  FTrack := -1;
  FReader := TMP4Reader.Create(Stream, False);
  for i := 0 to FReader.TrackCount - 1 do
    if FReader.Tracks[i].Info.Kind = TTrackKind.Audio then
    begin
      Track := FReader.Tracks[i].Info;
      if Track.Codec = 'mp4a' then
        FDecoder := TAACDecoder.Create
      else if Track.Codec = 'Opus' then
      begin
        var Opus := TOpusDecoder.Create;
        Opus.StereoAmbisonics := True;
        Opus.StereoOutput := True;
        FDecoder := Opus;
      end
      else
        Continue;
      try
        FDecoder.Configure(Track);
        if Track.Codec = 'mp4a' then
        begin
          FLastRate := (FDecoder as TAACDecoder).OutputRate;
          FLastChannels := (FDecoder as TAACDecoder).OutputChannels;
        end
        else
        begin
          FLastRate := 48000;
          FLastChannels := Min(2, Track.Channels);
        end;
      except
        on E: EPlayerUnsupported do
        begin
          FDecoder := nil;
          Continue;
        end;
      end;
      FTrack := i;
      Break;
    end;
  if FTrack < 0 then
    raise EPlayerUnsupported.Create('MP4 has no supported AAC/Opus audio track');
  Seek(0);
end;

destructor TMP4AudioSource.Destroy;
begin
  FDecoder := nil;
  FReader.Free;
  inherited;
end;

function TMP4AudioSource.GetDuration: Int64;
begin
  Result := FReader.Tracks[FTrack].Info.Duration;
end;

procedure TMP4AudioSource.Seek(Time: Int64);
begin
  FTarget := EnsureRange(Time, Int64(0), GetDuration);
  FDecoder.Reset;
  FCursor := 0;
  FFlushed := False;
  FPriming := True;
  FHavePending := False;
  FPositionKnown := False;
  FPending := Default(TAudioFrame);
  FPacket := Default(TMediaPacket);
  // Both AAC and Opus carry recursive synthesis/filter/random history.
  // A finite Opus preroll is audibly sufficient but is not sample-exact.
  // Replay from the start; ReadFrame checks cancellation between packets.
end;

function TMP4AudioSource.Trim(var Frame: TAudioFrame): Boolean;
var
  First, Last: Integer;
  Target: Int64;
begin
  Target := RescaleTime(FTarget, PLAYER_TIME_BASE, Frame.SampleRate);
  if FPacket.HasEdit then
    Target := Max(Target, RescaleTime(FPacket.EditStart, FPacket.EditTimeScale, Frame.SampleRate));
  First := EnsureRange(Target - Frame.SamplePosition, Int64(0), Int64(Frame.Frames));
  Last :=
    EnsureRange(
    RescaleTime(FReader.Tracks[FTrack].DurationValue, FReader.Tracks[FTrack].DurationScale, Frame.SampleRate)
    - Frame.SamplePosition,
    Int64(0),
    Int64(Frame.Frames)
  );
  if FPacket.HasEdit then
    Last :=
      Min(
      Last,
      EnsureRange(
        RescaleTime(FPacket.EditEnd, FPacket.EditTimeScale, Frame.SampleRate) - Frame.SamplePosition,
        Int64(0),
        Int64(Frame.Frames)
      )
    );
  Result := Last > First;
  if not Result then
    Exit;
  Frame.Samples := Copy(Frame.Samples, First * Frame.Channels, (Last - First) * Frame.Channels);
  Frame.Frames := Last - First;
  Inc(Frame.SamplePosition, First);
  Frame.PTS := RescaleTime(Frame.SamplePosition, Frame.SampleRate, PLAYER_TIME_BASE);
end;

function TMP4AudioSource.EmitPending(out Frame: TAudioFrame): Boolean;
var
  Skip, Count: Integer;
begin
  if not FPositionKnown then
  begin
    FReadPosition := RescaleTime(FTarget, PLAYER_TIME_BASE, FPending.SampleRate);
    FPositionKnown := True;
  end;
  Skip := EnsureRange(FReadPosition - FPending.SamplePosition, Int64(0), Int64(FPending.Frames));
  if Skip > 0 then
  begin
    FPending.Samples := Copy(FPending.Samples, Skip * FPending.Channels, (FPending.Frames - Skip) * FPending.Channels);
    Dec(FPending.Frames, Skip);
    Inc(FPending.SamplePosition, Skip);
  end;
  Result := FPending.Frames > 0;
  if not Result then
  begin
    FPending := Default(TAudioFrame);
    FHavePending := False;
    Exit;
  end;
  if FPending.SamplePosition > FReadPosition then
  begin
    // Empty edit lists and timestamp gaps represent silence, not an instant
    // clock jump to the first decoded sample. Keep the real frame pending.
    Count := Min(Int64(1024), FPending.SamplePosition - FReadPosition);
    Frame := Default(TAudioFrame);
    Frame.SampleRate := FPending.SampleRate;
    Frame.Channels := FPending.Channels;
    Frame.SamplePosition := FReadPosition;
    Frame.Frames := Count;
    SetLength(Frame.Samples, Count * Frame.Channels);
  end
  else
  begin
    Frame := FPending;
    FPending := Default(TAudioFrame);
    FHavePending := False;
  end;
  Frame.PTS := RescaleTime(Frame.SamplePosition, Frame.SampleRate, PLAYER_TIME_BASE);
  Inc(FReadPosition, Frame.Frames);
end;

function TMP4AudioSource.ReadFrame(out Frame: TAudioFrame): Boolean;
var
  Valid, Drop: Integer;
begin
  if FTarget >= GetDuration then
  begin
    Frame := Default(TAudioFrame);
    Exit(False);
  end;
  while True do
  begin
    if Assigned(FCancel) and FCancel() then
      raise EAudioReadCancelled.Create('Audio read cancelled');
    if FHavePending then
    begin
      if EmitPending(Frame) then
        Exit(True);
      Continue;
    end;
    if FDecoder.Receive(Frame) then
    begin
      FLastRate := Frame.SampleRate;
      FLastChannels := Frame.Channels;
      if FPacket.HasEdit then
      begin
        Frame.SamplePosition :=
          Frame.SamplePosition
          + RescaleTime(FPacket.EditStart, FPacket.EditTimeScale, Frame.SampleRate)
          - RescaleTime(FPacket.MediaTime, FPacket.SourceTimeScale, Frame.SampleRate);
        Frame.PTS := RescaleTime(Frame.SamplePosition, Frame.SampleRate, PLAYER_TIME_BASE);
      end;
      if FReader.Tracks[FTrack].Info.Codec = 'mp4a' then
      begin
        // stts can describe zero-duration decoder priming and a shortened
        // first/last access unit. Preserve history but expose only its media.
        Valid :=
          Min(Int64(Frame.Frames), RescaleTime(FPacket.SourceDuration, FPacket.SourceTimeScale, Frame.SampleRate));
        if Valid = 0 then
          Continue;
        Drop := 0;
        if FPriming then
          Drop := Frame.Frames - Valid;
        if Valid < Frame.Frames then
          Frame.Samples := Copy(Frame.Samples, Drop * Frame.Channels, Valid * Frame.Channels);
        Frame.Frames := Valid;
        FPriming := False;
      end;
      if Trim(Frame) then
      begin
        FPending := Frame;
        FHavePending := True;
      end;
      Continue;
    end;
    if FCursor < Length(FReader.Tracks[FTrack].Samples) then
    begin
      FPacket := FReader.ReadSample(FTrack, FCursor);
      if FPacket.BeginsEdit then
      begin
        FDecoder.Reset;
        FPriming := True;
      end;
      FDecoder.Send(FPacket);
      Inc(FCursor);
    end
    else if not FFlushed then
    begin
      FDecoder.Flush;
      FFlushed := True;
    end
    else
    begin
      Frame := Default(TAudioFrame);
      if FLastRate = 0 then
      begin
        FLastRate := FReader.Tracks[FTrack].Info.SampleRate;
        FLastChannels := Min(2, FReader.Tracks[FTrack].Info.Channels);
      end;
      if (FLastRate > 0) and (FLastChannels > 0) then
      begin
        if not FPositionKnown then
        begin
          FReadPosition := RescaleTime(FTarget, PLAYER_TIME_BASE, FLastRate);
          FPositionKnown := True;
        end;
        var EndPosition :=
          RescaleTime(FReader.Tracks[FTrack].DurationValue, FReader.Tracks[FTrack].DurationScale, FLastRate);
        if (FReadPosition < EndPosition) and (FReader.Tracks[FTrack].TrailingEmptyStart >= 0) then
        begin
          if FReadPosition
            < RescaleTime(
FReader.Tracks[FTrack].TrailingEmptyStart,
FReader.Tracks[FTrack].DurationScale,
FLastRate) then
            raise EPlayerFormat.Create('MP4 media ends before trailing empty edit');
          Frame.SampleRate := FLastRate;
          Frame.Channels := FLastChannels;
          Frame.SamplePosition := FReadPosition;
          Frame.Frames := Min(Int64(1024), EndPosition - FReadPosition);
          Frame.PTS := RescaleTime(FReadPosition, FLastRate, PLAYER_TIME_BASE);
          SetLength(Frame.Samples, Frame.Frames * Frame.Channels);
          Inc(FReadPosition, Frame.Frames);
          Exit(True);
        end;
      end;
      Exit(False);
    end;
  end;
end;

procedure TMP4AudioSource.SetCancellation(const Check: TAudioCancelCheck);
begin
  FCancel := Check
end;

initialization
  TAudioSourceRegistry.RegisterFormat(
    'MP4/AAC/Opus',
    function(const Header: TBytes): Boolean
    begin
      Result :=
        (Length(Header) >= 8)
        and (Header[4] = Ord('f'))
        and (Header[5] = Ord('t'))
        and (Header[6] = Ord('y'))
        and (Header[7] = Ord('p'));
    end,
    function(Stream: TStream): IAudioSource
    begin
      Result := TMP4AudioSource.Create(Stream);
    end);

end.

