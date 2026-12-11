unit FMXAudio.UI.OS.Android;

interface

{$IFDEF ANDROID}
uses
  Androidapi.JNIBridge, Androidapi.JNI.JavaTypes,
  Androidapi.JNI.GraphicsContentViewText, FMXAudio.UI.OS;

type
  JAudioOSBridge = interface;

  JAudioOSBridgeClass = interface(JObjectClass)
    ['{9DF1CF26-E7DF-49AD-A77E-DBD202B365D8}']
    {class}         function init(Context: JContext): JAudioOSBridge; cdecl;
  end;

  [JavaSignature('org/fmxaudio/ui/AudioOSBridge')]
  JAudioOSBridge = interface(JObject)
    ['{6A6D0769-8790-434C-A395-C3B0D7206F90}']
    procedure setActive(Value: Boolean); cdecl;
    procedure setMetadata(MediaID, Title, Artist, Album, ArtworkURI: JString; ArtworkData: TJavaArray<Byte>; Duration: Int64); cdecl;
    procedure setPlayback(State: Integer; Position, Actions: Int64); cdecl;
    function requestAudioFocus: Boolean; cdecl;
    procedure abandonAudioFocus; cdecl;
    function pollCommand: Integer; cdecl;
    function commandPosition: Int64; cdecl;
    function backgroundError: JString; cdecl;
    procedure close; cdecl;
  end;

  TJAudioOSBridge = class(TJavaGenericImport<JAudioOSBridgeClass, JAudioOSBridge>);

  TAndroidAudioOSIntegration = class(TAudioOSIntegration)
  private
    FBridge: JAudioOSBridge;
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
  end;
{$ENDIF}

implementation

{$IFDEF ANDROID}
uses
  System.SysUtils, System.Classes, System.Math, Androidapi.Helpers,
  Androidapi.Jni, FMXAudio.Types;

constructor TAndroidAudioOSIntegration.Create;
begin
  inherited;
  // A missing application-built JAR is a deployment error, not lack of support.
  FBridge := TJAudioOSBridge.JavaClass.init(TAndroidHelper.Context);
end;

destructor TAndroidAudioOSIntegration.Destroy;
begin
  if FBridge <> nil then
  begin
    FBridge.close;
    FBridge := nil;
  end;
  inherited;
end;

function TAndroidAudioOSIntegration.Supported: Boolean;
begin
  Result := True;
end;

procedure TAndroidAudioOSIntegration.SetActive(Value: Boolean);
begin
  FBridge.setActive(Value);
end;

procedure TAndroidAudioOSIntegration.SetMetadata(const Value: TAudioOSMetadata);
var
  Bytes: TJavaArray<Byte>;
begin
  Bytes := TJavaArray<Byte>.Create(Length(Value.ArtworkData));
  try
    if Bytes.Length > 0 then
      Move(Value.ArtworkData[0], Bytes.Data^, Bytes.Length);
    FBridge.setMetadata(StringToJString(Value.MediaID), StringToJString(Value.Title),
      StringToJString(Value.Artist), StringToJString(Value.Album),
      StringToJString(Value.ArtworkURI), Bytes, Max(Int64(0), Value.Duration) div 1000);
  finally
    Bytes.Free;
  end;
end;

procedure TAndroidAudioOSIntegration.SetPlayback(const Value: TAudioOSPlayback);
var
  State: Integer;
  Actions: Int64;
begin
  case Value.State of
    TPlayerState.Closed:
      State := 0; // PlaybackState.STATE_NONE
      TPlayerState.Ready:
      State := 1; // STATE_STOPPED
      TPlayerState.Playing:
      State := 3;
    TPlayerState.Paused:
      State := 2;
    TPlayerState.Ended:
      State := 1;
  else
    State := 7; // STATE_ERROR
  end;
  if Value.Buffering then
    State := 6; // STATE_BUFFERING
  Actions := 0;
  if TAudioOSAction.Play in Value.Actions then
    Actions := Actions or 4;
  if TAudioOSAction.Pause in Value.Actions then
    Actions := Actions or 2;
  if TAudioOSAction.Stop in Value.Actions then
    Actions := Actions or 1;
  if TAudioOSAction.Next in Value.Actions then
    Actions := Actions or 32;
  if TAudioOSAction.Previous in Value.Actions then
    Actions := Actions or 16;
  if TAudioOSAction.Seek in Value.Actions then
    Actions := Actions or 256;
  FBridge.setPlayback(State, Max(Int64(0), Value.Position) div 1000, Actions);
end;

function TAndroidAudioOSIntegration.RequestAudioFocus: Boolean;
begin
  Result := FBridge.requestAudioFocus;
end;

procedure TAndroidAudioOSIntegration.AbandonAudioFocus;
begin
  FBridge.abandonAudioFocus;
end;

function TAndroidAudioOSIntegration.PollCommand(out Command: TAudioOSCommand): Boolean;
var
  Kind: Integer;
begin
  Command := Default(TAudioOSCommand);
  Kind := FBridge.pollCommand;
  Result := (Kind > 0) and (Kind <= Ord(High(TAudioOSCommandKind)));
  if not Result then
    Exit;
  Command.Kind := TAudioOSCommandKind(Kind);
  if Command.Kind = TAudioOSCommandKind.Seek then
    Command.Position := Min(Max(Int64(0), FBridge.commandPosition), High(Int64) div 1000) * 1000;
end;

function TAndroidAudioOSIntegration.Error: string;
begin
  Result := JStringToString(FBridge.backgroundError);
end;
{$ENDIF}

end.

