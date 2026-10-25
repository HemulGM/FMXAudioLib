unit FMXAudio.Playlists;

interface

uses
  System.SysUtils,
  System.Classes,
  System.Generics.Collections,
  System.SyncObjs,
  System.Net.HttpClient;

const
  MAX_PLAYLIST_BYTES = 8 * 1024 * 1024;
  MAX_PLAYLIST_ENTRIES = 100000;

type
  EPlaylistHTTPStatus = class(EStreamError)
  private
    FStatusCode: Integer;
  public
    constructor Create(StatusCode: Integer);
    property StatusCode: Integer read FStatusCode;
  end;

  TAudioPlaylistEntry = record
    Location, Title, Group, Logo, ID: string;
    Duration: Double;
    Attributes, Directives: TArray<string>;
    function Attribute(const Name: string): string;
  end;

  TAudioPlaylist = record
    Title, Source, UpdateURL: string;
    RefreshSeconds: Integer;
    IsHLS: Boolean;
    Directives: TArray<string>;
    Entries: TArray<TAudioPlaylistEntry>;
    class function Parse(
        const Data: TBytes;
        const Base: string;
        const LegacyEncoding: string = 'windows-1251'
    ): TAudioPlaylist; static;
    class function Load(
        Stream: TStream;
        const Base: string;
        const LegacyEncoding: string = 'windows-1251'
    ): TAudioPlaylist; static;
    procedure Save(Stream: TStream);
    class function Resolve(const Base, Reference: string): string; static;
    class function Attributes(const Text: string): TArray<string>; static;
    class function Value(const Values: TArray<string>; const Name: string): string; static;
  end;

  TPlaylistHTTPResult = record
    Data: TBytes;
    URL, ETag, Modified: string;
    NotModified: Boolean;
    TransferMilliseconds, ElapsedMilliseconds: Int64;
  end;

  // One bounded HTTP request; owned by a worker. Cancel is safe from the UI thread.
  TPlaylistHTTP = class
  private
    FLock: TCriticalSection;
    FRequest: IHTTPRequest;
    FClient: THTTPClient;
    FPrefixReady: TEvent;
    FCancelled: Boolean;
    procedure ReceiveData(const Sender: TObject; AContentLength, AReadCount: Int64; var AAbort: Boolean);

  public
    constructor Create;
    destructor Destroy; override;
    procedure Cancel;
    function Get(
        const URL: string;
        const ETag: string = '';
        const Modified: string = '';
        const ByteRange: string = '';
        Limit: Integer = MAX_PLAYLIST_BYTES;
        TimeoutMilliseconds: Integer = 5000;
        FirstFragmentOnly: Boolean = False
    ): TPlaylistHTTPResult;
  end;

  TPlaylistSubscriptionSnapshot = record
    Playlist: TAudioPlaylist;
    Revision: Int64;
    Updating: Boolean;
    Error: string;
  end;

  // Poll Snapshot on the calling thread; no callbacks or UI objects on the worker.
  TAudioPlaylistSubscription = class(TThread)
  private
    FURL: string;
    FInterval: Integer;
    FRunning: Boolean;
    FWake, FStop: TEvent;
    FHTTP: TPlaylistHTTP;
    FLock: TCriticalSection;
    FSnapshot: TPlaylistSubscriptionSnapshot;
  protected
    procedure Execute; override;
  public
    constructor Create(const URL: string; RefreshSeconds: Integer = 300);
    destructor Destroy; override;
    procedure AfterConstruction; override;
    procedure Refresh;
    function Snapshot: TPlaylistSubscriptionSnapshot;
  end;

implementation

uses
  System.StrUtils,
  System.IOUtils,
  System.Net.URLClient,
  System.NetEncoding,
  System.Diagnostics,
  System.Types;

type
  TLimitedPlaylistStream = class(TMemoryStream)
  public
    Limit: Integer;
    FirstWrite, LastWrite: Int64;
    FragmentReady: TEvent;
    ScanOffset, FragmentEnd: Integer;
    HaveMoof: Boolean;
    procedure Scan;
    function Write(const Buffer; Count: Longint): Longint; override;
  end;

function TLimitedPlaylistStream.Write(const Buffer; Count: Longint): Longint;
begin
  if (Count < 0) or (Size + Count > Limit) then
    raise EStreamError.Create('Playlist/resource exceeds configured size limit');
  if Count > 0 then
  begin
    LastWrite := TStopwatch.GetTimeStamp;
    if FirstWrite = 0 then
      FirstWrite := LastWrite;
  end;
  Result := inherited Write(Buffer, Count);
  if FragmentReady <> nil then
    Scan;
end;

procedure TLimitedPlaylistStream.Scan;
var
  HeaderSize: Integer;
  BoxSize: UInt64;
  Tag: string;
  function ByteAt(Index: Integer): Byte;
  begin
    Result := PByte(NativeUInt(Memory) + NativeUInt(Index))^;
  end;
begin
  if FragmentEnd > 0 then
    Exit;
  while ScanOffset + 8 <= Size do
  begin
    BoxSize := 0;
    for var i := 0 to 3 do
      BoxSize := (BoxSize shl 8) or ByteAt(ScanOffset + i);
    HeaderSize := 8;
    if BoxSize = 1 then
    begin
      if ScanOffset + 16 > Size then
        Exit;
      BoxSize := 0;
      for var i := 8 to 15 do
        BoxSize := (BoxSize shl 8) or ByteAt(ScanOffset + i);
      HeaderSize := 16;
    end;
    if (BoxSize < UInt64(HeaderSize)) or (BoxSize > UInt64(Limit)) or (BoxSize > UInt64(Size - ScanOffset)) then
      Exit;
    Tag := '';
    for var i := 4 to 7 do
      Tag := Tag + Char(ByteAt(ScanOffset + i));
    Inc(ScanOffset, Integer(BoxSize));
    if Tag = 'moof' then
      HaveMoof := True;
    if (Tag = 'mdat') and HaveMoof then
    begin
      FragmentEnd := ScanOffset;
      FragmentReady.SetEvent;
      Exit;
    end;
  end;
end;

constructor EPlaylistHTTPStatus.Create(StatusCode: Integer);
begin
  inherited CreateFmt('Playlist HTTP %d', [StatusCode]);
  FStatusCode := StatusCode;
end;

function TAudioPlaylistEntry.Attribute(const Name: string): string;
begin
  Result := TAudioPlaylist.Value(Attributes, Name);
end;

class function TAudioPlaylist.Attributes(const Text: string): TArray<string>;
var
  Index, Start: Integer;
  Name, Item: string;
  Quote: Char;
begin
  Result := nil;
  Index := 1;
  while Index <= Length(Text) do
  begin
    while (Index <= Length(Text)) and CharInSet(Text[Index], [#9, ' ', ',']) do
      Inc(Index);
    Start := Index;
    while (Index <= Length(Text)) and not CharInSet(Text[Index], ['=', ' ', #9, ',']) do
      Inc(Index);
    Name := Copy(Text, Start, Index - Start);
    while (Index <= Length(Text)) and CharInSet(Text[Index], [' ', #9]) do
      Inc(Index);
    if (Index > Length(Text)) or (Text[Index] <> '=') then
    begin
      Inc(Index);
      Continue;
    end;
    Inc(Index);
    while (Index <= Length(Text)) and CharInSet(Text[Index], [' ', #9]) do
      Inc(Index);
    Quote := #0;
    if (Index <= Length(Text)) and CharInSet(Text[Index], ['"', '''']) then
    begin
      Quote := Text[Index];
      Inc(Index);
    end;
    Start := Index;
    if Quote <> #0 then
    begin
      while (Index <= Length(Text)) and (Text[Index] <> Quote) do
        Inc(Index);
      if Index > Length(Text) then
        raise EConvertError.Create('Unterminated playlist attribute');
    end
    else
      while (Index <= Length(Text)) and not CharInSet(Text[Index], [' ', #9, ',']) do
        Inc(Index);
    Item := Copy(Text, Start, Index - Start);
    if Quote <> #0 then
      Inc(Index);
    Result := Result + [LowerCase(Name) + '=' + Item];
  end;
end;

class function TAudioPlaylist.Value(const Values: TArray<string>; const Name: string): string;
begin
  Result := '';
  for var Item in Values do
    if SameText(Copy(Item, 1, Pos('=', Item) - 1), Name) then
      Exit(Copy(Item, Pos('=', Item) + 1, MaxInt));
end;

class function TAudioPlaylist.Resolve(const Base, Reference: string): string;
var
  Ref, Origin, Path, Suffix, BasePath: string;
  Parts: TList<string>;
  First, Last: Integer;
begin
  Ref := Trim(Reference);
  if (Ref = '') or (Pos(#0, Ref) > 0) or (Pos(#13, Ref) > 0) or (Pos(#10, Ref) > 0) then
    raise EConvertError.Create('Invalid playlist location');
  if StartsText('http://', Ref) or StartsText('https://', Ref) then
    Exit(Ref);
  if StartsText('http://', Base) or StartsText('https://', Base) then
  begin
    if StartsText('//', Ref) then
      Exit(Copy(Base, 1, Pos(':', Base)) + Ref);
    if (Pos(':', Ref) > 0) and ((Pos('/', Ref) = 0) or (Pos(':', Ref) < Pos('/', Ref))) then
      raise EConvertError.Create('Unsupported playlist URL scheme');
    Path := Base.Split(['#'])[0];
    if Ref[1] = '#' then
      Exit(Path + Ref);
    Path := Path.Split(['?'])[0];
    if Ref[1] = '?' then
      Exit(Path + Ref);
    First := Pos('://', Path) + 3;
    Last := First;
    while (Last <= Length(Path)) and (Path[Last] <> '/') do
      Inc(Last);
    Origin := Copy(Path, 1, Last - 1);
    BasePath := Copy(Path, Last, MaxInt);
    Suffix := '';
    Last := 1;
    while (Last <= Length(Ref)) and not CharInSet(Ref[Last], ['?', '#']) do
      Inc(Last);
    Suffix := Copy(Ref, Last, MaxInt);
    Path := Copy(Ref, 1, Last - 1);
    if Path[1] <> '/' then
      Path := Copy(BasePath, 1, LastDelimiter('/', BasePath)) + Path;
    if (Path = '') or (Path[1] <> '/') then
      Path := '/' + Path;
    Parts := TList<string>.Create;
    try
      for var Part in Copy(Path, 2, MaxInt).Split(['/']) do
        if Part = '..' then
        begin
          if Parts.Count > 0 then
            Parts.Delete(Parts.Count - 1);
        end
        else if Part <> '.' then
          Parts.Add(Part);
      if EndsText('/.', Path) or EndsText('/..', Path) then
        Parts.Add('');
      Result := Origin + '/' + string.Join('/', Parts.ToArray) + Suffix;
    finally
      Parts.Free;
    end;
    Exit;
  end;
  if StartsText('file://', Ref) then
    Ref := TNetEncoding.URL.Decode(Copy(Ref, 8, MaxInt));
  if TPath.IsPathRooted(Ref) then
    Exit(TPath.GetFullPath(Ref));
  Result := TPath.GetFullPath(TPath.Combine(TPath.GetDirectoryName(Base), Ref));
end;

class function TAudioPlaylist.Parse(const Data: TBytes; const Base, LegacyEncoding: string): TAudioPlaylist;
var
  Text, Line, RawLine, Head, Tail, EncodingName: string;
  Lines: TArray<string>;
  Encoding: TEncoding;
  Entry: TAudioPlaylistEntry;
  Entries: TList<TAudioPlaylistEntry>;
  Index, Separator, Quote: Integer;
  Format: TFormatSettings;
begin
  Result := Default(TAudioPlaylist);
  Result.Source := Base;
  Result.RefreshSeconds := 300;
  if Length(Data) > MAX_PLAYLIST_BYTES then
    raise EStreamError.Create('Playlist exceeds 8 MiB');
  if (Length(Data) >= 2) and (((Data[0] = $FF) and (Data[1] = $FE)) or ((Data[0] = $FE) and (Data[1] = $FF))) then
    raise EConvertError.Create('M3U must use UTF-8 or an explicitly selected legacy encoding');
  try
    Text := TEncoding.UTF8.GetString(Data).TrimLeft([#$FEFF]);
  except
    on E: EEncodingError do
    begin
      if SameText(TPath.GetExtension(Base.Split(['?', '#'])[0]), '.m3u8')
          or ((Length(Data) >= 3) and (Data[0] = $EF) and (Data[1] = $BB) and (Data[2] = $BF)) then
        raise;
      Encoding := TEncoding.GetEncoding(LegacyEncoding);
      try
        Text := Encoding.GetString(Data);
      finally
        Encoding.Free;
      end;
    end;
  end;
  EncodingName := LegacyEncoding;
  Lines := Text.Replace(#13#10, #10).Replace(#13, #10).Split([#10]);
  for Line in Lines do
    if StartsText('#EXTENC:', Trim(Line)) then
      EncodingName := Trim(Copy(Trim(Line), 9, MaxInt));
  if (Length(Data) > 0)
      and not ((Length(Data) >= 3) and (Data[0] = $EF) and (Data[1] = $BB) and (Data[2] = $BF))
      and not SameText(TPath.GetExtension(Base.Split(['?', '#'])[0]), '.m3u8') then
  begin
    var Roundtrip := TEncoding.UTF8.GetBytes(Text);
    if (Length(Roundtrip) <> Length(Data)) or not CompareMem(@Roundtrip[0], @Data[0], Length(Data)) then
    begin
      Encoding := TEncoding.GetEncoding(EncodingName);
      try
        Text := Encoding.GetString(Data);
      finally
        Encoding.Free;
      end;
      Lines := Text.Replace(#13#10, #10).Replace(#13, #10).Split([#10]);
    end;
  end;
  Entries := TList<TAudioPlaylistEntry>.Create;
  Format := TFormatSettings.Invariant;
  Entry := Default(TAudioPlaylistEntry);
  Entry.Duration := -1;
  try
    for RawLine in Lines do
    begin
      Line := Trim(RawLine);
      if Line = '' then
        Continue;
      if Line[1] = '#' then
      begin
        Separator := Pos(':', Line);
        if Separator = 0 then
          Separator := Length(Line) + 1;
        Head := UpperCase(Copy(Line, 1, Separator - 1));
        if StartsText('#EXTM3U ', Head) then
        begin
          Separator := 8;
          Head := '#EXTM3U';
        end;
        Tail := Trim(Copy(Line, Separator + 1, MaxInt));
        if StartsText('#EXT-X-', Head) then
          Result.IsHLS := True;
        if Head = '#EXTINF' then
        begin
          Quote := 0;
          Separator := 0;
          for Index := 1 to Length(Tail) do
          begin
            if Tail[Index] = '"' then
              Quote := 1 - Quote;
            if (Tail[Index] = ',') and (Quote = 0) then
            begin
              Separator := Index;
              Break;
            end;
          end;
          // Some real-world catalogs contain stray quotes in logo attributes.
          if Separator = 0 then
            Separator := LastDelimiter(',', Tail);
          if Separator = 0 then
            raise EConvertError.Create('EXTINF is missing its title separator');
          Head := Trim(Copy(Tail, 1, Separator - 1));
          Entry.Title := Trim(Copy(Tail, Separator + 1, MaxInt));
          Separator := Pos(' ', Head);
          if Separator = 0 then
            Separator := Length(Head) + 1;
          if not TryStrToFloat(Copy(Head, 1, Separator - 1), Entry.Duration, Format) then
            raise EConvertError.Create('Invalid EXTINF duration');
          Entry.Attributes := Attributes(Copy(Head, Separator + 1, MaxInt));
          Entry.ID := Entry.Attribute('tvg-id');
          Entry.Group := Entry.Attribute('group-title');
          Entry.Logo := Entry.Attribute('tvg-logo');
        end
        else if Head = '#EXTGRP' then
          Entry.Group := Tail
        else if Head = '#PLAYLIST' then
          Result.Title := Tail
        else if (Head = '#EXTUPDATE') or (Head = '#EXTUPD') then
        begin
          if not TryStrToInt(Tail, Result.RefreshSeconds) then
            Result.UpdateURL := Resolve(Base, Tail);
        end
        else if Head = '#EXTM3U' then
        begin
          var HeaderAttributes := Attributes(Tail);
          if Value(HeaderAttributes, 'url-playlist') <> '' then
            Result.UpdateURL := Resolve(Base, Value(HeaderAttributes, 'url-playlist'));
          if Value(HeaderAttributes, 'refresh') <> '' then
            Result.RefreshSeconds := StrToIntDef(Value(HeaderAttributes, 'refresh'), 300);
        end;
        Result.Directives := Result.Directives + [Line];
        Entry.Directives := Entry.Directives + [Line];
        Continue;
      end;
      Entry.Location := Resolve(Base, Line);
      if Entry.Logo <> '' then
        Entry.Logo := Resolve(Base, Entry.Logo);
      if Entry.Title = '' then
        Entry.Title := Line;
      Entries.Add(Entry);
      if Entries.Count > MAX_PLAYLIST_ENTRIES then
        raise EStreamError.Create('Too many playlist entries');
      Entry := Default(TAudioPlaylistEntry);
      Entry.Duration := -1;
    end;
    Result.Entries := Entries.ToArray;
    if (Length(Result.Entries) = 0) and not Result.IsHLS then
      raise EConvertError.Create('Empty playlist');
    if Result.RefreshSeconds < 5 then
      Result.RefreshSeconds := 5;
    if Result.RefreshSeconds > 86400 then
      Result.RefreshSeconds := 86400;
  finally
    Entries.Free;
  end;
end;

class function TAudioPlaylist.Load(Stream: TStream; const Base, LegacyEncoding: string): TAudioPlaylist;
var
  Data, Block: TBytes;
  Count: Integer;
begin
  Data := nil;
  SetLength(Block, 16384);
  repeat
    Count := Stream.Read(Block[0], Length(Block));
    if (Count < 0) or (Length(Data) + Count > MAX_PLAYLIST_BYTES) then
      raise EStreamError.Create('Playlist exceeds 8 MiB');
    Data := Data + Copy(Block, 0, Count);
  until Count = 0;
  Result := Parse(Data, Base, LegacyEncoding);
end;

procedure TAudioPlaylist.Save(Stream: TStream);
var
  Builder: TStringBuilder;
  Data: TBytes;
begin
  if IsHLS then
    raise EConvertError.Create('HLS playlists must retain protocol-specific sequencing');
  Builder := TStringBuilder.Create;
  try
    Builder.AppendLine('#EXTM3U');
    if Title <> '' then
      Builder.AppendLine('#PLAYLIST:' + Title);
    if UpdateURL <> '' then
      Builder.AppendLine('#EXTUPD:' + UpdateURL);
    Builder.AppendLine('#EXTUPDATE:' + IntToStr(RefreshSeconds));
    for var Entry in Entries do
    begin
      if (Pos(#10, Entry.Title) > 0) or (Pos(#13, Entry.Title) > 0) then
        raise EConvertError.Create('Playlist title contains a newline');
      Builder.Append('#EXTINF:' + FloatToStr(Entry.Duration, TFormatSettings.Invariant));
      for var Attribute in Entry.Attributes do
      begin
        var Separator := Pos('=', Attribute);
        var Name := Copy(Attribute, 1, Separator - 1);
        var Text := Copy(Attribute, Separator + 1, MaxInt);
        if Name = 'tvg-logo' then
          Text := Entry.Logo;
        if Name = 'group-title' then
          Text := Entry.Group;
        if Name = 'tvg-id' then
          Text := Entry.ID;
        if Text.Contains('"') or Text.Contains(#10) or Text.Contains(#13) then
          raise EConvertError.Create('Playlist attribute cannot be serialized');
        Builder.Append(' ' + Name + '="' + Text + '"');
      end;
      Builder.AppendLine(',' + Entry.Title);
      if Entry.Group <> '' then
        Builder.AppendLine('#EXTGRP:' + Entry.Group);
      for var Directive in Entry.Directives do
        if StartsText('#EXTVLCOPT:', Directive) or StartsText('#KODIPROP:', Directive) then
          Builder.AppendLine(Directive);
      Builder.AppendLine(Entry.Location);
    end;
    Data := TEncoding.UTF8.GetPreamble + TEncoding.UTF8.GetBytes(Builder.ToString);
    if Length(Data) > MAX_PLAYLIST_BYTES then
      raise EStreamError.Create('Playlist exceeds 8 MiB');
    Stream.WriteBuffer(Data[0], Length(Data));
  finally
    Builder.Free;
  end;
end;

constructor TPlaylistHTTP.Create;
begin
  inherited;
  FLock := TCriticalSection.Create;
  FClient := THTTPClient.Create;
end;

destructor TPlaylistHTTP.Destroy;
begin
  FClient.Free;
  FLock.Free;
  inherited;
end;

procedure TPlaylistHTTP.Cancel;
var
  Request: IHTTPRequest;
begin
  FLock.Acquire;
  try
    FCancelled := True;
    Request := FRequest;
  finally
    FLock.Release;
  end;

  if Request <> nil then
    Request.Cancel;

end;

procedure TPlaylistHTTP.ReceiveData(const Sender: TObject; AContentLength, AReadCount: Int64; var AAbort: Boolean);
begin
  FLock.Acquire;
  try
    AAbort := FCancelled or ((FPrefixReady <> nil) and (FPrefixReady.WaitFor(0) = wrSignaled));
  finally
    FLock.Release;
  end;
end;

function TPlaylistHTTP.Get(
    const URL, ETag, Modified, ByteRange: string;
    Limit, TimeoutMilliseconds: Integer;
    FirstFragmentOnly: Boolean
): TPlaylistHTTPResult;
var
  Client: THTTPClient;
  Request: IHTTPRequest;
  Response: IHTTPResponse;
  Stream: TLimitedPlaylistStream;
  Ranges, ContentRanges: TArray<string>;
  Watch: TStopwatch;
  Ready: TEvent;
  Prefix: Boolean;
  DataSize: Integer;
begin
  Result := Default(TPlaylistHTTPResult);
  if not (StartsText('http://', URL) or StartsText('https://', URL)) then
    raise EArgumentException.Create('Playlist HTTP URL required');
  Client := FClient;
  Stream := TLimitedPlaylistStream.Create;
  Ready := nil;
  Prefix := False;
  try
    if FirstFragmentOnly then
    begin
      Ready := TEvent.Create(nil, True, False, '');
      Stream.FragmentReady := Ready;
    end;
    Stream.Limit := Limit;
    Client.ConnectionTimeout := 5000;
    Client.ResponseTimeout := TimeoutMilliseconds;
    Client.MaxRedirects := 5;
    Client.UserAgent := 'FMXAudioLib/1.0';
    Client.AcceptEncoding := 'identity';
    Request := Client.GetRequest('GET', URL);
    if ETag <> '' then
      Request.SetHeaderValue('If-None-Match', ETag)
    else if Modified <> '' then
      Request.SetHeaderValue('If-Modified-Since', Modified);
    if ByteRange <> '' then
      Request.SetHeaderValue('Range', 'bytes=' + ByteRange);
    FLock.Acquire;
    try
      if FCancelled then
        raise EAbort.Create('Playlist request cancelled');
      FRequest := Request;
    finally
      FLock.Release;
    end;

    Watch := TStopwatch.StartNew;
    // The receiver is already a worker thread. Stopping the synchronous read
    // through OnReceiveData avoids nesting an RTL async result during shutdown.
    FPrefixReady := Ready;
    Client.OnReceiveData := ReceiveData;
    Response := Client.Execute(Request, Stream);
    Prefix := (Ready <> nil) and (Ready.WaitFor(0) = wrSignaled);
    Result.ElapsedMilliseconds := Watch.ElapsedMilliseconds;
    Result.TransferMilliseconds := (Stream.LastWrite - Stream.FirstWrite) * 1000 div TStopwatch.Frequency;
    if Result.TransferMilliseconds < 1 then
      Result.TransferMilliseconds := 1;
    Result.NotModified := Response.StatusCode = 304;
    if not Result.NotModified and not (Response.StatusCode in [200, 206]) then
      raise EPlaylistHTTPStatus.Create(Response.StatusCode);
    if (ByteRange <> '')
        and ((Response.StatusCode <> 206)
            or not StartsText('bytes ' + ByteRange.Split(['-'])[0] + '-', Response.HeaderValue['Content-Range'])) then
      raise EStreamError.Create('Server did not honor HLS byte range');
    if (ByteRange = '') and (Response.StatusCode = 206) then
      raise EStreamError.Create('Unexpected partial resource');
    if (ByteRange <> '') and not Result.NotModified then
    begin
      Ranges := ByteRange.Split(['-']);
      ContentRanges := Copy(Response.HeaderValue['Content-Range'], 7, MaxInt).Split(['-', '/']);
      if (Length(Ranges) <> 2)
          or (Length(ContentRanges) <> 3)
          or (StrToInt64(ContentRanges[0]) <> StrToInt64(Ranges[0]))
          or ((Ranges[1] <> '') and (StrToInt64(ContentRanges[1]) <> StrToInt64(Ranges[1])))
          or ((ContentRanges[2] <> '*') and (StrToInt64(ContentRanges[2]) <= StrToInt64(ContentRanges[1])))
          or (not Prefix and (Stream.Size <> StrToInt64(ContentRanges[1]) - StrToInt64(ContentRanges[0]) + 1)) then
        raise EStreamError.Create('Invalid HLS Content-Range');
    end;
    if not Prefix
        and not Result.NotModified
        and (Response.ContentLength >= 0)
        and (Stream.Size <> Response.ContentLength) then
      raise EStreamError.Create('Truncated playlist/resource response');
    Result.URL := Request.URL.ToString;
    Result.ETag := Response.HeaderValue['ETag'];
    Result.Modified := Response.HeaderValue['Last-Modified'];
    DataSize := Stream.Size;
    if Prefix then
      DataSize := Stream.FragmentEnd;
    SetLength(Result.Data, DataSize);
    if DataSize > 0 then
      Move(Stream.Memory^, Result.Data[0], DataSize);
  finally
    FLock.Acquire;
    try
      FRequest := nil;
    finally
      FLock.Release;
    end;

    Client.OnReceiveData := nil;
    FPrefixReady := nil;
    Stream.Free;
    Ready.Free;
  end;
end;

constructor TAudioPlaylistSubscription.Create(const URL: string; RefreshSeconds: Integer);
begin
  inherited Create(True);
  if (RefreshSeconds < 5) or (RefreshSeconds > 86400) then
    raise EArgumentOutOfRangeException.Create('Refresh interval must be 5..86400 seconds');
  FreeOnTerminate := False;
  FURL := URL;
  FInterval := RefreshSeconds;
  FLock := TCriticalSection.Create;
  FWake := TEvent.Create(nil, False, False, '');
  FStop := TEvent.Create(nil, True, False, '');
  FHTTP := TPlaylistHTTP.Create;
end;

procedure TAudioPlaylistSubscription.AfterConstruction;
begin
  inherited;
  Start;
  FRunning := True;
end;

destructor TAudioPlaylistSubscription.Destroy;
begin
  if FStop <> nil then
    FStop.SetEvent;
  if FWake <> nil then
    FWake.SetEvent;
  if FHTTP <> nil then
    FHTTP.Cancel;
  if FRunning then
    WaitFor;
  FHTTP.Free;
  FWake.Free;
  FStop.Free;
  FLock.Free;
  inherited;
end;

procedure TAudioPlaylistSubscription.Refresh;
begin
  FWake.SetEvent;
end;

function TAudioPlaylistSubscription.Snapshot: TPlaylistSubscriptionSnapshot;
begin
  FLock.Acquire;
  try
    Result := FSnapshot;
  finally
    FLock.Release;
  end;
end;

procedure TAudioPlaylistSubscription.Execute;
var
  ETag, Modified: string;
  Response: TPlaylistHTTPResult;
  Playlist: TAudioPlaylist;
begin
  while FStop.WaitFor(0) <> WrSignaled do
  begin
    FLock.Acquire;
    try
      FSnapshot.Updating := True;
    finally
      FLock.Release;
    end;
    try
      Response := FHTTP.Get(FURL, ETag, Modified);
      if not Response.NotModified then
      begin
        Playlist := TAudioPlaylist.Parse(Response.Data, Response.URL);
        if Playlist.IsHLS then
          raise EConvertError.Create('HLS is a playback source, not a station subscription');
        FLock.Acquire;
        try
          FSnapshot.Playlist := Playlist;
          Inc(FSnapshot.Revision);
        finally
          FLock.Release;
        end;
        ETag := Response.ETag;
        Modified := Response.Modified;
        if Playlist.RefreshSeconds < FInterval then
          FInterval := Playlist.RefreshSeconds;
        if (Playlist.UpdateURL <> '') and (Playlist.UpdateURL <> FURL) then
        begin
          FURL := Playlist.UpdateURL;
          ETag := '';
          Modified := '';
        end;
      end;
      FLock.Acquire;
      try
        FSnapshot.Error := '';
      finally
        FLock.Release;
      end;
    except
      on E: Exception do
      begin
        FLock.Acquire;
        try
          FSnapshot.Error := E.Message;
        finally
          FLock.Release;
        end;
      end;
    end;
    FLock.Acquire;
    try
      FSnapshot.Updating := False;
    finally
      FLock.Release;
    end;
    if FStop.WaitFor(0) = WrSignaled then
      Break;
    FWake.WaitFor(FInterval * 1000);
  end;
end;

end.
