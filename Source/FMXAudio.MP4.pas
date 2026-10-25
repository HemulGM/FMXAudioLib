unit FMXAudio.MP4;

// ISO BMFF sample-table reader. FFmpeg n7.1 mov.c is the behavioral reference.
// No FFmpeg binary or platform media service is used.

interface

uses
  System.SysUtils, System.Classes, System.Generics.Collections, FMXAudio.Types;

type
  TMP4Sample = record
    Offset: Int64;
    Size: Cardinal;
    DTS, PTS, Duration: Int64;
    SourceDTS, SourcePTS, SourceDuration: Int64;
    HasEdit, BeginsEdit: Boolean;
    EditStart, EditEnd, MediaTime: Int64;
    KeyFrame: Boolean;
  end;

  TMP4Track = class
  public
    Info: TTrackInfo;
    DurationValue, StartValue: Int64;
    TrailingEmptyStart: Int64;
    DurationScale, StartScale: Cardinal;
    Samples: TArray<TMP4Sample>;
    DefaultDescription, DefaultDuration, DefaultSize, DefaultFlags: Cardinal;
    Cursor: Integer;
  end;

  TMP4Reader = class
  private
    type
      TBox = record
        Tag: string;
        Start, DataStart, Limit: Int64;
      end;

      TTimeEntry = record
        Count: Cardinal;
        Value: Int64;
      end;

      TChunkEntry = record
        First, Count, Description: Cardinal;
      end;
  private
    FStream: TStream;
    FOwnsStream: Boolean;
    FTracks: TObjectList<TMP4Track>;
    FTrackBoxes: TArray<TBox>;
    FMovieScale: Cardinal;
    FLimit: Int64;
    function U8: Byte;
    function U16: Word;
    function U32: Cardinal;
    function U64: UInt64;
    function Bytes(Count: Cardinal): TBytes;
    function Tag: string;
    procedure Skip(Count: Int64);
    function NextBox(ParentLimit: Int64; out Box: TBox): Boolean;
    function Children(const Parent: TBox): TArray<TBox>;
    function Find(const Parent: TBox; const Name: string; out Box: TBox): Boolean;
    procedure Parse;
    procedure ParseTrack(const Box: TBox);
    procedure ParseDescription(const Box: TBox; Track: TMP4Track);
    function ReadTimes(const Box: TBox; SignedValues: Boolean): TArray<TTimeEntry>;
    procedure BuildSamples(const Table: TBox; Track: TMP4Track);
    procedure ParseFragments(const Boxes: TArray<TBox>; const Movie: TBox);
    procedure ParseEdit(const TrackBox: TBox; Track: TMP4Track);
    function GetTrackCount: Integer;
    function GetTrack(Index: Integer): TMP4Track;
    function GetDuration: Int64;
  public
    constructor Create(const FileName: string); overload;
    constructor Create(Stream: TStream; OwnsStream: Boolean = False); overload;
    destructor Destroy; override;
    function ReadPacket(out Packet: TMediaPacket): Boolean;
    function ReadSample(TrackIndex, SampleIndex: Integer): TMediaPacket;
    procedure Rewind;
    // Return the chosen video keyframe's time. All tracks start at/before it.
    function Seek(Time: Int64): Int64;
    property TrackCount: Integer read GetTrackCount;
    property Tracks[Index: Integer]: TMP4Track read GetTrack;
    property Duration: Int64 read GetDuration;
  end;

implementation

uses
  System.Math, FMXAudio.Opus.Packet;

const
  MAX_SAMPLES = 10000000;
  MAX_PACKET_SIZE = 64 * 1024 * 1024;

type
  // Metadata contains millions of tiny reads; keep logical seeks in memory.
  // Packet reads larger than the cache go directly to the underlying file.
  TPlayerReadStream = class(TStream)
  private
    FFile: TFileStream;
    FPosition, FLength, FStart: Int64;
    FCount: Integer;
    FBuffer: array[0..65535] of Byte;
  protected
    function GetSize: Int64; override;
  public
    constructor Create(const FileName: string);
    destructor Destroy; override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Write(const Buffer; Count: Longint): Longint; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
  end;

constructor TPlayerReadStream.Create(const FileName: string);
begin
  inherited Create;
  FFile := TFileStream.Create(FileName, FmOpenRead or FmShareDenyWrite);
  FLength := FFile.Size
end;

destructor TPlayerReadStream.Destroy;
begin
  FFile.Free;
  inherited
end;

function TPlayerReadStream.GetSize: Int64;
begin
  Result := FLength
end;

function TPlayerReadStream.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
var
  Base: Int64;
begin
  case Origin of
    SoBeginning:
      Base := 0;
    SoCurrent:
      Base := FPosition;
    SoEnd:
      Base := FLength
  else
    Base := 0
  end;
  if (Offset > 0) and (Base > High(Int64) - Offset) then
    raise EPlayerFormat.Create('Stream seek overflow');
  if (Offset < 0) and (Offset < -Base) then
    raise EPlayerFormat.Create('Negative stream seek');
  FPosition := Base + Offset;
  Result := FPosition;
end;

function TPlayerReadStream.Write(const Buffer; Count: Longint): Longint;
begin
  raise EPlayerError.Create('Read-only media stream')
end;

function TPlayerReadStream.Read(var Buffer; Count: Longint): Longint;
var
  N, Available: Integer;
  Dest: PByte;
begin
  Result := 0;
  if Count <= 0 then
    Exit;
  Dest := @Buffer;
  while (Count > 0) and (FPosition < FLength) do
  begin
    if (FCount > 0) and (FPosition >= FStart) and (FPosition < FStart + FCount) then
    begin
      Available := FCount - Integer(FPosition - FStart);
      N := Min(Count, Available);
      Move(FBuffer[Integer(FPosition - FStart)], Dest^, N);
    end
    else
    begin
      FFile.Position := FPosition;
      if Count >= SizeOf(FBuffer) then
      begin
        N := FFile.Read(Dest^, Count);
        FCount := 0;
        if N = 0 then
          Break;
      end
      else
      begin
        FStart := FPosition;
        FCount := FFile.Read(FBuffer, SizeOf(FBuffer));
        if FCount = 0 then
          Break;
        Continue;
      end;
    end;
    Inc(FPosition, N);
    Inc(Result, N);
    Inc(Dest, N);
    Dec(Count, N);
  end;
end;

constructor TMP4Reader.Create(const FileName: string);
begin
  Create(TPlayerReadStream.Create(FileName), True);
end;

constructor TMP4Reader.Create(Stream: TStream; OwnsStream: Boolean);
begin
  inherited Create;
  if Stream = nil then
    raise EArgumentNilException.Create('MP4 stream is nil');
  FStream := Stream;
  FOwnsStream := OwnsStream;
  FTracks := TObjectList<TMP4Track>.Create(True);
  FLimit := FStream.Size;
  Parse;
end;

destructor TMP4Reader.Destroy;
begin
  FTracks.Free;
  if FOwnsStream then
    FStream.Free;
  inherited;
end;

function TMP4Reader.U8: Byte;
begin
  if FStream.Position >= FLimit then
    raise EPlayerFormat.Create('Truncated MP4 box');
  FStream.ReadBuffer(Result, 1);
end;

function TMP4Reader.U16: Word;
var
  A: Byte;
begin
  A := U8;
  Result := (Word(A) shl 8) or U8;
end;

function TMP4Reader.U32: Cardinal;
var
  A: Word;
begin
  A := U16;
  Result := (Cardinal(A) shl 16) or U16;
end;

function TMP4Reader.U64: UInt64;
var
  A: Cardinal;
begin
  A := U32;
  Result := (UInt64(A) shl 32) or U32;
end;

function TMP4Reader.Bytes(Count: Cardinal): TBytes;
begin
  if (Count > MAX_PACKET_SIZE) or (Int64(Count) > FLimit - FStream.Position) then
    raise EPlayerFormat.Create('Invalid MP4 data length');
  SetLength(Result, Count);
  if Count <> 0 then
    FStream.ReadBuffer(Result[0], Count);
end;

function TMP4Reader.Tag: string;
var
  i: Integer;
begin
  Result := '';
  for i := 1 to 4 do
    Result := Result + Char(U8);
end;

procedure TMP4Reader.Skip(Count: Int64);
begin
  if (Count < 0) or (Count > FLimit - FStream.Position) then
    raise EPlayerFormat.Create('Invalid MP4 box field');
  FStream.Position := FStream.Position + Count;
end;

function TMP4Reader.NextBox(ParentLimit: Int64; out Box: TBox): Boolean;
var
  Start, Header: Int64;
  Size: UInt64;
begin
  Result := FStream.Position < ParentLimit;
  if not Result then
    Exit;
  FLimit := ParentLimit;
  Start := FStream.Position;
  Size := U32;
  Box.Tag := Tag;
  Header := 8;
  if Size = 1 then
  begin
    Size := U64;
    Header := 16;
  end
  else if Size = 0 then
    Size := ParentLimit - Start;
  if (Size < UInt64(Header)) or (Size > UInt64(ParentLimit - Start)) then
    raise EPlayerFormat.Create('Invalid MP4 box size: ' + Box.Tag);
  Box.Start := Start;
  Box.DataStart := FStream.Position;
  Box.Limit := Start + Int64(Size);
end;

function TMP4Reader.Children(const Parent: TBox): TArray<TBox>;
var
  Box: TBox;
  List: TList<TBox>;
begin
  List := TList<TBox>.Create;
  try
    FStream.Position := Parent.DataStart;
    while NextBox(Parent.Limit, Box) do
    begin
      List.Add(Box);
      if List.Count > 100000 then
        raise EPlayerFormat.Create('Too many MP4 boxes');
      FStream.Position := Box.Limit;
    end;
    Result := List.ToArray;
  finally
    List.Free;
  end;
end;

function TMP4Reader.Find(const Parent: TBox; const Name: string; out Box: TBox): Boolean;
var
  b: TBox;
begin
  for b in Children(Parent) do
    if b.Tag = Name then
    begin
      Box := b;
      FLimit := Box.Limit;
      FStream.Position := Box.DataStart;
      Exit(True);
    end;
  Result := False;
end;

procedure TMP4Reader.Parse;
var
  Root, Movie, Box: TBox;
  Boxes: TArray<TBox>;
  Found: Boolean;
  Version: Byte;
begin
  Root.DataStart := 0;
  Root.Limit := FStream.Size;
  Boxes := Children(Root);
  Found := False;
  for Box in Boxes do
  begin
    if Box.Tag = 'moov' then
    begin
      if Found then
        raise EPlayerFormat.Create('Duplicate moov box');
      Movie := Box;
      Found := True;
    end;
  end;
  if not Found then
    raise EPlayerFormat.Create('MP4 has no moov box');
  if not Find(Movie, 'mvhd', Box) then
    raise EPlayerFormat.Create('MP4 has no mvhd box');
  Version := U8;
  Skip(3);
  if Version = 0 then
    Skip(8)
  else if Version = 1 then
    Skip(16)
  else
    raise EPlayerFormat.Create('Invalid mvhd version');
  FMovieScale := U32;
  if FMovieScale = 0 then
    raise EPlayerFormat.Create('Invalid movie timescale');
  for Box in Children(Movie) do
    if Box.Tag = 'trak' then
    begin
      if FTracks.Count >= 32 then
        raise EPlayerFormat.Create('Too many tracks');
      ParseTrack(Box);
    end;
  if FTracks.Count = 0 then
    raise EPlayerUnsupported.Create('MP4 has no supported audio/video tracks');
  ParseFragments(Boxes, Movie);
  for var i := 0 to FTracks.Count - 1 do
    ParseEdit(FTrackBoxes[i], FTracks[i]);
end;

procedure TMP4Reader.ParseTrack(const Box: TBox);
var
  Track: TMP4Track;
  Header, Media, Info, Table: TBox;
  V: Byte;
  Duration: UInt64;
begin
  Track := TMP4Track.Create;
  Track.TrailingEmptyStart := -1;
  try
    if not Find(Box, 'tkhd', Header) then
      raise EPlayerFormat.Create('Track has no tkhd');
    V := U8;
    Skip(3);
    if V = 0 then
      Skip(8)
    else if V = 1 then
      Skip(16)
    else
      raise EPlayerFormat.Create('Invalid tkhd version');
    Track.Info.ID := U32;
    if not Find(Box, 'mdia', Media) then
      raise EPlayerFormat.Create('Track has no mdia');
    if not Find(Media, 'mdhd', Header) then
      raise EPlayerFormat.Create('Track has no mdhd');
    V := U8;
    Skip(3);
    if V = 0 then
      Skip(8)
    else if V = 1 then
      Skip(16)
    else
      raise EPlayerFormat.Create('Invalid mdhd version');
    Track.Info.TimeScale := U32;
    if V = 0 then
      Duration := U32
    else
      Duration := U64;
    if Duration > UInt64(High(Int64)) then
      raise EPlayerFormat.Create('Track duration overflow');
    Track.DurationValue := Int64(Duration);
    Track.DurationScale := Track.Info.TimeScale;
    Track.StartScale := Track.Info.TimeScale;
    Track.Info.Duration := RescaleTime(Int64(Duration), Track.Info.TimeScale, PLAYER_TIME_BASE);
    if not Find(Media, 'hdlr', Header) then
      raise EPlayerFormat.Create('Track has no hdlr');
    Skip(8);
    Track.Info.Codec := Tag;
    if Track.Info.Codec = 'vide' then
      Track.Info.Kind := TTrackKind.Video
    else if Track.Info.Codec = 'soun' then
      Track.Info.Kind := TTrackKind.Audio
    else
      Exit;
    if not Find(Media, 'minf', Info) or not Find(Info, 'stbl', Table) then
      raise EPlayerFormat.Create('Track has no sample table');
    if not Find(Table, 'stsd', Header) then
      raise EPlayerFormat.Create('Track has no stsd');
    ParseDescription(Header, Track);
    BuildSamples(Table, Track);
    FTrackBoxes := FTrackBoxes + [Box];
    FTracks.Add(Track);
    Track := nil;
  finally
    Track.Free;
  end;
end;

procedure TMP4Reader.ParseDescription(const Box: TBox; Track: TMP4Track);
var
  Entry, Child, Extension: TBox;
  N: Cardinal;
  V: Word;
  Config: TBytes;
  OpusConfig: TOpusConfig;

  procedure ReadESDS;
  var
    p, Limit, Len: Integer;
    T: Byte;

    procedure Descriptor;
    var
      i: Integer;
    begin
      if p >= Length(Config) then
        raise EPlayerFormat.Create('Truncated esds');
      T := Config[p];
      Inc(p);
      Len := 0;
      for i := 0 to 3 do
      begin
        if p >= Length(Config) then
          raise EPlayerFormat.Create('Truncated esds length');
        Len := (Len shl 7) or (Config[p] and 127);
        Inc(p);
        if Config[p - 1] and 128 = 0 then
          Break;
        if i = 3 then
          raise EPlayerFormat.Create('Invalid esds length');
      end;
      if Len > Length(Config) - p then
        raise EPlayerFormat.Create('Invalid esds descriptor');
    end;

  begin
    p := 4;
    Descriptor;
    if T <> 3 then
      raise EPlayerFormat.Create('Expected ES descriptor');
    Limit := p + Len;
    if Len < 3 then
      raise EPlayerFormat.Create('Invalid ES descriptor');
    Inc(p, 2);
    V := Config[p];
    Inc(p);
    if V and $80 <> 0 then
      Inc(p, 2);
    if V and $40 <> 0 then
    begin
      if p >= Limit then
        raise EPlayerFormat.Create('Truncated ES URL');
      Inc(p, 1 + Config[p]);
    end;
    if V and $20 <> 0 then
      Inc(p, 2);
    if p >= Limit then
      raise EPlayerFormat.Create('Truncated ES descriptor');
    Descriptor;
    if (T <> 4) or (Len < 13) then
      raise EPlayerFormat.Create('Expected DecoderConfig descriptor');
    if Config[p] <> $40 then
      raise EPlayerUnsupported.Create('Only MPEG-4 AAC audio is supported');
    Limit := p + Len;
    Inc(p, 13);
    while p < Limit do
    begin
      Descriptor;
      if p + Len > Limit then
        raise EPlayerFormat.Create('Invalid DecoderConfig descriptor');
      if T = 5 then
      begin
        Track.Info.CodecConfig := Copy(Config, p, Len);
        Exit;
      end;
      Inc(p, Len);
    end;
    raise EPlayerFormat.Create('AAC track has no AudioSpecificConfig');
  end;

begin
  FLimit := Box.Limit;
  FStream.Position := Box.DataStart;
  Skip(4);
  N := U32;
  if N <> 1 then
    raise EPlayerUnsupported.Create('Multiple MP4 sample descriptions are not supported');
  if not NextBox(Box.Limit, Entry) then
    raise EPlayerFormat.Create('Missing sample description');
  FLimit := Entry.Limit;
  Track.Info.Codec := Entry.Tag;
  Skip(8); // reserved + data_reference_index
  if Track.Info.Kind = TTrackKind.Video then
  begin
    // Video samples are indexed but never decoded by this audio library.
    Exit;
  end
  else
  begin
    if (Entry.Tag <> 'mp4a') and (Entry.Tag <> 'Opus') then
      Exit; // Keep other tracks indexed; the audio adapter selects a supported one.
    V := U16;
    Skip(6);
    Track.Info.Channels := U16;
    Skip(6);
    Track.Info.SampleRate := U32 shr 16;
    if V = 1 then
      Skip(16)
    else if V <> 0 then
      raise EPlayerUnsupported.Create('Unsupported audio sample-entry version');
    Entry.DataStart := FStream.Position;
    if Entry.Tag = 'Opus' then
    begin
      if not Find(Entry, 'dOps', Child) then
        raise EPlayerFormat.Create('Opus track has no dOps');
      Track.Info.CodecConfig := Bytes(Child.Limit - Child.DataStart);
      OpusConfig := ParseOpusConfig(Track.Info.CodecConfig);
      Track.Info.Channels := OpusConfig.Channels;
      Track.Info.SampleRate := 48000; // Opus timestamps/output use the 48 kHz clock.
      Exit;
    end;
    if not Find(Entry, 'esds', Child) then
    begin
      if not Find(Entry, 'wave', Extension) or not Find(Extension, 'esds', Child) then
        raise EPlayerFormat.Create('AAC track has no esds');
    end;
    Config := Bytes(Child.Limit - Child.DataStart);
    ReadESDS;
  end;
end;

function TMP4Reader.ReadTimes(const Box: TBox; SignedValues: Boolean): TArray<TTimeEntry>;
var
  Count, Value: Cardinal;
  i: Integer;
  V: Byte;
begin
  FLimit := Box.Limit;
  FStream.Position := Box.DataStart;
  V := U8;
  Skip(3);
  if (V > 1) or ((not SignedValues) and (V <> 0)) then
    raise EPlayerFormat.Create('Invalid sample-time table version');
  Count := U32;
  if (Count > MAX_SAMPLES) or (Int64(Count) * 8 > FLimit - FStream.Position) then
    raise EPlayerFormat.Create('Invalid sample-time table');
  SetLength(Result, Count);
  for i := 0 to High(Result) do
  begin
    Result[i].Count := U32;
    Value := U32;
    if SignedValues and (V = 1) then
      Result[i].Value := Integer(Value)
    else
      Result[i].Value := Value;
  end;
end;

procedure TMP4Reader.BuildSamples(const Table: TBox; Track: TMP4Track);
var
  Box: TBox;
  Sizes: TArray<Cardinal>;
  Offsets: TArray<Int64>;
  Chunks: TArray<TChunkEntry>;
  Times: TArray<TTimeEntry>;
  Count, FixedSize, K: Cardinal;
  i, j, S, c, e, FieldSize: Integer;
  Position, Time: Int64;
  Offset64: UInt64;
begin
  if Find(Table, 'stsz', Box) then
  begin
    Skip(4);
    FixedSize := U32;
    Count := U32;
    if Count > MAX_SAMPLES then
      raise EPlayerFormat.Create('Too many MP4 samples');
    SetLength(Sizes, Count);
    for i := 0 to High(Sizes) do
      if FixedSize = 0 then
        Sizes[i] := U32
      else
        Sizes[i] := FixedSize;
  end
  else if Find(Table, 'stz2', Box) then
  begin
    Skip(7);
    FieldSize := U8;
    Count := U32;
    if Count > MAX_SAMPLES then
      raise EPlayerFormat.Create('Too many MP4 samples');
    SetLength(Sizes, Count);
    K := 0;
    for i := 0 to High(Sizes) do
      case FieldSize of
        4:
          begin
            if not Odd(i) then
              K := U8;
            if Odd(i) then
              Sizes[i] := K and 15
            else
              Sizes[i] := K shr 4;
          end;
        8:
          Sizes[i] := U8;
        16:
          Sizes[i] := U16;
      else
        raise EPlayerFormat.Create('Invalid stz2 field size');
      end;
  end
  else
    raise EPlayerFormat.Create('Missing MP4 sample sizes');
  SetLength(Track.Samples, Length(Sizes));
  if Length(Sizes) = 0 then
    Exit;
  FieldSize := 4;
  if not Find(Table, 'stco', Box) then
  begin
    if not Find(Table, 'co64', Box) then
      raise EPlayerFormat.Create('Missing chunk offsets');
    FieldSize := 8;
  end;
  Skip(4);
  Count := U32;
  if (Count > MAX_SAMPLES) or (Int64(Count) * FieldSize > FLimit - FStream.Position) then
    raise EPlayerFormat.Create('Invalid chunk offset table');
  SetLength(Offsets, Count);
  for i := 0 to High(Offsets) do
  begin
    if FieldSize = 4 then
      Offset64 := U32
    else
      Offset64 := U64;
    if Offset64 > UInt64(FStream.Size) then
      raise EPlayerFormat.Create('Chunk outside MP4');
    Offsets[i] := Int64(Offset64);
  end;
  if not Find(Table, 'stsc', Box) then
    raise EPlayerFormat.Create('Missing stsc');
  Skip(4);
  Count := U32;
  if (Count = 0) or (Count > Cardinal(Length(Offsets))) or (Int64(Count) * 12 > FLimit - FStream.Position) then
    raise EPlayerFormat.Create('Invalid stsc table');
  SetLength(Chunks, Count);
  for i := 0 to High(Chunks) do
  begin
    Chunks[i].First := U32;
    Chunks[i].Count := U32;
    Chunks[i].Description := U32;
    if (Chunks[i].Count = 0) or (Chunks[i].Description <> 1) or (Chunks[i].First > Cardinal(Length(Offsets))) then
      raise EPlayerFormat.Create('Invalid stsc entry');
    if i = 0 then
    begin
      if Chunks[i].First <> 1 then
        raise EPlayerFormat.Create('stsc must start at chunk 1');
    end
    else if Chunks[i].First <= Chunks[i - 1].First then
      raise EPlayerFormat.Create('Unsorted stsc');
  end;
  S := 0;
  e := 0;
  for c := 0 to High(Offsets) do
  begin
    while (e < High(Chunks)) and (Chunks[e + 1].First <= Cardinal(c + 1)) do
      Inc(e);
    if Chunks[e].Count > Cardinal(Length(Sizes) - S) then
      raise EPlayerFormat.Create('stsc sample count mismatch');
    Position := Offsets[c];
    for j := 1 to Integer(Chunks[e].Count) do
    begin
      if (Sizes[S] > MAX_PACKET_SIZE) or (Int64(Sizes[S]) > FStream.Size - Position) then
        raise EPlayerFormat.Create('Sample outside MP4 or too large');
      Track.Samples[S].Offset := Position;
      Track.Samples[S].Size := Sizes[S];
      Track.Samples[S].KeyFrame := True;
      Inc(Position, Sizes[S]);
      Inc(S);
    end;
  end;
  if S <> Length(Sizes) then
    raise EPlayerFormat.Create('stsc sample count mismatch');
  if not Find(Table, 'stts', Box) then
    raise EPlayerFormat.Create('Missing stts');
  Times := ReadTimes(Box, False);
  S := 0;
  Time := 0;
  for i := 0 to High(Times) do
  begin
    if (Times[i].Count > Cardinal(Length(Sizes) - S)) or (Times[i].Value < 0) then
      raise EPlayerFormat.Create('Invalid stts entry');
    for j := 1 to Integer(Times[i].Count) do
    begin
      Track.Samples[S].DTS := RescaleTime(Time, Track.Info.TimeScale, PLAYER_TIME_BASE);
      Track.Samples[S].PTS := Track.Samples[S].DTS;
      Track.Samples[S].SourcePTS := Time;
      Track.Samples[S].SourceDTS := Time;
      Track.Samples[S].SourceDuration := Times[i].Value;
      Track.Samples[S].Duration :=
        RescaleTime(Time + Times[i].Value, Track.Info.TimeScale, PLAYER_TIME_BASE) - Track.Samples[S].DTS;
      Inc(Time, Times[i].Value);
      Inc(S);
    end;
  end;
  if S <> Length(Sizes) then
    raise EPlayerFormat.Create('stts sample count mismatch');
  if Find(Table, 'ctts', Box) then
  begin
    Times := ReadTimes(Box, True);
    S := 0;
    for i := 0 to High(Times) do
    begin
      if Times[i].Count > Cardinal(Length(Sizes) - S) then
        raise EPlayerFormat.Create('Invalid ctts entry');
      for j := 1 to Integer(Times[i].Count) do
      begin
        Track.Samples[S].PTS :=
          Track.Samples[S].DTS + RescaleTime(Times[i].Value, Track.Info.TimeScale, PLAYER_TIME_BASE);
        Inc(Track.Samples[S].SourcePTS, Times[i].Value);
        Inc(S);
      end;
    end;
    if S <> Length(Sizes) then
      raise EPlayerFormat.Create('ctts sample count mismatch');
  end;
  if Find(Table, 'stss', Box) then
  begin
    for i := 0 to High(Track.Samples) do
      Track.Samples[i].KeyFrame := False;
    Skip(4);
    Count := U32;
    K := 0;
    if Count > Cardinal(Length(Sizes)) then
      raise EPlayerFormat.Create('Invalid stss count');
    for i := 1 to Integer(Count) do
    begin
      FixedSize := U32;
      if (FixedSize <= K) or (FixedSize > Cardinal(Length(Sizes))) then
        raise EPlayerFormat.Create('Invalid stss entry');
      Track.Samples[FixedSize - 1].KeyFrame := True;
      K := FixedSize;
    end;
  end;
end;

procedure TMP4Reader.ParseFragments(const Boxes: TArray<TBox>; const Movie: TBox);
var
  MVEX, Box, Header: TBox;
  Track: TMP4Track;
  TrackID, Flags, Count, Description, Duration, Size, SampleFlags, FirstFlags, Version: Cardinal;
  Base, ImplicitBase, Position, Time, Offset, Composition, EndTime: Int64;
  Value: UInt64;
  Sample: TMP4Sample;

  function FindTrack(ID: Cardinal): TMP4Track;
  begin
    Result := nil;
    for var Item in FTracks do
      if Item.Info.ID = ID then
        Exit(Item);
  end;

  function AddTime(A, B: Int64): Int64;
  begin
    if ((B > 0) and (A > High(Int64) - B)) or ((B < 0) and (A < Low(Int64) - B)) then
      raise EPlayerFormat.Create('MP4 fragment time/offset overflow');
    Result := A + B;
  end;

begin
  if Find(Movie, 'mvex', MVEX) then
    for Box in Children(MVEX) do
      if Box.Tag = 'trex' then
      begin
        FLimit := Box.Limit;
        FStream.Position := Box.DataStart;
        if U32 <> 0 then
          raise EPlayerFormat.Create('Invalid trex version');
        Track := FindTrack(U32);
        if Track = nil then
          Continue;
        Track.DefaultDescription := U32;
        Track.DefaultDuration := U32;
        Track.DefaultSize := U32;
        Track.DefaultFlags := U32;
      end;
  for var Fragment in Boxes do
    if Fragment.Tag = 'moof' then
    begin
      ImplicitBase := Fragment.Start;
      for var Traf in Children(Fragment) do
        if Traf.Tag = 'traf' then
        begin
          if not Find(Traf, 'tfhd', Header) then
            raise EPlayerFormat.Create('MP4 fragment has no tfhd');
          Flags := U32;
          if Flags shr 24 <> 0 then
            raise EPlayerFormat.Create('Invalid tfhd version');
          TrackID := U32;
          Track := FindTrack(TrackID);
          if Track = nil then
            raise EPlayerUnsupported.Create('Fragment references unknown track');
          Base := ImplicitBase;
          if Flags and 131072 <> 0 then
            Base := Fragment.Start;
          if Flags and 1 <> 0 then
          begin
            Value := U64;
            if Value > UInt64(FStream.Size) then
              raise EPlayerFormat.Create('Fragment base outside MP4');
            Base := Value;
          end;
          Description := Track.DefaultDescription;
          if Description = 0 then
            Description := 1;
          Duration := Track.DefaultDuration;
          Size := Track.DefaultSize;
          SampleFlags := Track.DefaultFlags;
          if Flags and 2 <> 0 then
            Description := U32;
          if Flags and 8 <> 0 then
            Duration := U32;
          if Flags and 16 <> 0 then
            Size := U32;
          if Flags and 32 <> 0 then
            SampleFlags := U32;
          if Description <> 1 then
            raise EPlayerUnsupported.Create('Fragment changes sample description');
          Time := 0;
          if Length(Track.Samples) > 0 then
            Time :=
              AddTime(
              Track.Samples[High(Track.Samples)].SourceDTS,
              Track.Samples[High(Track.Samples)].SourceDuration
            );
          if Find(Traf, 'tfdt', Header) then
          begin
            Version := U32 shr 24;
            if Version = 0 then
              Value := U32
            else if Version = 1 then
              Value := U64
            else
              raise EPlayerFormat.Create('Invalid tfdt version');
            if Value > UInt64(High(Int64)) then
              raise EPlayerFormat.Create('MP4 decode time overflow');
            Time := Value;
          end;
          Position := Base;
          for var Run in Children(Traf) do
            if Run.Tag = 'trun' then
            begin
              FLimit := Run.Limit;
              FStream.Position := Run.DataStart;
              Flags := U32;
              Version := Flags shr 24;
              if Version > 1 then
                raise EPlayerFormat.Create('Invalid trun version');
              Count := U32;
              if Count > Cardinal(MAX_SAMPLES - Length(Track.Samples)) then
                raise EPlayerFormat.Create('Too many MP4 fragment samples');
              if Flags and 1 <> 0 then
              begin
                Offset := Integer(U32);
                Position := AddTime(Base, Offset);
              end;
              FirstFlags := SampleFlags;
              if Flags and 4 <> 0 then
                FirstFlags := U32;
              var FirstIndex := Length(Track.Samples);
              SetLength(Track.Samples, FirstIndex + Integer(Count));
              for var N := 0 to Integer(Count) - 1 do
              begin
                Sample := Default(TMP4Sample);
                Sample.Offset := Position;
                Sample.SourceDuration := Duration;
                Sample.Size := Size;
                var CurrentFlags := SampleFlags;
                if N = 0 then
                  CurrentFlags := FirstFlags;
                if Flags and 256 <> 0 then
                  Sample.SourceDuration := U32;
                if Flags and 512 <> 0 then
                  Sample.Size := U32;
                if Flags and 1024 <> 0 then
                  CurrentFlags := U32;
                Composition := 0;
                if Flags and 2048 <> 0 then
                begin
                  Value := U32;
                  if Version = 1 then
                    Composition := Integer(Value)
                  else
                    Composition := Value;
                end;
                if (Position < 0)
                  or (Position > FStream.Size)
                  or (Sample.Size > MAX_PACKET_SIZE)
                  or (Int64(Sample.Size) > FStream.Size - Position) then
                  raise EPlayerFormat.Create('MP4 fragment sample outside stream');
                Sample.SourcePTS := AddTime(Time, Composition);
                Sample.SourceDTS := Time;
                Sample.DTS := RescaleTime(Time, Track.Info.TimeScale, PLAYER_TIME_BASE);
                Sample.PTS := RescaleTime(Sample.SourcePTS, Track.Info.TimeScale, PLAYER_TIME_BASE);
                EndTime := AddTime(Time, Sample.SourceDuration);
                Sample.Duration := RescaleTime(EndTime, Track.Info.TimeScale, PLAYER_TIME_BASE) - Sample.DTS;
                Sample.KeyFrame := CurrentFlags and 65536 = 0;
                Track.Samples[FirstIndex + N] := Sample;
                Track.DurationValue := Max(Track.DurationValue, AddTime(Sample.SourcePTS, Sample.SourceDuration));
                Track.DurationScale := Track.Info.TimeScale;
                Inc(Position, Sample.Size);
                Time := EndTime;
              end;
            end;
          ImplicitBase := Position;
          Track.Info.Duration := RescaleTime(Track.DurationValue, Track.DurationScale, PLAYER_TIME_BASE);
        end;
    end;
end;

procedure TMP4Reader.ParseEdit(const TrackBox: TBox; Track: TMP4Track);
var
  Edit, Box: TBox;
  Version: Byte;
  Count: Cardinal;
  Segment: UInt64;
  MediaTime, Position, MediaEnd, SourceShift, Shift: Int64;
  BaseSamples: TArray<TMP4Sample>;
  Samples: TList<TMP4Sample>;
  Sample: TMP4Sample;
  ExactLast: Boolean;
  ExactEnd, Remaining: Int64;
begin
  if not Find(TrackBox, 'edts', Edit) or not Find(Edit, 'elst', Box) then
  begin
    if Track.Info.Codec = 'Opus' then
    begin
      SourceShift := RescaleTime(ParseOpusConfig(Track.Info.CodecConfig).PreSkip, 48000, Track.Info.TimeScale);
      Shift := RescaleTime(SourceShift, Track.Info.TimeScale, PLAYER_TIME_BASE);
      for var N := 0 to High(Track.Samples) do
      begin
        Dec(Track.Samples[N].SourcePTS, SourceShift);
        Dec(Track.Samples[N].PTS, Shift);
        Dec(Track.Samples[N].DTS, Shift);
      end;
      Track.DurationValue := Max(Int64(0), Track.DurationValue - SourceShift);
      Track.Info.Duration := RescaleTime(Track.DurationValue, Track.DurationScale, PLAYER_TIME_BASE);
    end;
    Exit;
  end;
  Version := U8;
  Skip(3);
  Count := U32;
  if Version > 1 then
    raise EPlayerFormat.Create('Invalid MP4 edit version');
  if Count > MAX_SAMPLES then
    raise EPlayerFormat.Create('Too many MP4 edits');
  if Count = 0 then
    Exit;
  BaseSamples := Track.Samples;
  Samples := TList<TMP4Sample>.Create;
  try
    Position := 0;
    ExactLast := False;
    ExactEnd := 0;
    for var e := 1 to Count do
    begin
      if Version = 1 then
      begin
        Segment := U64;
        MediaTime := Int64(U64)
      end
      else
      begin
        Segment := U32;
        MediaTime := Integer(U32)
      end;
      if (U16 <> 1) or (U16 <> 0) then
        raise EPlayerUnsupported.Create('Non-unit MP4 audio edit rate');
      if (Segment = 0) and (MediaTime >= 0) then
      begin
        Remaining := Max(Int64(0), Track.DurationValue - MediaTime);
        Segment := RescaleTime(Remaining, Track.Info.TimeScale, FMovieScale);
        if (UInt64(Remaining mod Track.Info.TimeScale) * FMovieScale) mod Track.Info.TimeScale <> 0 then
          Inc(Segment);
        if e = Count then
        begin
          ExactLast := True;
          ExactEnd := RescaleTime(Position, FMovieScale, Track.Info.TimeScale) + Remaining;
        end;
      end;
      if Segment > UInt64(High(Int64) - Position) then
        raise EPlayerFormat.Create('MP4 edit duration overflow');
      if MediaTime < -1 then
        raise EPlayerFormat.Create('Invalid MP4 edit media time');
      if (MediaTime >= 0) and (Segment <> 0) then
      begin
        Track.TrailingEmptyStart := -1;
        SourceShift := RescaleTime(Int64(Segment), FMovieScale, Track.Info.TimeScale);
        if (Segment mod FMovieScale) * Track.Info.TimeScale mod FMovieScale <> 0 then
        begin
          if SourceShift = High(Int64) then
            raise EPlayerFormat.Create('MP4 edit media end overflow');
          Inc(SourceShift);
        end;
        if MediaTime > High(Int64) - SourceShift then
          raise EPlayerFormat.Create('MP4 edit media end overflow');
        MediaEnd := MediaTime + SourceShift;
        var First := True;
        for var Original in BaseSamples do
        begin
          if Original.SourceDTS >= MediaEnd then
            Break;
          Sample := Original;
          Sample.HasEdit := True;
          Sample.BeginsEdit := First;
          First := False;
          Sample.EditStart := Position;
          Sample.EditEnd := Position + Int64(Segment);
          Sample.MediaTime := MediaTime;
          Sample.DTS :=
            RescaleTime(Original.SourceDTS - MediaTime, Track.Info.TimeScale, PLAYER_TIME_BASE)
            + RescaleTime(Position, FMovieScale, PLAYER_TIME_BASE);
          Sample.PTS :=
            RescaleTime(Original.SourcePTS - MediaTime, Track.Info.TimeScale, PLAYER_TIME_BASE)
            + RescaleTime(Position, FMovieScale, PLAYER_TIME_BASE);
          if Samples.Count = MAX_SAMPLES then
            raise EPlayerFormat.Create('MP4 edit expansion exceeds sample limit');
          Samples.Add(Sample);
        end;
      end;
      if (MediaTime = -1) and (Segment <> 0) and (Track.TrailingEmptyStart < 0) then
        Track.TrailingEmptyStart := Position;
      Inc(Position, Int64(Segment));
    end;
    Track.Samples := Samples.ToArray;
    Track.DurationValue := Position;
    Track.DurationScale := FMovieScale;
    if ExactLast then
    begin
      Track.DurationValue := ExactEnd;
      Track.DurationScale := Track.Info.TimeScale;
    end;
    Track.StartValue := 0;
    Track.StartScale := FMovieScale;
    Track.Info.Duration := RescaleTime(Track.DurationValue, Track.DurationScale, PLAYER_TIME_BASE);
    Track.Info.StartTime := 0;
  finally
    Samples.Free
  end;
end;

function TMP4Reader.GetTrackCount: Integer;
begin
  Result := FTracks.Count
end;

function TMP4Reader.GetTrack(Index: Integer): TMP4Track;
begin
  Result := FTracks[Index]
end;

function TMP4Reader.GetDuration: Int64;
var
  Track: TMP4Track;
begin
  Result := 0;
  for Track in FTracks do
    Result := Max(Result, Track.Info.Duration);
end;

function TMP4Reader.ReadSample(TrackIndex, SampleIndex: Integer): TMediaPacket;
var
  Sample: TMP4Sample;
begin
  Sample := FTracks[TrackIndex].Samples[SampleIndex];
  Result.TrackIndex := TrackIndex;
  Result.DTS := Sample.DTS;
  Result.PTS := Sample.PTS;
  Result.Duration := Sample.Duration;
  Result.SourcePTS := Sample.SourcePTS;
  Result.SourceDuration := Sample.SourceDuration;
  Result.HasEdit := Sample.HasEdit;
  Result.BeginsEdit := Sample.BeginsEdit;
  Result.EditStart := Sample.EditStart;
  Result.EditEnd := Sample.EditEnd;
  Result.MediaTime := Sample.MediaTime;
  Result.EditTimeScale := FMovieScale;
  Result.SourceTimeScale := FTracks[TrackIndex].Info.TimeScale;
  Result.KeyFrame := Sample.KeyFrame;
  FLimit := FStream.Size;
  FStream.Position := Sample.Offset;
  Result.Data := Bytes(Sample.Size);
end;

function TMP4Reader.ReadPacket(out Packet: TMediaPacket): Boolean;
var
  i, Best: Integer;
  Track: TMP4Track;
  Time: Int64;
begin
  Best := -1;
  Time := High(Int64);
  for i := 0 to FTracks.Count - 1 do
  begin
    Track := FTracks[i];
    if (Track.Cursor < Length(Track.Samples)) and (Track.Samples[Track.Cursor].DTS < Time) then
    begin
      Best := i;
      Time := Track.Samples[Track.Cursor].DTS
    end;
  end;
  Result := Best >= 0;
  if not Result then
  begin
    Packet := Default(TMediaPacket);
    Exit
  end;
  Packet := ReadSample(Best, FTracks[Best].Cursor);
  Inc(FTracks[Best].Cursor);
end;

procedure TMP4Reader.Rewind;
var
  Track: TMP4Track;
begin
  for Track in FTracks do
    Track.Cursor := 0;
end;

function TMP4Reader.Seek(Time: Int64): Int64;
var
  Track: TMP4Track;
  i, Best: Integer;
begin
  Result := Max(Int64(0), Min(Time, Duration));
  for Track in FTracks do
    if Track.Info.Kind = TTrackKind.Video then
    begin
      Best := -1;
      for i := 0 to High(Track.Samples) do
        if Track.Samples[i].KeyFrame and (Track.Samples[i].PTS <= Result) then
          Best := i;
      if Best < 0 then
        for i := 0 to High(Track.Samples) do
          if Track.Samples[i].KeyFrame then
          begin
            Best := i;
            Break
          end;
      if Best < 0 then
        raise EPlayerFormat.Create('Video has no seekable keyframe');
      Result := Track.Samples[Best].PTS;
      Break;
    end;
  for Track in FTracks do
  begin
    Best := 0;
    for i := 0 to High(Track.Samples) do
      if Track.Samples[i].DTS <= Result then
        Best := i
      else
        Break;
    if Track.Info.Kind = TTrackKind.Video then
      while (Best > 0) and not Track.Samples[Best].KeyFrame do
        Dec(Best);
    Track.Cursor := Best;
  end;
end;

end.

