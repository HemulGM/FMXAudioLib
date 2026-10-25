unit FMXAudio.HLS;

interface

uses
  System.SysUtils,
  System.Classes,
  System.Generics.Collections,
  System.SyncObjs,
  FMXAudio.Playlists,
  FMXAudio.HLS.Model;

type
  THLSPush = reference to procedure(const Data: TBytes; Discontinuity: Boolean);
  THLSStatusEvent = reference to procedure(const Status: THLSStatus);

  // Audio HLS: packed ADTS/MP3, MPEG-TS AAC/MP3, fragmented MP4 AAC, AES-128 CBC.
  // The byte queue and persistent elementary decoder remain owned by the engine.
  TAudioHLS = class
  private
    FHTTP: TPlaylistHTTP;
    FStop: TEvent;
    FPush: THLSPush;
    FAudioPID, FPMTPID: Integer;
    FPMT, FPAT, FPES, FInit: TBytes;
    FKeyURL, FMapURL: string;
    FKey: TBytes;
    FSamplePending: TBytes;
    FOptions: THLSOptions;
    FStatus: THLSStatus;
    FNotify: THLSStatusEvent;
    procedure Publish;
    function SampleAES(const Data, IV: TBytes): TBytes;
    function Fetch(
        const URL: string;
        const ByteRange: string = '';
        Limit: Integer = MAX_PLAYLIST_BYTES
    ): TPlaylistHTTPResult;
    procedure Section(PID: Integer; Start: Boolean; const Data: TBytes);
    function Transport(const Data: TBytes): TBytes;
    function Fragment(const Data: TBytes; SampleEncrypted: Boolean = False): TBytes;
  public
    constructor Create(HTTP: TPlaylistHTTP; Stop: TEvent; const Push: THLSPush);
    procedure Play(const Data: TBytes; const URL: string);
    procedure Configure(const Options: THLSOptions; const Notify: THLSStatusEvent);
    class function Decrypt(const Data, Key, IV: TBytes): TBytes; static;
  end;

implementation

uses
  System.StrUtils,
  System.Math,
  FMXAudio.Types,
  FMXAudio.MP4,
  FMXAudio.HLS.Crypto,
  FMXAudio.HLS.Cenc;

class function TAudioHLS.Decrypt(const Data, Key, IV: TBytes): TBytes;
var
  Cipher: TAES128;
begin
  Cipher := TAES128.Create(Key);
  try
    Result := Cipher.CBC(Data, IV, True);
  finally
    Cipher.Free;
  end;
end;

constructor TAudioHLS.Create(HTTP: TPlaylistHTTP; Stop: TEvent; const Push: THLSPush);
begin
  inherited Create;
  FHTTP := HTTP;
  FStop := Stop;
  FPush := Push;
  FOptions := THLSOptions.Default;
  FAudioPID := -1;
  FPMTPID := -1;
end;

function TAudioHLS.Fetch(const URL, ByteRange: string; Limit: Integer): TPlaylistHTTPResult;
begin
  for var Attempt := 0 to 3 do
  begin
    if FStop.WaitFor(0) = WrSignaled then
      raise EAbort.Create('HLS cancelled');
    try
      Result := FHTTP.Get(URL, '', '', ByteRange, Limit);
      Inc(FStatus.ReceivedBytes, Length(Result.Data));
      FStatus.Reconnecting := False;
      Publish;
      Exit;
    except
      on E: Exception do
      begin
        if (E is EPlaylistHTTPStatus)
            and ((EPlaylistHTTPStatus(E).StatusCode = 400)
                or (EPlaylistHTTPStatus(E).StatusCode = 401)
                or (EPlaylistHTTPStatus(E).StatusCode = 403)
                or (EPlaylistHTTPStatus(E).StatusCode = 404)
                or (EPlaylistHTTPStatus(E).StatusCode = 410)
                or (EPlaylistHTTPStatus(E).StatusCode = 412)
                or (EPlaylistHTTPStatus(E).StatusCode = 416)) then
          raise;
        Inc(FStatus.Retries);
        FStatus.Reconnecting := True;
        Publish;
        if (Attempt = 3) or (FStop.WaitFor(500 shl Attempt) = WrSignaled) then
          raise;
      end;
    end;
  end;
end;

procedure TAudioHLS.Section(PID: Integer; Start: Boolean; const Data: TBytes);
var
  Buffer: TBytes;
  Index, Limit, ProgramInfo, Kind, ElementaryPID, InfoLength: Integer;
begin
  if PID = 0 then
    Buffer := FPAT
  else
    Buffer := FPMT;
  if Start then
  begin
    if (Length(Data) = 0) or (Data[0] + 1 >= Length(Data)) then
      Exit;
    Buffer := Copy(Data, Data[0] + 1, MaxInt);
  end
  else
    Buffer := Buffer + Data;
  if Length(Buffer) > 8192 then
    raise EPlayerFormat.Create('HLS PSI section too large');
  if PID = 0 then
    FPAT := Buffer
  else
    FPMT := Buffer;
  if Length(Buffer) < 3 then
    Exit;
  Limit := 3 + ((Buffer[1] and 15) shl 8) + Buffer[2];
  if Length(Buffer) < Limit then
    Exit;
  if PID = 0 then
  begin
    Index := 8;
    while Index + 4 <= Limit - 4 do
    begin
      if (Buffer[Index] <> 0) or (Buffer[Index + 1] <> 0) then
      begin
        FPMTPID := ((Buffer[Index + 2] and 31) shl 8) + Buffer[Index + 3];
        Break;
      end;
      Inc(Index, 4);
    end;
    FPAT := nil;
  end
  else
  begin
    if (Limit < 16) or (Buffer[0] <> 2) then
      raise EPlayerFormat.Create('Invalid HLS PMT');
    ProgramInfo := ((Buffer[10] and 15) shl 8) + Buffer[11];
    Index := 12 + ProgramInfo;
    while Index + 5 <= Limit - 4 do
    begin
      Kind := Buffer[Index];
      ElementaryPID := ((Buffer[Index + 1] and 31) shl 8) + Buffer[Index + 2];
      InfoLength := ((Buffer[Index + 3] and 15) shl 8) + Buffer[Index + 4];
      if Kind in [$03, $04, $0F, $CF] then
      begin
        FAudioPID := ElementaryPID;
        Break;
      end;
      Inc(Index, 5 + InfoLength);
    end;
    FPMT := nil;
  end;
end;

function TAudioHLS.Transport(const Data: TBytes): TBytes;
var
  Offset, PID, Payload, Control, HeaderSize, PESLength: Integer;
  Start: Boolean;
  Bytes: TBytes;
  Output: TMemoryStream;
begin
  Output := TMemoryStream.Create;
  try
    Offset := 0;
    while Offset + 188 <= Length(Data) do
    begin
      if Data[Offset] <> $47 then
        raise EPlayerFormat.Create('Invalid HLS MPEG-TS sync');
      if Data[Offset + 1] and $80 <> 0 then
        raise EPlayerFormat.Create('Corrupt HLS transport packet');
      PID := ((Data[Offset + 1] and 31) shl 8) + Data[Offset + 2];
      Start := Data[Offset + 1] and $40 <> 0;
      Control := (Data[Offset + 3] shr 4) and 3;
      Payload := Offset + 4;
      if Data[Offset + 3] and $C0 <> 0 then
        raise EPlayerUnsupported.Create('Scrambled HLS transport packet');
      if Control = 3 then
        Inc(Payload, 1 + Data[Payload]);
      if (Control and 1 <> 0) and (Payload < Offset + 188) then
      begin
        Bytes := Copy(Data, Payload, Offset + 188 - Payload);
        if (PID = 0) or (PID = FPMTPID) then
          Section(PID, Start, Bytes)
        else if PID = FAudioPID then
        begin
          if Start then
          begin
            if (Length(FPES) >= 9) and (FPES[4] = 0) and (FPES[5] = 0) then
            begin
              HeaderSize := 9 + FPES[8];
              if HeaderSize < Length(FPES) then
                Output.WriteBuffer(FPES[HeaderSize], Length(FPES) - HeaderSize);
            end;
            FPES := nil;
          end;
          FPES := FPES + Bytes;
          if Length(FPES) > 2 * 1024 * 1024 then
            raise EPlayerFormat.Create('HLS PES exceeds resource limit');
          if Length(FPES) >= 9 then
          begin
            if (FPES[0] <> 0) or (FPES[1] <> 0) or (FPES[2] <> 1) then
              raise EPlayerFormat.Create('Invalid HLS audio PES');
            HeaderSize := 9 + FPES[8];
            PESLength := (FPES[4] shl 8) + FPES[5];
            if (PESLength > 0) and (Length(FPES) >= PESLength + 6) then
            begin
              if HeaderSize > PESLength + 6 then
                raise EPlayerFormat.Create('Invalid HLS PES header');
              Output.WriteBuffer(FPES[HeaderSize], PESLength + 6 - HeaderSize);
              FPES := nil;
            end;
          end;
        end;
      end;
      Inc(Offset, 188);
    end;
    if Offset <> Length(Data) then
      raise EPlayerFormat.Create('Truncated HLS transport packet');
    // Audio PES with unspecified length ends at the segment boundary.
    if (Length(FPES) >= 9) and (FPES[4] = 0) and (FPES[5] = 0) then
    begin
      HeaderSize := 9 + FPES[8];
      if HeaderSize <= Length(FPES) then
        Output.WriteBuffer(FPES[HeaderSize], Length(FPES) - HeaderSize);
      FPES := nil;
    end;
    if FAudioPID < 0 then
      raise EPlayerUnsupported.Create('HLS TS has no supported AAC/MP3 audio track');
    SetLength(Result, Output.Size);
    if Output.Size > 0 then
      Move(Output.Memory^, Result[0], Output.Size);
  finally
    Output.Free;
  end;
end;

function TAudioHLS.Fragment(const Data: TBytes; SampleEncrypted: Boolean): TBytes;
var
  Stream, Output: TMemoryStream;
  Reader: TMP4Reader;
  Track: TMP4Track;
  Packet: TMediaPacket;
  Header: array[0..6] of Byte;
  ObjectType, RateIndex, Channels, Size, TrackIndex: Integer;
begin
  Stream := TMemoryStream.Create;
  Output := TMemoryStream.Create;
  try
    if SampleEncrypted then
    begin
      var Clear := THLSCenc.Clear(FInit, Data, FKey);
      if Length(Clear) > 0 then
        Stream.WriteBuffer(Clear[0], Length(Clear));
    end
    else
    begin
      if Length(FInit) > 0 then
        Stream.WriteBuffer(FInit[0], Length(FInit));
      if Length(Data) > 0 then
        Stream.WriteBuffer(Data[0], Length(Data));
    end;
    Stream.Position := 0;
    Reader := TMP4Reader.Create(Stream);
    try
      Track := nil;
      TrackIndex := -1;
      for var i := 0 to Reader.TrackCount - 1 do
        if Reader.Tracks[i].Info.Kind = TTrackKind.Audio then
        begin
          Track := Reader.Tracks[i];
          TrackIndex := i;
          Break;
        end;
      if (Track = nil) or (Track.Info.Codec <> 'mp4a') or (Length(Track.Info.CodecConfig) < 2) then
        raise EPlayerUnsupported.Create('HLS fragmented MP4 requires an AAC audio track');
      ObjectType := Track.Info.CodecConfig[0] shr 3;
      RateIndex := ((Track.Info.CodecConfig[0] and 7) shl 1) or (Track.Info.CodecConfig[1] shr 7);
      Channels := (Track.Info.CodecConfig[1] shr 3) and 15;
      if (ObjectType < 1) or (ObjectType > 4) or (RateIndex > 12) or (Channels > 7) then
        raise EPlayerUnsupported.Create('HLS AAC configuration cannot be represented by ADTS');
      for var i := 0 to High(Track.Samples) do
      begin
        Packet := Reader.ReadSample(TrackIndex, i);
        Size := Length(Packet.Data) + 7;
        if Size > 8191 then
          raise EPlayerFormat.Create('HLS AAC packet too large for ADTS');
        Header[0] := $FF;
        Header[1] := $F1;
        Header[2] := ((ObjectType - 1) shl 6) or (RateIndex shl 2) or (Channels shr 2);
        Header[3] := ((Channels and 3) shl 6) or (Size shr 11);
        Header[4] := Size shr 3;
        Header[5] := ((Size and 7) shl 5) or $1F;
        Header[6] := $FC;
        Output.WriteBuffer(Header, 7);
        if Length(Packet.Data) > 0 then
          Output.WriteBuffer(Packet.Data[0], Length(Packet.Data));
      end;
    finally
      Reader.Free;
    end;
    SetLength(Result, Output.Size);
    if Output.Size > 0 then
      Move(Output.Memory^, Result[0], Output.Size);
  finally
    Output.Free;
    Stream.Free;
  end;
end;

procedure TAudioHLS.Configure(const Options: THLSOptions; const Notify: THLSStatusEvent);
begin
  FOptions := Options;
  FNotify := Notify;
end;

procedure TAudioHLS.Publish;
begin
  if Assigned(FNotify) then
    FNotify(FStatus);
end;

function TAudioHLS.SampleAES(const Data, IV: TBytes): TBytes;
var
  Offset, FrameSize, HeaderSize, ProtectedSize, First: Integer;
  Pending, Plain: TBytes;
  Output: TMemoryStream;
  Cipher: TAES128;
begin
  Pending := FSamplePending + Data;
  if Length(Pending) > 2 * 1024 * 1024 then
    raise EPlayerFormat.Create('SAMPLE-AES pending frame exceeds limit');
  Offset := 0;
  Output := TMemoryStream.Create;
  Cipher := TAES128.Create(FKey);
  try
    while Offset + 7 <= Length(Pending) do
    begin
      if (Pending[Offset] <> $FF) or ((Pending[Offset + 1] and $F6) <> $F0) then
        raise EPlayerUnsupported.Create('SAMPLE-AES packed/TS audio requires ADTS AAC');
      FrameSize := ((Pending[Offset + 3] and 3) shl 11) or (Pending[Offset + 4] shl 3) or (Pending[Offset + 5] shr 5);
      HeaderSize := 7;
      if Pending[Offset + 1] and 1 = 0 then
        HeaderSize := 9;
      if (FrameSize < HeaderSize) or (Pending[Offset + 6] and 3 <> 0) then
        raise EPlayerUnsupported.Create('SAMPLE-AES requires one raw data block per ADTS frame');
      if Offset + FrameSize > Length(Pending) then
        Break;
      First := Offset + HeaderSize + 16;
      ProtectedSize := Max(0, (FrameSize - HeaderSize - 16) div 16) * 16;
      if ProtectedSize > 0 then
      begin
        Plain := Cipher.CBC(Copy(Pending, First, ProtectedSize), IV);
        Move(Plain[0], Pending[First], ProtectedSize);
      end;
      Output.WriteBuffer(Pending[Offset], FrameSize);
      Inc(Offset, FrameSize);
    end;
    FSamplePending := Copy(Pending, Offset, MaxInt);
    SetLength(Result, Output.Size);
    if Output.Size > 0 then
      Move(Output.Memory^, Result[0], Output.Size);
  finally
    Cipher.Free;
    Output.Free;
  end;
end;

function HLSQuery(const URL: string; Sequence: Int64; Part: Integer; Skip: Boolean): string;
var
  Path, Query, Fragment: string;
  Separator: Integer;
begin
  Path := URL;
  Fragment := '';
  Separator := Pos('#', Path);
  if Separator > 0 then
  begin
    Fragment := Copy(Path, Separator, MaxInt);
    Path := Copy(Path, 1, Separator - 1);
  end;
  Separator := Pos('?', Path);
  Query := '';
  if Separator > 0 then
  begin
    for var Item in Copy(Path, Separator + 1, MaxInt).Split(['&']) do
      if (Item <> '')
          and not StartsText('_HLS_msn=', Item)
          and not StartsText('_HLS_part=', Item)
          and not StartsText('_HLS_skip=', Item) then
      begin
        if Query <> '' then
          Query := Query + '&';
        Query := Query + Item;
      end;
    Path := Copy(Path, 1, Separator - 1);
  end;
  if Sequence >= 0 then
  begin
    if Query <> '' then
      Query := Query + '&';
    Query := Query + '_HLS_msn=' + IntToStr(Sequence);
    if Part >= 0 then
      Query := Query + '&_HLS_part=' + IntToStr(Part);
  end;
  if Skip then
  begin
    if Query <> '' then
      Query := Query + '&';
    Query := Query + '_HLS_skip=YES';
  end;
  Result := Path;
  if Query <> '' then
    Result := Result + '?' + Query;
  Result := Result + Fragment;
end;

function ADTSFrames(const Data: TBytes; Skip: Integer; out Frames: Integer): TBytes;
var
  Offset, Size, First: Integer;
begin
  Offset := 0;
  First := 0;
  Frames := 0;
  while Offset + 7 <= Length(Data) do
  begin
    if (Data[Offset] <> $FF) or ((Data[Offset + 1] and $F6) <> $F0) then
    begin
      if Skip <> 0 then
        raise EPlayerUnsupported.Create('Partial-segment overlap requires framed AAC');
      Exit(Data);
    end;
    Size := ((Data[Offset + 3] and 3) shl 11) or (Data[Offset + 4] shl 3) or (Data[Offset + 5] shr 5);
    if (Size < 7) or (Offset + Size > Length(Data)) then
    begin
      if Skip <> 0 then
        raise EPlayerFormat.Create('Invalid AAC overlap boundary');
      Exit(Data);
    end;
    Inc(Offset, Size);
    Inc(Frames);
    if Frames <= Skip then
      First := Offset;
  end;
  if Skip > Frames then
    raise EPlayerFormat.Create('Full segment is shorter than its published parts');
  Result := Copy(Data, First, MaxInt);
end;

procedure TAudioHLS.Play(const Data: TBytes; const URL: string);
var
  Model, Previous: THLSPlaylist;
  Variants: TArray<THLSVariant>;
  Response, HintResponse: TPlaylistHTTPResult;
  Body, Bytes, IV: TBytes;
  Current, PendingURL, CachedHint, CachedRange, LastHint, MapIdentity, LastConfig: string;
  NextSequence, LastDiscontinuity: Int64;
  NextPart, DeliveredFrames, ActiveVariant, NextVariant, Stable, Reloads, Nested, ExpiredReloads: Integer;
  DeliveredDuration, Estimate, NextProgramTime, JoinSkippedDuration: Double;
  Started, Boundary, SwitchNow, LowLatency, ForceBoundary, NeedReload: Boolean;
  Complete: TDictionary<Int64, Double>;
  Seen: TDictionary<string, Boolean>;

  function VariantURL(Index: Integer): string;
  begin
    Result := Variants[Index].URL;
    if Variants[Index].AudioURL <> '' then
      Result := Variants[Index].AudioURL;
  end;

  function Choose(Budget: Double): Integer;
  var
    Best, Lowest: Integer;
  begin
    Best := -1;
    Lowest := -1;
    for var i := 0 to High(Variants) do
    begin
      if (FOptions.MaxBitrate > 0) and (Variants[i].Bandwidth > FOptions.MaxBitrate) then
        Continue;
      if (Variants[i].Codecs <> '')
          and not ContainsText(Variants[i].Codecs, 'mp4a')
          and not ContainsText(Variants[i].Codecs, 'mp3') then
        Continue;
      if (Lowest < 0) or (Variants[i].Bandwidth < Variants[Lowest].Bandwidth) then
        Lowest := i;
      if (Variants[i].Bandwidth <= Budget) and ((Best < 0) or (Variants[i].Bandwidth > Variants[Best].Bandwidth)) then
        Best := i;
    end;
    if Best < 0 then
      Best := Lowest;
    if Best < 0 then
      raise EPlayerUnsupported.Create('HLS master has no eligible AAC/MP3 variant');
    Result := Best;
  end;

  function WantsSwitch: Boolean;
  begin
    Result := False;
    // MP3 reservoirs need codec-specific preroll across independently encoded variants.
    if (LastConfig = '') or not FOptions.Adaptive or (Length(Variants) < 2) or (NextPart <> 0) then
      Exit;
    NextVariant := Choose(Estimate * 0.72);
    if (NextVariant <> ActiveVariant) and (VariantURL(NextVariant) <> Current) then
      Result := (Variants[NextVariant].Bandwidth < Variants[ActiveVariant].Bandwidth) or (Stable >= 2);
  end;

  procedure GetKey(const Key: THLSKey);
  begin
    if Key.Method = 'NONE' then
      Exit;
    if (Key.URL = '') then
      raise EPlayerFormat.Create('Encrypted HLS has no key URI');
    if FKeyURL <> Key.URL + '|' + Key.IV + '|' + IntToStr(Key.Generation) then
    begin
      FKey := Fetch(Key.URL, '', 16).Data;
      if Length(FKey) <> 16 then
        raise EPlayerFormat.Create('HLS identity key must have 16 bytes');
      FKeyURL := Key.URL + '|' + Key.IV + '|' + IntToStr(Key.Generation);
    end;
  end;

  procedure ResetTransport;
  begin
    FPES := nil;
    FPAT := nil;
    FPMT := nil;
    FSamplePending := nil;
    FAudioPID := -1;
    FPMTPID := -1;
  end;

  function DecodeItem(const Item: THLSItem; const Payload: TBytes): TBytes;
  begin
    Result := Payload;
    GetKey(Item.Key);
    IV := Item.Key.Vector(Item.Sequence);
    if Item.Key.Method = 'AES-128' then
      Result := Decrypt(Result, FKey, IV);
    if Item.Map.URL <> '' then
    begin
      MapIdentity :=
          Item.Map.URL
              + '|'
              + Item.Map.ByteRange
              + '|'
              + Item.Map.Key.URL
              + '|'
              + Item.Map.Key.IV
              + '|'
              + IntToStr(Item.Map.Key.Generation);
      if FMapURL <> MapIdentity then
      begin
        FInit := Fetch(Item.Map.URL, Item.Map.ByteRange).Data;
        if Item.Map.Key.Method = 'AES-128' then
        begin
          if Item.Map.Key.IV = '' then
            raise EPlayerFormat.Create('Encrypted HLS map requires explicit IV');
          GetKey(Item.Map.Key);
          FInit := Decrypt(FInit, FKey, Item.Map.Key.Vector(Item.Sequence));
          GetKey(Item.Key);
        end;
        FMapURL := MapIdentity;
      end;
      Exit(Fragment(Result, Item.Key.Method = 'SAMPLE-AES'));
    end;
    if (Length(Result) >= 188) and (Result[0] = $47) then
      Result := Transport(Result)
    else if (Length(Result) >= 10) and (Result[0] = Ord('I')) and (Result[1] = Ord('D')) and (Result[2] = Ord('3')) then
    begin
      var Size :=
          10
              + ((Result[6] and 127) shl 21)
              + ((Result[7] and 127) shl 14)
              + ((Result[8] and 127) shl 7)
              + (Result[9] and 127);
      if Result[5] and $10 <> 0 then
        Inc(Size, 10);
      if Size > Length(Result) then
        raise EPlayerFormat.Create('Truncated HLS ID3');
      Result := Copy(Result, Size, MaxInt);
    end;
    if Item.Key.Method = 'SAMPLE-AES' then
      Result := SampleAES(Result, IV);
  end;

  function ReadItem(const Item: THLSItem): TPlaylistHTTPResult;
  begin
    if (CachedHint = Item.URL)
        and ((CachedRange = Item.ByteRange)
            or ((CachedRange <> '') and EndsText('-', CachedRange) and StartsText(CachedRange, Item.ByteRange))) then
    begin
      Result := HintResponse;
      if (Item.ByteRange <> '') and not EndsText('-', Item.ByteRange) then
      begin
        var Parts := Item.ByteRange.Split(['-']);
        var Count := StrToInt64(Parts[1]) - StrToInt64(Parts[0]) + 1;
        if Count > Length(Result.Data) then
          Exit(Fetch(Item.URL, Item.ByteRange, 32 * 1024 * 1024));
        Result.Data := Copy(Result.Data, 0, Count);
      end;
      CachedHint := '';
      HintResponse := Default(TPlaylistHTTPResult);
      Exit;
    end;
    Result := Fetch(Item.URL, Item.ByteRange, 32 * 1024 * 1024);
  end;

begin
  Body := Data;
  Current := URL;
  Previous := Default(THLSPlaylist);
  Variants := nil;
  ActiveVariant := -1;
  NextVariant := -1;
  NextSequence := -1;
  NextPart := 0;
  LastDiscontinuity := -1;
  DeliveredFrames := 0;
  DeliveredDuration := 0;
  NextProgramTime := -1;
  JoinSkippedDuration := 0;
  Stable := 0;
  Reloads := 0;
  Nested := 0;
  Estimate := 0;
  Started := False;
  ForceBoundary := False;
  ExpiredReloads := 0;
  FStatus.Active := True;
  FStatus.Adaptive := FOptions.Adaptive;
  Complete := TDictionary<Int64, Double>.Create;
  Seen := TDictionary<string, Boolean>.Create;
  try
    while FStop.WaitFor(0) <> WrSignaled do
    begin
      FKeyURL := '';
      Model := THLSPlaylist.Parse(Body, Current, Previous.LastKey, Previous.LastMap);
      if Length(Model.Variants) > 0 then
      begin
        Inc(Nested);
        if Nested > 5 then
          raise EPlayerFormat.Create('Too many nested HLS master playlists');
        Variants := Model.Variants;
        ActiveVariant := Choose(Max(1, FOptions.InitialBitrate));
        FStatus.Bandwidth := Variants[ActiveVariant].Bandwidth;
        Current := VariantURL(ActiveVariant);
        Response := Fetch(Current);
        Current := Response.URL;
        Body := Response.Data;
        Continue;
      end;
      if (Model.Skipped > 0) and ((NextSequence < 0) or (NextSequence < Model.MediaSequence + Model.Skipped)) then
      begin
        Response := Fetch(HLSQuery(Current, -1, -1, False));
        Body := Response.Data;
        var Full := THLSPlaylist.Parse(Body, Current, Previous.LastKey, Previous.LastMap);
        if Full.Skipped > 0 then
          raise EPlayerFormat.Create('Server returned delta to a full HLS reload');
        Continue;
      end;
      LowLatency := FOptions.LowLatency and (Model.PartTarget > 0);
      FStatus.LowLatency := LowLatency;
      FStatus.PartTargetMilliseconds := Round(Model.PartTarget * 1000);
      FStatus.VariantURL := Current;
      Publish;
      Complete.Clear;
      for var Item in Model.Items do
        if Item.Part < 0 then
          Complete.AddOrSetValue(Item.Sequence, Item.Duration);
      // A rendition report translates sequence spaces when switching playlists.
      if PendingURL <> '' then
      begin
        if NextProgramTime >= 0 then
          for var Item in Model.Items do
            if ((Item.Part < 0) or (Item.Part = 0))
                and (Item.ProgramTime >= 0)
                and (Abs(Item.ProgramTime - NextProgramTime) < 0.03) then
            begin
              NextSequence := Item.Sequence;
              NextPart := 0;
              Break;
            end;
        PendingURL := '';
      end;
      if not Started and LowLatency and FOptions.StartAtLiveEdge and not Model.EndList then
      begin
        var Edge: Double := 0;
        for var Item in Model.Items do
          Edge := Max(Edge, Item.StartTime + Item.Duration);
        var Start: THLSItem := Default(THLSItem);
        var Found := False;
        for var Item in Model.Items do
          if (Item.StartTime <= Edge - Model.PartHoldBack)
              and ((Item.Part < 0) or Item.Independent or (Item.Part = 0)) then
          begin
            if not Found or (Item.StartTime > Start.StartTime) then
              Start := Item;
            Found := True;
          end;
        if Found then
        begin
          NextSequence := Start.Sequence;
          NextPart := Max(0, Start.Part);
          if Start.Part > 0 then
          begin
            JoinSkippedDuration := 0;
            for var Earlier in Model.Items do
              if (Earlier.Sequence = Start.Sequence) and (Earlier.Part >= 0) and (Earlier.Part < Start.Part) then
                JoinSkippedDuration := JoinSkippedDuration + Earlier.Duration;
            DeliveredDuration := JoinSkippedDuration;
          end;
        end;
      end;
      var Progress := 0;
      SwitchNow := False;
      NeedReload := False;
      for var Item in Model.Items do
      begin
        if FStop.WaitFor(0) = WrSignaled then
          Exit;
        if Item.Sequence < NextSequence then
          Continue;
        if LowLatency and (Item.Part >= 0) then
        begin
          if (Item.Sequence = NextSequence) and (Item.Part < NextPart) then
            Continue;
          if Complete.ContainsKey(Item.Sequence) and ((Item.Sequence <> NextSequence) or (NextPart = 0)) then
            Continue;
        end
        else if Item.Part >= 0 then
          Continue;
        if Seen.ContainsKey(Item.Identity) then
          Continue;
        Boundary := ForceBoundary or ((LastDiscontinuity >= 0) and (LastDiscontinuity <> Item.Discontinuity));
        if (NextSequence >= 0) and (Item.Sequence > NextSequence) then
        begin
          Boundary := Boundary or (Item.Sequence > NextSequence + 1);
          NextPart := 0;
          DeliveredFrames := 0;
          DeliveredDuration := 0;
        end;
        if (Item.Sequence = NextSequence)
            and (Item.Part < 0)
            and (NextPart > 0)
            and (DeliveredDuration >= Item.Duration - 0.002) then
        begin
          NextSequence := Item.Sequence + 1;
          NextPart := 0;
          DeliveredFrames := 0;
          DeliveredDuration := 0;
          if Item.ProgramTime >= 0 then
            NextProgramTime := Item.ProgramTime + Item.Duration;
          Inc(Stable);
          Inc(FStatus.Segments);
          Publish;
          if WantsSwitch then
          begin
            SwitchNow := True;
            Break;
          end;
          Continue;
        end;
        if Item.Gap then
        begin
          ResetTransport;
          FPush(nil, True);
          if Item.Part < 0 then
          begin
            NextSequence := Item.Sequence + 1;
            NextPart := 0;
          end
          else
          begin
            NextSequence := Item.Sequence;
            NextPart := Item.Part + 1;
          end;
          Continue;
        end;
        if Boundary then
          ResetTransport;
        var RetriesBefore := FStatus.Retries;
        try
          Response := ReadItem(Item);
        except
          on E: EPlaylistHTTPStatus do
          begin
            if Model.EndList or not ((E.StatusCode = 404) or (E.StatusCode = 410) or (E.StatusCode = 416)) then
              raise;
            Inc(ExpiredReloads);
            if ExpiredReloads > 4 then
              raise;
            Inc(FStatus.Retries);
            FStatus.Reconnecting := True;
            Publish;
            NeedReload := True;
            ForceBoundary := True;
            CachedHint := '';
            LastHint := '';
            Break;
          end;
        end;
        // A tiny final audio fragment is dominated by request latency, not bandwidth.
        if Length(Response.Data) >= 1024 then
        begin
          var Measured :=
              Length(Response.Data)
                  * 8000.0
                  / Max(Int64(1), Max(Response.TransferMilliseconds, Response.ElapsedMilliseconds));
          if Estimate = 0 then
            Estimate := Measured
          else if Measured < Estimate then
            Estimate := Estimate * 0.25 + Measured * 0.75
          else
            Estimate := Estimate * 0.75 + Measured * 0.25;
          if (Response.ElapsedMilliseconds > Item.Duration * 900) then
            Estimate := Min(Estimate, Measured);
          if (FStatus.Retries > RetriesBefore) and (ActiveVariant >= 0) then
            Estimate := Min(Estimate, Variants[ActiveVariant].Bandwidth * 0.65);
        end;
        FStatus.EstimatedBandwidth := Round(Estimate);
        Bytes := DecodeItem(Item, Response.Data);
        var FrameCount: Integer;
        var Already := 0;
        if (Item.Part < 0) and (Item.Sequence = NextSequence) and (NextPart > 0) then
          Already := DeliveredFrames;
        Bytes := ADTSFrames(Bytes, Already, FrameCount);
        if (Length(Bytes) >= 4) and (Bytes[0] = $FF) and ((Bytes[1] and $F6) = $F0) then
        begin
          var Config := IntToHex(Bytes[1] and $0E, 2) + IntToHex(Bytes[2], 2) + IntToHex(Bytes[3] and $C0, 2);
          if (LastConfig <> '') and (Config <> LastConfig) then
            Boundary := True;
          LastConfig := Config;
        end
        else if Length(Bytes) > 0 then
          LastConfig := '';
        FPush(Bytes, Boundary and Started);
        LastDiscontinuity := Item.Discontinuity;
        ForceBoundary := False;
        ExpiredReloads := 0;
        Started := True;
        Seen.AddOrSetValue(Item.Identity, True);
        if Seen.Count > MAX_PLAYLIST_ENTRIES then
          Seen.Clear;
        Inc(Progress);
        if Item.Part < 0 then
        begin
          NextSequence := Item.Sequence + 1;
          NextPart := 0;
          DeliveredFrames := 0;
          DeliveredDuration := 0;
          Inc(FStatus.Segments);
          Inc(Stable);
        end
        else
        begin
          if Item.Sequence <> NextSequence then
          begin
            DeliveredFrames := 0;
            DeliveredDuration := 0;
          end;
          NextSequence := Item.Sequence;
          NextPart := Item.Part + 1;
          if JoinSkippedDuration > 0 then
          begin
            DeliveredFrames := DeliveredFrames + Round(JoinSkippedDuration * FrameCount / Item.Duration);
            JoinSkippedDuration := 0;
          end;
          Inc(DeliveredFrames, FrameCount);
          DeliveredDuration := DeliveredDuration + Item.Duration;
          Inc(FStatus.Parts);
        end;
        if Item.ProgramTime >= 0 then
          NextProgramTime := Item.ProgramTime + Item.Duration;
        Publish;
        if WantsSwitch then
        begin
          SwitchNow := True;
          Break;
        end;
      end;
      if NeedReload then
      begin
        if FStop.WaitFor(100) = wrSignaled then
          Exit;
        Response := Fetch(HLSQuery(Current, -1, -1, False));
        Body := Response.Data;
        Continue;
      end;
      if SwitchNow then
      begin
        var TargetURL := VariantURL(NextVariant);
        for var Report in Model.Reports do
          if (Report.URL = TargetURL) and (Length(Model.Items) > 0) then
            Inc(NextSequence, Report.Sequence - Model.Items[High(Model.Items)].Sequence);
        PendingURL := TargetURL;
        Response := Fetch(TargetURL);
        Current := Response.URL;
        Body := Response.Data;
        ActiveVariant := NextVariant;
        Stable := 0;
        FStatus.Bandwidth := Variants[ActiveVariant].Bandwidth;
        Inc(FStatus.Switches);
        CachedHint := '';
        LastHint := '';
        Previous := Default(THLSPlaylist);
        Publish;
        Continue;
      end;
      if Model.EndList then
      begin
        if Length(FSamplePending) <> 0 then
          raise EPlayerFormat.Create('Truncated SAMPLE-AES frame');
        Exit;
      end;
      if Progress = 0 then
        Inc(Reloads)
      else
        Reloads := 0;
      if Reloads > 60 then
        raise EPlayerFormat.Create('HLS playlist stopped advancing');
      Previous := Model;
      if LowLatency
          and Model.HasHint
          and (Model.Hint.Identity <> LastHint)
          and ((Model.Hint.Sequence > NextSequence)
              or ((Model.Hint.Sequence = NextSequence) and (Model.Hint.Part >= NextPart))) then
      begin
        LastHint := Model.Hint.Identity;
        try
          HintResponse :=
              FHTTP.Get(
                  Model.Hint.URL,
                  '',
                  '',
                  Model.Hint.ByteRange,
                  32 * 1024 * 1024,
                  Min(60000, Max(5000, Round(Model.Target * 3000))),
                  True
              );
          CachedHint := Model.Hint.URL;
          CachedRange := Model.Hint.ByteRange;
          Inc(FStatus.ReceivedBytes, Length(HintResponse.Data));
        except
          if FStop.WaitFor(0) = WrSignaled then
            Exit;
          CachedHint := '';
          HintResponse := Default(TPlaylistHTTPResult);
        end;
      end;
      var ReloadURL := HLSQuery(Current, -1, -1, LowLatency and (Model.SkipUntil > 0));
      if LowLatency and Model.CanBlock then
        ReloadURL := HLSQuery(Current, Max(Int64(0), NextSequence), NextPart, Model.SkipUntil > 0)
      else if FStop.WaitFor(Max(50, Round(IfThen(LowLatency, Model.PartTarget * 500, Model.Target * 500))))
          = WrSignaled then
        Exit;
      try
        Response :=
            FHTTP.Get(ReloadURL, '', '', '', MAX_PLAYLIST_BYTES, Min(60000, Max(5000, Round(Model.Target * 3000))));
      except
        if FStop.WaitFor(0) = WrSignaled then
          Exit;
        // Delivery directives can be rejected after eviction or by an older CDN.
        Response := Fetch(HLSQuery(Current, -1, -1, False));
      end;
      Body := Response.Data;
    end;
  finally
    Seen.Free;
    Complete.Free;
  end;
end;

end.
