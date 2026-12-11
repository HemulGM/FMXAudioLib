unit FMXAudio.UI.Player;

interface

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.Diagnostics,
  FMXAudio.Types, FMXAudio.Player, FMXAudio.UI.OS;

type
  // Owns the OS integration, borrows Player. Free before Player. No FMX timers.
  // Use these transport methods (including Open(..., False) internally) so that
  // every playback start waits for foreground-service readiness and audio focus.
  TAudioOSPlayer = class
  private
    type
      TWorker = class(TThread)
      private
        FOwner: TAudioOSPlayer;
      protected
        procedure Execute; override;
      public
        constructor Create(Owner: TAudioOSPlayer);
      end;

      TArtworkWorker = class(TThread)
      private
        FOwner: TAudioOSPlayer;
      protected
        procedure Execute; override;
      public
        constructor Create(Owner: TAudioOSPlayer);
      end;
  private
    FPlayer: TAudioPlayer;
    FOS: TAudioOSIntegration;
    FLock: TCriticalSection;
    FWake: TEvent;
    FWorker: TWorker;
    FArtworkWorker: TArtworkWorker;
    FArtworkWake: TEvent;
    FArtworkFileName: string;
    FArtworkGeneration: UInt64;
    FMetadata, FPublishedMetadata: TAudioOSMetadata;
    FPendingPlay, FActive, FMetadataPublished, FWaitingOpen, FClosing: Boolean;
    FExpectedFileName: string;
    FOpenSequence: UInt64;
    FPlayWatch: TStopwatch;
    FLastState: TPlayerState;
    FError: string;
    FOnNavigate: TProc<Integer>;
    FOnEnded: TProc;
    FNavigationPending: Integer;
    FIntegrationEnabled, FRunning: Boolean;
    FWindowHandle: NativeUInt;
    function GetIntegrationEnabled: Boolean;
    procedure SetIntegrationEnabled(Value: Boolean);
    procedure BeginPlay;
    procedure Handle(const Command: TAudioOSCommand);
    procedure Tick;
    procedure QueueNavigate(Direction: Integer);
    procedure NavigationFinished;
    procedure PublishOpening;
    function GetError: string;
  public
    // A supplied Integration is owned as well; useful for platform hosts/tests.
    constructor Create(Player: TAudioPlayer; Integration: TAudioOSIntegration = nil; IntegrationEnabled: Boolean = True);
    destructor Destroy; override;
    procedure Open(const FileName: string; const Metadata: TAudioOSMetadata);
    procedure SetMetadata(const Metadata: TAudioOSMetadata);
    procedure Play;
    procedure Pause;
    procedure Stop;
    procedure Close;
    procedure SetWindowHandle(Value: NativeUInt);
    // Does not mute audio. Disables OS metadata/commands/focus/notifications.
    // With a native host window attached, change this on its window thread.
    property IntegrationEnabled: Boolean read GetIntegrationEnabled write SetIntegrationEnabled;
    // Assign before starting. Events run on the Delphi main thread via Queue,
    // independently of FMX timers; queued calls are removed during destruction.
    property OnNavigate: TProc<Integer> read FOnNavigate write FOnNavigate;
    property OnEnded: TProc read FOnEnded write FOnEnded;
    property Error: string read GetError;
  end;

implementation

uses
  FMXAudio.Engine, FMXAudio.UI.Artwork;

constructor TAudioOSPlayer.TArtworkWorker.Create(Owner: TAudioOSPlayer);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FOwner := Owner;
end;

procedure TAudioOSPlayer.TArtworkWorker.Execute;
var
  FileName: string;
  Generation: UInt64;
  Data: TBytes;
begin
  while not Terminated do
  begin
    FOwner.FArtworkWake.WaitFor(INFINITE);
    if Terminated then
      Exit;
    FOwner.FLock.Acquire;
    try
      FileName := FOwner.FArtworkFileName;
      Generation := FOwner.FArtworkGeneration;
    finally
      FOwner.FLock.Release;
    end;
    if (FileName = '') or not TryReadAudioArtwork(FileName, Data) then
      Continue;
    FOwner.FLock.Acquire;
    try
      if not Terminated and not FOwner.FClosing
        and (Generation = FOwner.FArtworkGeneration) then
      begin
        FOwner.FMetadata.ArtworkData := Data;
        FOwner.FMetadataPublished := False;
        FOwner.FWake.SetEvent;
      end;
    finally
      FOwner.FLock.Release;
    end;
  end;
end;

constructor TAudioOSPlayer.TWorker.Create(Owner: TAudioOSPlayer);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FOwner := Owner;
end;

procedure TAudioOSPlayer.TWorker.Execute;
begin
  while not Terminated do
  begin
    FOwner.FLock.Acquire;
    try
      try
        FOwner.Tick;
      except
        on E: Exception do
        begin
          FOwner.FError := E.Message;
          FOwner.FPendingPlay := False;
          FOwner.FRunning := False;
          FOwner.FPlayer.Pause;
          FOwner.FActive := False;
          // Cleanup errors must not escape the worker or hide the original error.
          if FOwner.FIntegrationEnabled and (FOwner.FOS <> nil) then
          try
            FOwner.FOS.SetActive(False);
          except
          end;
        end;
      end;
    finally
      FOwner.FLock.Release;
    end;
    FOwner.FWake.WaitFor(50);
  end;
end;

constructor TAudioOSPlayer.Create(Player: TAudioPlayer; Integration: TAudioOSIntegration; IntegrationEnabled: Boolean);
begin
  inherited Create;
  if Player = nil then
    raise EArgumentNilException.Create('Audio player is nil');
  FPlayer := Player;
  FLock := TCriticalSection.Create;
  FWake := TEvent.Create(nil, False, False, '');
  FArtworkWake := TEvent.Create(nil, False, False, '');
  FOS := Integration;
  FIntegrationEnabled := IntegrationEnabled;
  if (FOS = nil) and IntegrationEnabled then
    FOS := CreateAudioOSIntegration;
  FWorker := TWorker.Create(Self);
  FArtworkWorker := TArtworkWorker.Create(Self);
  FWorker.Start;
  FArtworkWorker.Start;
end;

destructor TAudioOSPlayer.Destroy;
begin
  // WaitFor on the main thread may itself run CheckSynchronize. Invalidate
  // callbacks before waiting, then remove any remaining queued work.
  FClosing := True;
  if FArtworkWorker <> nil then
  begin
    FArtworkWorker.Terminate;
    FArtworkWake.SetEvent;
  end;
  if FWorker <> nil then
  begin
    FWorker.Terminate;
    FWake.SetEvent;
    FWorker.WaitFor;
    TThread.RemoveQueuedEvents(FWorker);
    FWorker.Free;
  end;
  if FArtworkWorker <> nil then
  begin
    FArtworkWorker.WaitFor;
    FArtworkWorker.Free;
  end;
  // Do not leave native audio running after its foreground owner disappears.
  if FPlayer <> nil then
    FPlayer.Pause;
  FOS.Free;
  FArtworkWake.Free;
  FWake.Free;
  FLock.Free;
  inherited;
end;

procedure TAudioOSPlayer.BeginPlay;
begin
  FRunning := True;
  FPendingPlay := True;
  FPlayWatch := TStopwatch.StartNew;
  FError := '';
end;

function TAudioOSPlayer.GetIntegrationEnabled: Boolean;
begin
  FLock.Acquire;
  try
    Result := FIntegrationEnabled;
  finally
    FLock.Release;
  end;
end;

procedure TAudioOSPlayer.SetIntegrationEnabled(Value: Boolean);
begin
  FLock.Acquire;
  try
    if Value = FIntegrationEnabled then
      Exit;
    if Value then
    begin
      if FOS = nil then
        FOS := CreateAudioOSIntegration;
      var Discard: TAudioOSCommand;
      while FOS.PollCommand(Discard) do
        ;
      FOS.SetWindowHandle(FWindowHandle);
      // Android requires foreground promotion/focus before resuming audio.
      if FPlayer.Snapshot.State = TPlayerState.Playing then
      begin
        FPlayer.Pause;
        BeginPlay;
      end;
    end
    else if FOS <> nil then
    begin
      FOS.SetActive(False);
      FOS.AbandonAudioFocus;
      FOS.SetWindowHandle(0);
      // Discard commands accepted before deactivation, including test/host backends.
      var Discard: TAudioOSCommand;
      while FOS.PollCommand(Discard) do
        ;
    end;
    FIntegrationEnabled := Value;
    FActive := False;
    FMetadataPublished := False;
    FError := '';
  finally
    FLock.Release;
  end;
  FWake.SetEvent;
end;

procedure TAudioOSPlayer.SetWindowHandle(Value: NativeUInt);
begin
  FLock.Acquire;
  try
    FWindowHandle := Value;
    if (FOS <> nil) and (FIntegrationEnabled or (Value = 0)) then
      FOS.SetWindowHandle(Value);
  finally
    FLock.Release;
  end;
end;

procedure TAudioOSPlayer.Open(const FileName: string; const Metadata: TAudioOSMetadata);
begin
  FLock.Acquire;
  try
    FMetadata := Metadata;
    FMetadata.ArtworkData := Copy(Metadata.ArtworkData);
    Inc(FArtworkGeneration);
    FArtworkFileName := '';
    if (Length(Metadata.ArtworkData) = 0) and (Metadata.ArtworkURI = '') then
      FArtworkFileName := FileName;
    FArtworkWake.SetEvent;
    FMetadataPublished := False;
    FLastState := TPlayerState.Closed;
    FOpenSequence := FPlayer.OpenAsync(FileName, False);
    FExpectedFileName := FileName;
    FWaitingOpen := True;
    BeginPlay;
  finally
    FLock.Release;
  end;
  FWake.SetEvent;
end;

procedure TAudioOSPlayer.SetMetadata(const Metadata: TAudioOSMetadata);
begin
  FLock.Acquire;
  try
    FMetadata := Metadata;
    FMetadata.ArtworkData := Copy(Metadata.ArtworkData);
    Inc(FArtworkGeneration); // Explicit metadata supersedes a pending tag read.
    FArtworkFileName := '';
    FMetadataPublished := False;
  finally
    FLock.Release;
  end;
  FWake.SetEvent;
end;

procedure TAudioOSPlayer.Play;
begin
  FLock.Acquire;
  try
    BeginPlay;
  finally
    FLock.Release;
  end;
  FWake.SetEvent;
end;

procedure TAudioOSPlayer.Pause;
begin
  FLock.Acquire;
  try
    FPendingPlay := False;
    FPlayer.Pause;
  finally
    FLock.Release;
  end;
end;

procedure TAudioOSPlayer.Stop;
begin
  FLock.Acquire;
  try
    FPendingPlay := False;
    FRunning := False;
    FPlayer.Stop;
    if FIntegrationEnabled and (FOS <> nil) then
      FOS.SetActive(False);
    FActive := False;
  finally
    FLock.Release;
  end;
end;

procedure TAudioOSPlayer.Close;
begin
  Stop;
  FLock.Acquire;
  try
    Inc(FArtworkGeneration);
    FArtworkFileName := '';
    FPlayer.Close;
  finally
    FLock.Release;
  end;
end;

procedure TAudioOSPlayer.QueueNavigate(Direction: Integer);
begin
  if Assigned(FOnNavigate) then
  begin
    Inc(FNavigationPending);
    TThread.Queue(FWorker,
      procedure
      begin
        try
          if not FClosing and Assigned(FOnNavigate) then
            FOnNavigate(Direction);
        finally
          NavigationFinished;
        end;
      end);
  end;
end;

procedure TAudioOSPlayer.NavigationFinished;
begin
  FLock.Acquire;
  try
    Dec(FNavigationPending);
  finally
    FLock.Release;
  end;
  FWake.SetEvent;
end;

procedure TAudioOSPlayer.PublishOpening;
var
  Playback: TAudioOSPlayback;
begin
  if not FIntegrationEnabled or not FActive then
    Exit;
  if not FMetadataPublished then
  begin
    FOS.SetMetadata(FMetadata);
    FMetadataPublished := True;
    FPublishedMetadata := FMetadata;
  end;
  Playback := Default(TAudioOSPlayback);
  Playback.State := TPlayerState.Ready;
  Playback.Buffering := FPendingPlay;
  Playback.Actions := [TAudioOSAction.Play, TAudioOSAction.Pause, TAudioOSAction.Stop];
  if Assigned(FOnNavigate) then
    Playback.Actions := Playback.Actions + [TAudioOSAction.Next, TAudioOSAction.Previous];
  FOS.SetPlayback(Playback);
end;

procedure TAudioOSPlayer.Handle(const Command: TAudioOSCommand);
begin
  case Command.Kind of
    TAudioOSCommandKind.Play:
      BeginPlay;
    TAudioOSCommandKind.Pause, TAudioOSCommandKind.FocusLossTransient, TAudioOSCommandKind.FocusDuck, TAudioOSCommandKind.BecomingNoisy:
      begin
        FPendingPlay := False;
        FPlayer.Pause;
      end;
    TAudioOSCommandKind.Stop:
      begin
        FPendingPlay := False;
        FRunning := False;
        FPlayer.Stop;
        FOS.SetActive(False);
        FActive := False;
      end;
    TAudioOSCommandKind.FocusLoss:
      begin
        FPendingPlay := False;
        FPlayer.Pause;
        FOS.AbandonAudioFocus;
      end;
    TAudioOSCommandKind.Seek:
      if FPlayer.Snapshot.Seekable and not FPlayer.Snapshot.IsNetwork then
        FPlayer.Seek(Command.Position);
    TAudioOSCommandKind.Next:
      QueueNavigate(1);
    TAudioOSCommandKind.Previous:
      QueueNavigate(-1);
  end;
end;

procedure TAudioOSPlayer.Tick;
var
  Command: TAudioOSCommand;
  Snapshot: TAudioSnapshot;
  Playback: TAudioOSPlayback;
  Metadata: TAudioOSMetadata;
  EndSequence: UInt64;
begin
  if FIntegrationEnabled then
    while FOS.PollCommand(Command) do
      Handle(Command);
  if FActive and (FOS.Error <> '') then
    raise EPlayerError.Create(FOS.Error);
  Snapshot := FPlayer.Snapshot;
  if FWaitingOpen and (Snapshot.OpenSequence = FOpenSequence) and not Snapshot.Opening then
  begin
    if Snapshot.Error <> '' then
      raise EPlayerError.Create(Snapshot.Error);
    if (Snapshot.State in [TPlayerState.Ready, TPlayerState.Paused])
      and SameFileName(Snapshot.FileName, FExpectedFileName) then
      FWaitingOpen := False;
  end;
  if FPendingPlay then
  begin
    if not FIntegrationEnabled then
    begin
      if not FWaitingOpen then
      begin
        FPendingPlay := False;
        FPlayer.Play;
      end;
    end
    else
    begin
      if not FActive then
      begin
        FOS.SetActive(True);
        FActive := True;
        FMetadataPublished := False;
        FOS.SetMetadata(FMetadata);
        Playback := Default(TAudioOSPlayback);
        Playback.State := TPlayerState.Ready;
        Playback.Actions := [TAudioOSAction.Play, TAudioOSAction.Pause, TAudioOSAction.Stop];
        if Assigned(FOnNavigate) then
          Playback.Actions := Playback.Actions + [TAudioOSAction.Next, TAudioOSAction.Previous];
        FOS.SetPlayback(Playback);
      end;
      if FOS.RequestAudioFocus then
      begin
        if not FWaitingOpen then
        begin
          FPendingPlay := False;
          FPlayer.Play;
        end;
      end
      else if FPlayWatch.ElapsedMilliseconds >= 5000 then
        raise EPlayerError.Create('OS playback activation/audio focus was not granted within 5 seconds');
    end;
  end;

  if not FRunning then
    Exit;
  if FWaitingOpen then
  begin
    PublishOpening;
    Exit;
  end;
  Snapshot := FPlayer.Snapshot;
  if FIntegrationEnabled and FActive then
  begin
    Metadata := FMetadata;
    Metadata.Duration := Snapshot.Duration;
    if Snapshot.IsNetwork then
    begin
      if Snapshot.Network.StreamTitle <> '' then
        Metadata.Title := Snapshot.Network.StreamTitle;
      if Snapshot.Network.StationName <> '' then
        Metadata.Artist := Snapshot.Network.StationName;
    end;
    if not FMetadataPublished or (Metadata.Title <> FPublishedMetadata.Title)
      or (Metadata.Artist <> FPublishedMetadata.Artist) or (Metadata.Duration <> FPublishedMetadata.Duration) then
    begin
      FOS.SetMetadata(Metadata);
      FPublishedMetadata := Metadata;
      FMetadataPublished := True;
    end;
    Playback := Default(TAudioOSPlayback);
    Playback.State := Snapshot.State;
    Playback.Position := Snapshot.Position;
    Playback.Actions := [TAudioOSAction.Play, TAudioOSAction.Pause, TAudioOSAction.Stop];
    if Snapshot.Seekable and not Snapshot.IsNetwork then
      Include(Playback.Actions, TAudioOSAction.Seek);
    if Assigned(FOnNavigate) then
      Playback.Actions := Playback.Actions + [TAudioOSAction.Next, TAudioOSAction.Previous];
    FOS.SetPlayback(Playback);
  end;
  if (Snapshot.State = TPlayerState.Ended) and (FLastState <> TPlayerState.Ended)
    and (FNavigationPending = 0) and Assigned(FOnEnded) then
  begin
    EndSequence := FOpenSequence;
    Inc(FNavigationPending);
    TThread.Queue(FWorker,
      procedure
      begin
        try
          if not FClosing and (FOpenSequence = EndSequence) and Assigned(FOnEnded) then
            FOnEnded;
        finally
          NavigationFinished;
        end;
      end);
  end;
  FLastState := Snapshot.State;
  if not FPendingPlay and (FNavigationPending = 0)
    and (Snapshot.State in [TPlayerState.Ended, TPlayerState.Failed]) then
  begin
    if FIntegrationEnabled and (FOS <> nil) then
      FOS.SetActive(False);
    FActive := False;
    FRunning := False;
  end;
end;

function TAudioOSPlayer.GetError: string;
begin
  FLock.Acquire;
  try
    Result := FError;
  finally
    FLock.Release;
  end;
end;

end.

