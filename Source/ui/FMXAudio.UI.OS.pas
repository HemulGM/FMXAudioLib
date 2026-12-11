unit FMXAudio.UI.OS;

interface

{$SCOPEDENUMS ON}

uses
  System.SysUtils, FMXAudio.Types;

type
  TAudioOSAction = (Play, Pause, Stop, Next, Previous, Seek);

  TAudioOSActions = set of TAudioOSAction;

  // Notifications of focus changes are policy inputs, not automatic Play calls.
  TAudioOSCommandKind = (None, Play, Pause, Stop, Next, Previous, Seek,
    FocusGain, FocusLoss, FocusLossTransient, FocusDuck, BecomingNoisy);

  TAudioOSCommand = record
    Kind: TAudioOSCommandKind;
    Position: Int64; // Microseconds, like TAudioPlayer.Seek.
  end;

  TAudioOSMetadata = record
    MediaID, Title, Artist, Album, ArtworkURI: string;
    // Encoded PNG/JPEG, preferred over ArtworkURI. Both empty clear the cover.
    // The integration copies these bytes; callers may reuse their buffer.
    ArtworkData: TBytes;
    Duration: Int64; // Microseconds; zero means unknown/live.
  end;

  TAudioOSPlayback = record
    State: TPlayerState;
    Position: Int64; // Microseconds.
    Buffering: Boolean; // A requested playback is preparing its next source.
    Actions: TAudioOSActions; // Advertise only commands the app can handle.
  end;

  // Optional presentation layer. No ownership of TAudioPlayer or playlist.
  // Calls may come from a background controller; use a single command consumer.
  // Stop that consumer before destruction. Platform callbacks only enqueue
  // commands; they never invoke the player or application callbacks directly.
  TAudioOSIntegration = class abstract
  public
    function Supported: Boolean; virtual; abstract;
    procedure SetActive(Value: Boolean); virtual; abstract;
    procedure SetMetadata(const Value: TAudioOSMetadata); virtual; abstract;
    procedure SetPlayback(const Value: TAudioOSPlayback); virtual; abstract;
    // Must succeed BEFORE starting/resuming playback.
    function RequestAudioFocus: Boolean; virtual; abstract;
    procedure AbandonAudioFocus; virtual; abstract;
    function PollCommand(out Command: TAudioOSCommand): Boolean; virtual; abstract;
    function Error: string; virtual;
    // Optional native host window (Windows thumbnail toolbar). Call on the
    // window thread, pass 0 before destroying/replacing its native handle.
    procedure SetWindowHandle(Value: NativeUInt); virtual;
  end;

// Android/Windows are selected at compile time. Other targets receive an inert backend
// (Supported=False, focus granted), so portable callers need no IFDEFs.
function CreateAudioOSIntegration(Enabled: Boolean = True): TAudioOSIntegration;

implementation

{$IFDEF ANDROID}

uses
  FMXAudio.UI.OS.Android;
{$ENDIF}
{$IFDEF MSWINDOWS}

uses
  FMXAudio.UI.OS.Windows;
{$ENDIF}

function TAudioOSIntegration.Error: string;
begin
  Result := '';
end;

procedure TAudioOSIntegration.SetWindowHandle(Value: NativeUInt);
begin
end;

type
  TNullAudioOSIntegration = class(TAudioOSIntegration)
  public
    function Supported: Boolean; override;
    procedure SetActive(Value: Boolean); override;
    procedure SetMetadata(const Value: TAudioOSMetadata); override;
    procedure SetPlayback(const Value: TAudioOSPlayback); override;
    function RequestAudioFocus: Boolean; override;
    procedure AbandonAudioFocus; override;
    function PollCommand(out Command: TAudioOSCommand): Boolean; override;
  end;

function CreateAudioOSIntegration(Enabled: Boolean): TAudioOSIntegration;
begin
  if not Enabled then
    Exit(TNullAudioOSIntegration.Create);
  {$IFDEF ANDROID}
  Result := TAndroidAudioOSIntegration.Create;
  {$ELSE}
    {$IFDEF MSWINDOWS}
  Result := TWindowsAudioOSIntegration.Create;
    {$ELSE}
  Result := TNullAudioOSIntegration.Create;
    {$ENDIF}
  {$ENDIF}
end;

function TNullAudioOSIntegration.Supported: Boolean;
begin
  Result := False;
end;

procedure TNullAudioOSIntegration.SetActive(Value: Boolean);
begin
end;

procedure TNullAudioOSIntegration.SetMetadata(const Value: TAudioOSMetadata);
begin
end;

procedure TNullAudioOSIntegration.SetPlayback(const Value: TAudioOSPlayback);
begin
end;

function TNullAudioOSIntegration.RequestAudioFocus: Boolean;
begin
  Result := True;
end;

procedure TNullAudioOSIntegration.AbandonAudioFocus;
begin
end;

function TNullAudioOSIntegration.PollCommand(out Command: TAudioOSCommand): Boolean;
begin
  Command := Default(TAudioOSCommand);
  Result := False;
end;

end.

