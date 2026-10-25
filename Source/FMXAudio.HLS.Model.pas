unit FMXAudio.HLS.Model;

interface

uses
  System.SysUtils,
  System.Generics.Collections;

type
  THLSOptions = record
    Adaptive, LowLatency, StartAtLiveEdge: Boolean;
    InitialBitrate, MaxBitrate: Integer;
    class function Default: THLSOptions; static;
  end;

  THLSKey = record
    Method, URL, IV, Format: string;
    Generation: Integer;
    function Vector(Sequence: Int64): TBytes;
  end;

  THLSMap = record
    URL, ByteRange: string;
    Key: THLSKey;
  end;

  THLSItem = record
    URL, ByteRange: string;
    Sequence, Discontinuity: Int64;
    Part: Integer; // -1 is a complete segment, >=0 is a partial segment.
    Duration, StartTime, ProgramTime: Double;
    Independent, Gap: Boolean;
    Key: THLSKey;
    Map: THLSMap;
    function Identity: string;
  end;

  THLSVariant = record
    URL, Codecs, AudioGroup, AudioURL: string;
    Bandwidth: Int64;
  end;

  THLSReport = record
    URL: string;
    Sequence: Int64;
    Part: Integer;
  end;

  THLSPlaylist = record
    URL: string;
    Items: TArray<THLSItem>;
    Variants: TArray<THLSVariant>;
    Reports: TArray<THLSReport>;
    Target, PartTarget, HoldBack, PartHoldBack, SkipUntil: Double;
    MediaSequence, Skipped: Int64;
    EndList, CanBlock, HasHint: Boolean;
    Hint: THLSItem;
    LastKey: THLSKey;
    LastMap: THLSMap;
    class function Parse(
        const Data: TBytes;
        const URL: string;
        const SeedKey: THLSKey;
        const SeedMap: THLSMap
    ): THLSPlaylist; static;
  end;

  THLSStatus = record
    Active, LowLatency, Adaptive, Reconnecting: Boolean;
    VariantURL: string;
    Bandwidth, EstimatedBandwidth, ReceivedBytes: Int64;
    Switches, Segments, Parts, Retries, PartTargetMilliseconds: Integer;
  end;

implementation

uses
  System.StrUtils,
  System.Math,
  System.DateUtils,
  FMXAudio.Playlists,
  FMXAudio.Types;

class function THLSOptions.Default: THLSOptions;
begin
  Result := System.Default(THLSOptions);
  Result.Adaptive := True;
  Result.LowLatency := True;
  Result.StartAtLiveEdge := True;
  Result.InitialBitrate := 128000;
end;

function THLSKey.Vector(Sequence: Int64): TBytes;
var
  Hex: string;
begin
  SetLength(Result, 16);
  FillChar(Result[0], 16, 0);
  if IV = '' then
    for var i := 0 to 7 do
      Result[15 - i] := UInt64(Sequence) shr (i * 8)
  else
  begin
    if not StartsText('0x', IV) or (Length(IV) < 3) or (Length(IV) > 34) then
      raise EPlayerFormat.Create('Invalid HLS IV');
    Hex := Copy(IV, 3, MaxInt);
    Hex := StringOfChar('0', 32 - Length(Hex)) + Hex;
    for var i := 0 to 15 do
      Result[i] := StrToInt('$' + Copy(Hex, i * 2 + 1, 2));
  end;
end;

function THLSItem.Identity: string;
begin
  Result := URL + '|' + ByteRange + '|' + IntToStr(Sequence) + '|' + IntToStr(Part);
end;

function Decimal(const Text: string; Maximum: Double = 86400): Double;
begin
  if not TryStrToFloat(Text, Result, TFormatSettings.Invariant)
      or IsNan(Result)
      or IsInfinite(Result)
      or (Result < 0)
      or (Result > Maximum) then
    raise EPlayerFormat.Create('Invalid HLS decimal value');
end;

function IntegerValue(const Text: string): Int64;
begin
  if not TryStrToInt64(Text, Result) or (Result < 0) or (Result > High(Int64) - MAX_PLAYLIST_ENTRIES) then
    raise EPlayerFormat.Create('Invalid HLS integer');
end;

class function THLSPlaylist.Parse(
    const Data: TBytes;
    const URL: string;
    const SeedKey: THLSKey;
    const SeedMap: THLSMap
): THLSPlaylist;
var
  Text, Line, Tag, Tail, PendingRange, PendingVariant: string;
  Lines, Fields: TArray<string>;
  Items: TList<THLSItem>;
  Variants: TList<THLSVariant>;
  Reports: TList<THLSReport>;
  Audio: TDictionary<string, string>;
  Key: THLSKey;
  Map: THLSMap;
  Item: THLSItem;
  Sequence, Discontinuity, LastRangeEnd: Int64;
  LastRangeURL: string;
  Part, KeySerial: Integer;
  Duration, Time, PartTime, ProgramTime: Double;
  Gap: Boolean;

  function Value(const Name: string): string;
  begin
    Result := TAudioPlaylist.Value(Fields, Name);
  end;

  function Range(const Spec, Resource: string; ExplicitOffset: Boolean = False): string;
  var
    Values: TArray<string>;
    Count, Offset: Int64;
  begin
    Result := '';
    if Spec = '' then
      Exit;
    Values := Spec.Split(['@']);
    if (Length(Values) > 2) or (ExplicitOffset and (Length(Values) <> 2)) then
      raise EPlayerFormat.Create('Invalid HLS byte range');
    Count := IntegerValue(Values[0]);
    if Length(Values) = 2 then
      Offset := IntegerValue(Values[1])
    else
    begin
      if LastRangeURL <> Resource then
        raise EPlayerFormat.Create('Implicit HLS byte range has no predecessor');
      Offset := LastRangeEnd;
    end;
    if (Count < 1) or (Count > 32 * 1024 * 1024) or (Offset > High(Int64) - Count) then
      raise EPlayerFormat.Create('HLS byte range exceeds limits');
    Result := IntToStr(Offset) + '-' + IntToStr(Offset + Count - 1);
    LastRangeEnd := Offset + Count;
    LastRangeURL := Resource;
  end;

  function NewItem(const Reference: string; Index: Integer; LengthValue: Double): THLSItem;
  begin
    Result := System.Default(THLSItem);
    Result.URL := TAudioPlaylist.Resolve(URL, Reference);
    Result.Sequence := Sequence;
    Result.Discontinuity := Discontinuity;
    Result.Part := Index;
    Result.Duration := LengthValue;
    Result.StartTime := Time;
    Result.ProgramTime := ProgramTime;
    if Index >= 0 then
    begin
      Result.StartTime := Time + PartTime;
      if ProgramTime >= 0 then
        Result.ProgramTime := ProgramTime + PartTime;
    end;
    Result.Key := Key;
    Result.Map := Map;
    Result.Gap := Gap;
    Result.Independent := Index < 0;
  end;

begin
  Result := System.Default(THLSPlaylist);
  Result.URL := URL;
  if Length(Data) > MAX_PLAYLIST_BYTES then
    raise EPlayerFormat.Create('HLS playlist exceeds limit');
  Text := TEncoding.UTF8.GetString(Data).TrimLeft([#$FEFF]);
  if not StartsText('#EXTM3U', Text.TrimLeft) then
    raise EPlayerFormat.Create('HLS requires EXTM3U');
  Lines := Text.Replace(#13, '').Split([#10]);
  if Length(Lines) > MAX_PLAYLIST_ENTRIES * 4 then
    raise EPlayerFormat.Create('Too many HLS lines');
  Key := System.Default(THLSKey);
  Key.Method := 'NONE';
  Map := System.Default(THLSMap);
  for var RawLine in Lines do
    if StartsText('#EXT-X-SKIP:', Trim(RawLine)) then
    begin
      Key := SeedKey;
      Map := SeedMap;
      Break;
    end;
  Items := TList<THLSItem>.Create;
  Variants := TList<THLSVariant>.Create;
  Reports := TList<THLSReport>.Create;
  Audio := TDictionary<string, string>.Create;
  Sequence := 0;
  Discontinuity := 0;
  LastRangeEnd := 0;
  LastRangeURL := '';
  KeySerial := Key.Generation;
  if Key.Method = '' then
    Key.Method := 'NONE';
  Part := 0;
  Duration := -1;
  Time := 0;
  PartTime := 0;
  ProgramTime := -1;
  Gap := False;
  Result.Target := 6;
  try
    for var RawLine in Lines do
    begin
      Line := Trim(RawLine);
      if Line = '' then
        Continue;
      if Line[1] <> '#' then
      begin
        if PendingVariant <> '' then
        begin
          Fields := TAudioPlaylist.Attributes(PendingVariant);
          var Variant := System.Default(THLSVariant);
          Variant.URL := TAudioPlaylist.Resolve(URL, Line);
          Variant.Bandwidth := IntegerValue(Value('bandwidth'));
          if Variant.Bandwidth = 0 then
            raise EPlayerFormat.Create('HLS variant bandwidth is zero');
          Variant.Codecs := Value('codecs');
          Variant.AudioGroup := Value('audio');
          Variants.Add(Variant);
          PendingVariant := '';
          Continue;
        end;
        if Duration < 0 then
          raise EPlayerFormat.Create('HLS segment has no EXTINF');
        Item := NewItem(Line, -1, Duration);
        Item.ByteRange := Range(PendingRange, Item.URL);
        Items.Add(Item);
        Time := Time + Duration;
        if ProgramTime >= 0 then
          ProgramTime := ProgramTime + Duration;
        Inc(Sequence);
        Part := 0;
        PartTime := 0;
        Duration := -1;
        Gap := False;
        PendingRange := '';
        Continue;
      end;
      var Separator := Pos(':', Line);
      Tag := Line;
      Tail := '';
      if Separator > 0 then
      begin
        Tag := Copy(Line, 1, Separator - 1);
        Tail := Copy(Line, Separator + 1, MaxInt);
      end;
      Fields := nil;
      if Tag = '#EXTINF' then
        Duration := Decimal(Tail.Split([','])[0])
      else if Tag = '#EXT-X-TARGETDURATION' then
      begin
        Result.Target := Decimal(Tail, 3600);
        if Result.Target < 1 then
          raise EPlayerFormat.Create('Invalid HLS target');
      end
      else if Tag = '#EXT-X-MEDIA-SEQUENCE' then
      begin
        Sequence := IntegerValue(Tail);
        Result.MediaSequence := Sequence;
      end
      else if Tag = '#EXT-X-DISCONTINUITY-SEQUENCE' then
        Discontinuity := IntegerValue(Tail)
      else if Tag = '#EXT-X-DISCONTINUITY' then
        Inc(Discontinuity)
      else if Tag = '#EXT-X-ENDLIST' then
        Result.EndList := True
      else if Tag = '#EXT-X-GAP' then
        Gap := True
      else if Tag = '#EXT-X-BYTERANGE' then
        PendingRange := Tail
      else if Tag = '#EXT-X-STREAM-INF' then
        PendingVariant := Tail
      else if Tag = '#EXT-X-PROGRAM-DATE-TIME' then
        ProgramTime := (ISO8601ToDate(Tail, True) - EncodeDate(1970, 1, 1)) * 86400
      else if Tag = '#EXT-X-KEY' then
      begin
        Fields := TAudioPlaylist.Attributes(Tail);
        Key := System.Default(THLSKey);
        Inc(KeySerial);
        Key.Generation := KeySerial;
        Key.Method := Value('method');
        Key.IV := Value('iv');
        Key.Format := Value('keyformat');
        if (Key.Format <> '') and (Key.Format <> 'identity') then
          raise EPlayerUnsupported.Create('HLS DRM requires a license provider');
        if not ((Key.Method = 'NONE') or (Key.Method = 'AES-128') or (Key.Method = 'SAMPLE-AES')) then
          raise EPlayerUnsupported.Create('Unsupported HLS encryption method: ' + Key.Method);
        if Key.Method <> 'NONE' then
          Key.URL := TAudioPlaylist.Resolve(URL, Value('uri'));
        if Key.IV <> '' then
          Key.Vector(0);
      end
      else if Tag = '#EXT-X-MAP' then
      begin
        Fields := TAudioPlaylist.Attributes(Tail);
        Map.URL := TAudioPlaylist.Resolve(URL, Value('uri'));
        Map.ByteRange := Range(Value('byterange'), Map.URL, True);
        Map.Key := Key;
      end
      else if Tag = '#EXT-X-PART-INF' then
      begin
        Fields := TAudioPlaylist.Attributes(Tail);
        Result.PartTarget := Decimal(Value('part-target'));
      end
      else if Tag = '#EXT-X-SERVER-CONTROL' then
      begin
        Fields := TAudioPlaylist.Attributes(Tail);
        Result.CanBlock := SameText(Value('can-block-reload'), 'YES');
        if Value('can-skip-until') <> '' then
          Result.SkipUntil := Decimal(Value('can-skip-until'));
        if Value('hold-back') <> '' then
          Result.HoldBack := Decimal(Value('hold-back'));
        if Value('part-hold-back') <> '' then
          Result.PartHoldBack := Decimal(Value('part-hold-back'));
      end
      else if Tag = '#EXT-X-SKIP' then
      begin
        Fields := TAudioPlaylist.Attributes(Tail);
        Result.Skipped := IntegerValue(Value('skipped-segments'));
        if Result.Skipped > MAX_PLAYLIST_ENTRIES then
          raise EPlayerFormat.Create('HLS delta skips too many segments');
        Inc(Sequence, Result.Skipped);
      end
      else if Tag = '#EXT-X-PART' then
      begin
        Fields := TAudioPlaylist.Attributes(Tail);
        Item := NewItem(Value('uri'), Part, Decimal(Value('duration')));
        if Item.Duration <= 0 then
          raise EPlayerFormat.Create('Invalid HLS part duration');
        Item.Independent := SameText(Value('independent'), 'YES');
        Item.Gap := SameText(Value('gap'), 'YES');
        Item.ByteRange := Range(Value('byterange'), Item.URL);
        Items.Add(Item);
        Inc(Part);
        PartTime := PartTime + Item.Duration;
      end
      else if Tag = '#EXT-X-PRELOAD-HINT' then
      begin
        Fields := TAudioPlaylist.Attributes(Tail);
        if Value('type') = 'PART' then
        begin
          Result.Hint := NewItem(Value('uri'), Part, 0);
          if Value('byterange-start') <> '' then
          begin
            var Offset := IntegerValue(Value('byterange-start'));
            Result.Hint.ByteRange := IntToStr(Offset) + '-';
            if Value('byterange-length') <> '' then
            begin
              var Count := IntegerValue(Value('byterange-length'));
              if (Count < 1) or (Count > 32 * 1024 * 1024) or (Offset > High(Int64) - Count) then
                raise EPlayerFormat.Create('Invalid preload byte range');
              Result.Hint.ByteRange := Result.Hint.ByteRange + IntToStr(Offset + Count - 1);
            end;
          end;
          Result.HasHint := True;
        end;
      end
      else if Tag = '#EXT-X-RENDITION-REPORT' then
      begin
        Fields := TAudioPlaylist.Attributes(Tail);
        var Report := System.Default(THLSReport);
        Report.URL := TAudioPlaylist.Resolve(URL, Value('uri'));
        Report.Sequence := Sequence;
        Report.Part := Part - 1;
        if Part = 0 then
          Report.Sequence := Max(Int64(0), Sequence - 1);
        if Value('last-msn') <> '' then
          Report.Sequence := IntegerValue(Value('last-msn'));
        if Value('last-part') <> '' then
          Report.Part := IntegerValue(Value('last-part'));
        Reports.Add(Report);
      end
      else if Tag = '#EXT-X-MEDIA' then
      begin
        Fields := TAudioPlaylist.Attributes(Tail);
        if (Value('type') = 'AUDIO') and (Value('uri') <> '') then
          if not Audio.ContainsKey(Value('group-id')) or (Value('default') = 'YES') then
            Audio.AddOrSetValue(Value('group-id'), TAudioPlaylist.Resolve(URL, Value('uri')));
      end;
      if Items.Count > MAX_PLAYLIST_ENTRIES then
        raise EPlayerFormat.Create('Too many HLS items');
      if (Variants.Count > 256) or (Reports.Count > 256) then
        raise EPlayerFormat.Create('Too many HLS renditions');
    end;
    Result.Items := Items.ToArray;
    Result.Variants := Variants.ToArray;
    for var i := 0 to High(Result.Variants) do
      Audio.TryGetValue(Result.Variants[i].AudioGroup, Result.Variants[i].AudioURL);
    Result.Reports := Reports.ToArray;
    Result.LastKey := Key;
    Result.LastMap := Map;
    if Result.PartTarget > 0 then
    begin
      if Result.PartTarget > Result.Target then
        raise EPlayerFormat.Create('HLS part target exceeds segment target');
      if Result.PartHoldBack = 0 then
        Result.PartHoldBack := Result.PartTarget * 3;
      if Result.PartHoldBack < Result.PartTarget * 2 then
        raise EPlayerFormat.Create('Invalid HLS part hold-back');
    end;
  finally
    Audio.Free;
    Reports.Free;
    Variants.Free;
    Items.Free;
  end;
end;

end.
