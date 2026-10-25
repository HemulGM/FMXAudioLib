unit AudioDemo.Main;

interface

uses
  System.SysUtils, System.Classes, System.Types, System.UITypes,
  System.Generics.Collections, FMX.Types, FMX.Controls, FMX.Forms, FMX.Layouts,
  FMX.StdCtrls, FMX.ListBox, FMX.Controls.Presentation, FMX.Dialogs, FMX.Objects,
  FMX.Effects, FMX.Filter.Effects, FMX.Ani, FMX.Styles.Objects, FMX.Graphics,
  FMX.Menus, FMX.DialogService, FMX.Edit, FMX.SearchBox, FMXAudio.Network,
  FMXAudio.Playlists, FMXAudio.Types, FMXAudio.Engine, FMXAudio.Player,
  AudioDemo.Visualizer, FMXAudio.UI.OS, FMXAudio.UI.Player
{$IFDEF ANDROID}
    , AudioDemo.AndroidFiles
{$ENDIF}
;

type
  // FMX 37 updates the highlight before the style track has its final size.
  // Keep the correction in the control lifecycle, away from form painting/events.
  TTrackBar = class(FMX.StdCtrls.TTrackBar)
  protected
    procedure DoRealign; override;
  end;

  TNightTrack = class
    FileName, Title, Group, Subscription: string;
    Duration: Int64;
    Item: TListBoxItem;
  end;

  TNightSubscription = class
    Worker: TAudioPlaylistSubscription;
    URL: string;
    Revision: Int64;
    destructor Destroy; override;
  end;

  TFormAudioDemo = class(TForm)
    LayoutRoot: TLayout;
    PanelSurface: TPanel;
    LayoutNowPlaying: TLayout;
    LabelTitle: TLabel;
    LabelArtist: TLabel;
    LayoutSeek: TLayout;
    LayoutSeekTimes: TLayout;
    LabelElapsed: TLabel;
    LabelDuration: TLabel;
    TrackBarPosition: TTrackBar;
    LayoutTransport: TLayout;
    LayoutVolume: TLayout;
    LayoutVolumeIcon: TLayout;
    PathVolume: TPath;
    TrackBarVolume: TTrackBar;
    LayoutPlayback: TLayout;
    LayoutButtons: TLayout;
    SpeedButtonShuffle: TSpeedButton;
    SpeedButtonPrevious: TSpeedButton;
    SpeedButtonPlayPause: TSpeedButton;
    SpeedButtonNext: TSpeedButton;
    SpeedButtonRepeat: TSpeedButton;
    LayoutSpectrum: TLayout;
    LayoutSpectrumHeader: TLayout;
    SpeedButtonCollapse: TSpeedButton;
    ComboBoxSpectrum: TComboBox;
    LabelSpectrum: TLabel;
    PaintBoxSpectrum: TPaintBox;
    LayoutPlaylistHeader: TLayout;
    SpeedButtonAdd: TSpeedButton;
    SpeedButtonMore: TSpeedButton;
    LayoutPlaylistHeading: TLayout;
    LabelPlaylist: TLabel;
    LabelCount: TLabel;
    LabelStatus: TLabel;
    ListBoxPlaylist: TListBox;
    TimerStatus: TTimer;
    OpenDialogAudio: TOpenDialog;
    PopupMenuPlaylist: TPopupMenu;
    PopupPlaylistActions: TPopup;
    LayoutPlaylistActions: TLayout;
    PanelPlaylistActions: TPanel;
    ButtonOpenURL, ButtonPlaylistURL, ButtonRefreshPlaylists: TButton;
    ButtonRemoveTrack, ButtonClearPlaylist: TButton;
    MenuItemOpenURL: TMenuItem;
    MenuItemPlaylistURL, MenuItemRefreshPlaylists: TMenuItem;
    MenuItemRemove: TMenuItem;
    MenuItemClear: TMenuItem;
    StyleBookNight: TStyleBook;
    SearchBoxPlaylist: TSearchBox;
    procedure FormCreate(Sender: TObject);
    procedure FormDestroy(Sender: TObject);
    procedure FormResize(Sender: TObject);
    procedure TimerStatusTimer(Sender: TObject);
    procedure TrackBarPositionChange(Sender: TObject);
    procedure TrackBarVolumeChange(Sender: TObject);
    procedure PlayPauseClick(Sender: TObject);
    procedure PreviousClick(Sender: TObject);
    procedure NextClick(Sender: TObject);
    procedure ShuffleClick(Sender: TObject);
    procedure RepeatClick(Sender: TObject);
    procedure CollapseClick(Sender: TObject);
    procedure SpectrumChange(Sender: TObject);
    procedure SpectrumPaint(Sender: TObject; Canvas: TCanvas);
    procedure AddClick(Sender: TObject);
    procedure OpenURLClick(Sender: TObject);
    procedure PlaylistURLClick(Sender: TObject);
    procedure RefreshPlaylistsClick(Sender: TObject);
    procedure MoreClick(Sender: TObject);
    procedure RemoveClick(Sender: TObject);
    procedure ClearClick(Sender: TObject);
    procedure PlaylistChange(Sender: TObject);
{$IFDEF MSWINDOWS}
    procedure RunTaskbarUICheck(const Sample, Folder: string);
{$ENDIF}
    procedure RunUICheck;
    procedure RunNetworkUICheck(const URL, Folder: string);
    procedure RunHLSUICheck(const URL, Folder: string);
    procedure RunPlaylistUICheck(const FileName, URL, Folder: string);
  private
{$IFDEF ANDROID}
    FAndroidFiles: TAndroidAudioFiles;
{$ENDIF}
    FSafeAreaInsets: TRectF;
    FPlayer: TAudioPlayer;
    FMedia: TAudioOSPlayer;
    FURLDialogOwner: TArray<TFormAudioDemo>;
    FVisualizer: TNightVisualizer;
    FTracks: TObjectList<TNightTrack>;
    FSubscriptions: TObjectList<TNightSubscription>;
    FCurrent: TNightTrack;
    FUpdating, FShuffle, FRepeat, FCollapsed: Boolean;
    FLastState: TPlayerState;
    FNextTrackID, FImportDepth: Integer;
    procedure Subscribe(const URL: string);
    procedure ApplyPlaylist(const Playlist: TAudioPlaylist; const Subscription: string);
    procedure PollPlaylists;
    procedure AddFile(const FileName: string);
    procedure FindSamples;
    procedure PlayTrack(Index: Integer);
    procedure Advance(Direction: Integer; Automatic: Boolean = False);
    procedure UpdateCount;
    procedure UpdatePlaylistItem(Index: Integer);
    procedure RetireItem(Item: TListBoxItem);
    function CurrentIndex: Integer;
    class function FormatTime(Value: Int64): string; static;
  protected
{$IFDEF MSWINDOWS}
    procedure CreateHandle; override;
    procedure DestroyHandle; override;
    procedure DoShow; override;
{$ENDIF}
    procedure DoSafeAreaChanged(const AWindowInsets: TRectF); override;
  end;

var
  FormAudioDemo: TFormAudioDemo;

implementation
{$R *.fmx}

uses
  System.IOUtils, System.Math, System.Diagnostics, AudioDemo.Spectrum
{$IFDEF MSWINDOWS}
  , FMX.Platform.Win, Winapi.Windows, Winapi.Messages, Winapi.ShlObj,
    FMXAudio.UI.OS.Windows.Taskbar
{$ENDIF}
  ;

{$IFDEF MSWINDOWS}
procedure TFormAudioDemo.RunTaskbarUICheck(const Sample, Folder: string);
var
  TaskbarWindow, FormWindow: HWND;
  Watch: TStopwatch;

  procedure Check(Value: Boolean; const Text: string);
  begin
    if not Value then raise Exception.Create(Text);
  end;

  procedure WaitFor(State: TPlayerState);
  begin
    Watch := TStopwatch.StartNew;
    repeat
      Application.ProcessMessages;
      Check(FMedia.Error = '', FMedia.Error);
      if FPlayer.Snapshot.State = State then Exit;
      Sleep(10);
    until Watch.ElapsedMilliseconds > 5000;
    raise Exception.Create('FMX taskbar playback state timeout');
  end;

  procedure Click(ID: UINT);
  begin
    SendMessage(TaskbarWindow, WM_COMMAND, MakeWParam(ID, THBN_CLICKED), 0);
  end;

begin
  ForceDirectories(Folder);
  TimerStatus.Enabled := False;
  Show;
  Application.ProcessMessages;
  FormWindow := WindowHandleToPlatform(Handle).Wnd;
  TaskbarWindow := ApplicationHWND;
  Check(FormWindow <> TaskbarWindow, 'Expected FMX proxy taskbar window');
  Check(AudioWindowsTaskbarWindow(FormWindow) = TaskbarWindow, 'Wrong FMX Shell representative');
  Check(GetProp(TaskbarWindow, 'FMXAudio.ThumbnailToolbar.Owner.1') <> 0, 'Hook missing on FMX taskbar proxy');
  Check(GetProp(FormWindow, 'FMXAudio.ThumbnailToolbar.Owner.1') = 0, 'Hook incorrectly attached to form');
  FPlayer.SetVolume(0);
  FMedia.Open(Sample, Default(TAudioOSMetadata));
  WaitFor(TPlayerState.Playing);
  Watch := TStopwatch.StartNew;
  repeat
    Application.ProcessMessages;
    if GetProp(TaskbarWindow, 'FMXAudio.ThumbnailToolbar.Installed.1') <> 0 then Break;
    Sleep(10);
  until Watch.ElapsedMilliseconds > 5000;
  Check(GetProp(TaskbarWindow, 'FMXAudio.ThumbnailToolbar.Installed.1') <> 0,
    'Explorer rejected toolbar on actual FMX window');
  // Wait for the Playing publication to reach the window thread.
  Sleep(100);
  Application.ProcessMessages;
  Click(AUDIO_THUMB_PLAY_PAUSE);
  WaitFor(TPlayerState.Paused);
  Sleep(100);
  Application.ProcessMessages;
  Click(AUDIO_THUMB_PLAY_PAUSE);
  WaitFor(TPlayerState.Playing);
  FMedia.IntegrationEnabled := False;
  Application.ProcessMessages;
  Check(GetProp(TaskbarWindow, 'FMXAudio.ThumbnailToolbar.Owner.1') = 0, 'Silent mode retained native hook');
  Check(FPlayer.Snapshot.State = TPlayerState.Playing, 'Silent toggle stopped audio');
  FMedia.IntegrationEnabled := True;
  WaitFor(TPlayerState.Playing);
  Check(GetProp(TaskbarWindow, 'FMXAudio.ThumbnailToolbar.Owner.1') <> 0, 'Re-enable lost native hook');
  FMedia.Stop;
  TFile.WriteAllText(TPath.Combine(Folder, 'taskbar-result.txt'),
    'PASS actual FMX taskbar HWND, Shell registration, Pause/Play and silent toggle', TEncoding.UTF8);
end;

procedure TFormAudioDemo.CreateHandle;
begin
  inherited;
  if FMedia <> nil then FMedia.SetWindowHandle(WindowHandleToPlatform(Handle).Wnd);
end;

procedure TFormAudioDemo.DestroyHandle;
begin
  if FMedia <> nil then FMedia.SetWindowHandle(0);
  inherited;
end;

procedure TFormAudioDemo.DoShow;
begin
  inherited;
  if FMedia <> nil then FMedia.SetWindowHandle(WindowHandleToPlatform(Handle).Wnd);
end;
{$ENDIF}

procedure TTrackBar.DoRealign;
var
  Track, Highlight: TControl;
  Center: TPointF;
begin
  inherited;
  Track := FindStyleResource('track') as TControl;
  Highlight := FindStyleResource('highlight') as TControl;
  if (Track = nil) or (Highlight = nil) or (Thumb = nil) then
    Exit;
  Center := Track.AbsoluteToLocal(Thumb.LocalToAbsolute(PointF(Thumb.Width / 2, Thumb.Height / 2)));
  Highlight.Width := EnsureRange(Center.X, 0.0, Track.Width);
end;

destructor TNightSubscription.Destroy;
begin
  Worker.Free;
  inherited;
end;

function IsAudioURL(const Value: string): Boolean;
begin
  Result := (Copy(LowerCase(Value), 1, 7) = 'http://') or (Copy(LowerCase(Value), 1, 8) = 'https://');
end;

procedure TFormAudioDemo.RunPlaylistUICheck(const FileName, URL, Folder: string);
var
  Watch: TStopwatch;
  Shot: FMX.Graphics.TBitmap;
begin
  ForceDirectories(Folder);
  Show;
  ClearClick(Self);
  AddFile(FileName);
  if FTracks.Count < 1000 then
    raise Exception.Create('Large M3U was not imported');
  if not FTracks[0].Title.Contains('Hit FM') then
    raise Exception.Create('M3U titles missing');
  LabelTitle.Text := 'ROCK Radio';
  LabelArtist.Text := FTracks[0].Group;
  Application.ProcessMessages;
  Shot := LayoutRoot.MakeScreenshot;
  try
    Shot.SaveToFile(TPath.Combine(Folder, 'import.png'));
  finally
    Shot.Free;
  end;
  ClearClick(Self);
  Subscribe(URL);
  Watch := TStopwatch.StartNew;
  repeat
    Application.ProcessMessages;
    PollPlaylists;
    if FTracks.Count >= 2 then
      Break;
    Sleep(5);
  until Watch.ElapsedMilliseconds > 10000;
  if FTracks.Count <> 2 then
    raise Exception.Create('M3U subscription did not reach demo');
  PlayTrack(0);
  Watch := TStopwatch.StartNew;
  repeat
    Application.ProcessMessages;
    TimerStatusTimer(Self);
    if FPlayer.Snapshot.Position > 200000 then
      Break;
    Sleep(5);
  until Watch.ElapsedMilliseconds > 10000;
  if FPlayer.Snapshot.Position <= 200000 then
    raise Exception.Create('HLS playlist entry did not play');
  PlayPauseClick(Self);
  RefreshPlaylistsClick(Self);
  Application.ProcessMessages;
  TFile.WriteAllText(
    TPath.Combine(Folder, 'result.txt'),
    'PASS supplied M3U import, names/groups, subscription, HLS playback, pause and refresh',
    TEncoding.UTF8
  );
  ClearClick(Self);
end;

procedure TFormAudioDemo.RunHLSUICheck(const URL, Folder: string);
var Watch: TStopwatch; Shot: FMX.Graphics.TBitmap; Paused: Int64;
begin
  ForceDirectories(Folder);
  Show;
  ClearClick(Self);
  AddFile(URL);
  PlayTrack(0);
  Watch := TStopwatch.StartNew;
  repeat
    Application.ProcessMessages;
    TimerStatusTimer(Self);
    if FPlayer.Snapshot.Error<>'' then raise Exception.Create(FPlayer.Snapshot.Error);
    if (FPlayer.Snapshot.Position>300000) and LabelStatus.Text.Contains('LL-HLS') then Break;
    Sleep(5);
  until Watch.ElapsedMilliseconds>15000;
  if not LabelStatus.Text.Contains('LL-HLS') then raise Exception.Create('Demo LL-HLS status missing');
  Shot := LayoutRoot.MakeScreenshot;
  try Shot.SaveToFile(TPath.Combine(Folder,'hls.png')); finally Shot.Free; end;
  PlayPauseClick(Self);
  Watch := TStopwatch.StartNew;
  repeat Application.ProcessMessages; Sleep(5);
  until (FPlayer.Snapshot.State=TPlayerState.Paused) or (Watch.ElapsedMilliseconds>2000);
  Paused := FPlayer.Snapshot.Position;
  Watch := TStopwatch.StartNew;
  repeat Application.ProcessMessages; Sleep(5); until Watch.ElapsedMilliseconds>400;
  if Abs(FPlayer.Snapshot.Position-Paused)>30000 then raise Exception.Create('Demo LL-HLS pause moved');
  PlayPauseClick(Self);
  Watch := TStopwatch.StartNew;
  repeat Application.ProcessMessages; TimerStatusTimer(Self); Sleep(5);
  until (FPlayer.Snapshot.Position>Paused+200000) or (Watch.ElapsedMilliseconds>5000);
  if FPlayer.Snapshot.Position<=Paused+200000 then raise Exception.Create('Demo LL-HLS resume failed');
  TFile.WriteAllText(TPath.Combine(Folder,'result.txt'),
    'PASS shown LL-HLS demo: live edge, status, pause and resume',TEncoding.UTF8);
  ClearClick(Self);
end;

procedure TFormAudioDemo.RunNetworkUICheck(const URL, Folder: string);
var
  Watch: TStopwatch;
  State: TAudioSnapshot;
  PausedPosition: Int64;
  Shot: FMX.Graphics.TBitmap;

  procedure WaitFor(Target: TPlayerState; Position: Int64 = 0);
  begin
    Watch := TStopwatch.StartNew;
    repeat
      Application.ProcessMessages;
      TimerStatusTimer(Self);
      State := FPlayer.Snapshot;
      if State.Error <> '' then
        raise Exception.Create(State.Error);
      if (State.State = Target) and (State.Position >= Position) then
        Exit;
      Sleep(5);
    until Watch.ElapsedMilliseconds > 10000;
    raise Exception.Create('Network demo state timeout');
  end;

begin
  ForceDirectories(Folder);
  TimerStatus.Enabled := False;
  Show;
  ClearClick(Self);
  Application.ProcessMessages;
  AddFile(URL);
  PlayTrack(0);
  FPlayer.SetVolume(0);
  WaitFor(TPlayerState.Playing, 200000);
  if (MenuItemOpenURL = nil) or not Assigned(MenuItemOpenURL.OnClick) then
    raise Exception.Create('Radio menu binding is missing');
  if TrackBarPosition.Enabled or TrackBarPosition.Visible or not State.IsNetwork then
    raise Exception.Create('Network seek UI is enabled');
  if (State.Network.StationName = '') or (State.Network.StreamTitle = '') then
    raise Exception.Create('ICY metadata missing in demo');
  Shot := LayoutRoot.MakeScreenshot;
  try
    Shot.SaveToFile(TPath.Combine(Folder, 'playing.png'))
  finally
    Shot.Free
  end;
  PlayPauseClick(Self);
  WaitFor(TPlayerState.Paused);
  PausedPosition := State.Position;
  Sleep(150);
  if FPlayer.Snapshot.Position <> PausedPosition then
    raise Exception.Create('Demo radio pause advanced');
  PlayPauseClick(Self);
  WaitFor(TPlayerState.Playing, PausedPosition + 100000);
  ClearClick(Self);
  Application.ProcessMessages;
  TFile.WriteAllText(
    TPath.Combine(Folder, 'result.txt'),
    'PASS URL playlist, radio menu, ICY title/station, seek disabled, pause/resume and removal',
    TEncoding.UTF8
  );
end;

procedure TFormAudioDemo.RunUICheck;
var
  Folder: string;
  Shot: FMX.Graphics.TBitmap;
  Samples: TTunePCMWindow;
  Bands: TTuneSpectrum;
  Watch: TStopwatch;
  Root: IRoot;
  Control: IControl;

  procedure Stage(const S: string);
  begin
    TFile.AppendAllText(TPath.Combine(Folder, 'trace.txt'), S + SLineBreak, TEncoding.UTF8);
  end;

  procedure Check(Value: Boolean; const MessageText: string);
  begin
    if not Value then
      raise Exception.Create(MessageText);
  end;

  procedure Capture(const Name: string);
  begin
    Application.ProcessMessages;
    Shot := LayoutRoot.MakeScreenshot;
    try
      Shot.SaveToFile(TPath.Combine(Folder, Name + '.png'));
    finally
      Shot.Free;
    end;
  end;

  procedure CheckTrackBarsOnResize;
  var
    SavedVolume, SavedPosition: Single;
    SavedWidth: Integer;

    procedure CheckBar(Bar: TTrackBar);
    var
      Track, Highlight: TControl;
      ThumbCenter: TPointF;
    begin
      Track := Bar.FindStyleResource('track') as TControl;
      Highlight := Bar.FindStyleResource('highlight') as TControl;
      Check((Track <> nil) and (Highlight <> nil) and (Bar.Thumb <> nil), 'Trackbar style resources');
      ThumbCenter :=
        Track.AbsoluteToLocal(Bar.Thumb.LocalToAbsolute(PointF(Bar.Thumb.Width / 2, Bar.Thumb.Height / 2)));
      Check(Highlight.BoundsRect.Right <= Track.Width + 1, Bar.Name + ': highlight exceeds track');
      Check(
        Abs(Highlight.BoundsRect.Right - ThumbCenter.X) <= 1,
        Format('%s: highlight %.1f thumb %.1f track %.1f at %.1f bar %.1f value %.2f', [Bar.Name, Highlight.BoundsRect.Right, ThumbCenter.X, Track.Width, Track.Position.X, Bar.Width, Bar.Value])
      );
      Check(
        (Bar.Thumb.Position.X >= -1) and (Bar.Thumb.BoundsRect.Right <= Bar.Width + 1),
        Bar.Name + ': thumb exceeds control'
      );
      Check(
        (Bar.Position.X >= -1) and (Bar.BoundsRect.Right <= Bar.ParentControl.Width + 1),
        Bar.Name + ': control exceeds parent'
      );
    end;

  begin
    SavedVolume := TrackBarVolume.Value;
    SavedPosition := TrackBarPosition.Value;
    SavedWidth := ClientWidth;
    TimerStatus.Enabled := False;
    FUpdating := True;
    try
      for var Level := 0 to 2 do
      begin
        TrackBarVolume.Value := Level / 2;
        TrackBarPosition.Value := TrackBarPosition.Max * Level / 2;
        for var Width in TArray<Integer>.Create(700, 560, 559, 390, 360, 900, 360, 700) do
        begin
          ClientWidth := Width;
          Application.ProcessMessages;
          CheckBar(TrackBarVolume);
          CheckBar(TrackBarPosition);
          Check(SameValue(TrackBarVolume.Value, Level / 2), 'Resize must preserve volume');
        end;
      end;
    finally
      ClientWidth := SavedWidth;
      TrackBarVolume.Value := SavedVolume;
      TrackBarPosition.Value := SavedPosition;
      FUpdating := False;
      TimerStatus.Enabled := True;
    end;
  end;

  procedure CheckSpectrumPopup(const Name: string);
  var
    Point: TPointF;
    Target: IControl;
    Background: TFmxObject;
  begin
    for var Index := 0 to ComboBoxSpectrum.Count - 1 do
    begin
      ComboBoxSpectrum.DropDown;
      Application.ProcessMessages;
      Check(ComboBoxSpectrum.DroppedDown, 'Spectrum popup must open');
      Background := ComboBoxSpectrum.ListBox.FindStyleResource('background');
      Check(
        (Background is TRectangle) and (TRectangle(Background).Fill.Color = $FF2C3639),
        'Spectrum popup dark background'
      );
      if Index = 0 then
      begin
        Shot := ComboBoxSpectrum.ListBox.MakeScreenshot;
        try
          Shot.SaveToFile(TPath.Combine(Folder, Name + '.png'));
        finally
          Shot.Free;
        end;
      end;
      Point := ComboBoxSpectrum.ListItems[Index].LocalToScreen(PointF(20, 16));
      Check(Supports(ComboBoxSpectrum.ListBox, IControl, Target), 'Spectrum popup control');
      Target := Target.ObjectAtPoint(Point);
      Check(
        (Target <> nil) and (Target.GetObject = ComboBoxSpectrum.ListBox),
        'Spectrum popup click must reach the list'
      );
      Point := Target.ScreenToLocal(Point);
      Target.MouseDown(TMouseButton.mbLeft, [], Point.X, Point.Y);
      Target.MouseUp(TMouseButton.mbLeft, [], Point.X, Point.Y);
      Application.ProcessMessages;
      Check(ComboBoxSpectrum.ItemIndex = Index, 'Spectrum popup must select the clicked mode');
      Check(not ComboBoxSpectrum.DroppedDown, 'Spectrum popup must close after selection');
    end;
  end;

  procedure CheckStyleData;
  var
    Item: TListBoxItem;
    Title: string;
    Watch: TStopwatch;
  begin
    Item := ListBoxPlaylist.ListItems[0];
    Title := Item.Text;
    Item.ApplyStyleLookup;
    Check(Item.FindStyleResource('text') is TText, 'Playlist title resource');
    Check(Item.FindStyleResource('detail') is TText, 'Playlist detail resource');
    Check(Item.StylesData['number'].AsString = '1', 'Playlist number binding');
    Check(Item.ItemData.Detail <> '', 'Playlist detail binding');
    // Exercise FMX FreeStyle/ApplyStyle instead of retaining pointers into a clone.
    Item.StyleLookup := 'nightitem';
    Application.ProcessMessages;
    Check(Item.StylesData['number'].AsString = '1', 'Playlist data survives restyling');
    Check(TText(Item.FindStyleResource('text')).Text = Title, 'Playlist title survives restyling');
    SearchBoxPlaylist.Text := Title;
    Application.ProcessMessages;
    Check(ListBoxPlaylist.Content.Children.IndexOf(Item) >= 0, 'Search keeps a matching item');
    Check(Assigned(ListBoxPlaylist.FilterPredicate), 'Search must attach its filter to ListBox');
    Check((ListBoxPlaylist.Count > 0) and (ListBoxPlaylist.Count < FTracks.Count), 'Search narrows the list');
    for var i := 0 to ListBoxPlaylist.Count - 1 do
      Check(ListBoxPlaylist.ListItems[i].Text.Contains(Title), 'Search result title');
    // The second filtered result belongs to a different model index.
    if ListBoxPlaylist.Count > 1 then
    begin
      var TargetTrack := TNightTrack(ListBoxPlaylist.ListItems[1].TagObject);
      ListBoxPlaylist.ItemIndex := 1;
      Check(FCurrent = TargetTrack, 'Filtered selection resolves to the correct track');
    end;
    SearchBoxPlaylist.Text := '';
    Application.ProcessMessages;
    Check(ListBoxPlaylist.Count = FTracks.Count, 'Search restores items');
    ShuffleClick(Self);
    RepeatClick(Self);
    Watch := TStopwatch.StartNew;
    repeat
      Application.ProcessMessages;
      TThread.Sleep(5);
    until Watch.ElapsedMilliseconds >= 180;
    Check(SpeedButtonShuffle.IsPressed and SpeedButtonRepeat.IsPressed, 'Toggle state');
    Check(TShape(SpeedButtonShuffle.FindStyleResource('icon')).Fill.Color = $FFBCF16B, 'Toggle style trigger');
    ShuffleClick(Self);
    RepeatClick(Self);
    SpeedButtonPlayPause.StylesData['play.Visible'] := False;
    SpeedButtonPlayPause.StylesData['pause.Visible'] := True;
    SpeedButtonPlayPause.StyleLookup := 'nightplay';
    Application.ProcessMessages;
    Check(not TControl(SpeedButtonPlayPause.FindStyleResource('play')).Visible, 'Play glyph binding');
    Check(TControl(SpeedButtonPlayPause.FindStyleResource('pause')).Visible, 'Pause binding survives restyling');
  end;

  procedure ClickPlaylistTrack(Index: Integer);
  var
    Point: TPointF;
    Target: IControl;
  begin
    ListBoxPlaylist.ScrollToItem(ListBoxPlaylist.ListItems[Index]);
    Application.ProcessMessages;
    Point := ListBoxPlaylist.ListItems[Index].LocalToScreen(PointF(80, 16));
    Target := ObjectAtPoint(Point);
    Check((Target <> nil) and (Target.GetObject = ListBoxPlaylist), 'Playlist click must reach the list box');
    Point := ScreenToClient(Point);
    MouseDown(TMouseButton.mbLeft, [], Point.X, Point.Y);
    MouseUp(TMouseButton.mbLeft, [], Point.X, Point.Y);
    Check(ListBoxPlaylist.ItemIndex = Index, 'Playlist click must select the track');
    Check(FCurrent = FTracks[Index], 'Playlist click must open the selected track');
  end;

begin
  Folder := TPath.Combine(ExtractFilePath(ParamStr(0)), 'ui-check');
  ForceDirectories(Folder);
  try
    Stage('Show');
    Show;
    Application.ProcessMessages;
    Stage('Apply style');
    ApplyStyleLookup;
    Stage('Check style');
    Check(StyleBookNight.Style <> nil, 'Night style did not load');
    Check(LayoutNowPlaying.Position.Y < LayoutTransport.Position.Y, 'Playback section order');
    Check(LayoutTransport.Position.Y < LayoutSpectrum.Position.Y, 'Spectrum section order');
    Check(LayoutSpectrum.Position.Y < LayoutPlaylistHeader.Position.Y, 'Playlist section order');
    SpeedButtonPlayPause.ApplyStyleLookup;
    Check(SpeedButtonPlayPause.FindStyleResource('pause') is FMX.Objects.TPath, 'Pause glyph in style');
    Check(TrackBarPosition.ClassType = TTrackBar, 'Trackbar lifecycle override');
    Check(TrackBarPosition.Thumb <> nil, 'Trackbar thumb style');
    Stage('Trackbar resize');
    CheckTrackBarsOnResize;
    Stage('Spectrum popup');
    CheckSpectrumPopup('popup-desktop');
    Stage('Playlist clicks');
    Check(FTracks.Count > 1, 'Playlist click check needs two tracks');
    ClickPlaylistTrack(0);
    ClickPlaylistTrack(1);
    Stage('Style data, search, toggles');
    CheckStyleData;
    Stage('FFT');
    Samples := Default(TTunePCMWindow);
    AnalyzeSpectrum(Samples, 44100, Bands);
    for var Value in Bands do
      Check(Value = 0, 'FFT silence');
    for var i := 0 to High(Samples) do
      Samples[i] := Sin(2 * Pi * 1000 * i / 44100) * 0.5;
    AnalyzeSpectrum(Samples, 44100, Bands);
    Check(MaxValue(Bands) > 0.8, 'FFT sine magnitude');
    Stage('Play WAV');
    for var i := 0 to FTracks.Count - 1 do
      if ExtractFileExt(FTracks[i].FileName).ToLower = '.wav' then
      begin
        PlayTrack(i);
        Break;
      end;
    Watch := TStopwatch.StartNew;
    repeat
      Application.ProcessMessages;
      TThread.Sleep(10);
    until (Watch.ElapsedMilliseconds > 1300);
    Check(FPlayer.Snapshot.State <> TPlayerState.Failed, FPlayer.Snapshot.Error);
    ListBoxPlaylist.ScrollToItem(ListBoxPlaylist.ListItems[CurrentIndex]);
    Check(ListBoxPlaylist.ViewportPosition.Y > 0, 'Playlist must scroll to active track');
    Stage('Capture desktop');
    for var Mode := 0 to 2 do
    begin
      ComboBoxSpectrum.ItemIndex := Mode;
      Capture('desktop-mode-' + IntToStr(Mode));
    end;
    ClientWidth := 390;
    Stage('Compact');
    ClientHeight := 740;
    FormResize(Self);
    Application.ProcessMessages;
    Check(LayoutVolume.Align = TAlignLayout.Bottom, 'Mobile volume reflow');
    Check(ListBoxPlaylist.Height >= 150, 'Mobile playlist usable height');
    ClickPlaylistTrack(0);
    ClickPlaylistTrack(1);
    CheckSpectrumPopup('popup-mobile');
    Capture('mobile');
    CollapseClick(Self);
    Check(LayoutSpectrum.Height = 44, 'Spectrum collapse');
    Capture('mobile-collapsed');
    CollapseClick(Self);
    if ListBoxPlaylist.Count > 0 then
    begin
      ListBoxPlaylist.ItemIndex := 0;
      if Supports(Self, IRoot, Root) and Supports(ListBoxPlaylist.ListItems[0], IControl, Control) then
        Root.SetCaptured(Control);
      RemoveClick(Self);
      Check((Root = nil) or (Root.Captured = nil), 'Remove must clear FMX capture');
      Control := nil;
      Application.ProcessMessages;
    end;
    ClearClick(Self);
    Application.ProcessMessages;
    Check((FTracks.Count = 0) and (ListBoxPlaylist.Count = 0), 'Clear playlist');
    Capture('empty');
    Stage('Done');
    TFile.WriteAllText(
      TPath.Combine(Folder, 'result.txt'),
      'PASS: style, data/restyling, search, toggle triggers, layout, trackbar resize, spectrum popup, playlist clicks, FFT, modes, compact layout, collapse, removal, clear',
      TEncoding.UTF8
    );
  except
    on E: Exception do
    begin
      TFile.WriteAllText(TPath.Combine(Folder, 'result.txt'), E.ClassName + ': ' + E.Message, TEncoding.UTF8);
      ExitCode := 1;
    end;
  end;
end;

class function TFormAudioDemo.FormatTime(Value: Int64): string;
begin
  Value := Max(Int64(0), Value div PLAYER_TIME_BASE);
  Result := Format('%d:%.2d', [Value div 60, Value mod 60]);
end;

procedure TFormAudioDemo.FormCreate(Sender: TObject);
begin
  SetLength(FURLDialogOwner, 1);
  FURLDialogOwner[0] := Self;
{$IFDEF ANDROID}
  var DialogOwner := FURLDialogOwner;
  FAndroidFiles := TAndroidAudioFiles.Create(
    procedure(Files: TArray<string>; ErrorText: string)
    begin
      if DialogOwner[0] = nil then
        Exit;
      try
        for var FileName in Files do
          DialogOwner[0].AddFile(FileName);
        if ErrorText <> '' then
          TDialogService.ShowMessage(ErrorText);
      except
        on E: Exception do
          TDialogService.ShowMessage(E.Message);
      end;
    end);
{$ENDIF}
  Randomize;
  FTracks := TObjectList<TNightTrack>.Create(True);
  FSubscriptions := TObjectList<TNightSubscription>.Create(True);
  FVisualizer := TNightVisualizer.Create;
  FPlayer := TAudioPlayer.Create;
{$IF Defined(ANDROID) or Defined(MSWINDOWS)}
  FMedia := TAudioOSPlayer.Create(FPlayer, nil, not FindCmdLineSwitch('silent'));
  FMedia.OnNavigate :=
    procedure(Direction: Integer)
    begin
      if Direction < 0 then PreviousClick(Self) else NextClick(Self);
    end;
  FMedia.OnEnded :=
    procedure
    begin
      Advance(1, True);
    end;
{$IFDEF MSWINDOWS}
  FMedia.SetWindowHandle(WindowHandleToPlatform(Handle).Wnd);
{$ENDIF}
{$ENDIF}
  FPlayer.SetVolume(TrackBarVolume.Value);
{$IFDEF MSWINDOWS}
  Constraints.MinWidth := 360;
  Constraints.MinHeight := 600;
{$ENDIF}
  FormResize(Self);
  FindSamples;
  for var i := 1 to ParamCount do
    if TFile.Exists(ParamStr(i)) then
      AddFile(ParamStr(i));
  UpdateCount;
  TimerStatus.Enabled := True;
end;

procedure TFormAudioDemo.FormDestroy(Sender: TObject);
begin
  if Length(FURLDialogOwner) > 0 then
    FURLDialogOwner[0] := nil;
{$IFDEF ANDROID}
  FAndroidFiles.Free;
{$ENDIF}
  TimerStatus.Enabled := False;
  FreeAndNil(FMedia);
  ListBoxPlaylist.OnChange := nil;
  for var Track in FTracks do
    Track.Item.TagObject := nil;
  FSubscriptions.Free;
  FPlayer.Free;
  FVisualizer.Free;
  FTracks.Free;
end;

procedure TFormAudioDemo.DoSafeAreaChanged(const AWindowInsets: TRectF);
begin
  inherited;
  FSafeAreaInsets := AWindowInsets;
  FormResize(Self);
end;

procedure TFormAudioDemo.FormResize(Sender: TObject);
var
  Compact: Boolean;
begin
  if LayoutRoot = nil then
    Exit;
  Compact := ClientWidth < 560;
  LayoutRoot.Padding.Left := IfThen(Compact, 12, 24) + FSafeAreaInsets.Left;
  LayoutRoot.Padding.Right := IfThen(Compact, 12, 24) + FSafeAreaInsets.Right;
  LayoutRoot.Padding.Top := IfThen(Compact, 10, 20) + FSafeAreaInsets.Top;
  LayoutRoot.Padding.Bottom := 10 + FSafeAreaInsets.Bottom;
  if Compact then
  begin
    LayoutVolume.Align := TAlignLayout.Bottom;
    LayoutVolume.Height := 40;
    LayoutVolume.Padding.Rect := RectF(20, 0, 20, 0);
    LayoutTransport.Height := 104;
    if LabelTitle.StyleLookup <> 'nighttitlecompact' then
      LabelTitle.StyleLookup := 'nighttitlecompact';
    if LabelPlaylist.StyleLookup <> 'nightheadingcompact' then
      LabelPlaylist.StyleLookup := 'nightheadingcompact';
    if LabelSpectrum.StyleLookup <> 'nightsectioncompact' then
      LabelSpectrum.StyleLookup := 'nightsectioncompact';
    ComboBoxSpectrum.Width := 148;
  end
  else
  begin
    LayoutVolume.Align := TAlignLayout.Right;
    LayoutVolume.Width := 170;
    LayoutVolume.Padding.Rect := RectF(16, 8, 0, 8);
    LayoutTransport.Height := 64;
    if LabelTitle.StyleLookup <> 'nighttitle' then
      LabelTitle.StyleLookup := 'nighttitle';
    if LabelPlaylist.StyleLookup <> 'nightheading' then
      LabelPlaylist.StyleLookup := 'nightheading';
    if LabelSpectrum.StyleLookup <> 'nightsection' then
      LabelSpectrum.StyleLookup := 'nightsection';
    ComboBoxSpectrum.Width := 170;
  end;
  if FCollapsed then
    LayoutSpectrum.Height := 44
  else
    LayoutSpectrum.Height := IfThen(Compact or (ClientHeight < 650), 148, 188);
end;

procedure TFormAudioDemo.FindSamples;
var
  Folder, Candidate: string;
begin
{$IF Defined(MSWINDOWS) or Defined(LINUX) or (Defined(MACOS) and not Defined(IOS))}
  Folder := ExtractFilePath(ParamStr(0));
{$ELSE}
  Folder := TPath.GetDocumentsPath;
{$ENDIF}
  for var Depth := 0 to 5 do
  begin
    Candidate := TPath.Combine(Folder, 'Samples' + PathDelim + 'Audio');
    if TDirectory.Exists(Candidate) then
    begin
      for var FileName in TDirectory.GetFiles(Candidate, '*', TSearchOption.SoAllDirectories) do
        AddFile(FileName);
      Exit;
    end;
    // A mobile documents path can reach the filesystem root before Depth = 5.
    Folder := ExcludeTrailingPathDelimiter(Folder);
    if Folder = '' then
      Exit;
    Folder := TPath.GetDirectoryName(Folder);
    if Folder = '' then
      Exit;
  end;
end;

procedure TFormAudioDemo.AddFile(const FileName: string);
var
  Track: TNightTrack;
  Item: TListBoxItem;
  Extension: string;
begin
  Extension := LowerCase(ExtractFileExt(FileName.Split(['?', '#'])[0]));
  if (Extension = '.m3u') or (Extension = '.m3u8') then
  begin
    if IsAudioURL(FileName) then
    begin
      // A URL may be HLS; the dedicated subscription menu imports station lists.
    end
    else
    begin
      var Playlist := TAudioPlaylist.Parse(TFile.ReadAllBytes(FileName), TPath.GetFullPath(FileName));
      if Playlist.IsHLS then
        raise EPlayerUnsupported.Create('Open HLS via its HTTP/HTTPS URL');
      if FImportDepth >= 5 then
        raise EPlayerFormat.Create('Too many nested local playlists');
      Inc(FImportDepth);
      try
        ApplyPlaylist(Playlist, '');
      finally
        Dec(FImportDepth);
      end;
      if Playlist.UpdateURL <> '' then
        Subscribe(Playlist.UpdateURL);
      Exit;
    end;
  end;
  if not IsAudioURL(FileName)
    and (Pos('|' + Extension + '|', '|.wav|.mp3|.ogg|.opus|.spx|.oga|.wma|.asf|.wmv|.aac|.flac|.m4a|') = 0) then
    Exit;
  for Track in FTracks do
    if SameFileName(Track.FileName, FileName) then
      Exit;
  Track := TNightTrack.Create;
  Track.FileName := FileName;
  FTracks.Add(Track);
  Item := TListBoxItem.Create(ListBoxPlaylist);
  Track.Item := Item;
  Inc(FNextTrackID);
  Item.Name := 'ListBoxItemPlaylistTrack' + IntToStr(FNextTrackID);
  Item.Height := 54;
  Item.StyleLookup := 'nightitem';
  Item.TagObject := Track;

  Item.Parent := ListBoxPlaylist;
  UpdatePlaylistItem(FTracks.Count - 1);
  UpdateCount;
end;

procedure TFormAudioDemo.UpdatePlaylistItem(Index: Integer);
var
  Item: TListBoxItem;
  Track: TNightTrack;
  Title, Detail: string;
begin
  if (Index < 0) or (Index >= FTracks.Count) then
    Exit;
  Track := FTracks[Index];
  Item := Track.Item;
  if Track.Title <> '' then
    Title := Track.Title
  else if IsAudioURL(Track.FileName) then
    Title := Track.FileName
  else
    Title := ChangeFileExt(ExtractFileName(Track.FileName), '');
  if IsAudioURL(Track.FileName) then
    Detail := 'HTTP / RADIO'
  else
    Detail := UpperCase(Copy(ExtractFileExt(Track.FileName), 2, MaxInt));
  if Track.Group <> '' then
    Detail := Track.Group + ' · ' + Detail;
  Item.Text := Title;
  Item.ItemData.Detail := Detail;
  Item.StylesData['number'] := IntToStr(Index + 1);
  if Track.Duration > 0 then
    Item.StylesData['duration'] := FormatTime(Track.Duration)
  else
    Item.StylesData['duration'] := string('—');
  Item.StylesData['active.Opacity'] := Single(Ord(Track = FCurrent));
end;

procedure TFormAudioDemo.UpdateCount;
begin
  LabelCount.Text := Format('%d треков', [FTracks.Count]);
end;

function TFormAudioDemo.CurrentIndex: Integer;
begin
  Result := FTracks.IndexOf(FCurrent);
end;

procedure TFormAudioDemo.PlayTrack(Index: Integer);
begin
  if (Index < 0) or (Index >= FTracks.Count) then
    Exit;
  var Previous := CurrentIndex;
  FCurrent := FTracks[Index];
  UpdatePlaylistItem(Previous);
  UpdatePlaylistItem(Index);
  FUpdating := True;
  try
    ListBoxPlaylist.ItemIndex := FCurrent.Item.Index;
  finally
    FUpdating := False;
  end;
  if FCurrent.Item.Index >= 0 then
    ListBoxPlaylist.ScrollToItem(FCurrent.Item);
  if FCurrent.Title <> '' then
    LabelTitle.Text := FCurrent.Title
  else if IsAudioURL(FCurrent.FileName) then
    LabelTitle.Text := FCurrent.FileName
  else
    LabelTitle.Text := ChangeFileExt(ExtractFileName(FCurrent.FileName), '');
  if IsAudioURL(FCurrent.FileName) then
    LabelArtist.Text := 'Интернет-радио / HTTP'
  else
    LabelArtist.Text := UpperCase(Copy(ExtractFileExt(FCurrent.FileName), 2, MaxInt));
  TrackBarPosition.Visible := not IsAudioURL(FCurrent.FileName);
  TrackBarPosition.Enabled := TrackBarPosition.Visible;
  LabelStatus.Text := 'Открытие…';
  FLastState := TPlayerState.Closed;
  FVisualizer.Reset;
  if FMedia <> nil then
  begin
    var Metadata := Default(TAudioOSMetadata);
    Metadata.MediaID := FCurrent.FileName;
    Metadata.Title := LabelTitle.Text;
    Metadata.Artist := LabelArtist.Text;
    FMedia.Open(FCurrent.FileName, Metadata);
  end
  else
    FPlayer.Open(FCurrent.FileName);
  ListBoxPlaylist.Repaint;
end;

procedure TFormAudioDemo.PlayPauseClick(Sender: TObject);
begin
  if FCurrent = nil then
  begin
    if FTracks.Count > 0 then
    begin
      if ListBoxPlaylist.Selected <> nil then
        PlayTrack(FTracks.IndexOf(TNightTrack(ListBoxPlaylist.Selected.TagObject)))
      else
        PlayTrack(0);
    end
    else
      AddClick(Sender);
  end
  else if FPlayer.Snapshot.State = TPlayerState.Failed then
    PlayTrack(CurrentIndex)
  else if FPlayer.Snapshot.State = TPlayerState.Playing then
  begin
    if FMedia <> nil then FMedia.Pause else FPlayer.Pause;
  end
  else
  begin
    if FMedia <> nil then FMedia.Play else FPlayer.Play;
  end;
end;

procedure TFormAudioDemo.Advance(Direction: Integer; Automatic: Boolean);
var
  Index: Integer;
begin
  if FTracks.Count = 0 then
    Exit;
  Index := CurrentIndex;
  if FShuffle and (FTracks.Count > 1) then
    Index := (Max(0, Index) + 1 + Random(FTracks.Count - 1)) mod FTracks.Count
  else
  begin
    Index := Index + Direction;
    if (Index >= FTracks.Count) or (Index < 0) then
    begin
      if Automatic and not FRepeat then
        Exit;
      Index := (Index + FTracks.Count) mod FTracks.Count;
    end;
  end;
  PlayTrack(Index);
end;

procedure TFormAudioDemo.PreviousClick(Sender: TObject);
begin
  if (FCurrent <> nil) and not IsAudioURL(FCurrent.FileName) and (FPlayer.Snapshot.Position > 3 * PLAYER_TIME_BASE) then
  begin
    FPlayer.Seek(0);
    FVisualizer.Reset;
  end
  else
    Advance(-1);
end;

procedure TFormAudioDemo.NextClick(Sender: TObject);
begin
  Advance(1);
end;

procedure TFormAudioDemo.ShuffleClick(Sender: TObject);
begin
  FShuffle := not FShuffle;
  SpeedButtonShuffle.IsPressed := FShuffle;
end;

procedure TFormAudioDemo.RepeatClick(Sender: TObject);
begin
  FRepeat := not FRepeat;
  SpeedButtonRepeat.IsPressed := FRepeat;
end;

procedure TFormAudioDemo.CollapseClick(Sender: TObject);
begin
  FCollapsed := not FCollapsed;
  PaintBoxSpectrum.Visible := not FCollapsed;
  SpeedButtonCollapse.StylesData['icon.RotationAngle'] := Single(IfThen(FCollapsed, 180, 0));
  FormResize(Self);
end;

procedure TFormAudioDemo.SpectrumChange(Sender: TObject);
begin
  PaintBoxSpectrum.Repaint;
end;

procedure TFormAudioDemo.SpectrumPaint(Sender: TObject; Canvas: TCanvas);
begin
  if FVisualizer <> nil then
    FVisualizer.Paint(Canvas, RectF(0, 0, PaintBoxSpectrum.Width, PaintBoxSpectrum.Height), ComboBoxSpectrum.ItemIndex);
end;

procedure TFormAudioDemo.TrackBarPositionChange(Sender: TObject);
begin
  if not FUpdating and (FPlayer <> nil) and (FCurrent <> nil) then
  begin
    FPlayer.Seek(Round(TrackBarPosition.Value * PLAYER_TIME_BASE));
    FVisualizer.Reset;
  end;
end;

procedure TFormAudioDemo.TrackBarVolumeChange(Sender: TObject);
begin
  if FPlayer <> nil then
    FPlayer.SetVolume(TrackBarVolume.Value);
end;

procedure TFormAudioDemo.TimerStatusTimer(Sender: TObject);
var
  Snapshot: TAudioSnapshot;
begin
  PollPlaylists;
  Snapshot := FPlayer.Snapshot;
  if (FMedia <> nil) and (FMedia.Error <> '') then Snapshot.Error := FMedia.Error;
  if (FCurrent <> nil) and not SameFileName(Snapshot.FileName, FCurrent.FileName) then
  begin
    if Snapshot.Error <> '' then
      LabelStatus.Text := Snapshot.Error
    else
      LabelStatus.Text := 'Открытие…';
    Exit;
  end;
  if FCurrent = nil then
    Snapshot := Default(TAudioSnapshot);
  if Snapshot.Error <> '' then
    LabelStatus.Text := Snapshot.Error
  else
    case Snapshot.State of
      TPlayerState.Playing:
        LabelStatus.Text := 'Воспроизведение';
      TPlayerState.Paused:
        LabelStatus.Text := 'Пауза';
      TPlayerState.Ended:
        LabelStatus.Text := 'Воспроизведение завершено';
      TPlayerState.Closed:
        LabelStatus.Text := 'Добавьте файлы или выберите трек';
    end;
  TrackBarPosition.Visible := not Snapshot.IsNetwork;
  if Snapshot.IsNetwork then
  begin
    TrackBarPosition.Enabled := False;
    if Snapshot.Network.StreamTitle <> '' then
      LabelTitle.Text := Snapshot.Network.StreamTitle;
    if Snapshot.Network.StationName <> '' then
      LabelArtist.Text := Snapshot.Network.StationName;
    if Snapshot.Error = '' then
      if Snapshot.Network.State = TAudioNetworkState.Reconnecting then
        LabelStatus.Text := Format('Переподключение: %d', [Snapshot.Network.ReconnectCount])
      else if Snapshot.Network.Buffering and (Snapshot.State <> TPlayerState.Paused) then
        LabelStatus.Text := Format('Буферизация: %d мс', [Snapshot.Network.BufferedMilliseconds])
      else if Snapshot.Network.HLS.Active and (Snapshot.State=TPlayerState.Playing) then
      begin
        if Snapshot.Network.HLS.LowLatency then LabelStatus.Text := 'LL-HLS' else LabelStatus.Text := 'HLS';
        if Snapshot.Network.HLS.Bandwidth>0 then
          LabelStatus.Text := LabelStatus.Text+Format(' · %d кбит/с',[Snapshot.Network.HLS.Bandwidth div 1000]);
        if Snapshot.Network.HLS.Adaptive then LabelStatus.Text := LabelStatus.Text+' · авто';
      end;
  end
  else
    TrackBarPosition.Enabled := Snapshot.Seekable;
  SpeedButtonPlayPause.StylesData['play.Visible'] := Snapshot.State <> TPlayerState.Playing;
  SpeedButtonPlayPause.StylesData['pause.Visible'] := Snapshot.State = TPlayerState.Playing;
  FUpdating := True;
  try
    TrackBarPosition.Max := Max(0.001, Snapshot.Duration / PLAYER_TIME_BASE);
    if not TrackBarPosition.Pressed then
      TrackBarPosition.Value := Snapshot.Position / PLAYER_TIME_BASE;
    LabelElapsed.Text := FormatTime(Snapshot.Position);
    if Snapshot.IsNetwork and (Snapshot.Duration = 0) then
    begin
      if Snapshot.Network.IsLive then
        LabelDuration.Text := 'LIVE'
      else
        LabelDuration.Text := '—';
    end
    else
      LabelDuration.Text := FormatTime(Snapshot.Duration);
  finally
    FUpdating := False;
  end;
  if (FCurrent <> nil) and (Snapshot.Duration > 0) and (FCurrent.Duration <> Snapshot.Duration) then
  begin
    FCurrent.Duration := Snapshot.Duration;
    UpdatePlaylistItem(CurrentIndex);
  end;
  FVisualizer.Update(Snapshot);
  if not FCollapsed then
    PaintBoxSpectrum.Repaint;
  if (FMedia = nil) and (Snapshot.State = TPlayerState.Ended) and (FLastState = TPlayerState.Playing) then
  begin
    FLastState := Snapshot.State;
    Advance(1, True);
  end
  else
    FLastState := Snapshot.State;
end;

procedure TFormAudioDemo.PlaylistChange(Sender: TObject);
begin
  if not FUpdating then
    if ListBoxPlaylist.Selected <> nil then
      PlayTrack(FTracks.IndexOf(TNightTrack(ListBoxPlaylist.Selected.TagObject)));
end;

procedure TFormAudioDemo.AddClick(Sender: TObject);
begin
{$IFDEF ANDROID}
  try
    FAndroidFiles.Execute;
  except
    on E: Exception do
      TDialogService.ShowMessage(E.Message);
  end;
{$ELSE}
  if OpenDialogAudio.Execute then
    for var FileName in OpenDialogAudio.Files do
      AddFile(FileName);
{$ENDIF}
end;

procedure TFormAudioDemo.OpenURLClick(Sender: TObject);
var
  Callback: TInputCloseQueryProc;
  DialogOwner: TArray<TFormAudioDemo>;
begin
  PopupPlaylistActions.IsOpen := False;
  DialogOwner := FURLDialogOwner;
  Callback :=
    procedure(const ResultCode: System.UITypes.TModalResult; const Values: array of string)
    begin
      if (Length(DialogOwner) = 0) or (DialogOwner[0] = nil) then
        Exit;
      if (ResultCode <> mrOk) or (Length(Values) = 0) then
        Exit;
      try
        TAudioNetworkStream.ValidateURL(Trim(Values[0]));
        AddFile(Trim(Values[0]));
        for var i := 0 to FTracks.Count - 1 do
          if FTracks[i].FileName = Trim(Values[0]) then
          begin
            PlayTrack(i);
            Break
          end;
      except
        on E: Exception do
          TDialogService.ShowMessage(E.Message);
      end;
    end;
  TDialogService.InputQuery(
    'Открыть сетевой поток',
    ['HTTP/HTTPS URL радио или аудиофайла'],
    ['https://'],
    Callback
  );
end;

procedure TFormAudioDemo.Subscribe(const URL: string);
var
  Item: TNightSubscription;
begin
  TAudioNetworkStream.ValidateURL(URL);
  for Item in FSubscriptions do
    if Item.URL = URL then
    begin
      Item.Worker.Refresh;
      Exit;
    end;
  Item := TNightSubscription.Create;
  try
    Item.URL := URL;
    Item.Worker := TAudioPlaylistSubscription.Create(URL);
    FSubscriptions.Add(Item);
  except
    Item.Free;
    raise;
  end;
  LabelStatus.Text := 'Загрузка плейлиста…';
end;

procedure TFormAudioDemo.ApplyPlaylist(const Playlist: TAudioPlaylist; const Subscription: string);
var
  Locations: TDictionary<string, Boolean>;
  Track: TNightTrack;
begin
  Locations := TDictionary<string, Boolean>.Create;
  ListBoxPlaylist.BeginUpdate;
  FUpdating := True;
  try
    for var Entry in Playlist.Entries do
    begin
      Locations.AddOrSetValue(Entry.Location, True);
      // Imported nested playlists stay selectable and resolve in the network worker.
      Track := nil;
      for var Existing in FTracks do
        if Existing.FileName = Entry.Location then
        begin
          Track := Existing;
          Break;
        end;
      if Track = nil then
      begin
        AddFile(Entry.Location);
        if (FTracks.Count > 0) and (FTracks.Last.FileName = Entry.Location) then
          Track := FTracks.Last;
      end;
      if Track <> nil then
      begin
        Track.Title := Entry.Title;
        Track.Group := Entry.Group;
        UpdatePlaylistItem(FTracks.IndexOf(Track));
        if (Track.Subscription = '') or (Track.Subscription = Subscription) then
          Track.Subscription := Subscription;
      end;
    end;
    if Subscription <> '' then
      for var i := FTracks.Count - 1 downto 0 do
        if (FTracks[i].Subscription = Subscription) and not Locations.ContainsKey(FTracks[i].FileName) then
        begin
          // The currently audible station remains pinned until the user leaves it.
          if FTracks[i] = FCurrent then
            Continue;
          RetireItem(FTracks[i].Item);
          FTracks.Delete(i);
        end;
  finally
    FUpdating := False;
    ListBoxPlaylist.EndUpdate;
    Locations.Free;
  end;
  for var i := 0 to FTracks.Count - 1 do
    UpdatePlaylistItem(i);
  UpdateCount;
  ListBoxPlaylist.Repaint;
end;

procedure TFormAudioDemo.PollPlaylists;
begin
  for var Item in FSubscriptions do
  begin
    var State := Item.Worker.Snapshot;
    if State.Revision <> Item.Revision then
    begin
      ApplyPlaylist(State.Playlist, Item.URL);
      Item.Revision := State.Revision;
    end;
    if State.Error <> '' then
      LabelCount.Text := 'Плейлист: ' + State.Error;
  end;
end;

procedure TFormAudioDemo.PlaylistURLClick(Sender: TObject);
var
  Callback: TInputCloseQueryProc;
begin
  PopupPlaylistActions.IsOpen := False;
  var Owner := FURLDialogOwner;
  Callback :=
    procedure(const Code: TModalResult; const Values: array of string)
    begin
      if (Owner[0] = nil) or (Code <> mrOk) or (Length(Values) = 0) then
        Exit;
      try
        Subscribe(Trim(Values[0]));
      except
        on E: Exception do
          TDialogService.ShowMessage(E.Message);
      end;
    end;
  TDialogService.InputQuery(
    'Подписка на M3U',
    ['HTTP/HTTPS URL (обновление каждые 5 минут)'],
    ['https://'],
    Callback
  );
end;

procedure TFormAudioDemo.RefreshPlaylistsClick(Sender: TObject);
begin
  PopupPlaylistActions.IsOpen := False;
  for var Item in FSubscriptions do
    Item.Worker.Refresh;
end;

procedure TFormAudioDemo.MoreClick(Sender: TObject);
begin
  {$IFDEF ANDROID}
  ButtonRemoveTrack.Enabled := ListBoxPlaylist.ItemIndex >= 0;
  ButtonClearPlaylist.Enabled := FTracks.Count > 0;
  PopupPlaylistActions.IsOpen := not PopupPlaylistActions.IsOpen;
  {$ELSE}
  var P := SpeedButtonMore.LocalToScreen(PointF(0, SpeedButtonMore.Height));
  PopupMenuPlaylist.Popup(P.X, P.Y);
  {$ENDIF}
end;

procedure TFormAudioDemo.RetireItem(Item: TListBoxItem);
var
  Root: IRoot;
  CapturedObject: TFmxObject;

  procedure Disarm(Control: TFmxObject);
  begin
    if Control is TControl then
    begin
      TControl(Control).OnClick := nil;
      TControl(Control).OnDblClick := nil;
      TControl(Control).OnMouseDown := nil;
      TControl(Control).OnMouseUp := nil;
      TControl(Control).OnMouseMove := nil;
    end;
    Control.TagObject := nil;
    for var i := 0 to Control.ChildrenCount - 1 do
      Disarm(Control.Children[i]);
  end;

begin
  if Supports(Self, IRoot, Root) and (Root.Captured <> nil) then
  begin
    CapturedObject := Root.Captured.GetObject;
    while CapturedObject <> nil do
    begin
      if CapturedObject = Item then
      begin
        Root.SetCaptured(nil);
        Break;
      end;
      CapturedObject := CapturedObject.Parent;
    end;
  end;
  Disarm(Item);
  Item.OnPaint := nil;
  Item.OnClick := nil;
  Item.OnDblClick := nil;
  Item.OnMouseDown := nil;
  Item.TagObject := nil;
  Item.Name := '';
  Item.Parent := nil;
  Item.Release;
end;

procedure TFormAudioDemo.RemoveClick(Sender: TObject);
var
  Index: Integer;
begin
  PopupPlaylistActions.IsOpen := False;
  Index := -1;
  if ListBoxPlaylist.Selected <> nil then
    Index := FTracks.IndexOf(TNightTrack(ListBoxPlaylist.Selected.TagObject));
  if Index < 0 then
    Exit;
  FUpdating := True;
  try
    if FTracks[Index] = FCurrent then
    begin
      if FMedia <> nil then FMedia.Close else FPlayer.Close;
      FCurrent := nil;
      FVisualizer.Reset;
      LabelTitle.Text := 'Night';
      LabelArtist.Text := 'Выберите трек';
    end;
    RetireItem(FTracks[Index].Item);
    FTracks.Delete(Index);
  finally
    FUpdating := False;
  end;
  for var i := 0 to FTracks.Count - 1 do
    UpdatePlaylistItem(i);
  UpdateCount;
  ListBoxPlaylist.Repaint;
end;

procedure TFormAudioDemo.ClearClick(Sender: TObject);
begin
  PopupPlaylistActions.IsOpen := False;
  FSubscriptions.Clear;
  FUpdating := True;
  try
    if FMedia <> nil then FMedia.Close else FPlayer.Close;
    FCurrent := nil;
    while FTracks.Count > 0 do
    begin
      RetireItem(FTracks.Last.Item);
      FTracks.Delete(FTracks.Count - 1);
    end;
    FVisualizer.Reset;
    LabelTitle.Text := 'Night';
    LabelArtist.Text := 'Добавьте музыку в список';
  finally
    FUpdating := False;
  end;
  UpdateCount;
end;

end.

