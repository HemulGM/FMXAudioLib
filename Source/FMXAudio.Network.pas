unit FMXAudio.Network;

interface

uses
  System.SysUtils,
  System.Classes,
  System.SyncObjs,
  System.Generics.Collections,
  System.Net.HttpClient,
  FMXAudio.Types,
  FMXAudio.Playlists,
  FMXAudio.HLS.Model;

type
  EAudioNetworkDiscontinuity = class(EStreamError);

  EAudioNetworkFatal = class(EPlayerError);

  TAudioNetworkState = (Connecting, Receiving, Reconnecting, Completed, Failed, Stopped);

  TAudioNetworkOptions = record
    Radio: Boolean;
    HLS: THLSOptions;
    BufferMilliseconds, MaxBufferMilliseconds: Integer;
    MaxEncodedBytes, MaxDownloadBytes: Integer;
    ConnectionTimeout, ReceiveTimeout: Integer;
    ReconnectDelay, MaxReconnectDelay, MaxReconnectAttempts: Integer;
    class function Default: TAudioNetworkOptions; static;
    procedure Validate;
  end;

  TAudioNetworkSnapshot = record
    State: TAudioNetworkState;
    IsLive, Buffering: Boolean;
    BufferedMilliseconds, EncodedBytes, ReconnectCount: Integer;
    ReceivedBytes: Int64;
    HLS: THLSStatus;
    StationName, StreamTitle, ContentType, LastError: string;
  end;

  // A bounded forward-only stream. A live reconnect is an explicit boundary,
  // never a concatenation of unrelated codec predictor/bit-reservoir state.
  TAudioNetworkStream = class(TStream)
  private
    type
      TChunk = record
        Data: TBytes;
        Discontinuity: Boolean;
      end;

      TReceiver = class(TThread)
      private
        FOwner: TAudioNetworkStream;
      protected
        procedure Execute; override;
      public
        constructor Create(Owner: TAudioNetworkStream);
      end;
  private
    FLock: TCriticalSection;
    FChanged, FStop: TEvent;
    FThread: TReceiver;
    FChunks: TQueue<TChunk>;
    FCurrent: TBytes;
    FOffset: Integer;
    FPosition: Int64;
    FURL: string;
    FOptions: TAudioNetworkOptions;
    FSnapshot: TAudioNetworkSnapshot;
    FRequest: IHTTPRequest;
    FPlaylistHTTP: TPlaylistHTTP;
    FDone: Boolean;
    procedure Receive;
    procedure Push(const Data: TBytes; Discontinuity: Boolean = False);
    procedure SetFailure(const MessageText: string);
  protected
    function GetSize: Int64; override;
  public
    constructor Create(const URL: string; const Options: TAudioNetworkOptions);
    destructor Destroy; override;
    class procedure ValidateURL(const URL: string); static;
    procedure Cancel;
    function Cancelled: Boolean;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Write(const Buffer; Count: Longint): Longint; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
    function Snapshot: TAudioNetworkSnapshot;
  end;

implementation

uses
  System.Types,
  System.Math,
  System.NetConsts,
  System.StrUtils,
  System.Diagnostics,
  System.Net.URLClient,
  FMXAudio.HLS;

type
  TResponseSink = class(TStream)
  private
    FOwner: TAudioNetworkStream;
    FResponse: IHTTPResponse;
    FGate: TEvent;
    FInitialized, FLive: Boolean;
    FMetaInterval, FUntilMeta, FMetaRemaining: Integer;
    FMetadata, FPlaylist, FProbe: TBytes;
    FSniffed: Boolean;
    FIsPlaylist: Boolean;
    FExpected, FRead, FResume: Int64;
    FValidator: string;
    procedure Initialize;
    procedure Metadata;
  protected
    function GetSize: Int64; override;
    procedure SetSize(const NewSize: Int64); override;
  public
    constructor Create(Owner: TAudioNetworkStream; Resume: Int64; const Validator: string);
    destructor Destroy; override;
    function Write(const Buffer; Count: Longint): Longint; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
  end;

function StrongETag(const Value: string): string;
begin
  Result := Trim(Value);
  if (Length(Result) < 2) or (Result[1] <> '"') or (Result[Length(Result)] <> '"') then
    Exit('');
  for var i := 2 to Length(Result) - 1 do
    if (Ord(Result[i]) < 33) or (Result[i] = '"') or (Ord(Result[i]) = 127) then
      Exit('');
end;

class function TAudioNetworkOptions.Default: TAudioNetworkOptions;
begin
  Result := System.Default(TAudioNetworkOptions);
  Result.HLS := THLSOptions.Default;
  Result.BufferMilliseconds := 1000;
  Result.MaxBufferMilliseconds := 10000;
  Result.MaxEncodedBytes := 2 * 1024 * 1024;
  Result.MaxDownloadBytes := 64 * 1024 * 1024;
  Result.ConnectionTimeout := 5000;
  Result.ReceiveTimeout := 5000;
  Result.ReconnectDelay := 500;
  Result.MaxReconnectDelay := 5000;
  Result.MaxReconnectAttempts := 10;
end;

procedure TAudioNetworkOptions.Validate;
begin
  if (HLS.InitialBitrate < 0) or (HLS.MaxBitrate < 0) then
    raise EArgumentOutOfRangeException.Create('Invalid HLS bitrate limits');
  if (BufferMilliseconds < 100)
      or (MaxBufferMilliseconds < BufferMilliseconds)
      or (MaxBufferMilliseconds > 120000)
      or (MaxEncodedBytes < 65536)
      or (MaxEncodedBytes > 64 * 1024 * 1024)
      or (MaxDownloadBytes < 65536)
      or (ConnectionTimeout < 100)
      or (ReceiveTimeout < 100)
      or (ConnectionTimeout > 60000)
      or (ReceiveTimeout > 60000)
      or (ReconnectDelay < 10)
      or (MaxReconnectDelay < ReconnectDelay)
      or (MaxReconnectDelay > 60000)
      or (MaxReconnectAttempts < 0)
      or (MaxReconnectAttempts > 1000) then
    raise EArgumentOutOfRangeException.Create('Invalid network buffer, timeout or reconnect options');
end;

class procedure TAudioNetworkStream.ValidateURL(const URL: string);
var
  URI: TURI;
begin
  if (URL = '') or (Length(URL) > 16384) or (Pos(#13, URL) > 0) or (Pos(#10, URL) > 0) then
    raise EArgumentException.Create('Invalid audio URL');
  URI := TURI.Create(URL);
  if not (SameText(URI.Scheme, 'http') or SameText(URI.Scheme, 'https')) or (URI.Host = '') then
    raise EArgumentException.Create('Audio URLs must use HTTP or HTTPS');
end;

constructor TAudioNetworkStream.TReceiver.Create(Owner: TAudioNetworkStream);
begin
  inherited Create(True);
  FOwner := Owner;
  FreeOnTerminate := False;
end;

procedure TAudioNetworkStream.TReceiver.Execute;
begin
  FOwner.Receive;
end;

constructor TAudioNetworkStream.Create(const URL: string; const Options: TAudioNetworkOptions);
begin
  inherited Create;
  ValidateURL(URL);
  Options.Validate;
  FURL := URL;
  FPlaylistHTTP := TPlaylistHTTP.Create;
  FOptions := Options;
  FLock := TCriticalSection.Create;
  FChanged := TEvent.Create(nil, False, False, '');
  FStop := TEvent.Create(nil, True, False, '');
  FChunks := TQueue<TChunk>.Create;
  FSnapshot.State := TAudioNetworkState.Connecting;
  FThread := TReceiver.Create(Self);
  FThread.Start;
end;

destructor TAudioNetworkStream.Destroy;
begin

  Cancel;
  if FThread <> nil then
  begin

    FThread.WaitFor;

    FThread.Free;
  end;
  FPlaylistHTTP.Free;
  FChunks.Free;
  FChanged.Free;
  FStop.Free;
  FLock.Free;
  inherited;
end;

function TAudioNetworkStream.Cancelled: Boolean;
begin
  Result := (FStop = nil) or (FStop.WaitFor(0) = WrSignaled);
end;

procedure TAudioNetworkStream.Cancel;
var
  Request: IHTTPRequest;
begin
  if FStop = nil then
    Exit;
  FStop.SetEvent;

  if FPlaylistHTTP <> nil then
    FPlaylistHTTP.Cancel;

  FChanged.SetEvent;
  FLock.Acquire;
  try
    Request := FRequest
  finally
    FLock.Release
  end;
  if Request <> nil then
    Request.Cancel;
end;

function TAudioNetworkStream.Snapshot: TAudioNetworkSnapshot;
begin
  FLock.Acquire;
  try
    Result := FSnapshot
  finally
    FLock.Release
  end;
end;

procedure TAudioNetworkStream.SetFailure(const MessageText: string);
begin
  FLock.Acquire;
  try
    FSnapshot.LastError := MessageText;
    FSnapshot.State := TAudioNetworkState.Failed;
    FDone := True;
  finally
    FLock.Release
  end;
  FChanged.SetEvent;
end;

procedure TAudioNetworkStream.Push(const Data: TBytes; Discontinuity: Boolean);
var
  Chunk: TChunk;
  Offset, Count: Integer;
begin
  Offset := 0;
  repeat
    if Cancelled then
      raise EAbort.Create('Network input cancelled');
    Count := Min(16384, Length(Data) - Offset);
    FLock.Acquire;
    try
      if (FSnapshot.EncodedBytes + Count <= FOptions.MaxEncodedBytes) and (FChunks.Count < 4096) then
      begin
        Chunk.Data := Copy(Data, Offset, Count);
        Chunk.Discontinuity := Discontinuity;
        FChunks.Enqueue(Chunk);
        Inc(FSnapshot.EncodedBytes, Count);
        Inc(Offset, Count);
        Discontinuity := False;
      end;
    finally
      FLock.Release
    end;
    FChanged.SetEvent;
    if Offset < Length(Data) then
      FStop.WaitFor(5);
  until (Offset = Length(Data)) and not Discontinuity;
end;

function TAudioNetworkStream.Read(var Buffer; Count: Longint): Longint;
var
  Chunk: TChunk;
  Done: Boolean;
  ErrorText: string;
begin
  if Count <= 0 then
    Exit(0);
  while True do
  begin
    if Cancelled then
      raise EAbort.Create('Network input cancelled');
    FLock.Acquire;
    try
      if (FOffset = Length(FCurrent)) and (FChunks.Count > 0) then
      begin
        Chunk := FChunks.Dequeue;
        FCurrent := Chunk.Data;
        FOffset := 0;
        if Chunk.Discontinuity then
          raise EAudioNetworkDiscontinuity.Create('Radio reconnected; restart codec state');
      end;
      if FOffset < Length(FCurrent) then
      begin
        Result := Min(Count, Length(FCurrent) - FOffset);
        Move(FCurrent[FOffset], Buffer, Result);
        Inc(FOffset, Result);
        Inc(FPosition, Result);
        Dec(FSnapshot.EncodedBytes, Result);
        FChanged.SetEvent;
        Exit;
      end;
      Done := FDone;
      ErrorText := FSnapshot.LastError;
    finally
      FLock.Release
    end;
    if Done then
    begin
      if ErrorText <> '' then
        raise EPlayerError.Create(ErrorText);
      Exit(0);
    end;
    FChanged.WaitFor(10);
  end;
end;

function TAudioNetworkStream.GetSize: Int64;
begin
  raise EStreamError.Create('Network input has no seekable size');
end;

function TAudioNetworkStream.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
begin
  if (Origin <> SoCurrent) or (Offset <> 0) then
    raise EStreamError.Create('Network input is forward-only');
  Result := FPosition;
end;

function TAudioNetworkStream.Write(const Buffer; Count: Longint): Longint;
begin
  raise EWriteError.Create('Network input is read-only');
end;

constructor TResponseSink.Create(Owner: TAudioNetworkStream; Resume: Int64; const Validator: string);
begin
  inherited Create;
  FOwner := Owner;
  FResume := Resume;
  FValidator := Validator;
  FGate := TEvent.Create(nil, True, False, '');
  FMetaRemaining := -1;
end;

destructor TResponseSink.Destroy;
begin
  FResponse := nil;
  FGate.Free;
  inherited;
end;

function TResponseSink.GetSize: Int64;
begin
  Result := FRead
end;

procedure TResponseSink.SetSize(const NewSize: Int64);
begin
  if (NewSize <> 0) or (FRead <> 0) then
    raise EStreamError.Create('Cannot resize delivered HTTP audio');
end;

function TResponseSink.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
begin
  // HTTPClient inspects position/size and restores position after completion.
  // This is a write sink; restoring that bookkeeping never replays its output.
  if (Origin = SoBeginning) and (Offset = 0) then
    Exit(0);
  if (Origin = SoCurrent) and (Offset = 0) then
    Exit(FRead);
  raise EStreamError.Create('Cannot seek in delivered HTTP audio');
end;

procedure TResponseSink.Initialize;
var
  Status: Integer;
  RangeText, Validator, ContentType: string;
  Parts: TArray<string>;
  FirstByte, LastByte, TotalBytes: Int64;
begin
  if FInitialized then
    Exit;
  while FGate.WaitFor(10) <> WrSignaled do
    if FOwner.Cancelled then
      raise EAbort.Create('HTTP cancelled');
  Status := FResponse.StatusCode;
  if not (Status in [200, 206]) then
  begin
    if (Status = 408) or (Status = 429) or (Status >= 500) then
      raise EPlayerError.CreateFmt('HTTP %d', [Status]);
    raise EAudioNetworkFatal.CreateFmt('HTTP %d', [Status]);
  end;
  if FResponse.HeaderValue['Content-Encoding'] <> '' then
    if not SameText(FResponse.HeaderValue['Content-Encoding'], 'identity') then
      raise EAudioNetworkFatal.Create('Compressed HTTP content encoding is not supported for audio');
  FExpected := FResponse.ContentLength;
  FMetaInterval := StrToIntDef(FResponse.HeaderValue['icy-metaint'], 0);
  if (FMetaInterval < 0) or (FMetaInterval > 64 * 1024 * 1024) then
    raise EAudioNetworkFatal.Create('Invalid icy-metaint');
  FUntilMeta := FMetaInterval;
  FLive := FOwner.FOptions.Radio or (FMetaInterval > 0) or (FExpected < 0);
  Validator := StrongETag(FResponse.HeaderValue['ETag']);
  if FResume > 0 then
  begin
    RangeText := FResponse.HeaderValue['Content-Range'];
    if (Status <> 206)
        or not StartsText('bytes ' + IntToStr(FResume) + '-', RangeText)
        or (FValidator = '')
        or (Validator <> FValidator) then
      raise EAudioNetworkFatal.Create('Server did not safely resume the same audio representation');
    Parts := Copy(RangeText, 7, MaxInt).Split(['-', '/']);
    if (Length(Parts) <> 3)
        or not TryStrToInt64(Parts[0], FirstByte)
        or not TryStrToInt64(Parts[1], LastByte)
        or not TryStrToInt64(Parts[2], TotalBytes)
        or (FirstByte <> FResume)
        or (LastByte < FirstByte)
        or (TotalBytes <= LastByte)
        or (FExpected <> LastByte - FirstByte + 1) then
      raise EAudioNetworkFatal.Create('Invalid Content-Range in resumed audio');
  end;
  if (FResume = 0) and (Status <> 200) then
    raise EAudioNetworkFatal.Create('Unexpected partial HTTP representation');
  ContentType := LowerCase(FResponse.MimeType);
  FIsPlaylist :=
      ContainsText(ContentType, 'mpegurl')
          or ContainsText(ContentType, 'scpls')
          or EndsText('.m3u', FOwner.FURL.Split(['?', '#'])[0])
          or EndsText('.m3u8', FOwner.FURL.Split(['?', '#'])[0])
          or EndsText('.pls', FOwner.FURL);
  FOwner.FLock.Acquire;
  try
    FOwner.FSnapshot.IsLive := FLive;
    FOwner.FSnapshot.ContentType := ContentType;
    FOwner.FSnapshot.StationName := FResponse.HeaderValue['icy-name'];
    FOwner.FSnapshot.State := TAudioNetworkState.Receiving;
  finally
    FOwner.FLock.Release
  end;
  FInitialized := True;
end;

procedure TResponseSink.Metadata;
var
  Text: string;
  Roundtrip: TBytes;
  First, Last: Integer;
begin
  try
    Text := TEncoding.UTF8.GetString(FMetadata);
    Roundtrip := TEncoding.UTF8.GetBytes(Text);
  except
    on E: EEncodingError do
      Roundtrip := nil;
  end;
  if (Length(Roundtrip) <> Length(FMetadata))
      or ((Length(FMetadata) > 0) and not CompareMem(@Roundtrip[0], @FMetadata[0], Length(FMetadata))) then
  begin
    SetLength(Text, Length(FMetadata));
    for var i := 0 to High(FMetadata) do
      Text[i + 1] := Char(FMetadata[i]);
  end;
  Text := Text.Trim([#0]);
  First := Pos('StreamTitle=''', Text);
  if First > 0 then
  begin
    Inc(First, Length('StreamTitle='''));
    Last := PosEx(''';', Text, First);
    if Last >= First then
    begin
      FOwner.FLock.Acquire;
      try
        FOwner.FSnapshot.StreamTitle := Copy(Text, First, Last - First)
      finally
        FOwner.FLock.Release
      end;
    end;
  end;
  FMetadata := nil;
end;

function TResponseSink.Write(const Buffer; Count: Longint): Longint;
var
  Bytes: TBytes;
  Offset, Take: Integer;
begin
  Initialize;
  Result := Count;
  if Count <= 0 then
    Exit;
  Inc(FRead, Count);
  FOwner.FLock.Acquire;
  try
    Inc(FOwner.FSnapshot.ReceivedBytes, Count)
  finally
    FOwner.FLock.Release
  end;
  SetLength(Bytes, Count);
  Move(Buffer, Bytes[0], Count);
  if not FSniffed and (FResume = 0) and not FIsPlaylist then
  begin
    FProbe := FProbe + Bytes;
    if Length(FProbe) < 8 then
      Exit;
    Bytes := FProbe;
    FProbe := nil;
    FSniffed := True;
    if (Bytes[0] = Ord('#')) or (Bytes[0] = Ord('[')) or (Bytes[0] = $EF) then
    begin
      var Prefix := TEncoding.ASCII.GetString(Copy(Bytes, 0, 32));
      if Bytes[0] = $EF then
        Prefix := Copy(Prefix, 4, MaxInt);
      FIsPlaylist := StartsText('#EXTM3U', Prefix) or StartsText('[playlist]', Prefix);
    end;
  end;
  if FIsPlaylist then
  begin
    if Length(FPlaylist) + Count > MAX_PLAYLIST_BYTES then
      raise EAudioNetworkFatal.Create('Playlist exceeds 8 MiB');
    FPlaylist := FPlaylist + Bytes;
    Exit;
  end;
  if FMetaInterval = 0 then
  begin
    FOwner.Push(Bytes);
    Exit;
  end;
  Count := Length(Bytes);
  Offset := 0;
  while Offset < Count do
  begin
    if FUntilMeta > 0 then
    begin
      Take := Min(FUntilMeta, Count - Offset);
      FOwner.Push(Copy(Bytes, Offset, Take));
      Dec(FUntilMeta, Take);
      Inc(Offset, Take);
    end
    else if FMetaRemaining < 0 then
    begin
      FMetaRemaining := Bytes[Offset] * 16;
      Inc(Offset);
      if FMetaRemaining = 0 then
      begin
        FUntilMeta := FMetaInterval;
        FMetaRemaining := -1;
      end;
    end
    else
    begin
      Take := Min(FMetaRemaining, Count - Offset);
      FMetadata := FMetadata + Copy(Bytes, Offset, Take);
      Inc(Offset, Take);
      Dec(FMetaRemaining, Take);
      if FMetaRemaining = 0 then
      begin
        Metadata;
        FUntilMeta := FMetaInterval;
        FMetaRemaining := -1;
      end;
    end;
  end;
end;

procedure TAudioNetworkStream.Receive;
var
  Client: THTTPClient;
  Request: IHTTPRequest;
  Response: IHTTPResponse;
  Async: IAsyncResult;
  Sink: TResponseSink;
  Offset: Int64;
  Validator, ErrorText, Line, RawLine, NextURL: string;
  Attempts, Delay, Playlists: Integer;
  Live, Permanent: Boolean;
  Watch: TStopwatch;
begin
  Offset := 0;
  Attempts := 0;
  Playlists := 0;
  Validator := '';
  Live := FOptions.Radio;
  try
    while not Cancelled do
    begin
      Client := THTTPClient.Create;
      Sink := TResponseSink.Create(Self, Offset, Validator);
      Permanent := False;
      ErrorText := '';
      Watch := TStopwatch.StartNew;
      try
        Client.ConnectionTimeout := FOptions.ConnectionTimeout;
        Client.ResponseTimeout := FOptions.ReceiveTimeout;
        Client.UserAgent := 'FMXAudioLib/1.0';
        Client.AcceptEncoding := 'identity';
        Client.HandleRedirects := True;
        Client.MaxRedirects := 5;
        Request := Client.GetRequest('GET', FURL);
        Request.SetHeaderValue('Icy-MetaData', '1');
        if Offset > 0 then
        begin
          Request.SetHeaderValue('Range', 'bytes=' + IntToStr(Offset) + '-');
          Request.SetHeaderValue('If-Range', Validator);
        end;
        FLock.Acquire;
        try
          FRequest := Request
        finally
          FLock.Release
        end;
        Async := Client.BeginExecute(Request, Sink);
        Sink.FResponse := Async as IHTTPResponse;
        Sink.FGate.SetEvent;
        try
          Response := THTTPClient.EndAsyncHTTP(Async);
          Sink.Initialize;
          if (Sink.FExpected >= 0) and (Sink.FRead <> Sink.FExpected) then
            raise EPlayerError.Create('HTTP body ended before Content-Length');
        except
          on E: Exception do
          begin
            ErrorText := E.ClassName + ': ' + E.Message;
            Permanent := E is EAudioNetworkFatal;
          end;
        end;
        if Sink.FInitialized then
        begin
          Live := Sink.FLive;
          if not Live then
            Inc(Offset, Sink.FRead);
          if Validator = '' then
          begin
            Validator := StrongETag(Sink.FResponse.HeaderValue['ETag']);
          end;
        end;
        if (ErrorText = '') and Sink.FIsPlaylist then
        begin
          Inc(Playlists);
          if Playlists > 5 then
            raise EAudioNetworkFatal.Create('Too many nested radio playlists');
          NextURL := '';
          if not StartsText(
              '[playlist]',
              TEncoding.UTF8.GetString(Sink.FPlaylist).TrimLeft([#$FEFF, #13, #10, ' '])) then
          begin
            var Playlist := TAudioPlaylist.Parse(Sink.FPlaylist, Request.URL.ToString);
            if Playlist.IsHLS then
            begin
              FLock.Acquire;
              try
                FSnapshot.IsLive := True;
                FSnapshot.ContentType := 'application/octet-stream';
              finally
                FLock.Release;
              end;
              var HLS :=
                  TAudioHLS.Create(
                      FPlaylistHTTP,
                      FStop,
                      procedure(const Data: TBytes; Discontinuity: Boolean)
                      begin
                        if Discontinuity then
                          Push(nil, True);
                        Push(Data);
                      end
                  );
              try
                var LastHLSRetries: Integer := 0;
                HLS.Configure(
                    FOptions.HLS,
                    procedure(const Status: THLSStatus)
                    begin
                      FLock.Acquire;
                      try
                        FSnapshot.HLS := Status;
                        Inc(FSnapshot.ReconnectCount, Max(0, Status.Retries - LastHLSRetries));
                        LastHLSRetries := Status.Retries;
                        if Status.Reconnecting then
                          FSnapshot.State := TAudioNetworkState.Reconnecting
                        else
                          FSnapshot.State := TAudioNetworkState.Receiving;
                      finally
                        FLock.Release;
                      end;
                    end
                );

                HLS.Play(Sink.FPlaylist, Request.URL.ToString);

              finally

                HLS.Free;

              end;
              Break;
            end;
            NextURL := Playlist.Entries[0].Location;
          end;
          if NextURL = '' then
            for RawLine in TEncoding.UTF8.GetString(Sink.FPlaylist).Split([#10]) do
            begin
              Line := Trim(RawLine);
              if StartsText('#EXT-X-', Line) then
                raise EAudioNetworkFatal.Create('HLS requires a separate protocol source');
              if StartsText('File', Line) and (Pos('=', Line) > 0) then
                Line := Copy(Line, Pos('=', Line) + 1, MaxInt);
              if StartsText('http://', Line) or StartsText('https://', Line) then
              begin
                NextURL := Line;
                Break
              end;
            end;
          NextURL := TAudioPlaylist.Resolve(Request.URL.ToString, NextURL);
          ValidateURL(NextURL);
          FURL := NextURL;
          Offset := 0;
          Validator := '';
          Continue;
        end;
        if (ErrorText = '') and not Live then
          Break;
        // Retry budget covers an outage, rather than the lifetime of a station.
        if (Watch.ElapsedMilliseconds >= 10000) and (Sink.FRead >= 65536) then
          Attempts := 0;
      finally
        FLock.Acquire;
        try
          FRequest := nil
        finally
          FLock.Release
        end;
        Request := nil;
        Response := nil;
        Async := nil;
        Sink.Free;
        Client.Free;
      end;
      if Cancelled then
        Break;
      if Permanent then
        raise EAudioNetworkFatal.Create(ErrorText);
      if Attempts >= FOptions.MaxReconnectAttempts then
        raise EPlayerError.Create('Reconnect limit reached: ' + ErrorText);
      if (Offset > 0) and not Live and (Validator = '') then
        raise EAudioNetworkFatal.Create('Cannot resume HTTP audio without a strong ETag');
      Inc(Attempts);
      FLock.Acquire;
      try
        FSnapshot.State := TAudioNetworkState.Reconnecting;
        Inc(FSnapshot.ReconnectCount);
        FSnapshot.LastError := ErrorText;
      finally
        FLock.Release
      end;
      Delay := Min(Int64(FOptions.MaxReconnectDelay), Int64(FOptions.ReconnectDelay) shl Min(Attempts - 1, 16));
      if FStop.WaitFor(Delay) = WrSignaled then
        Break;
      if Live then
      begin
        Offset := 0;
        Validator := '';
        Push(nil, True);
      end;
    end;
    FLock.Acquire;
    try
      FDone := True;
      FSnapshot.LastError := '';
      if Cancelled then
        FSnapshot.State := TAudioNetworkState.Stopped
      else
        FSnapshot.State := TAudioNetworkState.Completed;
    finally
      FLock.Release
    end;
  except
    on E: Exception do
      if not Cancelled then
        SetFailure(E.ClassName + ': ' + E.Message);
  end;
  FChanged.SetEvent;

end;

end.
