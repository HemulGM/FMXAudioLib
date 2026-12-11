unit FMXAudio.UI.OS.Windows.Taskbar;

interface

{$IFDEF MSWINDOWS}
uses
  System.SysUtils, System.SyncObjs, System.Generics.Collections, Winapi.Windows,
  Winapi.ShlObj, FMXAudio.UI.OS;

const
  AUDIO_THUMB_PREVIOUS = $A701;
  AUDIO_THUMB_PLAY_PAUSE = $A702;
  AUDIO_THUMB_NEXT = $A703;

// Resolve the Shell representative of an owned window (including FMX forms).
function AudioWindowsTaskbarWindow(Value: HWND): HWND;

type
  // Attach/detach/free on the HWND thread. Playback/active updates are thread-safe.
  // The callback only feeds the backend's command queue, never application code.
  TAudioWindowsTaskbar = class
  private
    FLock: TCriticalSection;
    FWindow: HWND;
    FActive, FPosted, FAdded, FReady, FUninitialize: Boolean;
    FPlayback: TAudioOSPlayback;
    FTaskbar: ITaskbarList3;
    FIcons: TDictionary<string, HICON>;
    FEnqueue: TProc<TAudioOSCommand>;
    FError: string;
    function LoadButtonIcon(const Name: string; Size: Integer): HICON;
    procedure Schedule;
    procedure Refresh;
    procedure Disconnected;
    function MessageReceived(Message: UINT; WParam: WPARAM; LParam: LPARAM): Boolean;
  protected
    // Overridable for deterministic tests of the actual native hook/lifecycle.
    function Publish(AddButtons: Boolean; const Buttons: TArray<TThumbButton>): HRESULT; virtual;
  public
    constructor Create(const Enqueue: TProc<TAudioOSCommand>);
    destructor Destroy; override;
    procedure SetWindowHandle(Value: HWND);
    procedure SetActive(Value: Boolean);
    procedure SetPlayback(const Value: TAudioOSPlayback);
    property Error: string read FError;
  end;
{$ENDIF}

implementation

{$IFDEF MSWINDOWS}
{$R 'res\windows\fmxaudio-taskbar.res'}

uses
  System.Classes, System.Math, System.Win.ComObj, System.Win.Registry,
  Winapi.Messages, Winapi.CommCtrl, Winapi.ActiveX, FMXAudio.Types;

var
  UpdateMessage, TaskbarCreatedMessage: UINT;

const
  InstalledProperty = 'FMXAudio.ThumbnailToolbar.Installed.1';
  OwnerProperty = 'FMXAudio.ThumbnailToolbar.Owner.1';
  MSGFLT_ALLOW = 1;

// Stock Win7+ API missing from this Delphi RTL declaration set.
function ChangeWindowMessageFilterEx(Window: HWND; Message: UINT; Action: DWORD; ChangeInfo: Pointer): BOOL; stdcall; external 'user32.dll';

function ThumbnailWindowProc(Window: HWND; Message: UINT; WParam: WParam; LParam: LParam; SubclassID: UINT_PTR; RefData: DWORD_PTR): LRESULT; stdcall;
var
  Toolbar: TAudioWindowsTaskbar;
begin
  Toolbar := TAudioWindowsTaskbar(Pointer(RefData));
  try
    if Message = WM_NCDESTROY then
    begin
      RemoveWindowSubclass(Window, ThumbnailWindowProc, SubclassID);
      RemoveProp(Window, InstalledProperty);
      RemoveProp(Window, OwnerProperty);
      Toolbar.Disconnected;
    end
    else if Toolbar.MessageReceived(Message, WParam, LParam) then
      Exit(0);
  except
    // Never unwind Delphi exceptions through the native window dispatcher.
    on E: Exception do
      Toolbar.FError := E.Message;
  end;
  Result := DefSubclassProc(Window, Message, WParam, LParam);
end;

function DarkTheme: Boolean;
var
  Registry: TRegistry;
begin
  Result := False;
  Registry := TRegistry.Create(KEY_READ);
  try
    if Registry.OpenKeyReadOnly('Software\Microsoft\Windows\CurrentVersion\Themes\Personalize')
      and Registry.ValueExists('AppsUseLightTheme') then
      Result := Registry.ReadInteger('AppsUseLightTheme') = 0;
  finally
    Registry.Free;
  end;
end;

function AudioWindowsTaskbarWindow(Value: HWND): HWND;
begin
  Result := Value;
  // An explicit APPWINDOW has its own Shell button. Otherwise its owner is
  // represented on the taskbar: FMX's visible form is owned by TFMAppClass.
  while (Result <> 0) and ((GetWindowLong(Result, GWL_EXSTYLE) and WS_EX_APPWINDOW) = 0) do
  begin
    var Owner := GetWindow(Result, GW_OWNER);
    if Owner = 0 then
      Break;
    Result := Owner;
  end;
end;

function TAudioWindowsTaskbar.LoadButtonIcon(const Name: string; Size: Integer): HICON;
type
  TIconEntry = packed record
    Width, Height, Colors, Reserved: Byte;
    Planes, BitCount: Word;
    Bytes, Offset: Cardinal;
  end;
var
  Stream: TResourceStream;
  Header: array[0..2] of Word;
  Entry, Best: TIconEntry;
  Score, BestScore, Width: Integer;
  Key: string;
begin
  Key := Name + IntToStr(Size);
  if FIcons.TryGetValue(Key, Result) then
    Exit;
  // ICO files deliberately live in RCDATA. RT_GROUP_ICON would change Shell's
  // icon index 0 and introduce host RT_ICON ID collisions when units are linked.
  Stream := TResourceStream.Create(FindHInstance(@ThumbnailWindowProc), Name, RT_RCDATA);
  try
    Stream.ReadBuffer(Header, SizeOf(Header));
    if (Header[0] <> 0) or (Header[1] <> 1) or (Header[2] = 0)
      or (6 + Integer(Header[2]) * SizeOf(Entry) > Stream.Size) then
      raise EStreamError.Create('Invalid thumbnail ICO directory');
    Best := Default(TIconEntry);
    BestScore := MaxInt;
    for var Index := 1 to Header[2] do
    begin
      Stream.ReadBuffer(Entry, SizeOf(Entry));
      Width := Entry.Width;
      if Width = 0 then
        Width := 256;
      Score := Abs(Width - Size);
      if Width < Size then
        Inc(Score, 256);
      if Score < BestScore then
      begin
        Best := Entry;
        BestScore := Score;
      end;
    end;
    if (Best.Bytes = 0) or (Best.Offset < Cardinal(Stream.Position))
      or (UInt64(Best.Offset) + Best.Bytes > UInt64(Stream.Size)) then
      raise EStreamError.Create('Invalid thumbnail ICO image');
    Result := CreateIconFromResourceEx(PByte(NativeUInt(Stream.Memory) + Best.Offset),
      Best.Bytes, True, $00030000, Size, Size, LR_DEFAULTCOLOR);
    if Result = 0 then
      RaiseLastOSError;
    FIcons.Add(Key, Result);
  finally
    Stream.Free;
  end;
end;

constructor TAudioWindowsTaskbar.Create(const Enqueue: TProc<TAudioOSCommand>);
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FIcons := TDictionary<string, HICON>.Create;
  FEnqueue := Enqueue;
end;

destructor TAudioWindowsTaskbar.Destroy;
begin
  SetWindowHandle(0);
  FEnqueue := nil;
  if FIcons <> nil then
    for var Icon in FIcons.Values do
      DestroyIcon(Icon);
  FIcons.Free;
  FLock.Free;
  inherited;
end;

procedure TAudioWindowsTaskbar.Disconnected;
begin
  FLock.Acquire;
  try
    FWindow := 0;
    FPosted := False;
    FAdded := False;
    FReady := False;
  finally
    FLock.Release;
  end;
  FTaskbar := nil;
  if FUninitialize then
  begin
    FUninitialize := False;
    CoUninitialize;
  end;
end;

procedure TAudioWindowsTaskbar.SetWindowHandle(Value: HWND);
var
  ProcessID: DWORD;
  Controls: TInitCommonControlsEx;
begin
  Value := AudioWindowsTaskbarWindow(Value);
  if FWindow <> 0 then
    if GetWindowThreadProcessId(FWindow, nil) <> GetCurrentThreadId then
      raise EArgumentException.Create('Detach thumbnail toolbar on the window thread');
  if Value <> 0 then
    if (GetWindowThreadProcessId(Value, @ProcessID) <> GetCurrentThreadId)
      or (ProcessID <> GetCurrentProcessId) then
      raise EArgumentException.Create('Thumbnail toolbar requires an owned HWND on this thread');
  if Value = FWindow then
  begin
    if Value <> 0 then
    begin
      FReady := FReady or IsWindowVisible(Value);
      Refresh;
    end;
    Exit;
  end;
  if FWindow <> 0 then
  begin
    // Windows cannot remove a toolbar. Hide its complete fixed button set.
    FLock.Acquire;
    var WasActive := FActive;
    try
      FActive := False;
    finally
      FLock.Release;
    end;
    Refresh;
    FLock.Acquire;
    try
      FActive := WasActive;
    finally
      FLock.Release;
    end;
    RemoveWindowSubclass(FWindow, ThumbnailWindowProc, NativeUInt(Self));
    RemoveProp(FWindow, OwnerProperty);
    Disconnected;
  end;
  if Value = 0 then
    Exit;
  if GetProp(Value, OwnerProperty) <> 0 then
    raise EArgumentException.Create('This HWND already owns an audio thumbnail toolbar');
  FUninitialize := Succeeded(CoInitializeEx(nil, COINIT_APARTMENTTHREADED));
  // The RTL subclass wrappers require their ComCtl32 module cache to be primed,
  // including in non-VCL hosts and console tests.
  InitCommonControls;
  Controls.dwSize := SizeOf(Controls);
  Controls.dwICC := ICC_STANDARD_CLASSES;
  InitCommonControlsEx(Controls);
  // Explorer may run at a lower integrity level than the host application.
  ChangeWindowMessageFilterEx(Value, TaskbarCreatedMessage, MSGFLT_ALLOW, nil);
  if not SetWindowSubclass(Value, ThumbnailWindowProc, NativeUInt(Self), NativeUInt(Self)) then
  begin
    Disconnected;
    raise EOSError.Create('Cannot attach thumbnail toolbar to the window');
  end;
  FLock.Acquire;
  try
    FWindow := Value;
    SetProp(Value, OwnerProperty, THandle(Self));
    FAdded := GetProp(Value, InstalledProperty) <> 0;
    // For a previously shown window, TaskbarButtonCreated has already occurred.
    // New windows are registered when the actual Shell message arrives.
    FReady := FAdded or IsWindowVisible(Value);
  finally
    FLock.Release;
  end;
  Refresh;
end;

procedure TAudioWindowsTaskbar.Schedule;
begin
  // Called with the state lock held. Only one native message can be pending.
  if (FWindow <> 0) and not FPosted then
  begin
    FPosted := PostMessage(FWindow, UpdateMessage, 0, 0);
  end;
end;

procedure TAudioWindowsTaskbar.SetActive(Value: Boolean);
begin
  FLock.Acquire;
  try
    if FActive = Value then
      Exit;
    FActive := Value;
    Schedule;
  finally
    FLock.Release;
  end;
end;

procedure TAudioWindowsTaskbar.SetPlayback(const Value: TAudioOSPlayback);
begin
  FLock.Acquire;
  try
    if (FPlayback.State = Value.State) and (FPlayback.Buffering = Value.Buffering)
      and (FPlayback.Actions = Value.Actions) then
      Exit;
    FPlayback := Value;
    Schedule;
  finally
    FLock.Release;
  end;
end;

function TAudioWindowsTaskbar.Publish(AddButtons: Boolean; const Buttons: TArray<TThumbButton>): HRESULT;
begin
  if FTaskbar = nil then
  begin
    FTaskbar := CreateComObject(CLSID_TaskbarList) as ITaskbarList3;
    Result := FTaskbar.HrInit;
    if Result < 0 then
    begin
      FTaskbar := nil;
      Exit;
    end;
  end;
  if AddButtons then
    Result := FTaskbar.ThumbBarAddButtons(FWindow, Length(Buttons), @Buttons[0])
  else
    Result := FTaskbar.ThumbBarUpdateButtons(FWindow, Length(Buttons), @Buttons[0]);
end;

procedure TAudioWindowsTaskbar.Refresh;
var
  Playback: TAudioOSPlayback;
  Active, Playing: Boolean;
  Buttons: TArray<TThumbButton>;
  Palette: string;
  Code: HRESULT;
  Size: Integer;

  procedure Button(Index: Integer; ID: UINT; const IconName, Tip: string; Action: TAudioOSAction);
  begin
    Buttons[Index].iId := ID;
    Buttons[Index].dwMask := THB_ICON or THB_TOOLTIP or THB_FLAGS;
    Buttons[Index].hIcon := LoadButtonIcon('FMXAUDIO_THUMB_' + IconName + Palette, Size);
    StringToWideChar(Tip, Buttons[Index].szTip, Length(Buttons[Index].szTip));
    if not Active then
      Buttons[Index].dwFlags := THBF_HIDDEN or THBF_DISABLED
    else if not (Action in Playback.Actions) then
      Buttons[Index].dwFlags := THBF_DISABLED;
  end;

begin
  FLock.Acquire;
  try
    FPosted := False;
    Playback := FPlayback;
    Active := FActive;
  finally
    FLock.Release;
  end;
  if (FWindow = 0) or not FReady or (not Active and not FAdded) then
    Exit;
  try
    if DarkTheme then
      Palette := '_DARK'
    else
      Palette := '_LIGHT';
    Size := GetSystemMetrics(SM_CXSMICON);
    SetLength(Buttons, 3);
    Playing := (Playback.State = TPlayerState.Playing) or Playback.Buffering;
    Button(0, AUDIO_THUMB_PREVIOUS, 'PREVIOUS', 'Previous', TAudioOSAction.Previous);
    if Playing then
      Button(1, AUDIO_THUMB_PLAY_PAUSE, 'PAUSE', 'Pause', TAudioOSAction.Pause)
    else
      Button(1, AUDIO_THUMB_PLAY_PAUSE, 'PLAY', 'Play', TAudioOSAction.Play);
    Button(2, AUDIO_THUMB_NEXT, 'NEXT', 'Next', TAudioOSAction.Next);
    Code := Publish(not FAdded, Buttons);
    if Succeeded(Code) then
    begin
      FAdded := True;
      SetProp(FWindow, InstalledProperty, 1);
      FError := '';
    end
    else
    begin
      FError := SysErrorMessage(Code);
      if not FAdded then
        FReady := False; // Wait for the Shell readiness message.
    end;
  except
    on E: Exception do
      FError := E.Message; // Thumbnail failure must not stop audio.
  end;
end;

function TAudioWindowsTaskbar.MessageReceived(Message: UINT; WParam: WParam; LParam: LParam): Boolean;
var
  Command: TAudioOSCommand;
  Playback: TAudioOSPlayback;
  Action: TAudioOSAction;
begin
  Result := False;
  if Message = TaskbarCreatedMessage then
  begin
    // Explorer can recreate the taskbar without recreating our application HWND.
    FTaskbar := nil;
    RemoveProp(FWindow, InstalledProperty);
    FAdded := False;
    FReady := True;
    Refresh;
  end
  else if Message = UpdateMessage then
  begin
    Refresh;
    Result := True;
  end
  else if (Message = WM_THEMECHANGED) or (Message = WM_SETTINGCHANGE)
    or (Message = WM_DPICHANGED) then
  begin
    FLock.Acquire;
    try
      Schedule;
    finally
      FLock.Release;
    end;
  end
  else if (Message = WM_COMMAND) and (HiWord(WParam) = THBN_CLICKED)
    and (LoWord(WParam) >= AUDIO_THUMB_PREVIOUS) and (LoWord(WParam) <= AUDIO_THUMB_NEXT) then
  begin
    Result := True;
    FLock.Acquire;
    try
      if not FActive or not FAdded then
        Exit;
      Playback := FPlayback;
    finally
      FLock.Release;
    end;
    Command := Default(TAudioOSCommand);
    case LoWord(WParam) of
      AUDIO_THUMB_PREVIOUS:
        begin
          Command.Kind := TAudioOSCommandKind.Previous;
          Action := TAudioOSAction.Previous;
        end;
      AUDIO_THUMB_NEXT:
        begin
          Command.Kind := TAudioOSCommandKind.Next;
          Action := TAudioOSAction.Next;
        end;
    else
      if (Playback.State = TPlayerState.Playing) or Playback.Buffering then
      begin
        Command.Kind := TAudioOSCommandKind.Pause;
        Action := TAudioOSAction.Pause;
      end
      else
      begin
        Command.Kind := TAudioOSCommandKind.Play;
        Action := TAudioOSAction.Play;
      end;
    end;
    if (Action in Playback.Actions) and Assigned(FEnqueue) then
      FEnqueue(Command);
  end;
end;

initialization
  UpdateMessage := RegisterWindowMessage('FMXAudio.ThumbnailToolbar.Update.1');
  TaskbarCreatedMessage := RegisterWindowMessage('TaskbarButtonCreated');
{$ENDIF}

end.

