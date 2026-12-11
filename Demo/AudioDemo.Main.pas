unit AudioDemo.Main;

interface

uses
  System.SysUtils, System.Classes, System.Types, System.UITypes,
  System.Generics.Collections, FMX.Types, FMX.Controls, FMX.Forms, FMX.Layouts,
  FMX.StdCtrls, FMX.TabControl, FMX.ListBox, FMX.Controls.Presentation, FMX.Dialogs, FMX.Objects,
  FMX.Effects, FMX.Filter.Effects, FMX.Ani, FMX.Styles.Objects, FMX.Graphics,
  FMX.Menus, FMX.DialogService, FMX.Edit, FMX.SearchBox, FMXAudio.Network,
  FMXAudio.Playlists, FMXAudio.Types, FMXAudio.Engine, FMXAudio.Player,
  AudioDemo.Visualizer, FMXAudio.UI.OS, FMXAudio.UI.Player
{$IFDEF ANDROID}
    , AudioDemo.AndroidFiles
{$ENDIF}
;

type
  // Both demo sliders use a rail inset to the limits of the thumb's travel.
  TTrackBar = class(FMX.StdCtrls.TTrackBar)
  private
    procedure UpdateRailFill;
  protected
    procedure DoRealign; override;
    procedure DoChanged; override;
    procedure DoTracking; override;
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
    LayoutTabBar: TLayout;
    PanelTabBar: TPanel;
    SpeedButtonPlayerTab: TSpeedButton;
    SpeedButtonPlaylistTab: TSpeedButton;
    LayoutDesktopPlaylist: TLayout;
    PanelPlaylistDivider: TPanel;
    LayoutPlaylist: TLayout;
    LayoutPlaylistHeader: TLayout;
    SpeedButtonMore: TSpeedButton;
    SpeedButtonAdd: TSpeedButton;
    LayoutPlaylistHeading: TLayout;
    LabelPlaylist: TLabel;
    LabelPlaylistError: TLabel;
    LayoutMiniPlayer: TLayout;
    PanelMiniPlayer: TPanel;
    LayoutMiniCover: TLayout;
    ImageMiniCover: TImage;
    SpeedButtonMiniPlayPause: TSpeedButton;
    LayoutMiniText: TLayout;
    LayoutMiniLabels: TLayout;
    LabelMiniTitle: TLabel;
    LabelMiniArtist: TLabel;
    ListBoxPlaylist: TListBox;
    SearchBoxPlaylist: TSearchBox;
    TabControlContent: TTabControl;
    TabItemPlayer: TTabItem;
    LayoutPlayerHeader: TLayout;
    PanelPlayerHeader: TPanel;
    LabelPlayerHeader: TLabel;
    VertScrollBoxPlayer: TVertScrollBox;
    LayoutPlayer: TLayout;
    LayoutNowPlaying: TLayout;
    LayoutCover: TLayout;
    ImageCoverPlaceholder: TImage;
    ImageCover: TImage;
    LayoutMetadata: TLayout;
    LayoutMetadataText: TLayout;
    LabelTitle: TLabel;
    LabelArtist: TLabel;
    LayoutSeek: TLayout;
    TrackBarPosition: TTrackBar;
    LayoutSeekTimes: TLayout;
    LabelElapsed: TLabel;
    LabelDuration: TLabel;
    LayoutTransport: TLayout;
    LayoutPlayback: TLayout;
    LayoutButtons: TLayout;
    SpeedButtonShuffle: TSpeedButton;
    SpeedButtonPrevious: TSpeedButton;
    SpeedButtonPlayPause: TSpeedButton;
    SpeedButtonNext: TSpeedButton;
    SpeedButtonRepeat: TSpeedButton;
    LayoutVolume: TLayout;
    LayoutVolumeIcon: TLayout;
    PathVolumeIcon: TPath;
    LayoutVolumeHigh: TLayout;
    PathVolumeHigh: TPath;
    TrackBarVolume: TTrackBar;
    LayoutAudioBackend: TLayout;
    LabelAudioBackend: TLabel;
    ComboBoxAudioBackend: TComboBox;
    LayoutSpectrum: TLayout;
    PanelSpectrum: TPanel;
    LayoutSpectrumHeader: TLayout;
    SpeedButtonCollapse: TSpeedButton;
    ComboBoxSpectrum: TComboBox;
    LabelSpectrum: TLabel;
    PaintBoxSpectrum: TPaintBox;
    LabelStatus: TLabel;
    TabItemPlaylist: TTabItem;
    LayoutCompactPlaylist: TLayout;
    TimerStatus: TTimer;
    OpenDialogAudio: TOpenDialog;
    PopupPlaylistActions: TPopup;
    LayoutPlaylistActions: TLayout;
    PanelPlaylistActions: TPanel;
    ButtonOpenURL: TButton;
    ButtonPlaylistURL: TButton;
    ButtonRefreshPlaylists: TButton;
    ButtonRemoveTrack: TButton;
    ButtonClearPlaylist: TButton;
    PopupMenuPlaylist: TPopupMenu;
    MenuItemOpenURL: TMenuItem;
    MenuItemPlaylistURL: TMenuItem;
    MenuItemRefreshPlaylists: TMenuItem;
    MenuItemRemove: TMenuItem;
    MenuItemClear: TMenuItem;
    StyleBookNight: TStyleBook;
    procedure NavigateTabClick(Sender: TObject);
    procedure TabControlContentChange(Sender: TObject);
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
    procedure AudioBackendChange(Sender: TObject);
    procedure SpectrumPaint(Sender: TObject; Canvas: TCanvas);
    procedure AddClick(Sender: TObject);
    procedure OpenURLClick(Sender: TObject);
    procedure PlaylistURLClick(Sender: TObject);
    procedure RefreshPlaylistsClick(Sender: TObject);
    procedure MoreClick(Sender: TObject);
    procedure RemoveClick(Sender: TObject);
    procedure ClearClick(Sender: TObject);
    procedure PlaylistChange(Sender: TObject);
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
    FDirectOpenSequence, FArtworkRequest: UInt64;
    FCompact, FResizing: Boolean;
    FCompactTab: TTabItem;
    FNextTrackID, FImportDepth: Integer;
    procedure Subscribe(const URL: string);
    procedure ApplyPlaylist(const Playlist: TAudioPlaylist; const Subscription: string);
    procedure PollPlaylists;
    procedure AddFile(const FileName: string);
    procedure FindSamples;
    procedure InitAudioBackends;
    procedure PlayTrack(Index: Integer);
    procedure Advance(Direction: Integer; Automatic: Boolean = False);
    procedure LoadCover(const FileName: string);
    procedure UpdateMiniPlayer(Playing: Boolean);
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
  System.IOUtils, System.Math, System.Diagnostics, System.Threading, AudioDemo.Spectrum,
  FMXAudio.UI.Artwork, PCM.Audio.Backend, PCM.Audio.Factory, System.TypInfo
{$IFDEF MSWINDOWS}
    , FMX.Platform.Win, Winapi.Windows, Winapi.Messages, Winapi.ShlObj, Winapi.Dwmapi,
    FMXAudio.UI.OS.Windows.Taskbar
{$ENDIF}
;

{$IFDEF MSWINDOWS}
procedure ApplyNativeCaption(Window: HWND);
const
  UseImmersiveDarkMode = 20;
  CaptionColorAttribute = 35;
  TextColorAttribute = 36;
var
  Dark: BOOL;
  CaptionColor, TextColor: COLORREF;
begin
  Dark := False;
  CaptionColor := RGB(244, 246, 254);
  TextColor := RGB(18, 27, 62);
  DwmSetWindowAttribute(Window, UseImmersiveDarkMode, @Dark, SizeOf(Dark));
  DwmSetWindowAttribute(Window, CaptionColorAttribute, @CaptionColor, SizeOf(CaptionColor));
  DwmSetWindowAttribute(Window, TextColorAttribute, @TextColor, SizeOf(TextColor));
end;

procedure TFormAudioDemo.CreateHandle;
begin
  inherited;
  ApplyNativeCaption(WindowHandleToPlatform(Handle).Wnd);
  if FMedia <> nil then
    FMedia.SetWindowHandle(WindowHandleToPlatform(Handle).Wnd);
end;

procedure TFormAudioDemo.DestroyHandle;
begin
  if FMedia <> nil then
    FMedia.SetWindowHandle(0);
  inherited;
end;

procedure TFormAudioDemo.DoShow;
begin
  inherited;
  ApplyNativeCaption(WindowHandleToPlatform(Handle).Wnd);
  if FMedia <> nil then
    FMedia.SetWindowHandle(WindowHandleToPlatform(Handle).Wnd);
end;
{$ENDIF}

procedure TTrackBar.UpdateRailFill;
var
  Rail: TControl;
  Center: TPointF;
begin
  if (FTrackHighlight = nil) or (Thumb = nil) or (Thumb.ParentControl = nil) then
    Exit;
  Rail := FTrackHighlight.ParentControl;
  if Rail = nil then
    Exit;
  Center := Rail.ConvertLocalPointFrom(Thumb.ParentControl, GetThumbRect.CenterPoint);
  FTrackHighlight.Width := EnsureRange(Center.X, 0.0, Rail.Width);
end;

procedure TTrackBar.DoRealign;
begin
  inherited;
  UpdateRailFill;
end;

procedure TTrackBar.DoChanged;
begin
  inherited;
  UpdateRailFill;
end;

procedure TTrackBar.DoTracking;
begin
  inherited;
  UpdateRailFill;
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
      if Direction < 0 then
        PreviousClick(Self)
      else
        NextClick(Self);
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
  FRepeat := True;
  SpeedButtonRepeat.IsPressed := FRepeat;
  FPlayer.SetVolume(TrackBarVolume.Value);
  {$IFDEF MSWINDOWS}
  Constraints.MinWidth := 360;
  Constraints.MinHeight := 600;
  {$ENDIF}
  for var I := 0 to ComboBoxSpectrum.Items.Count - 1 do
    ComboBoxSpectrum.ListItems[I].StyleLookup := 'nightcomboitem';
  InitAudioBackends;
  FormResize(Self);
  FindSamples;
  for var i := 1 to ParamCount do
    if TFile.Exists(ParamStr(i)) then
      AddFile(ParamStr(i));
  TimerStatus.Enabled := True;
end;

procedure TFormAudioDemo.InitAudioBackends;

  procedure AddBackend(Kind: TPCMAudioBackendKind);
  begin
    ComboBoxAudioBackend.Items.Add(GetEnumName(TypeInfo(TPCMAudioBackendKind), Ord(Kind)));
    var Item := ComboBoxAudioBackend.ListItems[ComboBoxAudioBackend.Count - 1];
    Item.Tag := Ord(Kind);
    Item.StyleLookup := 'nightcomboitem';
  end;

begin
  var NativeBackends := SupportedPCMAudioBackends - [TPCMAudioBackendKind.Null];
  var Count := 0;
  for var Kind in NativeBackends do
    Inc(Count);
  LayoutAudioBackend.Visible := Count > 1;
  if not LayoutAudioBackend.Visible then
    Exit;

  AddBackend(TPCMAudioBackendKind.Auto);
  for var Kind in NativeBackends do
    AddBackend(Kind);
  AddBackend(TPCMAudioBackendKind.Null);
  ComboBoxAudioBackend.ItemIndex := 0;
end;

procedure TFormAudioDemo.AudioBackendChange(Sender: TObject);
begin
  if (FPlayer <> nil) and (ComboBoxAudioBackend.Selected <> nil) then
    FPlayer.SetBackend(TPCMAudioBackendKind(ComboBoxAudioBackend.Selected.Tag));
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
const
  CompactCoverReserve = 508;
var
  Compact: Boolean;
  AvailableHeight, CoverSize, PlayerWidth, SpectrumHeight: Integer;
begin
  if (FPlayer = nil) or FResizing then
    Exit;
  FResizing := True;
  LayoutRoot.BeginUpdate;
  try
    LayoutRoot.Padding.Rect := RectF(Round(FSafeAreaInsets.Left), Round(FSafeAreaInsets.Top),
      Round(FSafeAreaInsets.Right), Round(FSafeAreaInsets.Bottom));
    PlayerWidth := ClientWidth - Round(LayoutRoot.Padding.Left + LayoutRoot.Padding.Right);
    AvailableHeight := ClientHeight - Round(LayoutRoot.Padding.Top + LayoutRoot.Padding.Bottom);
    Compact := PlayerWidth < 760;
    if Compact <> FCompact then
    begin
      PopupPlaylistActions.IsOpen := False;
      FCompact := Compact;
      if Compact then
      begin
        LayoutPlaylist.Parent := LayoutCompactPlaylist;
        if FCompactTab <> nil then
          TabControlContent.ActiveTab := FCompactTab;
      end
      else
      begin
        FCompactTab := TabControlContent.ActiveTab;
        TabControlContent.ActiveTab := TabItemPlayer;
        LayoutPlaylist.Parent := LayoutDesktopPlaylist;
      end;
    end;
    LayoutDesktopPlaylist.Visible := not Compact;
    LayoutTabBar.Visible := Compact;
    LayoutPlayerHeader.Visible := Compact;
    LayoutMiniPlayer.Visible := Compact and (FCurrent <> nil);
    SpeedButtonPlayerTab.Width := PlayerWidth div 2;
    if Compact then
    begin
      LayoutPlayer.Padding.Rect := RectF(16, 10, 16, 0);
      LayoutCover.Align := TAlignLayout.Top;
      LayoutCover.Margins.Right := 0;
      LayoutMetadata.Align := TAlignLayout.Client;
      LayoutMetadataText.Height := 70;
      LabelTitle.Height := 38;
      LabelTitle.StyleLookup := 'nighttitlecompact';
      LabelPlaylist.StyleLookup := 'nightheadingcompact';
      CoverSize := Round(Max(142, Min(Min(PlayerWidth - 32, AvailableHeight * 0.43),
        AvailableHeight - CompactCoverReserve)));
      LayoutCover.Height := CoverSize;
      LayoutNowPlaying.Height := CoverSize + 70;
      LayoutSeek.Margins.Top := 7;
      LayoutTransport.Height := 68;
      LayoutSpectrum.Margins.Top := 0;
      LayoutSpectrumHeader.Height := 30;
      SpectrumHeight := 140;
    end
    else
    begin
      var PlaylistWidth := EnsureRange(Round(PlayerWidth * 0.365), 280, 420);
      LayoutDesktopPlaylist.Width := PlaylistWidth;
      Dec(PlayerWidth, PlaylistWidth);
      LayoutPlayer.Padding.Rect := RectF(20, 32, 18, 8);
      LayoutCover.Align := TAlignLayout.Left;
      LayoutCover.Margins.Right := 26;
      LayoutMetadata.Align := TAlignLayout.Client;
      LayoutMetadataText.Height := 100;
      LabelTitle.Height := 44;
      LabelTitle.StyleLookup := 'nighttitle';
      LabelPlaylist.StyleLookup := 'nightheading';
      CoverSize := 2 * Round(Max(156, Min(PlayerWidth * 0.46, AvailableHeight * 0.39)) / 2);
      LayoutCover.Width := CoverSize;
      LayoutNowPlaying.Height := CoverSize;
      LayoutSeek.Margins.Top := 24;
      LayoutTransport.Height := 100;
      LayoutSpectrum.Margins.Top := 15;
      LayoutSpectrumHeader.Height := 32;
      SpectrumHeight := EnsureRange(Round(AvailableHeight * 0.18), 105, 154);
    end;

    if FCollapsed then
      SpectrumHeight := 48;
    PaintBoxSpectrum.Visible := not FCollapsed;
    LayoutSpectrum.Height := SpectrumHeight;
    LayoutPlayer.Height := Round(LayoutPlayer.Padding.Top + LayoutPlayer.Padding.Bottom +
      LayoutNowPlaying.Height + LayoutSeek.Height + LayoutSeek.Margins.Top +
      LayoutTransport.Height + LayoutVolume.Height + LayoutSpectrum.Margins.Top +
      LayoutSpectrum.Height + LabelStatus.Height);
    if LayoutAudioBackend.Visible then
      LayoutPlayer.Height := LayoutPlayer.Height + LayoutAudioBackend.Height;
  finally
    LayoutRoot.EndUpdate;
    FResizing := False;
  end;
  TabControlContentChange(TabControlContent);
end;

procedure TFormAudioDemo.NavigateTabClick(Sender: TObject);
begin
  if Sender = SpeedButtonPlayerTab then
    TabControlContent.ActiveTab := TabItemPlayer
  else
    TabControlContent.ActiveTab := TabItemPlaylist;
  TabControlContentChange(TabControlContent);
end;

procedure TFormAudioDemo.TabControlContentChange(Sender: TObject);
begin
  if (SpeedButtonPlayerTab = nil) or (SpeedButtonPlaylistTab = nil) then
    Exit;
  if TabControlContent.ActiveTab = TabItemPlaylist then
  begin
    SpeedButtonPlayerTab.StyleLookup := 'nightnavplayer';
    SpeedButtonPlaylistTab.StyleLookup := 'nightnavplaylistactive';
  end
  else
  begin
    SpeedButtonPlayerTab.StyleLookup := 'nightnavplayeractive';
    SpeedButtonPlaylistTab.StyleLookup := 'nightnavplaylist';
  end;
end;

procedure TFormAudioDemo.LoadCover(const FileName: string);
begin
  Inc(FArtworkRequest);
  ImageCover.Visible := False;
  ImageCoverPlaceholder.Visible := True;
  ImageMiniCover.Bitmap.Assign(ImageCoverPlaceholder.Bitmap);
  if (FileName = '') or IsAudioURL(FileName) then
    Exit;
  var Lifetime := FURLDialogOwner;
  var Request := FArtworkRequest;
  TTask.Run(
    procedure
    begin
      var Data: TBytes;
      if not TryReadAudioArtwork(FileName, Data) then
        Exit;
      TThread.ForceQueue(nil,
        procedure
        begin
          var Form := Lifetime[0];
          if (Form = nil) or (Form.FArtworkRequest <> Request) then
            Exit;
          var Stream := TBytesStream.Create(Data);
          try
            try
              Form.ImageCover.Bitmap.LoadFromStream(Stream);
              Form.ImageCover.Visible := not Form.ImageCover.Bitmap.IsEmpty;
              Form.ImageCoverPlaceholder.Visible := not Form.ImageCover.Visible;
              if Form.ImageCover.Visible then
                Form.ImageMiniCover.Bitmap.Assign(Form.ImageCover.Bitmap);
            except
              on E: EBitmapLoadingFailed do
                Form.ImageCover.Visible := False;
            end;
          finally
            Stream.Free;
          end;
        end);
    end);
end;

procedure TFormAudioDemo.UpdateMiniPlayer(Playing: Boolean);
begin
  LayoutMiniPlayer.Visible := FCompact and (FCurrent <> nil);
  LabelMiniTitle.Text := LabelTitle.Text;
  if LabelStatus.Visible then
    LabelMiniArtist.Text := LabelStatus.Text
  else
    LabelMiniArtist.Text := LabelArtist.Text;
  SpeedButtonMiniPlayPause.StylesData['play.Visible'] := not Playing;
  SpeedButtonMiniPlayPause.StylesData['pause.Visible'] := Playing;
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
  Item.Height := ListBoxPlaylist.ItemHeight;
  Item.StyleLookup := 'nightitem';
  Item.TagObject := Track;

  Item.Parent := ListBoxPlaylist;
  UpdatePlaylistItem(FTracks.Count - 1);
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
  Item.StylesData['idleicon.Visible'] := Track <> FCurrent;
  Item.StylesData['liveicon.Visible'] := Track = FCurrent;
  if Track.Duration > 0 then
    Item.StylesData['duration'] := FormatTime(Track.Duration)
  else
    Item.StylesData['duration'] := string('—');
  Item.StylesData['active.Opacity'] := Single(Ord(Track = FCurrent));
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
    LabelArtist.Text := 'Internet radio / HTTP'
  else
    LabelArtist.Text := UpperCase(Copy(ExtractFileExt(FCurrent.FileName), 2, MaxInt));
  TrackBarPosition.Visible := not IsAudioURL(FCurrent.FileName);
  TrackBarPosition.Enabled := TrackBarPosition.Visible;
  LabelStatus.Text := 'Opening…';
  LabelStatus.Visible := False;
  LabelElapsed.Text := '0:00';
  LabelDuration.Text := '0:00';
  LoadCover(FCurrent.FileName);
  UpdateMiniPlayer(False);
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
    FDirectOpenSequence := FPlayer.OpenAsync(FCurrent.FileName);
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
    if FMedia <> nil then
      FMedia.Pause
    else
      FPlayer.Pause;
  end
  else
  begin
    if FMedia <> nil then
      FMedia.Play
    else
      FPlayer.Play;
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
  if (FMedia <> nil) and (FMedia.Error <> '') then
    Snapshot.Error := FMedia.Error;
  if (FCurrent <> nil) and (not SameFileName(Snapshot.FileName, FCurrent.FileName)
    or ((FMedia = nil) and (Snapshot.OpenSequence <> FDirectOpenSequence))) then
  begin
    if Snapshot.Error <> '' then
      LabelStatus.Text := Snapshot.Error
    else
      LabelStatus.Text := 'Opening…';
    LabelStatus.Visible := Snapshot.Error <> '';
    UpdateMiniPlayer(False);
    Exit;
  end;
  if FCurrent = nil then
    Snapshot := Default(TAudioSnapshot);
  if Snapshot.Error <> '' then
    LabelStatus.Text := Snapshot.Error
  else
    case Snapshot.State of
      TPlayerState.Playing:
        LabelStatus.Text := 'Playing';
      TPlayerState.Paused:
        LabelStatus.Text := 'Paused';
      TPlayerState.Ended:
        LabelStatus.Text := 'Playback finished';
      TPlayerState.Closed:
        LabelStatus.Text := 'Add files or choose a track';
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
        LabelStatus.Text := Format('Reconnecting: %d', [Snapshot.Network.ReconnectCount])
      else if Snapshot.Network.Buffering and (Snapshot.State <> TPlayerState.Paused) then
        LabelStatus.Text := Format('Buffering: %d ms', [Snapshot.Network.BufferedMilliseconds])
      else if Snapshot.Network.HLS.Active and (Snapshot.State = TPlayerState.Playing) then
      begin
        if Snapshot.Network.HLS.LowLatency then
          LabelStatus.Text := 'LL-HLS'
        else
          LabelStatus.Text := 'HLS';
        if Snapshot.Network.HLS.Bandwidth > 0 then
          LabelStatus.Text := LabelStatus.Text + Format(' · %d kbps', [Snapshot.Network.HLS.Bandwidth div 1000]);
        if Snapshot.Network.HLS.Adaptive then
          LabelStatus.Text := LabelStatus.Text + ' · auto';
      end;
  end
  else
    TrackBarPosition.Enabled := Snapshot.Seekable;
  if (Snapshot.Error = '') and (Snapshot.BackendSelectionError <> '') then
    LabelStatus.Text := 'Silent output: ' + Snapshot.BackendSelectionError;
  LabelStatus.Visible := (Snapshot.Error <> '') or (Snapshot.BackendSelectionError <> '') or
    (Snapshot.IsNetwork and (Snapshot.Network.Buffering or
      (Snapshot.Network.State = TAudioNetworkState.Reconnecting)));
  UpdateMiniPlayer(Snapshot.State = TPlayerState.Playing);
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
  if (FMedia = nil) and (Snapshot.State = TPlayerState.Ended) and (FLastState <> TPlayerState.Ended) then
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
    'Open stream',
    ['HTTP/HTTPS URL of an audio file or radio stream'],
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
  LabelStatus.Text := 'Loading playlist…';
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
  ListBoxPlaylist.Repaint;
end;

procedure TFormAudioDemo.PollPlaylists;
begin
  var ErrorText := '';
  for var Item in FSubscriptions do
  begin
    var State := Item.Worker.Snapshot;
    if State.Revision <> Item.Revision then
    begin
      ApplyPlaylist(State.Playlist, Item.URL);
      Item.Revision := State.Revision;
    end;
    if State.Error <> '' then
      ErrorText := State.Error;
  end;
  LabelPlaylistError.Text := ErrorText;
  LabelPlaylistError.Visible := ErrorText <> '';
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
    'Subscribe to playlist',
    ['HTTP/HTTPS URL (refreshes every 5 minutes)'],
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
      if FMedia <> nil then
        FMedia.Close
      else
        FPlayer.Close;
      FCurrent := nil;
      LoadCover('');
      UpdateMiniPlayer(False);
      FVisualizer.Reset;
      LabelTitle.Text := 'Night';
      LabelArtist.Text := 'Choose a track';
    end;
    RetireItem(FTracks[Index].Item);
    FTracks.Delete(Index);
  finally
    FUpdating := False;
  end;
  for var i := 0 to FTracks.Count - 1 do
    UpdatePlaylistItem(i);
  ListBoxPlaylist.Repaint;
end;

procedure TFormAudioDemo.ClearClick(Sender: TObject);
begin
  PopupPlaylistActions.IsOpen := False;
  FSubscriptions.Clear;
  FUpdating := True;
  try
    if FMedia <> nil then
      FMedia.Close
    else
      FPlayer.Close;
    FCurrent := nil;
    LoadCover('');
    UpdateMiniPlayer(False);
    while FTracks.Count > 0 do
    begin
      RetireItem(FTracks.Last.Item);
      FTracks.Delete(FTracks.Count - 1);
    end;
    FVisualizer.Reset;
    LabelTitle.Text := 'Night';
    LabelArtist.Text := 'Add music to the playlist';
  finally
    FUpdating := False;
  end;
end;

end.

