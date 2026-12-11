unit FMXAudio.UI.OS.Windows;

interface

{$IFDEF MSWINDOWS}
uses
  System.Classes, FMXAudio.UI.OS, FMXAudio.UI.OS.Windows.Taskbar;

type
  // A private native window keeps SMTC independent of FMX handle recreation.
  // All WinRT objects live on one STA thread; only values/commands cross it.
  TWindowsAudioOSIntegration = class(TAudioOSIntegration)
  private
    FWorker: TThread;
    FTaskbar: TAudioWindowsTaskbar;
  public
    constructor Create;
    destructor Destroy; override;
    function Supported: Boolean; override;
    procedure SetActive(Value: Boolean); override;
    procedure SetMetadata(const Value: TAudioOSMetadata); override;
    procedure SetPlayback(const Value: TAudioOSPlayback); override;
    function RequestAudioFocus: Boolean; override;
    procedure AbandonAudioFocus; override;
    function PollCommand(out Command: TAudioOSCommand): Boolean; override;
    function Error: string; override;
    procedure SetWindowHandle(Value: NativeUInt); override;
  end;
{$ENDIF}

implementation

{$IFDEF MSWINDOWS}
uses
  System.SysUtils, System.SyncObjs, System.Math, System.Generics.Collections,
  System.Win.ComObj, System.Win.WinRT, Winapi.Windows, Winapi.Messages,
  Winapi.ActiveX, Winapi.WinRT, Winapi.Foundation, Winapi.CommonTypes,
  Winapi.Media, Winapi.Storage.Streams, FMXAudio.Types,
  FMXAudio.UI.OS.Windows.WinRT, FMXAudio.UI.OS.Windows.Identity;

type
  // SMTC callbacks can arrive on RPC threads. They own the queue, never a player
  // or backend pointer, so a late callback cannot dereference a destroyed host.
  IAudioAgileObject = interface(IUnknown)
    ['{94EA2B94-E9CC-49E0-C0FF-EE64CA8F5B90}']
  end;

  TCommandSink = class(TInterfacedObject, IAudioAgileObject, TypedEventHandler_2__ISystemMediaTransportControls__ISystemMediaTransportControlsButtonPressedEventArgs, TypedEventHandler_2__ISystemMediaTransportControls__ISystemMediaTransportControlsPlaybackPositionChangeRequestedEventArgs)
  private
    FLock: TCriticalSection;
    FQueue: TQueue<TAudioOSCommand>;
    FActive: Boolean;
    FActions: TAudioOSActions;
    procedure Push(Kind: TAudioOSCommandKind; Action: TAudioOSAction; Position: Int64 = 0);
  public
    constructor Create;
    destructor Destroy; override;
    procedure Configure(Active: Boolean; Actions: TAudioOSActions);
    function Poll(out Command: TAudioOSCommand): Boolean;
    procedure Invoke(sender: ISystemMediaTransportControls; args: ISystemMediaTransportControlsButtonPressedEventArgs); overload; safecall;
    procedure Invoke(sender: ISystemMediaTransportControls; args: IPlaybackPositionChangeRequestedEventArgs); overload; safecall;
  end;

  TWindowsWorker = class(TThread)
  private
    FLock: TCriticalSection;
    FReady, FWake: TEvent;
    FSink: TCommandSink;
    FButtons: TypedEventHandler_2__ISystemMediaTransportControls__ISystemMediaTransportControlsButtonPressedEventArgs;
    FSeek: TypedEventHandler_2__ISystemMediaTransportControls__ISystemMediaTransportControlsPlaybackPositionChangeRequestedEventArgs;
    FActive, FSupported: Boolean;
    FMetadata: TAudioOSMetadata;
    FPlayback: TAudioOSPlayback;
    FRevision: UInt64;
    FError: string;
    FIdentity: TAudioWindowsIdentity;
    procedure Run;
  protected
    procedure Execute; override;
  public
    constructor Create;
    destructor Destroy; override;
  end;

// Stock Windows shcore.dll; the IStream adapter retains the Delphi stream.
function CreateRandomAccessStreamOverStream(const Stream: IStream; Options: Integer; const IID: TGUID; out ResultStream): HRESULT; stdcall; external 'shcore.dll';

function Artwork(const Metadata: TAudioOSMetadata): IRandomAccessStreamReference;
var
  Source: TStream;
  Adapter: IStream;
  Random: IRandomAccessStream;
begin
  Result := nil;
  Source := nil;
  try
    if Length(Metadata.ArtworkData) > 0 then
      Source := TBytesStream.Create(Copy(Metadata.ArtworkData))
    else if (Metadata.ArtworkURI <> '') and FileExists(Metadata.ArtworkURI) then
      Source := TFileStream.Create(Metadata.ArtworkURI, fmOpenRead or fmShareDenyNone)
    else if Metadata.ArtworkURI <> '' then
    begin
      Result := TRandomAccessStreamReference.CreateFromUri(
        TUri.CreateUri(TWindowsString.Create(Metadata.ArtworkURI)));
      Exit;
    end;
    if Source = nil then
      Exit;
    Adapter := TStreamAdapter.Create(Source, soOwned);
    Source := nil;
    OleCheck(CreateRandomAccessStreamOverStream(Adapter, 0, IRandomAccessStream, Random));
    Result := TRandomAccessStreamReference.CreateFromStream(Random);
  finally
    Source.Free;
  end;
end;

constructor TCommandSink.Create;
begin
  inherited;
  FLock := TCriticalSection.Create;
  FQueue := TQueue<TAudioOSCommand>.Create;
end;

destructor TCommandSink.Destroy;
begin
  FQueue.Free;
  FLock.Free;
  inherited;
end;

procedure TCommandSink.Configure(Active: Boolean; Actions: TAudioOSActions);
begin
  FLock.Acquire;
  try
    FActive := Active;
    FActions := Actions;
    if not Active then
      FQueue.Clear;
  finally
    FLock.Release;
  end;
end;

procedure TCommandSink.Push(Kind: TAudioOSCommandKind; Action: TAudioOSAction; Position: Int64);
var
  Command: TAudioOSCommand;
begin
  FLock.Acquire;
  try
    if not FActive or not (Action in FActions) then
      Exit;
    Command.Kind := Kind;
    Command.Position := Position;
    // Do not grow indefinitely when the application stops consuming commands.
    if FQueue.Count < 128 then
      FQueue.Enqueue(Command);
  finally
    FLock.Release;
  end;
end;

function TCommandSink.Poll(out Command: TAudioOSCommand): Boolean;
begin
  FLock.Acquire;
  try
    Command := Default(TAudioOSCommand);
    Result := FQueue.Count > 0;
    if Result then
      Command := FQueue.Dequeue;
  finally
    FLock.Release;
  end;
end;

procedure TCommandSink.Invoke(sender: ISystemMediaTransportControls; args: ISystemMediaTransportControlsButtonPressedEventArgs);
begin
  case args.Button of
    SystemMediaTransportControlsButton.Play:
      Push(TAudioOSCommandKind.Play, TAudioOSAction.Play);
    SystemMediaTransportControlsButton.Pause:
      Push(TAudioOSCommandKind.Pause, TAudioOSAction.Pause);
    SystemMediaTransportControlsButton.Stop:
      Push(TAudioOSCommandKind.Stop, TAudioOSAction.Stop);
    SystemMediaTransportControlsButton.Next:
      Push(TAudioOSCommandKind.Next, TAudioOSAction.Next);
    SystemMediaTransportControlsButton.Previous:
      Push(TAudioOSCommandKind.Previous, TAudioOSAction.Previous);
  end;
end;

procedure TCommandSink.Invoke(sender: ISystemMediaTransportControls; args: IPlaybackPositionChangeRequestedEventArgs);
begin
  Push(TAudioOSCommandKind.Seek, TAudioOSAction.Seek,
    Max(Int64(0), args.RequestedPlaybackPosition.Duration div 10));
end;

constructor TWindowsWorker.Create;
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FLock := TCriticalSection.Create;
  FReady := TEvent.Create(nil, True, False, '');
  FWake := TEvent.Create(nil, False, False, '');
  FSink := TCommandSink.Create;
  FButtons := FSink;
  FSeek := FSink;
  FIdentity := AudioOSWindowsIdentity;
end;

destructor TWindowsWorker.Destroy;
begin
  Terminate;
  FWake.SetEvent;
  WaitFor;
  FButtons := nil;
  FSeek := nil;
  FWake.Free;
  FReady.Free;
  FLock.Free;
  inherited;
end;

procedure TWindowsWorker.Execute;
var
  Initialized: Boolean;
begin
  Initialized := False;
  try
    try
      OleCheck(RoInitialize(RO_INIT_SINGLETHREADED));
      Initialized := True;
      Run;
    except
      on E: Exception do
      begin
        FLock.Acquire;
        try
          FError := E.Message;
        finally
          FLock.Release;
        end;
      end;
    end;
  finally
    FSink.Configure(False, []);
    FReady.SetEvent;
    if Initialized then
      RoUninitialize;
  end;
end;

procedure TWindowsWorker.Run;
var
  Window: HWND;
  Factory: ISystemMediaTransportControlsInterop;
  Controls: ISystemMediaTransportControls;
  Controls2: ISystemMediaTransportControls2;
  Updater: ISystemMediaTransportControlsDisplayUpdater;
  Music2: IMusicDisplayProperties2;
  Timeline: ISystemMediaTransportControlsTimelineProperties;
  ButtonToken, SeekToken: EventRegistrationToken;
  ButtonsAdded, SeekAdded, Active, AppliedActive: Boolean;
  Metadata: TAudioOSMetadata;
  Playback, Previous: TAudioOSPlayback;
  Revision, AppliedRevision, LastTimeline: UInt64;
  Status: MediaPlaybackStatus;
  Time: TimeSpan;
  Message: TMsg;
  WakeHandle: THandle;
begin
  Window := CreateWindowEx(WS_EX_TOOLWINDOW or WS_EX_NOACTIVATE, 'STATIC',
    'FMXAudio media session', WS_POPUP, 0, 0, 0, 0, 0, 0, HInstance, nil);
  if Window = 0 then
    RaiseLastOSError;
  ButtonsAdded := False;
  SeekAdded := False;
  AppliedActive := False;
  AppliedRevision := High(UInt64);
  LastTimeline := 0;
  Previous := Default(TAudioOSPlayback);
  try
    ApplyAudioOSWindowsIdentity(Window, FIdentity);
    Factory := TSystemMediaTransportControlsInterop.Factory;
    OleCheck(Factory.GetForWindow(Window, ISystemMediaTransportControls, Controls));
    Controls2 := Controls as ISystemMediaTransportControls2;
    Updater := Controls.DisplayUpdater;
    Timeline := TSystemMediaTransportControlsTimelineProperties.Create;
    ButtonToken := Controls.add_ButtonPressed(FButtons);
    ButtonsAdded := True;
    SeekToken := Controls2.add_PlaybackPositionChangeRequested(FSeek);
    SeekAdded := True;
    Controls.IsEnabled := False;
    FSupported := True;
    FReady.SetEvent;
    WakeHandle := FWake.Handle;
    while not Terminated do
    begin
      while PeekMessage(Message, 0, 0, 0, PM_REMOVE) do
      begin
        TranslateMessage(Message);
        DispatchMessage(Message);
      end;
      FLock.Acquire;
      try
        Active := FActive;
        Metadata := FMetadata;
        Playback := FPlayback;
        Revision := FRevision;
      finally
        FLock.Release;
      end;
      if Active then
      begin
        if (Revision <> AppliedRevision) or not AppliedActive then
        begin
          Updater.ClearAll;
          Updater.&Type := MediaPlaybackType.Music;
          Updater.AppMediaId := TWindowsString.Create(Metadata.MediaID);
          Updater.MusicProperties.Title := TWindowsString.Create(Metadata.Title);
          Updater.MusicProperties.Artist := TWindowsString.Create(Metadata.Artist);
          if Supports(Updater.MusicProperties, IMusicDisplayProperties2, Music2) then
            Music2.put_AlbumTitle(TWindowsString.Create(Metadata.Album));
          // Artwork is optional; an unreadable cover must not stop audio.
          try
            Updater.Thumbnail := Artwork(Metadata);
          except
            Updater.Thumbnail := nil;
          end;
          Updater.Update;
          AppliedRevision := Revision;
        end;
        if not AppliedActive or (Playback.Actions <> Previous.Actions) then
        begin
          Controls.IsPlayEnabled := TAudioOSAction.Play in Playback.Actions;
          Controls.IsPauseEnabled := TAudioOSAction.Pause in Playback.Actions;
          Controls.IsStopEnabled := TAudioOSAction.Stop in Playback.Actions;
          Controls.IsNextEnabled := TAudioOSAction.Next in Playback.Actions;
          Controls.IsPreviousEnabled := TAudioOSAction.Previous in Playback.Actions;
        end;
        case Playback.State of
          TPlayerState.Playing:
            Status := MediaPlaybackStatus.Playing;
          TPlayerState.Paused:
            Status := MediaPlaybackStatus.Paused;
          TPlayerState.Closed:
            Status := MediaPlaybackStatus.Closed;
        else
          Status := MediaPlaybackStatus.Stopped;
        end;
        if Playback.Buffering then
          Status := MediaPlaybackStatus.Changing;
        if not AppliedActive or (Playback.State <> Previous.State)
          or (Playback.Buffering <> Previous.Buffering) then
        begin
          Controls.PlaybackStatus := Status;
          Controls2.put_PlaybackRate(IfThen(Status = MediaPlaybackStatus.Playing, 1.0, 0.0));
        end;
        if (GetTickCount64 - LastTimeline >= 500) or not AppliedActive
          or (Playback.State <> Previous.State) or (Playback.Actions <> Previous.Actions)
          or (Abs(Playback.Position - Previous.Position) > 1000000) then
        begin
          Time.Duration := 0;
          Timeline.StartTime := Time;
          Timeline.MinSeekTime := Time;
          // Live sources have no duration. Keep a valid timeline while exposing
          // a zero-width seek range; Windows must not infer seekability.
          Time.Duration := Min(Max(Max(Int64(0), Metadata.Duration), Playback.Position), High(Int64) div 10) * 10;
          Timeline.EndTime := Time;
          if TAudioOSAction.Seek in Playback.Actions then
            Timeline.MaxSeekTime := Time;
          Time.Duration := Min(Max(Int64(0), Playback.Position), High(Int64) div 10) * 10;
          Timeline.Position := Time;
          if not (TAudioOSAction.Seek in Playback.Actions) then
          begin
            Timeline.MinSeekTime := Time;
            Timeline.MaxSeekTime := Time;
          end;
          Controls2.UpdateTimelineProperties(Timeline);
          LastTimeline := GetTickCount64;
        end;
      end;
      if Active <> AppliedActive then
      begin
        Controls.IsEnabled := Active;
        if not Active then
        begin
          Controls.PlaybackStatus := MediaPlaybackStatus.Closed;
          Updater.ClearAll;
          Updater.Update;
        end;
        AppliedActive := Active;
      end;
      Previous := Playback;
      MsgWaitForMultipleObjects(1, WakeHandle, False, 50, QS_ALLINPUT);
    end;
  finally
    FSink.Configure(False, []);
    // Revoke both handlers before releasing WinRT and the owning window.
    if Controls <> nil then
    begin
      try
        Controls.IsEnabled := False;
      except
      end;
      if ButtonsAdded then
      try
        Controls.remove_ButtonPressed(ButtonToken);
      except
      end;
      if SeekAdded then
      try
        Controls2.remove_PlaybackPositionChangeRequested(SeekToken);
      except
      end;
    end;
    Timeline := nil;
    Music2 := nil;
    Updater := nil;
    Controls2 := nil;
    Controls := nil;
    Factory := nil;
    ClearAudioOSWindowsIdentity(Window);
    DestroyWindow(Window);
  end;
end;

constructor TWindowsAudioOSIntegration.Create;
begin
  inherited;
  FWorker := TWindowsWorker.Create;
  FWorker.Start;
  TWindowsWorker(FWorker).FReady.WaitFor(INFINITE);
  var Sink := TWindowsWorker(FWorker).FSink;
  var KeepAlive := TWindowsWorker(FWorker).FButtons;
  FTaskbar := TAudioWindowsTaskbar.Create(
    procedure(Command: TAudioOSCommand)
    begin
      if KeepAlive = nil then
        Exit;
      case Command.Kind of
        TAudioOSCommandKind.Previous:
          Sink.Push(Command.Kind, TAudioOSAction.Previous);
        TAudioOSCommandKind.Next:
          Sink.Push(Command.Kind, TAudioOSAction.Next);
        TAudioOSCommandKind.Play:
          Sink.Push(Command.Kind, TAudioOSAction.Play);
        TAudioOSCommandKind.Pause:
          Sink.Push(Command.Kind, TAudioOSAction.Pause);
      end;
    end);
end;

destructor TWindowsAudioOSIntegration.Destroy;
begin
  FTaskbar.Free;
  FWorker.Free;
  inherited;
end;

function TWindowsAudioOSIntegration.Supported: Boolean;
begin
  Result := TWindowsWorker(FWorker).FSupported;
end;

procedure TWindowsAudioOSIntegration.SetActive(Value: Boolean);
var
  W: TWindowsWorker;
begin
  W := TWindowsWorker(FWorker);
  W.FLock.Acquire;
  try
    W.FActive := Value;
    W.FSink.Configure(Value, W.FPlayback.Actions);
  finally
    W.FLock.Release;
  end;
  W.FWake.SetEvent;
  FTaskbar.SetActive(Value);
end;

procedure TWindowsAudioOSIntegration.SetMetadata(const Value: TAudioOSMetadata);
var
  W: TWindowsWorker;
begin
  W := TWindowsWorker(FWorker);
  W.FLock.Acquire;
  try
    W.FMetadata := Value;
    W.FMetadata.ArtworkData := Copy(Value.ArtworkData);
    Inc(W.FRevision);
  finally
    W.FLock.Release;
  end;
  W.FWake.SetEvent;
end;

procedure TWindowsAudioOSIntegration.SetPlayback(const Value: TAudioOSPlayback);
var
  W: TWindowsWorker;
begin
  W := TWindowsWorker(FWorker);
  W.FLock.Acquire;
  try
    W.FPlayback := Value;
    W.FSink.Configure(W.FActive, Value.Actions);
  finally
    W.FLock.Release;
  end;
  W.FWake.SetEvent;
  FTaskbar.SetPlayback(Value);
end;

procedure TWindowsAudioOSIntegration.SetWindowHandle(Value: NativeUInt);
begin
  FTaskbar.SetWindowHandle(Value);
end;

function TWindowsAudioOSIntegration.RequestAudioFocus: Boolean;
begin
  // Windows shared-mode audio has no Android-style exclusive focus request.
  Result := Supported and (Error = '');
end;

procedure TWindowsAudioOSIntegration.AbandonAudioFocus;
begin
end;

function TWindowsAudioOSIntegration.PollCommand(out Command: TAudioOSCommand): Boolean;
begin
  Result := TWindowsWorker(FWorker).FSink.Poll(Command);
end;

function TWindowsAudioOSIntegration.Error: string;
var
  W: TWindowsWorker;
begin
  W := TWindowsWorker(FWorker);
  W.FLock.Acquire;
  try
    Result := W.FError;
  finally
    W.FLock.Release;
  end;
end;
{$ENDIF}

end.

