unit FMXAudio.UI.OS.Windows.Identity;

interface

{$IFDEF MSWINDOWS}

uses
  Winapi.Windows;

type
  TAudioWindowsIdentity = record
    AppID, DisplayName, IconFile: string;
  end;

// Call before creating application windows/media integration. Registers only
// this app's per-user Shell identity and Start-menu shortcut; no admin needed.
procedure RegisterAudioOSWindowsApplication(const AppID, DisplayName, IconFile: string);

function AudioOSWindowsIdentity: TAudioWindowsIdentity;

procedure ApplyAudioOSWindowsIdentity(Window: HWND; const Identity: TAudioWindowsIdentity);

procedure ClearAudioOSWindowsIdentity(Window: HWND);
{$ENDIF}

implementation

{$IFDEF MSWINDOWS}

uses
  System.SysUtils, System.Classes, System.IOUtils, System.Win.Registry,
  System.Win.ComObj, Winapi.ActiveX, Winapi.ShlObj, Winapi.ShellAPI,
  Winapi.PropSys, Winapi.PropKey, Winapi.Messages, Winapi.KnownFolders;

var
  IdentityValue: TAudioWindowsIdentity;

procedure SetText(const Store: IPropertyStore; const Key: TPropertyKey; const Value: string);
var
  Data: TPropVariant;
begin
  FillChar(Data, SizeOf(Data), 0);
  Data.vt := VT_LPWSTR;
  Data.pwszVal := PWideChar(Value); // SetValue copies the string.
  OleCheck(Store.SetValue(Key, Data));
end;

procedure RegisterAudioOSWindowsApplication(const AppID, DisplayName, IconFile: string);
var
  Registry: TRegistry;
  Link: IShellLinkW;
  Store: IPropertyStore;
  Folder: PWideChar;
  Shortcut, ShortcutName: string;
  Initialized, ShortcutExists: Boolean;
begin
  if (AppID = '') or (Length(AppID) > 128) or (DisplayName = '') then
    raise EArgumentException.Create('Invalid Windows application identity');
  for var C in AppID do
    if not CharInSet(C, ['A'..'Z', 'a'..'z', '0'..'9', '.', '-', '_']) then
      raise EArgumentException.Create('Invalid AppUserModelID character');
  if not FileExists(IconFile) then
    raise EFileNotFoundException.Create('Application icon not found: ' + IconFile);
  Initialized := Succeeded(CoInitializeEx(nil, COINIT_APARTMENTTHREADED));
  try
    // Use the same identity for process, shortcut, registry and hidden SMTC HWND.
    OleCheck(SetCurrentProcessExplicitAppUserModelID(PWideChar(AppID)));
    Registry := TRegistry.Create(KEY_READ or KEY_WRITE or KEY_WOW64_64KEY);
    try
      Registry.RootKey := HKEY_CURRENT_USER;
      if not Registry.OpenKey('Software\Classes\AppUserModelId\' + AppID, True) then
        raise EOSError.Create('Cannot register Windows media application');
      Registry.WriteString('DisplayName', DisplayName);
      Registry.WriteString('IconUri', TPath.GetFullPath(IconFile));
    finally
      Registry.Free;
    end;
    Link := CreateComObject(CLSID_ShellLink) as IShellLinkW;
    OleCheck(Link.SetPath(PWideChar(ParamStr(0))));
    OleCheck(Link.SetWorkingDirectory(PWideChar(ExtractFilePath(ParamStr(0)))));
    OleCheck(Link.SetDescription(PWideChar(DisplayName)));
    OleCheck(Link.SetIconLocation(PWideChar(ParamStr(0)), 0));
    Store := Link as IPropertyStore;
    SetText(Store, PKEY_AppUserModel_ID, AppID);
    OleCheck(Store.Commit);
    Folder := nil;
    OleCheck(SHGetKnownFolderPath(FOLDERID_Programs, 0, 0, Folder));
    ShortcutName := DisplayName;
    for var Invalid in TPath.GetInvalidFileNameChars do
      ShortcutName := ShortcutName.Replace(Invalid, '_');
    try
      Shortcut := TPath.Combine(string(Folder), ShortcutName + '.lnk');
    finally
      CoTaskMemFree(Folder);
    end;
    ShortcutExists := FileExists(Shortcut);
    OleCheck((Link as IPersistFile).Save(PWideChar(Shortcut), True));
    IdentityValue.AppID := AppID;
    IdentityValue.DisplayName := DisplayName;
    IdentityValue.IconFile := TPath.GetFullPath(IconFile);
    if ShortcutExists then
      SHChangeNotify(SHCNE_UPDATEITEM, SHCNF_PATHW or SHCNF_FLUSH, PWideChar(Shortcut), nil)
    else
      SHChangeNotify(SHCNE_CREATE, SHCNF_PATHW or SHCNF_FLUSH, PWideChar(Shortcut), nil);
  finally
    Store := nil;
    Link := nil;
    if Initialized then
      CoUninitialize;
  end;
end;

function AudioOSWindowsIdentity: TAudioWindowsIdentity;
var
  AppID: PWideChar;
begin
  // Configuration is immutable after starting the integration's worker.
  Result := IdentityValue;
  if Result.AppID <> '' then
    Exit;
  AppID := nil;
  if Succeeded(GetCurrentProcessExplicitAppUserModelID(AppID)) then
  try
    Result.AppID := AppID;
  finally
    CoTaskMemFree(AppID);
  end;
end;

procedure ApplyAudioOSWindowsIdentity(Window: HWND; const Identity: TAudioWindowsIdentity);
var
  Store: IPropertyStore;
  Icon: HICON;
begin
  Icon := LoadImage(HInstance, 'MAINICON', IMAGE_ICON, 0, 0, LR_DEFAULTSIZE or LR_SHARED);
  if Icon <> 0 then
  begin
    SendMessage(Window, WM_SETICON, ICON_BIG, Icon);
    SendMessage(Window, WM_SETICON, ICON_SMALL, Icon);
  end;
  if Identity.AppID = '' then
    Exit;
  OleCheck(SHGetPropertyStoreForWindow(Window, IPropertyStore, Pointer(Store)));
  SetText(Store, PKEY_AppUserModel_ID, Identity.AppID);
  SetText(Store, PKEY_AppUserModel_RelaunchCommand, '"' + ParamStr(0) + '"');
  if Identity.DisplayName <> '' then
    SetText(Store, PKEY_AppUserModel_RelaunchDisplayNameResource, Identity.DisplayName);
  SetText(Store, PKEY_AppUserModel_RelaunchIconResource, ParamStr(0) + ',0');
end;

procedure ClearAudioOSWindowsIdentity(Window: HWND);
var
  Store: IPropertyStore;
  Empty: TPropVariant;
begin
  if Failed(SHGetPropertyStoreForWindow(Window, IPropertyStore, Pointer(Store))) then
    Exit;
  FillChar(Empty, SizeOf(Empty), 0);
  Store.SetValue(PKEY_AppUserModel_ID, Empty);
  Store.SetValue(PKEY_AppUserModel_RelaunchCommand, Empty);
  Store.SetValue(PKEY_AppUserModel_RelaunchDisplayNameResource, Empty);
  Store.SetValue(PKEY_AppUserModel_RelaunchIconResource, Empty);
end;
{$ENDIF}

end.

