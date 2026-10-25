unit FMXAudio.HLS.Cenc;

// ISO BMFF audio protection metadata. Only identity-key audio decryption is done
// here; protected files are not exposed as clear to the ordinary MP4 adapter.
interface
uses
  System.SysUtils;
type
  THLSCenc = class
  public
    class function Clear(const Init, Fragment, Key: TBytes): TBytes; static;
  end;
implementation
uses
  System.Classes,
  System.Generics.Collections,
  FMXAudio.Types,
  FMXAudio.MP4,
  FMXAudio.HLS.Crypto;
type
  TBox = record
    Start, Data, Limit: Integer;
    Tag: string;
  end;
  TProtection = record
    ID: Cardinal;
    IVSize, Crypt, Skip: Integer;
    Encrypted: Boolean;
    IV, KID: TBytes;
  end;
  TBoxes = class
  public
    Bytes: TBytes;
    procedure Need(Offset, Count: Int64);
    function U8(var Offset: Integer): Byte;
    function U16(var Offset: Integer): Word;
    function U32(var Offset: Integer): Cardinal;
    function U64(var Offset: Integer): UInt64;
    function Take(var Offset: Integer; Count: Integer): TBytes;
    function Children(Start, Limit: Integer): TArray<TBox>;
    function Find(const Parent: TBox; const Tag: string): TBox;
    function Root(const Tag: string): TBox;
  end;

procedure TBoxes.Need(Offset, Count: Int64);
begin
  if (Offset < 0) or (Count < 0) or (Offset > Length(Bytes)) or (Count > Length(Bytes) - Offset) then
    raise EPlayerFormat.Create('Truncated Common Encryption metadata');
end;
function TBoxes.U8(var Offset: Integer): Byte;
begin
  Need(Offset, 1);
  Result := Bytes[Offset];
  Inc(Offset);
end;
function TBoxes.U16(var Offset: Integer): Word;
begin
  Result := U8(Offset) shl 8;
  Result := Result or U8(Offset);
end;
function TBoxes.U32(var Offset: Integer): Cardinal;
begin
  Result := Cardinal(U16(Offset)) shl 16;
  Result := Result or U16(Offset);
end;
function TBoxes.U64(var Offset: Integer): UInt64;
begin
  Result := UInt64(U32(Offset)) shl 32;
  Result := Result or U32(Offset);
end;
function TBoxes.Take(var Offset: Integer; Count: Integer): TBytes;
begin
  Need(Offset, Count);
  Result := Copy(Bytes, Offset, Count);
  Inc(Offset, Count);
end;
function TBoxes.Children(Start, Limit: Integer): TArray<TBox>;
var
  Box: TBox;
  Offset: Integer;
  Size: UInt64;
begin
  Need(Start, Limit - Start);
  Result := nil;
  Offset := Start;
  while Offset < Limit do
  begin
    Box.Start := Offset;
    Need(Offset, 8);
    Size := U32(Offset);
    Box.Tag := TEncoding.ASCII.GetString(Take(Offset, 4));
    if Size = 1 then
      Size := U64(Offset)
    else if Size = 0 then
      Size := Limit - Box.Start;
    if (Size < UInt64(Offset - Box.Start)) or (Size > UInt64(Limit - Box.Start)) then
      raise EPlayerFormat.Create('Invalid encrypted MP4 box');
    Box.Data := Offset;
    Box.Limit := Box.Start + Integer(Size);
    Result := Result + [Box];
    if Length(Result) > 100000 then
      raise EPlayerFormat.Create('Too many encrypted MP4 boxes');
    Offset := Box.Limit;
  end;
end;
function TBoxes.Find(const Parent: TBox; const Tag: string): TBox;
begin
  for var Box in Children(Parent.Data, Parent.Limit) do
    if Box.Tag = Tag then
      Exit(Box);
  Result := Default(TBox);
end;
function TBoxes.Root(const Tag: string): TBox;
begin
  for var Box in Children(0, Length(Bytes)) do
    if Box.Tag = Tag then
      Exit(Box);
  Result := Default(TBox);
end;

class function THLSCenc.Clear(const Init, Fragment, Key: TBytes): TBytes;
var
  Boxes: TBoxes;
  Protection: TDictionary<Cardinal, TProtection>;
  Cursors: TDictionary<Cardinal, Integer>;
  Cipher: TAES128;
  Reader: TMP4Reader;
  Stream: TBytesStream;
  Track: TMP4Track;
  Config, SampleConfig: TProtection;
  Aux, Sizes, IV: TBytes;
  Entries: TArray<TProtection>;
  Groups: TArray<Integer>;
  Offset, Index, Count, First, AuxOffset, AuxLimit, Flags, Size, SubCount: Integer;
  ClearSize, ProtectedSize, Version: Integer;
  TrackID: Cardinal;

  function ReadProtection(var Cursor: Integer; IsTenc: Boolean): TProtection;
  var
    Pattern, Version, VectorSize: Integer;
  begin
    Result := Default(TProtection);
    Version := 1;
    if IsTenc then
    begin
      Version := Boxes.U8(Cursor);
      Boxes.Take(Cursor, 3);
    end;
    Boxes.U8(Cursor); // reserved
    Pattern := Boxes.U8(Cursor);
    if Version > 0 then
    begin
      Result.Crypt := Pattern shr 4;
      Result.Skip := Pattern and 15;
    end;
    Result.Encrypted := Boxes.U8(Cursor) <> 0;
    Result.IVSize := Boxes.U8(Cursor);
    if not (Result.IVSize in [0, 8, 16]) then
      raise EPlayerFormat.Create('Invalid CENC IV size');
    Result.KID := Boxes.Take(Cursor, 16);
    if Result.Encrypted and (Result.IVSize = 0) then
    begin
      VectorSize := Boxes.U8(Cursor);
      if not (VectorSize in [8, 16]) then
        raise EPlayerFormat.Create('Invalid constant IV');
      Result.IV := Boxes.Take(Cursor, VectorSize);
      SetLength(Result.IV, 16);
    end;
  end;

  procedure DecryptSample(
      const Sample: TMP4Sample;
      const P: TProtection;
      const Vector: TBytes;
      const Regions: TArray<Integer>
  );
  var
    Cursor, ClearCount, EncryptedCount: Integer;
    Plain: TBytes;
  begin
    if not P.Encrypted then
      Exit;
    if Length(Vector) <> 16 then
      raise EPlayerFormat.Create('Encrypted sample has no IV');
    Boxes.Need(Sample.Offset, Sample.Size);
    Cursor := Sample.Offset;
    if Length(Regions) = 0 then
    begin
      Plain := Cipher.CBC(Copy(Boxes.Bytes, Cursor, Sample.Size), Vector, False, P.Crypt, P.Skip);
      if Length(Plain) > 0 then
        Move(Plain[0], Boxes.Bytes[Cursor], Length(Plain));
      Exit;
    end;
    for var i := 0 to Length(Regions) div 2 - 1 do
    begin
      ClearCount := Regions[i * 2];
      EncryptedCount := Regions[i * 2 + 1];
      if (ClearCount < 0)
          or (EncryptedCount < 0)
          or (Int64(ClearCount) + EncryptedCount > Sample.Offset + Sample.Size - Cursor) then
        raise EPlayerFormat.Create('CENC subsample exceeds audio sample');
      Inc(Cursor, ClearCount);
      // cbcs restarts the chain and the pattern at every protected subsample.
      Plain := Cipher.CBC(Copy(Boxes.Bytes, Cursor, EncryptedCount), Vector, False, P.Crypt, P.Skip);
      if Length(Plain) > 0 then
        Move(Plain[0], Boxes.Bytes[Cursor], Length(Plain));
      Inc(Cursor, EncryptedCount);
    end;
    if Cursor <> Sample.Offset + Sample.Size then
      raise EPlayerFormat.Create('CENC subsamples do not cover sample');
  end;

begin
  Boxes := TBoxes.Create;
  Protection := TDictionary<Cardinal, TProtection>.Create;
  Cursors := TDictionary<Cardinal, Integer>.Create;
  Cipher := nil;
  Reader := nil;
  Stream := nil;
  try
    Boxes.Bytes := Init + Fragment;
    var Movie := Boxes.Root('moov');
    if Movie.Tag = '' then
      raise EPlayerFormat.Create('Encrypted fMP4 has no initialization movie');
    for var Trak in Boxes.Children(Movie.Data, Movie.Limit) do
      if Trak.Tag = 'trak' then
      begin
        var Header := Boxes.Find(Trak, 'tkhd');
        Offset := Header.Data;
        Version := Boxes.U8(Offset);
        Offset := Header.Data + 12;
        if Version = 1 then
          Offset := Header.Data + 20;
        TrackID := Boxes.U32(Offset);
        var Table := Boxes.Find(Boxes.Find(Boxes.Find(Trak, 'mdia'), 'minf'), 'stbl');
        var Description := Boxes.Find(Table, 'stsd');
        for var Entry in Boxes.Children(Description.Data + 8, Description.Limit) do
          if Entry.Tag = 'enca' then
          begin
            var Children := Entry;
            Children.Data := Entry.Data + 28;
            Offset := Entry.Data + 8;
            if Boxes.U16(Offset) = 1 then
              Inc(Children.Data, 16);
            var Sinf := Boxes.Find(Children, 'sinf');
            var Format := Boxes.Find(Sinf, 'frma');
            Offset := Format.Data;
            if TEncoding.ASCII.GetString(Boxes.Take(Offset, 4)) <> 'mp4a' then
              raise EPlayerUnsupported.Create('SAMPLE-AES fMP4 requires AAC');
            var Scheme := Boxes.Find(Sinf, 'schm');
            Offset := Scheme.Data + 4;
            if TEncoding.ASCII.GetString(Boxes.Take(Offset, 4)) <> 'cbcs' then
              raise EPlayerUnsupported.Create('SAMPLE-AES fMP4 requires cbcs');
            var Tenc := Boxes.Find(Boxes.Find(Sinf, 'schi'), 'tenc');
            Offset := Tenc.Data;
            Config := ReadProtection(Offset, True);
            if Offset > Tenc.Limit then
              raise EPlayerFormat.Create('Truncated tenc');
            Config.ID := TrackID;
            Protection.AddOrSetValue(TrackID, Config);
            Move(PAnsiChar(AnsiString('mp4a'))^, Boxes.Bytes[Entry.Start + 4], 4);
          end;
      end;
    if Protection.Count = 0 then
      raise EPlayerFormat.Create('SAMPLE-AES MP4 has no protected audio');
    Stream := TBytesStream.Create(Boxes.Bytes);
    Reader := TMP4Reader.Create(Stream);
    Cipher := TAES128.Create(Key);
    for var Moof in Boxes.Children(Length(Init), Length(Boxes.Bytes)) do
      if Moof.Tag = 'moof' then
        for var Traf in Boxes.Children(Moof.Data, Moof.Limit) do
          if Traf.Tag = 'traf' then
          begin
            var Header := Boxes.Find(Traf, 'tfhd');
            Offset := Header.Data + 4;
            TrackID := Boxes.U32(Offset);
            if not Protection.TryGetValue(TrackID, Config) then
              Continue;
            Track := nil;
            for var i := 0 to Reader.TrackCount - 1 do
              if Reader.Tracks[i].Info.ID = TrackID then
              begin
                Track := Reader.Tracks[i];
                Break;
              end;
            if Track = nil then
              raise EPlayerFormat.Create('Protected track is not indexed');
            First := 0;
            Cursors.TryGetValue(TrackID, First);
            Count := 0;
            for var Run in Boxes.Children(Traf.Data, Traf.Limit) do
              if Run.Tag = 'trun' then
              begin
                Offset := Run.Data + 4;
                Inc(Count, Boxes.U32(Offset));
              end;
            if (Count < 0) or (Count > Length(Track.Samples) - First) then
              raise EPlayerFormat.Create('Invalid encrypted sample count');
            SetLength(Groups, Count);
            if Count > 0 then
              FillChar(Groups[0], Count * SizeOf(Integer), 0);
            Entries := nil;
            // Fragment-local seig supports clear lead and per-fragment IV/pattern overrides.
            for var GroupBox in Boxes.Children(Traf.Data, Traf.Limit) do
              if GroupBox.Tag = 'sgpd' then
              begin
                Offset := GroupBox.Data;
                Version := Boxes.U8(Offset);
                Boxes.Take(Offset, 3);
                if TEncoding.ASCII.GetString(Boxes.Take(Offset, 4)) <> 'seig' then
                  Continue;
                var DefaultLength: Cardinal := 0;
                if Version >= 1 then
                  DefaultLength := Boxes.U32(Offset);
                if Version >= 2 then
                  Boxes.U32(Offset);
                var Number := Boxes.U32(Offset);
                if Number > 10000 then
                  raise EPlayerFormat.Create('Too many seig entries');
                for var i := 0 to Integer(Number) - 1 do
                begin
                  var EntryLength := DefaultLength;
                  if (Version >= 1) and (EntryLength = 0) then
                    EntryLength := Boxes.U32(Offset);
                  var EntryStart := Offset;
                  var Override := ReadProtection(Offset, False);
                  if not CompareMem(@Override.KID[0], @Config.KID[0], 16) and Override.Encrypted then
                    raise EPlayerUnsupported.Create('A seig KID change requires a separate identity key URI');
                  Entries := Entries + [Override];
                  if EntryLength > 0 then
                  begin
                    if (EntryLength > Cardinal(GroupBox.Limit - EntryStart))
                        or (Offset > EntryStart + Integer(EntryLength)) then
                      raise EPlayerFormat.Create('Invalid seig length');
                    Offset := EntryStart + Integer(EntryLength);
                  end;
                end;
              end;
            for var GroupBox in Boxes.Children(Traf.Data, Traf.Limit) do
              if GroupBox.Tag = 'sbgp' then
              begin
                Offset := GroupBox.Data;
                Version := Boxes.U8(Offset);
                Boxes.Take(Offset, 3);
                if TEncoding.ASCII.GetString(Boxes.Take(Offset, 4)) <> 'seig' then
                  Continue;
                if Version = 1 then
                  Boxes.U32(Offset);
                var Number := Boxes.U32(Offset);
                Index := 0;
                if Number > Cardinal(Count + 1) then
                  raise EPlayerFormat.Create('Too many seig runs');
                for var i := 0 to Integer(Number) - 1 do
                begin
                  var RunCount := Boxes.U32(Offset);
                  var GroupIndex := Boxes.U32(Offset);
                  if GroupIndex >= $10000 then
                    Dec(GroupIndex, $10000);
                  if (RunCount > Cardinal(Count - Index)) or (GroupIndex > Cardinal(Length(Entries))) then
                    raise EPlayerFormat.Create('Invalid seig group mapping');
                  for var j := 0 to Integer(RunCount) - 1 do
                  begin
                    Groups[Index] := GroupIndex;
                    Inc(Index);
                  end;
                end;
              end;
            var Senc := Boxes.Find(Traf, 'senc');
            Aux := nil;
            Sizes := nil;
            Flags := 0;
            if Senc.Tag <> '' then
            begin
              Offset := Senc.Data;
              Flags := Boxes.U32(Offset);
              if Flags and 1 <> 0 then
                raise EPlayerUnsupported.Create('Legacy senc algorithm override');
              if Boxes.U32(Offset) <> Cardinal(Count) then
                raise EPlayerFormat.Create('senc count does not match trun');
              AuxOffset := Offset;
              AuxLimit := Senc.Limit;
            end
            else
            begin
              var Saiz := Boxes.Find(Traf, 'saiz');
              var Saio := Boxes.Find(Traf, 'saio');
              AuxOffset := 0;
              AuxLimit := 0;
              if (Saiz.Tag <> '') and (Saio.Tag <> '') then
              begin
                Offset := Saiz.Data;
                Flags := Boxes.U32(Offset);
                if Flags and 1 <> 0 then
                  Boxes.Take(Offset, 8);
                Size := Boxes.U8(Offset);
                if Boxes.U32(Offset) <> Cardinal(Count) then
                  raise EPlayerFormat.Create('saiz sample count mismatch');
                SetLength(Sizes, Count);
                for var i := 0 to Count - 1 do
                  if Size = 0 then
                    Sizes[i] := Boxes.U8(Offset)
                  else
                    Sizes[i] := Size;
                Offset := Saio.Data;
                Flags := Boxes.U32(Offset);
                if Flags and 1 <> 0 then
                  Boxes.Take(Offset, 8);
                if Boxes.U32(Offset) <> 1 then
                  raise EPlayerUnsupported.Create('CENC auxiliary offsets must use one run');
                var Relative: UInt64;
                if Flags shr 24 = 0 then
                  Relative := Boxes.U32(Offset)
                else
                  Relative := Boxes.U64(Offset);
                if Relative > UInt64(Length(Boxes.Bytes) - Moof.Start) then
                  raise EPlayerFormat.Create('saio offset exceeds resource');
                AuxOffset := Moof.Start + Integer(Relative);
                AuxLimit := Length(Boxes.Bytes);
              end;
            end;
            for Index := 0 to Count - 1 do
            begin
              SampleConfig := Config;
              if Groups[Index] > 0 then
                SampleConfig := Entries[Groups[Index] - 1];
              IV := SampleConfig.IV;
              var Regions: TArray<Integer> := nil;
              Offset := AuxOffset;
              var SampleLimit := AuxLimit;
              if Length(Sizes) > 0 then
                SampleLimit := Offset + Sizes[Index];
              if SampleConfig.IVSize > 0 then
              begin
                if AuxLimit = 0 then
                  raise EPlayerFormat.Create('Protected sample has no auxiliary IV');
                IV := Boxes.Take(Offset, SampleConfig.IVSize);
                SetLength(IV, 16);
              end;
              if ((Senc.Tag <> '') and (Flags and 2 <> 0)) or ((Length(Sizes) > 0) and (Offset < SampleLimit)) then
              begin
                SubCount := Boxes.U16(Offset);
                for var i := 0 to SubCount - 1 do
                begin
                  ClearSize := Boxes.U16(Offset);
                  var ProtectedValue := Boxes.U32(Offset);
                  if ProtectedValue > Cardinal(High(Integer)) then
                    raise EPlayerFormat.Create('CENC protected size overflow');
                  ProtectedSize := ProtectedValue;
                  Regions := Regions + [ClearSize, ProtectedSize];
                end;
              end;
              if Offset > SampleLimit then
                raise EPlayerFormat.Create('CENC auxiliary data exceeds box');
              if (Length(Sizes) > 0) and (Offset <> SampleLimit) then
                raise EPlayerFormat.Create('CENC auxiliary size mismatch');
              AuxOffset := Offset;
              DecryptSample(Track.Samples[First + Index], SampleConfig, IV, Regions);
            end;
            Cursors.AddOrSetValue(TrackID, First + Count);
          end;
    Result := Boxes.Bytes;
  finally
    Cipher.Free;
    Reader.Free;
    Stream.Free;
    Cursors.Free;
    Protection.Free;
    Boxes.Free;
  end;
end;
end.
