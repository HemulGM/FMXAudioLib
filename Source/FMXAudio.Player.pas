unit FMXAudio.Player;

interface

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.Generics.Collections,
  FMXAudio.Types, FMXAudio.Sources, FMXAudio.Engine, FMXAudio.Network, PCM.Audio;

type
  TAudioTransitionOptions = record
    Enabled: Boolean;
    FadeInMilliseconds: Integer;
    FadeOutMilliseconds: Integer;
    class function Default: TAudioTransitionOptions; static;
    procedure Validate;
  end;

  // Track player above independent audio voices. Crossfades do not depend on
  // FMX timers: every voice decodes/renders on its own audio worker.
  TAudioPlayer = class
  private
    type
      TKind = (OpenURL, OpenFile, OpenMemoryFile, OpenStream, OpenSource, Play, Pause, Stop, Seek, Close, Volume, Options, Backend);

      TCommand = record
        Kind: TKind;
        FileName: string;
        NetworkOptions: TAudioNetworkOptions;
        Input: IAudioStreamLease;
        Source: IAudioSource;
        AutoPlay: Boolean;
        Position: Int64;
        Options: TAudioTransitionOptions;
        OpenSequence: UInt64;
        BackendKind: TPCMAudioBackendKind;
      end;

      TWorker = class(TThread)
      private
        FOwner: TAudioPlayer;
      protected
        procedure Execute; override;
      public
        constructor Create(Owner: TAudioPlayer);
      end;
  private
    FLock: TCriticalSection;
    FWake: TEvent;
    FWorker: TWorker;
    FCommands: TQueue<TCommand>;
    FOutputFactory: TAudioOutputFactory;
    FOptions: TAudioTransitionOptions;
    FSnapshot: TAudioSnapshot;
    // Coordinator thread owns all voice objects and pending transitions.
    FCurrent, FPending: TAudioEngine;
    FCurrentFileName, FPendingFileName: string;
    FRetiring: TObjectList<TAudioEngine>;
    FAutoPlay: Boolean;
    FRequestedPause: Boolean;
    FVolume: Single;
    FBackendKind: TPCMAudioBackendKind;
    FError: string;
    FNextOpenSequence, FOpenSequence: UInt64;
    function Post(const Command: TCommand): UInt64;
    procedure Simple(Kind: TKind; Position: Int64 = 0);
    procedure Handle(const Command: TCommand);
    procedure Update;
    procedure Run;
    procedure ReleaseVoices;
    function GetTransitions: TAudioTransitionOptions;
    procedure SetTransitions(const Value: TAudioTransitionOptions);
  public
    constructor Create(const OutputFactory: TAudioOutputFactory = nil);
    destructor Destroy; override;
    procedure Open(const FileName: string; AutoPlay: Boolean = True); overload;
    // Correlate asynchronous preparation/failure with Snapshot.OpenSequence.
    function OpenAsync(const FileName: string; AutoPlay: Boolean = True): UInt64;
    procedure OpenURL(const URL: string; AutoPlay: Boolean = True); overload;
    procedure OpenURL(const URL: string; const Options: TAudioNetworkOptions; AutoPlay: Boolean = True); overload;
    procedure OpenFileAsStream(const FileName: string; AutoPlay: Boolean = True);
    procedure Open(Stream: TStream; OwnsStream: Boolean = False; AutoPlay: Boolean = True); overload;
    procedure Open(const Source: IAudioSource; AutoPlay: Boolean = True); overload;
    procedure Play;
    procedure Pause;
    procedure Stop;
    procedure Seek(Time: Int64);
    procedure Close;
    procedure SetVolume(Value: Single);
    procedure SetBackend(Kind: TPCMAudioBackendKind);
    function Snapshot: TAudioSnapshot;
    property Transitions: TAudioTransitionOptions read GetTransitions write SetTransitions;
  end;

implementation

uses
  System.Math;

type
  TPlayerStreamLease = class(TInterfacedObject, IAudioStreamLease)
  private
    FStream: TStream;
    FOwns: Boolean;
  public
    constructor Create(Stream: TStream; Owns: Boolean);
    destructor Destroy; override;
    function GetStream: TStream;
  end;

constructor TPlayerStreamLease.Create(Stream: TStream; Owns: Boolean);
begin
  inherited Create;
  FStream := Stream;
  FOwns := Owns
end;

destructor TPlayerStreamLease.Destroy;
begin
  if FOwns then
    FStream.Free;
  inherited
end;

function TPlayerStreamLease.GetStream: TStream;
begin
  Result := FStream
end;

class function TAudioTransitionOptions.Default: TAudioTransitionOptions;
begin
  Result.Enabled := False;
  Result.FadeInMilliseconds := 250;
  Result.FadeOutMilliseconds := 250;
end;

procedure TAudioTransitionOptions.Validate;
begin
  if (FadeInMilliseconds < 0)
    or (FadeInMilliseconds > 600000)
    or (FadeOutMilliseconds < 0)
    or (FadeOutMilliseconds > 600000) then
    raise EArgumentOutOfRangeException.Create('Fade duration must be in 0..600000 milliseconds');
end;

constructor TAudioPlayer.TWorker.Create(Owner: TAudioPlayer);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FOwner := Owner
end;

procedure TAudioPlayer.TWorker.Execute;
begin
  FOwner.Run
end;

constructor TAudioPlayer.Create(const OutputFactory: TAudioOutputFactory);
begin
  inherited Create;
  FVolume := 1;
  FOptions := TAudioTransitionOptions.Default;
  FOutputFactory := OutputFactory;
  FLock := TCriticalSection.Create;
  FWake := TEvent.Create(nil, False, False, '');
  FCommands := TQueue<TCommand>.Create;
  FRetiring := TObjectList<TAudioEngine>.Create(True);
  FWorker := TWorker.Create(Self);
  FWorker.Start;
end;

destructor TAudioPlayer.Destroy;
begin
  if FWorker <> nil then
  begin
    FWorker.Terminate;
    FWake.SetEvent;
    FWorker.WaitFor;
    FWorker.Free;
  end;
  FRetiring.Free;
  FCommands.Free;
  FWake.Free;
  FLock.Free;
  inherited;
end;

function TAudioPlayer.Post(const Command: TCommand): UInt64;
var
  Queued: TCommand;
begin
  Queued := Command;
  FLock.Acquire;
  try
    if Queued.Kind in [TKind.OpenURL, TKind.OpenFile, TKind.OpenMemoryFile, TKind.OpenStream, TKind.OpenSource] then
    begin
      Inc(FNextOpenSequence);
      Queued.OpenSequence := FNextOpenSequence;
    end;
    Result := Queued.OpenSequence;
    FCommands.Enqueue(Queued)
  finally
    FLock.Release
  end;
  FWake.SetEvent;
end;

procedure TAudioPlayer.Simple(Kind: TKind; Position: Int64);
var
  Command: TCommand;
begin
  Command := Default(TCommand);
  Command.Kind := Kind;
  Command.Position := Position;
  Post(Command);
end;

procedure TAudioPlayer.Open(const FileName: string; AutoPlay: Boolean);
begin
  OpenAsync(FileName, AutoPlay);
end;

function TAudioPlayer.OpenAsync(const FileName: string; AutoPlay: Boolean): UInt64;
var
  Command: TCommand;
begin
  Command := Default(TCommand);
  Command.Kind := TKind.OpenFile;
  if (Copy(LowerCase(FileName), 1, 7) = 'http://') or (Copy(LowerCase(FileName), 1, 8) = 'https://') then
  begin
    TAudioNetworkStream.ValidateURL(FileName);
    Command.Kind := TKind.OpenURL;
    Command.NetworkOptions := TAudioNetworkOptions.Default;
  end;
  Command.FileName := FileName;
  Command.AutoPlay := AutoPlay;
  Result := Post(Command);
end;

procedure TAudioPlayer.Open(Stream: TStream; OwnsStream, AutoPlay: Boolean);
var
  Command: TCommand;
begin
  if Stream = nil then
    raise EArgumentNilException.Create('Audio stream is nil');
  Command := Default(TCommand);
  Command.Kind := TKind.OpenStream;
  Command.Input := TPlayerStreamLease.Create(Stream, OwnsStream);
  Command.AutoPlay := AutoPlay;
  Post(Command);
end;

procedure TAudioPlayer.OpenURL(const URL: string; AutoPlay: Boolean);
begin
  OpenURL(URL, TAudioNetworkOptions.Default, AutoPlay)
end;

procedure TAudioPlayer.OpenURL(const URL: string; const Options: TAudioNetworkOptions; AutoPlay: Boolean);
var
  Command: TCommand;
begin
  TAudioNetworkStream.ValidateURL(URL);
  Options.Validate;
  Command := Default(TCommand);
  Command.Kind := TKind.OpenURL;
  Command.FileName := URL;
  Command.NetworkOptions := Options;
  Command.AutoPlay := AutoPlay;
  Post(Command);
end;

procedure TAudioPlayer.OpenFileAsStream(const FileName: string; AutoPlay: Boolean);
var
  Command: TCommand;
begin
  Command := Default(TCommand);
  Command.Kind := TKind.OpenMemoryFile;
  Command.FileName := FileName;
  Command.AutoPlay := AutoPlay;
  Post(Command);
end;

procedure TAudioPlayer.Open(const Source: IAudioSource; AutoPlay: Boolean);
var
  Command: TCommand;
begin
  if Source = nil then
    raise EArgumentNilException.Create('Audio source is nil');
  Command := Default(TCommand);
  Command.Kind := TKind.OpenSource;
  Command.Source := Source;
  Command.AutoPlay := AutoPlay;
  Post(Command);
end;

procedure TAudioPlayer.Play;
begin
  Simple(TKind.Play)
end;

procedure TAudioPlayer.Pause;
begin
  Simple(TKind.Pause)
end;

procedure TAudioPlayer.Stop;
begin
  Simple(TKind.Stop)
end;

procedure TAudioPlayer.Seek(Time: Int64);
begin
  if Snapshot.IsNetwork then
    raise EPlayerUnsupported.Create('Network sources do not support timeline seeking');
  Simple(TKind.Seek, Time)
end;

procedure TAudioPlayer.Close;
begin
  Simple(TKind.Close)
end;

procedure TAudioPlayer.SetVolume(Value: Single);
begin
  if IsNan(Value) or IsInfinite(Value) or (Value < 0) or (Value > 1) then
    raise EArgumentOutOfRangeException.Create('Volume must be in 0..1');
  Simple(TKind.Volume, Round(Value * 1000000));
end;

function TAudioPlayer.GetTransitions: TAudioTransitionOptions;
begin
  FLock.Acquire;
  try
    Result := FOptions
  finally
    FLock.Release
  end;
end;

procedure TAudioPlayer.SetTransitions(const Value: TAudioTransitionOptions);
var
  Command: TCommand;
begin
  Value.Validate;
  Command := Default(TCommand);
  Command.Kind := TKind.Options;
  Command.Options := Value;
  Post(Command);
end;

procedure TAudioPlayer.SetBackend(Kind: TPCMAudioBackendKind);
var
  Command: TCommand;
begin
  Command := Default(TCommand);
  Command.Kind := TKind.Backend;
  Command.BackendKind := Kind;
  Post(Command);
end;

function TAudioPlayer.Snapshot: TAudioSnapshot;
begin
  FLock.Acquire;
  try
    Result := FSnapshot
  finally
    FLock.Release
  end;
end;

procedure TAudioPlayer.ReleaseVoices;
begin
  FCurrentFileName := '';
  FPendingFileName := '';
  FreeAndNil(FPending);
  FreeAndNil(FCurrent);
  FRetiring.Clear;
end;

procedure TAudioPlayer.Handle(const Command: TCommand);
var
  Voice: TAudioEngine;
begin
  case Command.Kind of
    TKind.OpenURL, TKind.OpenFile, TKind.OpenMemoryFile, TKind.OpenStream, TKind.OpenSource:
      begin
        FOpenSequence := Command.OpenSequence;
        FreeAndNil(FPending);
        FError := '';
        FPending := TAudioEngine.Create(FOutputFactory);
        FPendingFileName := Command.FileName;
        FPending.SetVolume(FVolume);
        FPending.SetBackend(FBackendKind);
        if FOptions.Enabled then
          FPending.SetFadeIn(FOptions.FadeInMilliseconds);
        FAutoPlay := Command.AutoPlay;
        FRequestedPause := False;
        case Command.Kind of
          TKind.OpenURL:
            FPending.OpenURL(Command.FileName, Command.NetworkOptions, False);
          TKind.OpenFile:
            FPending.Open(Command.FileName, False);
          TKind.OpenMemoryFile:
            FPending.OpenFileAsStream(Command.FileName, False);
          TKind.OpenStream:
            FPending.Open(Command.Input, False);
          TKind.OpenSource:
            FPending.Open(Command.Source, False);
        end;
      end;
    TKind.Play:
      begin
        FAutoPlay := True;
        FRequestedPause := False;
        if (FCurrent <> nil) and (FPending = nil) then
        begin
          if FOptions.Enabled then
            FCurrent.SetFadeIn(FOptions.FadeInMilliseconds)
          else
            FCurrent.SetFadeIn(0);
          FCurrent.Play;
        end;
      end;
    TKind.Pause:
      begin
        FAutoPlay := False;
        FRequestedPause := True;
        FRetiring.Clear;
        if FCurrent <> nil then
          FCurrent.Pause;
      end;
    TKind.Stop:
      begin
        FreeAndNil(FPending);
        FAutoPlay := False;
        if FCurrent <> nil then
          if FOptions.Enabled then
            FCurrent.FadeOutAndStop(FOptions.FadeOutMilliseconds)
          else
            FCurrent.Stop;
        if not FOptions.Enabled then
          FRetiring.Clear;
      end;
    TKind.Seek:
      begin
        FRetiring.Clear;
        if FCurrent <> nil then
          FCurrent.Seek(Command.Position);
      end;
    TKind.Close:
      begin
        ReleaseVoices;
        FError := ''
      end;
    TKind.Volume:
      begin
        FVolume := Command.Position / 1000000;
        if FCurrent <> nil then
          FCurrent.SetVolume(FVolume);
        if FPending <> nil then
          FPending.SetVolume(FVolume);
        for Voice in FRetiring do
          Voice.SetVolume(FVolume);
      end;
    TKind.Backend:
      begin
        FBackendKind := Command.BackendKind;
        if FCurrent <> nil then
          FCurrent.SetBackend(FBackendKind);
        if FPending <> nil then
          FPending.SetBackend(FBackendKind);
        for Voice in FRetiring do
          Voice.SetBackend(FBackendKind);
      end;
    TKind.Options:
      begin
        FLock.Acquire;
        try
          FOptions := Command.Options
        finally
          FLock.Release
        end;
      end;
  end;
end;

procedure TAudioPlayer.Update;
var
  State, PendingState: TAudioSnapshot;
  i: Integer;
begin
  if FPending <> nil then
  begin
    PendingState := FPending.Snapshot;
    if PendingState.State = TPlayerState.Failed then
    begin
      FError := PendingState.Error;
      FreeAndNil(FPending);
    end
    else if PendingState.State in [TPlayerState.Ready, TPlayerState.Paused] then
    begin
      if (FCurrent <> nil) and FOptions.Enabled and FAutoPlay and (FCurrent.Snapshot.State = TPlayerState.Playing) then
      begin
        FCurrent.FadeOutAndStop(FOptions.FadeOutMilliseconds);
        // Bound resource use if the caller switches faster than voices can fade.
        if FRetiring.Count >= 8 then
          FRetiring.Delete(0);
        FRetiring.Add(FCurrent);
        FCurrent := nil;
      end
      else
        FreeAndNil(FCurrent);
      FCurrent := FPending;
      FCurrentFileName := FPendingFileName;
      FPending := nil;
      if FOptions.Enabled then
        FCurrent.SetFadeIn(FOptions.FadeInMilliseconds)
      else
        FCurrent.SetFadeIn(0);
      if FAutoPlay then
        FCurrent.Play;
      if FRequestedPause then
        FCurrent.Pause;
    end;
  end;
  for i := FRetiring.Count - 1 downto 0 do
    if FRetiring[i].Snapshot.State in [TPlayerState.Paused, TPlayerState.Ended, TPlayerState.Failed] then
      FRetiring.Delete(i);
  State := Default(TAudioSnapshot);
  if FCurrent <> nil then
    State := FCurrent.Snapshot
  else if FPending <> nil then
    State := FPending.Snapshot
  else if FError <> '' then
    State.State := TPlayerState.Failed;
  if FError <> '' then
    State.Error := FError;
  if FCurrent <> nil then
    State.FileName := FCurrentFileName
  else if FPending <> nil then
    State.FileName := FPendingFileName;
  State.ActiveVoices := Ord((FCurrent <> nil) and (State.State = TPlayerState.Playing)) + FRetiring.Count;
  State.OpenSequence := FOpenSequence;
  State.Opening := FPending <> nil;
  State.Transitioning := State.Transitioning or (FRetiring.Count > 0);
  FLock.Acquire;
  try
    FSnapshot := State
  finally
    FLock.Release
  end;
end;

procedure TAudioPlayer.Run;
var
  Command: TCommand;
  HasCommand: Boolean;
begin
  try
    while not FWorker.Terminated do
    begin
      HasCommand := False;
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
        end;
        Update;
      except
        on E: Exception do
        begin
          ReleaseVoices;
          FError := E.ClassName + ': ' + E.Message;
          Update;
        end;
      end;
      if not HasCommand then
        FWake.WaitFor(2);
    end;
  finally
    ReleaseVoices
  end;
end;

end.

