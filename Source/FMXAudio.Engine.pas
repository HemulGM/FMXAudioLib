unit FMXAudio.Engine;

// Audio-only adaptation of Player.Engine's command worker, snapshots and clock.

interface

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.Generics.Collections,
  FMXAudio.Types, FMXAudio.Sources, FMXAudio.Network, FMXAudio.Sources.Network,
  FMXAudio.Playlists, PCM.Audio;

type
  TAudioOutputFactory = reference to function: IAudioOutput;

  TAudioVisualization = array[0..1023] of Single;

  TAudioSnapshot = record
    State: TPlayerState;
    Position, Duration: Int64;
    Error: string;
    BackendKind: TPCMAudioBackendKind;
    BackendSelectionError: string;
    IsNetwork, Seekable: Boolean;
    Network: TAudioNetworkSnapshot;
    FileName: string; // Track identity supplied by TAudioPlayer.
    OpenSequence: UInt64; // Accepted TAudioPlayer open request; zero for a bare engine.
    Opening: Boolean; // Player is still preparing its pending source.
    ActiveVoices: Integer;
    Transitioning: Boolean;
    VisualizationRate: Integer;
    Visualization: TAudioVisualization;
  end;

  // The lease keeps queued and active streams alive, even if opening fails.
  IAudioStreamLease = interface
    ['{5E1FB371-F1D3-4644-97C4-208CC89ECCFE}']
    function GetStream: TStream;
  end;

  TAudioEngine = class
  private
    type
      TCommandKind = (
        OpenURL,
        OpenFile,
        OpenMemoryFile,
        OpenStream,
        OpenSource,
        Play,
        Pause,
        Seek,
        Close,
        Volume,
        Backend,
        FadeInSettings,
        FadeOutStop
        );

      TCommand = record
        Kind: TCommandKind;
        FileName: string;
        NetworkOptions: TAudioNetworkOptions;
        Input: IAudioStreamLease;
        Source: IAudioSource;
        Position: Int64;
        AutoPlay: Boolean;
        BackendKind: TPCMAudioBackendKind;
      end;

      TWorker = class(TThread)
      private
        FOwner: TAudioEngine;
      protected
        procedure Execute; override;
      public
        constructor Create(Owner: TAudioEngine);
      end;
  private
    FLock: TCriticalSection;
    FWake: TEvent;
    FWorker: TWorker;
    FCommands: TQueue<TCommand>;
    FDecoded: TQueue<TAudioFrame>;
    FSnapshot: TAudioSnapshot;
    // PCM ring is worker-owned. Publish only the window at the audible clock,
    // never the most recently decoded frame (which is buffered ahead).
    FVisualization: array[0..262143] of Single;
    FVisualizationStart, FVisualizationEnd, FVisualizationTime: Int64;
    FOutputFactory: TAudioOutputFactory;
    // Everything below is owned by the worker thread.
    FInput: IAudioStreamLease;
    FSource: IAudioSource;
    FNetwork: IAudioNetworkSource;
    FNetworkAutoPlay, FNetworkBufferPaused: Boolean;
    FNetworkOptions: TAudioNetworkOptions;
    FOutput: IAudioOutput;
    FBackendKind: TPCMAudioBackendKind;
    FState: TPlayerState;
    FRate, FChannels: Integer;
    FClock, FBase, FStartedAt, FLastEnd, FOrigin: Int64;
    FDecodedEnd: Int64;
    FStarted, FEOF, FDeviceClock: Boolean;
    FVolume: Single;
    FFadeInMilliseconds, FFadeOutMilliseconds: Integer;
    FFadeInPosition, FFadeOutPosition: Int64;
    FStopping: Boolean;
    procedure Post(const Command: TCommand);
    procedure PostSimple(Kind: TCommandKind; Position: Int64 = 0);
    procedure Run;
    procedure Handle(const Command: TCommand);
    procedure ReleaseMedia;
    procedure SetState(Value: TPlayerState);
    procedure ResetOutput(Time: Int64);
    procedure MoveTo(Time: Int64);
    procedure ChangeBackend(Kind: TPCMAudioBackendKind);
    procedure UpdateClock;
    procedure CaptureVisualization(const Frame: TAudioFrame);
    function ProcessAudio: Boolean;
  public
    constructor Create(const OutputFactory: TAudioOutputFactory = nil);
    destructor Destroy; override;
    procedure Open(const FileName: string; AutoPlay: Boolean = True); overload;
    procedure OpenURL(const URL: string; AutoPlay: Boolean = True); overload;
    procedure OpenURL(const URL: string; const Options: TAudioNetworkOptions; AutoPlay: Boolean = True); overload;
    procedure OpenFileAsStream(const FileName: string; AutoPlay: Boolean = True);
    // Ownership transfers immediately, including when parsing subsequently fails.
    // Keep borrowed streams alive until Destroy returns (Close is asynchronous).
    procedure Open(Stream: TStream; OwnsStream: Boolean = False; AutoPlay: Boolean = True); overload;
    procedure Open(const Source: IAudioSource; AutoPlay: Boolean = True); overload;
    procedure Open(const Input: IAudioStreamLease; AutoPlay: Boolean = True); overload;
    procedure Play;
    procedure Pause;
    procedure Stop;
    procedure Seek(Time: Int64);
    procedure Close;
    procedure SetVolume(Value: Single);
    procedure SetBackend(Kind: TPCMAudioBackendKind);
    procedure SetFadeIn(DurationMilliseconds: Integer);
    procedure FadeOutAndStop(DurationMilliseconds: Integer);
    function Snapshot: TAudioSnapshot;
  end;

implementation

uses
  System.Math, System.Diagnostics, FMXAudio.Audio.PCM, FMXAudio.Sources.MP4,
  FMXAudio.Sources.WAV, FMXAudio.Sources.MP3, FMXAudio.Sources.Compressed,
  FMXAudio.Sources.ADTS, FMXAudio.Sources.WMA, FMXAudio.Sources.Ogg;

type
  TStreamLease = class(TInterfacedObject, IAudioStreamLease)
  private
    FStream: TStream;
    FOwns: Boolean;
  public
    constructor Create(Stream: TStream; Owns: Boolean);
    destructor Destroy; override;
    function GetStream: TStream;
  end;

constructor TStreamLease.Create(Stream: TStream; Owns: Boolean);
begin
  inherited Create;
  FStream := Stream;
  FOwns := Owns
end;

destructor TStreamLease.Destroy;
begin
  if FOwns then
    FStream.Free;
  inherited
end;

function TStreamLease.GetStream: TStream;
begin
  Result := FStream
end;

constructor TAudioEngine.TWorker.Create(Owner: TAudioEngine);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FOwner := Owner
end;

procedure TAudioEngine.TWorker.Execute;
begin
  FOwner.Run
end;

constructor TAudioEngine.Create(const OutputFactory: TAudioOutputFactory);
begin
  inherited Create;
  FVolume := 1;
  FState := TPlayerState.Closed;
  FSnapshot.State := FState;
  FOutputFactory := OutputFactory;
  FLock := TCriticalSection.Create;
  FWake := TEvent.Create(nil, False, False, '');
  FCommands := TQueue<TCommand>.Create;
  FDecoded := TQueue<TAudioFrame>.Create;
  FWorker := TWorker.Create(Self);
  FWorker.Start;
end;

destructor TAudioEngine.Destroy;
begin
  if FWorker <> nil then
  begin
    FWorker.Terminate;
    FWake.SetEvent;
    FWorker.WaitFor;
    FWorker.Free;
  end;
  FCommands.Free;
  FDecoded.Free;
  FWake.Free;
  FLock.Free;
  inherited;
end;

procedure TAudioEngine.Post(const Command: TCommand);
begin
  FLock.Acquire;
  try
    FCommands.Enqueue(Command)
  finally
    FLock.Release
  end;
  FWake.SetEvent;
end;

procedure TAudioEngine.PostSimple(Kind: TCommandKind; Position: Int64);
var
  Command: TCommand;
begin
  Command := Default(TCommand);
  Command.Kind := Kind;
  Command.Position := Position;
  Post(Command);
end;

procedure TAudioEngine.Open(const FileName: string; AutoPlay: Boolean);
var
  Command: TCommand;
begin
  if (Copy(LowerCase(FileName), 1, 7) = 'http://') or (Copy(LowerCase(FileName), 1, 8) = 'https://') then
  begin
    OpenURL(FileName, AutoPlay);
    Exit
  end;
  Command := Default(TCommand);
  Command.Kind := TCommandKind.OpenFile;
  Command.FileName := FileName;
  Command.AutoPlay := AutoPlay;
  Post(Command);
end;

procedure TAudioEngine.OpenURL(const URL: string; AutoPlay: Boolean);
begin
  OpenURL(URL, TAudioNetworkOptions.Default, AutoPlay);
end;

procedure TAudioEngine.OpenURL(const URL: string; const Options: TAudioNetworkOptions; AutoPlay: Boolean);
var
  Command: TCommand;
begin
  TAudioNetworkStream.ValidateURL(URL);
  Options.Validate;
  Command := Default(TCommand);
  Command.Kind := TCommandKind.OpenURL;
  Command.FileName := URL;
  Command.NetworkOptions := Options;
  Command.AutoPlay := AutoPlay;
  Post(Command);
end;

procedure TAudioEngine.Open(Stream: TStream; OwnsStream, AutoPlay: Boolean);
var
  Command: TCommand;
begin
  if Stream = nil then
    raise EArgumentNilException.Create('Audio stream is nil');
  Command := Default(TCommand);
  Command.Kind := TCommandKind.OpenStream;
  Command.Input := TStreamLease.Create(Stream, OwnsStream);
  Command.AutoPlay := AutoPlay;
  Post(Command);
end;

procedure TAudioEngine.OpenFileAsStream(const FileName: string; AutoPlay: Boolean);
var
  Command: TCommand;
begin
  Command := Default(TCommand);
  Command.Kind := TCommandKind.OpenMemoryFile;
  Command.FileName := FileName;
  Command.AutoPlay := AutoPlay;
  Post(Command);
end;

procedure TAudioEngine.Open(const Source: IAudioSource; AutoPlay: Boolean);
var
  Command: TCommand;
begin
  if Source = nil then
    raise EArgumentNilException.Create('Audio source is nil');
  Command := Default(TCommand);
  Command.Kind := TCommandKind.OpenSource;
  Command.Source := Source;
  Command.AutoPlay := AutoPlay;
  Post(Command);
end;

procedure TAudioEngine.Play;
begin
  PostSimple(TCommandKind.Play)
end;

procedure TAudioEngine.Pause;
begin
  PostSimple(TCommandKind.Pause)
end;

procedure TAudioEngine.Stop;
begin
  FadeOutAndStop(0);
end;

procedure TAudioEngine.Seek(Time: Int64);
begin
  if Snapshot.IsNetwork then
    raise EPlayerUnsupported.Create('Network sources do not support timeline seeking');
  PostSimple(TCommandKind.Seek, Time)
end;

procedure TAudioEngine.Close;
begin
  PostSimple(TCommandKind.Close)
end;

procedure TAudioEngine.Open(const Input: IAudioStreamLease; AutoPlay: Boolean);
var
  Command: TCommand;
begin
  if (Input = nil) or (Input.GetStream = nil) then
    raise EArgumentNilException.Create('Audio input is nil');
  Command := Default(TCommand);
  Command.Kind := TCommandKind.OpenStream;
  Command.Input := Input;
  Command.AutoPlay := AutoPlay;
  Post(Command);
end;

procedure TAudioEngine.SetFadeIn(DurationMilliseconds: Integer);
begin
  if (DurationMilliseconds < 0) or (DurationMilliseconds > 600000) then
    raise EArgumentOutOfRangeException.Create('Fade duration must be in 0..600000 milliseconds');
  PostSimple(TCommandKind.FadeInSettings, DurationMilliseconds);
end;

procedure TAudioEngine.FadeOutAndStop(DurationMilliseconds: Integer);
begin
  if (DurationMilliseconds < 0) or (DurationMilliseconds > 600000) then
    raise EArgumentOutOfRangeException.Create('Fade duration must be in 0..600000 milliseconds');
  PostSimple(TCommandKind.FadeOutStop, DurationMilliseconds);
end;

procedure TAudioEngine.SetVolume(Value: Single);
begin
  if IsNan(Value) or IsInfinite(Value) or (Value < 0) or (Value > 1) then
    raise EArgumentOutOfRangeException.Create('Volume must be in 0..1');
  PostSimple(TCommandKind.Volume, Round(Value * 1000000));
end;

procedure TAudioEngine.SetBackend(Kind: TPCMAudioBackendKind);
var
  Command: TCommand;
begin
  Command := Default(TCommand);
  Command.Kind := TCommandKind.Backend;
  Command.BackendKind := Kind;
  Post(Command);
end;

function TAudioEngine.Snapshot: TAudioSnapshot;
begin
  FLock.Acquire;
  try
    Result := FSnapshot
  finally
    FLock.Release
  end;
end;

procedure TAudioEngine.SetState(Value: TPlayerState);
begin
  FState := Value;
  FLock.Acquire;
  try
    FSnapshot.State := Value;
    FSnapshot.Position := FClock;
    FSnapshot.ActiveVoices := Ord(Value = TPlayerState.Playing);
    FSnapshot.Transitioning := FStopping;
  finally
    FLock.Release
  end;
end;

procedure TAudioEngine.ReleaseMedia;
var
  Control: IAudioSourceCancellation;
begin
  if FNetwork <> nil then
    FNetwork.Stop;
  FNetwork := nil;
  FNetworkBufferPaused := False;

  FOutput := nil;
  if FDecoded <> nil then
    FDecoded.Clear;
  if Supports(FSource, IAudioSourceCancellation, Control) then
    Control.SetCancellation(nil);
  Control := nil;
  FSource := nil; // Source must release its borrowed stream before the lease does.
  FInput := nil;
  FClock := 0;
  FVisualizationStart := 0;
  FVisualizationEnd := 0;
  FVisualizationTime := -1;
  FStarted := False;
  FEOF := False;
  FStopping := False;
  FLock.Acquire;
  try
    FSnapshot := Default(TAudioSnapshot);
    FSnapshot.State := FState;
  finally
    FLock.Release
  end;
end;

procedure TAudioEngine.ResetOutput(Time: Int64);
begin
  if FOutput <> nil then
    FOutput.Clear;
  FOutput := nil;
  FClock := Time;
  FBase := Time;
  FLastEnd := Time;
  FDecodedEnd := Time;
  FDecoded.Clear;
  FVisualizationStart := 0;
  FVisualizationEnd := 0;
  FVisualizationTime := -1;
  FLock.Acquire;
  try
    FSnapshot.VisualizationRate := 0;
    FSnapshot.Visualization := Default(TAudioVisualization);
    FSnapshot.BackendKind := TPCMAudioBackendKind.Auto;
    FSnapshot.BackendSelectionError := '';
  finally
    FLock.Release;
  end;
  FStarted := False;
  FEOF := False;
  FDeviceClock := False;
  FNetworkBufferPaused := False;
  FStartedAt := TStopwatch.GetTimeStamp;
end;

procedure TAudioEngine.MoveTo(Time: Int64);
begin
  ResetOutput(EnsureRange(Time, Int64(0), FSource.Duration));
  FSource.Seek(FClock);
  FStopping := False;
  FFadeInPosition := 0;
  FFadeOutPosition := 0;
  SetState(FState);
end;

procedure TAudioEngine.ChangeBackend(Kind: TPCMAudioBackendKind);
begin
  if Assigned(FOutputFactory) or (Kind = FBackendKind) then
    Exit;
  FBackendKind := Kind;
  if (FOutput = nil) or not (FState in [TPlayerState.Playing, TPlayerState.Paused]) then
    Exit;

  UpdateClock;
  if FNetwork <> nil then
  begin
    try
      FSource.Seek(FClock);
    except
      on E: EPlayerUnsupported do
        FClock := FLastEnd; // Live history was already evicted. Resume from the next frame.
    end;
  end
  else
    FSource.Seek(FClock);

  ResetOutput(FClock);
  SetState(FState);
end;

procedure TAudioEngine.Handle(const Command: TCommand);
var
  Control: IAudioSourceCancellation;
  Memory: TMemoryStream;
  Playback: IAudioOutputPlaybackControl;
  Location: string;
begin
  case Command.Kind of
    TCommandKind.OpenURL, TCommandKind.OpenFile, TCommandKind.OpenMemoryFile, TCommandKind.OpenStream, TCommandKind.OpenSource:
      begin
        ReleaseMedia;
        if Command.Kind = TCommandKind.OpenURL then
        begin
          FNetworkOptions := Command.NetworkOptions;
          FSource := TNetworkAudioSource.Create(Command.FileName, Command.NetworkOptions);
        end
        else if Command.Kind = TCommandKind.OpenSource then
          FSource := Command.Source
        else
        begin
          if Command.Kind = TCommandKind.OpenFile then
          begin
            Location := Command.FileName;
            for var Depth := 0 to 5 do
            begin
              var Extension := LowerCase(ExtractFileExt(Location));
              if (Extension <> '.m3u') and (Extension <> '.m3u8') then
                Break;
              if Depth = 5 then
                raise EPlayerFormat.Create('Too many nested local playlists');
              var Input := TFileStream.Create(Location, FmOpenRead or FmShareDenyWrite);
              try
                Location := TAudioPlaylist.Load(Input, ExpandFileName(Location)).Entries[0].Location;
              finally
                Input.Free;
              end;
              if (Copy(LowerCase(Location), 1, 7) = 'http://') or (Copy(LowerCase(Location), 1, 8) = 'https://') then
                Break;
            end;
            if (Copy(LowerCase(Location), 1, 7) = 'http://') or (Copy(LowerCase(Location), 1, 8) = 'https://') then
            begin
              FNetworkOptions := TAudioNetworkOptions.Default;
              FSource := TNetworkAudioSource.Create(Location, FNetworkOptions);
            end
            else
              FInput := TStreamLease.Create(TFileStream.Create(Location, FmOpenRead or FmShareDenyWrite), True);
          end
          else if Command.Kind = TCommandKind.OpenMemoryFile then
          begin
            Memory := TMemoryStream.Create;
            FInput := TStreamLease.Create(Memory, True);
            Memory.LoadFromFile(Command.FileName);
          end
          else
            FInput := Command.Input;
          if FSource = nil then
            FSource := TAudioSourceRegistry.Open(FInput.GetStream, False);
        end;
        if FSource.Duration < 0 then
          raise EPlayerFormat.Create('Invalid audio duration');
        if Supports(FSource, IAudioSourceCancellation, Control) then
          Control.SetCancellation(
            function: Boolean
            begin
              Result := FWorker.Terminated;
              if Result then
                Exit;
              FLock.Acquire;
              try
                Result := FCommands.Count > 0
              finally
                FLock.Release
              end;
            end);
        FLock.Acquire;
        try
          FSnapshot.Duration := FSource.Duration
        finally
          FLock.Release
        end;
        Supports(FSource, IAudioNetworkSource, FNetwork);
        FLock.Acquire;
        try
          FSnapshot.IsNetwork := FNetwork <> nil;
          FSnapshot.Seekable := FNetwork = nil;
        finally
          FLock.Release
        end;
        if FNetwork <> nil then
        begin
          FNetworkAutoPlay := Command.AutoPlay;
          SetState(TPlayerState.Closed);
        end
        else
        begin
          SetState(TPlayerState.Ready);
          MoveTo(0);
          if Command.AutoPlay then
            SetState(TPlayerState.Playing);
        end;
      end;
    TCommandKind.Play:
      if (FSource <> nil) and ((FState <> TPlayerState.Playing) or FStopping) then
      begin
        if FNetwork <> nil then
        begin
          if FState = TPlayerState.Ended then
          begin
            FNetwork.Stop;
            if FOutput <> nil then
              FOutput.Clear;
            FOutput := nil;
            FDecoded.Clear;
            FStarted := False;
            FClock := 0;
          end;
          FNetwork.Start;
          FEOF := False;
          FStopping := False;
          FStartedAt := TStopwatch.GetTimeStamp;
          FBase := FClock;
          if FNetworkBufferPaused
            and not FNetwork.NetworkSnapshot.Buffering
            and (FOutput <> nil)
            and (FOutput.BufferedFrames > 0)
            and Supports(FOutput, IAudioOutputPlaybackControl, Playback) then
          begin
            Playback.SetPaused(False);
            FNetworkBufferPaused := False
          end;
          SetState(TPlayerState.Playing);
          Exit;
        end;
        if FStopping then
          UpdateClock;
        if FState = TPlayerState.Ended then
          MoveTo(0)
        else
          MoveTo(FClock);
        SetState(TPlayerState.Playing);
      end;
    TCommandKind.Pause:
      if (FSource <> nil) and (FState in [TPlayerState.Ready, TPlayerState.Playing]) then
      begin
        UpdateClock;
        if FNetwork <> nil then
        begin
          if (FOutput <> nil)
            and Supports(FOutput, IAudioOutputPlaybackControl, Playback)
            and Playback.SetPaused(True) then
            FNetworkBufferPaused := True
          else
          begin
            FSource.Seek(FClock);
            if FOutput <> nil then
              FOutput.Clear;
            FOutput := nil;
            FDecoded.Clear;
            FStarted := False;
          end;
        end
        else if FOutput <> nil then
          FOutput.Clear;
        SetState(TPlayerState.Paused);
      end;
    TCommandKind.Seek:
      if FSource <> nil then
      begin
        if FNetwork <> nil then
          Exit;
        MoveTo(Command.Position);
        if FState = TPlayerState.Ended then
          SetState(TPlayerState.Paused);
      end;
    TCommandKind.Close:
      begin
        ReleaseMedia;
        SetState(TPlayerState.Closed)
      end;
    TCommandKind.Backend:
      ChangeBackend(Command.BackendKind);
    TCommandKind.Volume:
      FVolume := Command.Position / 1000000;
    TCommandKind.FadeInSettings:
      FFadeInMilliseconds := Command.Position;
    TCommandKind.FadeOutStop:
      if FSource <> nil then
      begin
        if FStopping and (Command.Position > 0) then
          Exit; // Repeated Stop must not restart the outgoing ramp.
        if (Command.Position = 0) or (FState <> TPlayerState.Playing) then
        begin
          if FNetwork <> nil then
          begin
            FNetwork.Stop;
            if FOutput <> nil then
              FOutput.Clear;
            FOutput := nil;
            FDecoded.Clear;
            FStarted := False;
            FNetworkBufferPaused := False;
            FClock := 0;
          end
          else
            MoveTo(0);
          SetState(TPlayerState.Paused);
        end
        else
        begin
          FFadeOutMilliseconds := Command.Position;
          FFadeOutPosition := 0;
          FStopping := True;
          SetState(FState);
        end;
      end;
  end;
end;

procedure TAudioEngine.UpdateClock;
var
  Played, Elapsed, SampleIndex, DurationLimit, Counter, Frequency: Int64;
  i: Integer;
begin
  if (FState <> TPlayerState.Playing) or not FStarted then
    Exit;
  Counter := TStopwatch.GetTimeStamp - FStartedAt;
  Frequency := TStopwatch.Frequency;
  // Scale the remainder separately: a nanosecond counter can overflow the
  // product after only a few hours of continuous radio playback.
  Elapsed := (Counter div Frequency) * PLAYER_TIME_BASE + (Counter mod Frequency) * PLAYER_TIME_BASE div Frequency;
  FClock := FBase + Elapsed;
  if FDeviceClock and FOutput.PlayedFrames(Played) then
    FClock := FOrigin + RescaleTime(Played, FRate, PLAYER_TIME_BASE);
  // Never report audio that has not been submitted. Unknown device clocks use
  // monotonic time, and EOF waits for the actual bounded queue to drain.
  DurationLimit := FSource.Duration;
  if DurationLimit <= 0 then
    DurationLimit := FLastEnd;
  FClock := EnsureRange(FClock, FBase, Max(FBase, Min(FLastEnd, DurationLimit)));
  FLock.Acquire;
  try
    FSnapshot.Position := FClock;
    if (FRate > 0) and (Abs(FClock - FVisualizationTime) >= 10000) then
    begin
      FVisualizationTime := FClock;
      FSnapshot.VisualizationRate := FRate;
      SampleIndex := RescaleTime(FClock, PLAYER_TIME_BASE, FRate) - 1024;
      for i := 0 to High(FSnapshot.Visualization) do
      begin
        if (SampleIndex >= FVisualizationStart) and (SampleIndex < FVisualizationEnd) then
          FSnapshot.Visualization[i] := FVisualization[SampleIndex mod Length(FVisualization)]
        else
          FSnapshot.Visualization[i] := 0;
        Inc(SampleIndex);
      end;
    end;
  finally
    FLock.Release
  end;
end;

procedure TAudioEngine.CaptureVisualization(const Frame: TAudioFrame);
var
  i, Channel: Integer;
  Position: Int64;
  Mono: Single;
begin
  if Frame.SamplePosition < 0 then
    Exit;
  if (FVisualizationEnd = 0) or (Frame.SamplePosition <> FVisualizationEnd) then
    FVisualizationStart := Frame.SamplePosition;
  for i := 0 to Frame.Frames - 1 do
  begin
    Mono := 0;
    for Channel := 0 to Frame.Channels - 1 do
      Mono := Mono + Frame.Samples[i * Frame.Channels + Channel] / 32768;
    Position := Frame.SamplePosition + i;
    FVisualization[Position mod Length(FVisualization)] := Mono / Frame.Channels;
  end;
  FVisualizationEnd := Frame.SamplePosition + Frame.Frames;
  FVisualizationStart := Max(FVisualizationStart, FVisualizationEnd - Length(FVisualization));
end;

function TAudioEngine.ProcessAudio: Boolean;
const
  STARTUP_PREROLL = 120000; // Start promptly once the initial audio is prepared.
  PLAYBACK_BUFFER = 350000; // Retain headroom for device calls and scheduling stalls.
var
  Frame: TAudioFrame;
  Played: Int64;
  i: Integer;
  Ch, Keep: Integer;
  FadeInFrames, FadeOutFrames: Int64;
  Gain: Double;
  Control: IAudioOutputPlaybackControl;
  Drain: IAudioOutputDrain;
  PCMOutput: TPCMAudioOutput;
  Paused, HaveFrame: Boolean;
  NetworkResult: TNetworkReadResult;
begin
  Result := False;
  NetworkResult := TNetworkReadResult.Ended;
  if not FEOF and (not FStarted
    or (FOutput.BufferedFrames < Max(Int64(3072), Int64(FRate) * PLAYBACK_BUFFER div PLAYER_TIME_BASE))) then
  begin
    Result := True;
    if FNetwork <> nil then
    begin
      NetworkResult := FNetwork.TryReadFrame(Frame);
      HaveFrame := NetworkResult = TNetworkReadResult.Frame;
      if NetworkResult = TNetworkReadResult.Pending then
      begin
        Result := False;
        if FStarted and not FNetworkBufferPaused and (FOutput.BufferedFrames < FRate div 10) then
        begin
          if Supports(FOutput, IAudioOutputPlaybackControl, Control) and Control.SetPaused(True) then
            FNetworkBufferPaused := True
          else
          begin
            UpdateClock;
            FSource.Seek(FClock);
            FOutput.Clear;
            FOutput := nil;
            FDecoded.Clear;
            FStarted := False;
          end;
        end;
      end;
    end
    else
      HaveFrame := FSource.ReadFrame(Frame);
    if HaveFrame then
    begin
      if (Frame.Frames <= 0)
        or (Frame.SampleRate <= 0)
        or (Frame.Channels < 1)
        or (Frame.Channels > 2)
        or (Frame.Frames > Length(Frame.Samples) div Frame.Channels)
        or (Length(Frame.Samples) <> Int64(Frame.Frames) * Frame.Channels) then
        raise EPlayerFormat.Create('Invalid audio source frame');
      if FDecoded.Count >= 128 then
        raise EPlayerError.Create('Audio decode queue overflow');
      FDecoded.Enqueue(Frame);
      FDecodedEnd := RescaleTime(Frame.SamplePosition + Frame.Frames, Frame.SampleRate, PLAYER_TIME_BASE);
    end
    else if (FNetwork = nil) or (NetworkResult = TNetworkReadResult.Ended) then
      FEOF := True;
  end;
  if FDecoded.Count = 0 then
  begin
    if FEOF and Supports(FOutput, IAudioOutputDrain, Drain) then
      Drain.Flush;
    Exit;
  end;
  if not FStarted
    and not FEOF
    and (FDecoded.Count < 128)
    and (FDecodedEnd - FDecoded.Peek.PTS
    < Max(Int64(STARTUP_PREROLL), RescaleTime(3072, FDecoded.Peek.SampleRate, PLAYER_TIME_BASE))) then
    Exit;

  Paused := False;
  if not FStarted then
  begin
    Frame := FDecoded.Peek;
    PCMOutput := nil;
    if Assigned(FOutputFactory) then
      FOutput := FOutputFactory()
    else
    begin
      PCMOutput := TPCMAudioOutput.Create(FBackendKind);
      FOutput := PCMOutput;
    end;
    if FOutput = nil then
      raise EPlayerError.Create('Audio output factory returned nil');
    FOutput.Open(Frame.SampleRate, Frame.Channels);
    if PCMOutput <> nil then
    begin
      var ActiveBackend := PCMOutput.BackendKind;
      var SelectionError := PCMOutput.SelectionError;
      FLock.Acquire;
      try
        FSnapshot.BackendKind := ActiveBackend;
        FSnapshot.BackendSelectionError := SelectionError;
      finally
        FLock.Release;
      end;
    end;
    FRate := Frame.SampleRate;
    FChannels := Frame.Channels;
    FOrigin := Frame.PTS;
    FBase := FOrigin;
    FClock := FBase;
    if Supports(FOutput, IAudioOutputPlaybackControl, Control) then
      Paused := Control.SetPaused(True);
  end;
  while FDecoded.Count > 0 do
  begin
    Result := True;
    Frame := FDecoded.Dequeue;
    if (Frame.SampleRate <> FRate) or (Frame.Channels <> FChannels) then
      raise EPlayerUnsupported.Create('Midstream audio format changes are not supported');
    // Copy before changing volume: source-owned/shared PCM must stay immutable.
    FadeInFrames := Int64(FRate) * FFadeInMilliseconds div 1000;
    FadeOutFrames := Int64(FRate) * FFadeOutMilliseconds div 1000;
    if FStopping then
    begin
      Keep := Min(Int64(Frame.Frames), Max(Int64(0), FadeOutFrames - FFadeOutPosition));
      Frame.Frames := Keep;
      Frame.Samples := Copy(Frame.Samples, 0, Keep * FChannels);
    end;
    if (FVolume <> 1) or (FFadeInPosition < FadeInFrames) or FStopping then
    begin
      Frame.Samples := Copy(Frame.Samples);
      for i := 0 to Frame.Frames - 1 do
      begin
        Gain := FVolume;
        if FFadeInPosition < FadeInFrames then
          Gain := Gain * (FFadeInPosition / Max(Int64(1), FadeInFrames - 1));
        if FStopping then
          Gain := Gain * Max(0.0, 1 - FFadeOutPosition / Max(Int64(1), FadeOutFrames - 1));
        for Ch := 0 to FChannels - 1 do
          Frame.Samples[i * FChannels + Ch] := Round(Frame.Samples[i * FChannels + Ch] * Gain);
        Inc(FFadeInPosition);
        if FStopping then
          Inc(FFadeOutPosition);
      end;
    end;
    FOutput.Write(Frame);
    CaptureVisualization(Frame);
    FLastEnd := RescaleTime(Frame.SamplePosition + Frame.Frames, FRate, PLAYER_TIME_BASE);
    if FStopping and (FFadeOutPosition >= FadeOutFrames) then
    begin
      FEOF := True;
      FDecoded.Clear;
      Break;
    end;
  end;
  if (not FStarted or FEOF) and Supports(FOutput, IAudioOutputDrain, Drain) then
    Drain.Flush;
  if FNetworkBufferPaused
    and (FOutput <> nil)
    and (FOutput.BufferedFrames > 0)
    and Supports(FOutput, IAudioOutputPlaybackControl, Control) then
  begin
    if not Control.SetPaused(False) then
      raise EPlayerError.Create('Cannot resume network audio output');
    FNetworkBufferPaused := False;
    FStartedAt := TStopwatch.GetTimeStamp;
    FBase := FClock;
  end;
  if not FStarted then
  begin
    if Paused and not Control.SetPaused(False) then
      raise EPlayerError.Create('Cannot start prepared audio output');
    FStartedAt := TStopwatch.GetTimeStamp;
    FDeviceClock := FOutput.PlayedFrames(Played);
    FStarted := True;
  end;
end;

procedure TAudioEngine.Run;
var
  Command: TCommand;
  HasCommand, DidWork: Boolean;
  NetworkState: TAudioNetworkSnapshot;
begin
  try
    while not FWorker.Terminated do
    begin
      DidWork := False;
      try
        Command := Default(TCommand);
        FLock.Acquire;
        try
          HasCommand := FCommands.Count > 0;
          if HasCommand then
            Command := FCommands.Dequeue;
        finally
          FLock.Release
        end;
        if HasCommand then
        begin
          try
            Handle(Command)
          finally
            Command := Default(TCommand)
          end;
          Continue;
        end;
        if FNetwork <> nil then
        begin
          NetworkState := FNetwork.NetworkSnapshot;
          FLock.Acquire;
          try
            FSnapshot.Network := NetworkState;
            FSnapshot.Duration := FSource.Duration;
          finally
            FLock.Release
          end;
          if NetworkState.State = TAudioNetworkState.Failed then
            raise EPlayerError.Create(NetworkState.LastError);
          if (FState = TPlayerState.Closed)
            and ((NetworkState.BufferedMilliseconds >= FNetworkOptions.BufferMilliseconds)
            or (FSource.Duration > 0)) then
          begin
            SetState(TPlayerState.Ready);
            if FNetworkAutoPlay then
              SetState(TPlayerState.Playing);
          end;
        end;
        if (FSource <> nil) and (FState = TPlayerState.Playing) then
        begin
          UpdateClock;
          DidWork := ProcessAudio;
          if FEOF and ((FOutput = nil) or (FOutput.BufferedFrames = 0)) then
          begin
            if FStopping then
            begin
              if FNetwork <> nil then
              begin
                FNetwork.Stop;
                if FOutput <> nil then
                  FOutput.Clear;
                FOutput := nil;
                FDecoded.Clear;
                FStarted := False;
                FNetworkBufferPaused := False;
                FClock := 0;
              end
              else
                MoveTo(0);
              SetState(TPlayerState.Paused)
            end
            else
            begin
              FClock := FSource.Duration;
              SetState(TPlayerState.Ended)
            end;
          end;
        end;
      except
        on E: EAudioReadCancelled do
        begin
        end;
        on E: Exception do
        begin
          ReleaseMedia;
          FLock.Acquire;
          try
            FSnapshot.Error := E.ClassName + ': ' + E.Message
          finally
            FLock.Release
          end;
          SetState(TPlayerState.Failed);
        end;
      end;
      // Check commands between frames, but refill continuously until the queue
      // reaches its target. A timed wait after each packet can cause underruns.
      if not DidWork then
        FWake.WaitFor(2);
    end;
  finally
    ReleaseMedia
  end;
end;

end.

