// WinRT declarations adapted from Cod-Windows-Runtime (Copyright 2024 Codrut).
// MIT license: Licenses/Cod-Windows-Runtime-MIT.txt.
unit FMXAudio.UI.OS.Windows.WinRT;

interface

{$IFDEF MSWINDOWS}
{$SCOPEDENUMS ON}
uses
  Winapi.Windows, Winapi.WinRT, Winapi.Foundation, Winapi.Media,
  Winapi.CommonTypes, Winapi.CommonNames, System.Win.WinRT;

const
  SWindows_Media_SystemMediaTransportControlsTimelineProperties =
    'Windows.Media.SystemMediaTransportControlsTimelineProperties';
  SFactory_SystemMediaTransportControlsInterop = 'Windows.Media.SystemMediaTransportControls';

type
  IMusicDisplayProperties2 = interface(IInspectable)
    ['{00368462-97D3-44B9-B00F-008AFCEFAF18}']
    function get_AlbumTitle: HSTRING; safecall;
    procedure put_AlbumTitle(value: HSTRING); safecall;
  end;

  // ISystemMediaTransportControlsTimelineProperties
  [WinRTClassNameAttribute(SWindows_Media_SystemMediaTransportControlsTimelineProperties)]
  ISystemMediaTransportControlsTimelineProperties = interface(IInspectable)
  ['{5125316A-C3A2-475B-8507-93534DC88F15}']
    function get_StartTime: TimeSpan; safecall;
    procedure put_StartTime(value: TimeSpan); safecall;
    function get_EndTime: TimeSpan; safecall;
    procedure put_EndTime(value: TimeSpan); safecall;
    function get_MinSeekTime: TimeSpan; safecall;
    procedure put_MinSeekTime(value: TimeSpan); safecall;
    function get_MaxSeekTime: TimeSpan; safecall;
    procedure put_MaxSeekTime(value: TimeSpan); safecall;
    function get_Position: TimeSpan; safecall;
    procedure put_Position(value: TimeSpan); safecall;

    property StartTime: TimeSpan read get_StartTime write put_StartTime;
    property EndTime: TimeSpan read get_EndTime write put_EndTime;
    property MinSeekTime: TimeSpan read get_MinSeekTime write put_MinSeekTime;
    property MaxSeekTime: TimeSpan read get_MaxSeekTime write put_MaxSeekTime;
    property Position: TimeSpan read get_Position write put_Position;
  end;

  TSystemMediaTransportControlsTimelineProperties = class(TWinRTGenericImportI<ISystemMediaTransportControlsTimelineProperties>) end;

  // Windows.Media.ISystemMediaTransportControlsButtonPressedEventArgs
  IPlaybackPositionChangeRequestedEventArgs = interface(IInspectable)
  ['{B4493F88-EB28-4961-9C14-335E44F3E125}']
    function get_RequestedPlaybackPosition: TimeSpan; safecall;
    property RequestedPlaybackPosition: TimeSpan read get_RequestedPlaybackPosition;
  end;
  // Delegate for
  // Windows.Foundation.ITypedEventHandler<ABI.Windows.Media.SystemMediaTransportControls*, ABI.Windows.Media.PlaybackPositionChangeRequestedEventArgs*>
  TypedEventHandler_2__ISystemMediaTransportControls__ISystemMediaTransportControlsPlaybackPositionChangeRequestedEventArgs = interface(IUnknown)
  ['{44E34F15-BDC0-50A7-ACE4-39E91FB753F1}']
    procedure Invoke(sender: ISystemMediaTransportControls; args: IPlaybackPositionChangeRequestedEventArgs); safecall;
  end;

  // ISystemMediaTransportControls2
  // Windows.Media.SystemMediaTransportControls2
  ISystemMediaTransportControls2 = interface(IInspectable)
  ['{EA98D2F6-7F3C-4AF2-A586-72889808EFB1}']
    function get_AutoRepeatMode: Integer; safecall;
    procedure put_AutoRepeatMode(value: Integer); safecall;
    function get_ShuffleEnabled: boolean; safecall;
    procedure put_ShuffleEnabled(value: boolean); safecall;
    function get_PlaybackRate: double; safecall;
    procedure put_PlaybackRate(value: double); safecall;

    procedure UpdateTimelineProperties(timelineProperties: ISystemMediaTransportControlsTimelineProperties); safecall;

    function add_PlaybackPositionChangeRequested(handler: TypedEventHandler_2__ISystemMediaTransportControls__ISystemMediaTransportControlsPlaybackPositionChangeRequestedEventArgs): EventRegistrationToken; safecall;
    procedure remove_PlaybackPositionChangeRequested(token: EventRegistrationToken); safecall;

  end;

  // Interop for MediaTransportControls
  [WinRTClassNameAttribute(SFactory_SystemMediaTransportControlsInterop)]
  ISystemMediaTransportControlsInterop = interface(IInspectable)
    ['{DDB0472D-C911-4A1F-86D9-DC3D71A95F5A}']
    function GetForWindow(appWindow: HWND; const riid: TGUID; out mediaTransportControl: ISystemMediaTransportControls): HRESULT; stdcall;
  end;

  TSystemMediaTransportControlsInterop = class(TWinRTGenericImportF<ISystemMediaTransportControlsInterop>) end;

{$ENDIF}

implementation

end.
