unit FMXAudio.Sources.WAV;

interface

uses
  System.SysUtils,
  System.Classes,
  FMXAudio.Types,
  FMXAudio.Sources;

type
  // RIFF/RF64 PCM8/16/24/32, IEEE float32/64, G.711 and extensible fmt.
  // Stream is borrowed; ownership is managed by TAudioSourceRegistry.
  TWAVAudioSource = class(TInterfacedObject, IAudioSource)
  private
    FStream: TStream;
    FDataStart, FFrames, FCursor, FDataBytes, FCacheBlock: Int64;
    FSamplesPerBlock: Integer;
    FBlockCache: TArray<SmallInt>;
    FCoefficient1, FCoefficient2: TArray<Integer>;
    FRate, FChannels, FInputChannels, FBits, FBlockAlign, FEncoding, FValidBits: Integer;
    FChannelMask: Cardinal;
    FMatrix: array[0..1, 0..17] of Double;
    FFloat, FNeedsMix, FBigEndian: Boolean;
    function ADPCMFrames(Bytes: Integer): Integer;
    procedure DecodeADPCMBlock(Block: Int64);
    function ReadWord(const Data: TBytes; Offset: Integer): Word;
    function ReadCardinal(const Data: TBytes; Offset: Integer): Cardinal;
    procedure BuildMatrix;
    procedure Parse;
  public
    constructor Create(Stream: TStream);
    function ReadFrame(out Frame: TAudioFrame): Boolean;
    procedure Seek(Time: Int64);
    function GetDuration: Int64;
  end;

implementation

uses
  System.Math;

function LE16(const Bytes: TBytes; Offset: Integer): Word;
begin
  Result := Bytes[Offset] or (Word(Bytes[Offset + 1]) shl 8)
end;

function LE32(const Bytes: TBytes; Offset: Integer): Cardinal;
begin
  Result := Cardinal(LE16(Bytes, Offset)) or (Cardinal(LE16(Bytes, Offset + 2)) shl 16);
end;

function LE64(const Bytes: TBytes; Offset: Integer): Int64;
var
  Value: UInt64;
begin
  Value := UInt64(LE32(Bytes, Offset)) or (UInt64(LE32(Bytes, Offset + 4)) shl 32);
  if Value > UInt64(High(Int64)) then
    raise EPlayerFormat.Create('RF64 size overflow');
  Result := Value;
end;

function FourCC(const Bytes: TBytes; Offset: Integer; const Tag: AnsiString): Boolean;
begin
  Result :=
      (Bytes[Offset] = Ord(Tag[1]))
          and (Bytes[Offset + 1] = Ord(Tag[2]))
          and (Bytes[Offset + 2] = Ord(Tag[3]))
          and (Bytes[Offset + 3] = Ord(Tag[4]));
end;

constructor TWAVAudioSource.Create(Stream: TStream);
begin
  inherited Create;
  if Stream = nil then
    raise EArgumentNilException.Create('WAV stream is nil');
  FStream := Stream;
  Parse;
end;

function TWAVAudioSource.ReadWord(const Data: TBytes; Offset: Integer): Word;
begin
  if FBigEndian then
    Result := (Word(Data[Offset]) shl 8) or Data[Offset + 1]
  else
    Result := LE16(Data, Offset);
end;

function TWAVAudioSource.ReadCardinal(const Data: TBytes; Offset: Integer): Cardinal;
begin
  if FBigEndian then
    Result :=
        (Cardinal(Data[Offset]) shl 24)
            or (Cardinal(Data[Offset + 1]) shl 16)
            or (Cardinal(Data[Offset + 2]) shl 8)
            or Data[Offset + 3]
  else
    Result := LE32(Data, Offset);
end;

procedure TWAVAudioSource.Parse;
const
  GUID_TAIL: array[0..11] of Byte = (0, 0, $10, 0, $80, 0, 0, $AA, 0, $38, $9B, $71);
var
  Header, Chunk, Format, DS64: TBytes;
  TableTags: TArray<Cardinal>;
  TableSizes: TArray<Int64>;
  TableUsed: TArray<Boolean>;
  DataSize64, SampleCount64, FactSamples: Int64;
  RF64, Matched: Boolean;
  TableCount: Cardinal;
  Limit, ChunkStart, ChunkSize, DataSize, Next: Int64;
  FormatTag, ValidBits, i: Integer;
  FoundFormat, FoundData: Boolean;
begin
  FStream.Position := 0;
  if FStream.Size < 12 then
    raise EPlayerFormat.Create('Truncated WAV header');
  SetLength(Header, 12);
  FStream.ReadBuffer(Header[0], 12);
  RF64 := FourCC(Header, 0, 'RF64');
  FBigEndian := FourCC(Header, 0, 'RIFX');
  DataSize64 := -1;
  SampleCount64 := 0;
  FactSamples := -1;
  FCacheBlock := -1;
  if not (FourCC(Header, 0, 'RIFF') or RF64 or FBigEndian) or not FourCC(Header, 8, 'WAVE') then
    raise EPlayerUnsupported.Create('Expected RIFF/WAVE');
  Limit := Int64(ReadCardinal(Header, 4)) + 8;
  if RF64 then
  begin
    SetLength(Chunk, 8);
    FStream.ReadBuffer(Chunk[0], 8);
    if not FourCC(Chunk, 0, 'ds64') then
      raise EPlayerFormat.Create('RF64 requires a leading ds64 chunk');
    ChunkSize := ReadCardinal(Chunk, 4);
    if (ChunkSize < 28) or (ChunkSize > FStream.Size - FStream.Position) then
      raise EPlayerFormat.Create('Invalid RF64 ds64 size');
    ChunkStart := FStream.Position;
    SetLength(DS64, 28);
    FStream.ReadBuffer(DS64[0], 28);
    if ReadCardinal(Header, 4) = High(Cardinal) then
    begin
      Limit := LE64(DS64, 0);
      if Limit > High(Int64) - 8 then
        raise EPlayerFormat.Create('RF64 RIFF size overflow');
      Inc(Limit, 8);
    end;
    DataSize64 := LE64(DS64, 8);
    SampleCount64 := LE64(DS64, 16);
    TableCount := LE32(DS64, 24);
    if (ChunkSize <> 28 + Int64(TableCount) * 12) or (TableCount > 1000000) then
      raise EPlayerFormat.Create('Invalid RF64 size table');
    SetLength(TableTags, TableCount);
    SetLength(TableSizes, TableCount);
    SetLength(TableUsed, TableCount);
    SetLength(DS64, 12);
    for i := 0 to Integer(TableCount) - 1 do
    begin
      FStream.ReadBuffer(DS64[0], 12);
      TableTags[i] := LE32(DS64, 0);
      TableSizes[i] := LE64(DS64, 4);
    end;
    if ChunkStart + ChunkSize + (ChunkSize and 1) > Limit then
      raise EPlayerFormat.Create('RF64 ds64 exceeds RIFF');
    FStream.Position := ChunkStart + ChunkSize + (ChunkSize and 1);
  end;
  if (Limit < 12) or (Limit > FStream.Size) then
    raise EPlayerFormat.Create('Invalid RIFF size');
  FoundFormat := False;
  FoundData := False;
  DataSize := 0;
  SetLength(Chunk, 8);
  while FStream.Position < Limit do
  begin
    if Limit - FStream.Position < 8 then
      raise EPlayerFormat.Create('Truncated WAV chunk');
    FStream.ReadBuffer(Chunk[0], 8);
    ChunkStart := FStream.Position;
    ChunkSize := ReadCardinal(Chunk, 4);
    if RF64 and (ChunkSize = High(Cardinal)) then
    begin
      if FourCC(Chunk, 0, 'data') then
        ChunkSize := DataSize64
      else
      begin
        Matched := False;
        for i := 0 to High(TableTags) do
          if not TableUsed[i] and (TableTags[i] = LE32(Chunk, 0)) then
          begin
            TableUsed[i] := True;
            ChunkSize := TableSizes[i];
            Matched := True;
            Break;
          end;
        if not Matched then
          raise EPlayerFormat.Create('Missing RF64 chunk size');
      end;
    end;
    if RF64 and FourCC(Chunk, 0, 'ds64') then
      raise EPlayerFormat.Create('Duplicate RF64 ds64 chunk');
    if ChunkSize > Limit - ChunkStart then
      raise EPlayerFormat.Create('WAV chunk exceeds RIFF');
    Next := ChunkStart + ChunkSize + (ChunkSize and 1);
    if Next > Limit then
      raise EPlayerFormat.Create('Missing WAV chunk padding');
    if FourCC(Chunk, 0, 'fmt ') then
    begin
      if FoundFormat then
        raise EPlayerUnsupported.Create('Multiple WAV format chunks');
      if ChunkSize < 16 then
        raise EPlayerFormat.Create('Truncated WAV format');
      SetLength(Format, Min(ChunkSize, Int64(65536)));
      FStream.ReadBuffer(Format[0], Length(Format));
      FormatTag := ReadWord(Format, 0);
      FInputChannels := ReadWord(Format, 2);
      if (ReadCardinal(Format, 4) = 0) or (ReadCardinal(Format, 4) > 768000) then
        raise EPlayerUnsupported.Create('Unsupported WAV sample rate');
      FRate := ReadCardinal(Format, 4);
      FBlockAlign := ReadWord(Format, 12);
      FBits := ReadWord(Format, 14);
      FValidBits := FBits;
      if FormatTag = $FFFE then
      begin
        if (ChunkSize < 40) or (ReadWord(Format, 16) < 22) or (Int64(ReadWord(Format, 16)) + 18 > ChunkSize) then
          raise EPlayerFormat.Create('Invalid extensible WAV format');
        FChannelMask := ReadCardinal(Format, 20);
        ValidBits := ReadWord(Format, 18);
        if (ValidBits <> 0) and ((ValidBits > FBits) or (ValidBits < 1)) then
          raise EPlayerFormat.Create('Invalid WAV valid bits');
        if ValidBits <> 0 then
          FValidBits := ValidBits;
        if (ReadWord(Format, 28) <> 0) or (ReadWord(Format, 30) <> 16) then
          raise EPlayerUnsupported.Create('Unsupported WAV subformat GUID');
        for i := 4 to High(GUID_TAIL) do
          if Format[28 + i] <> GUID_TAIL[i] then
            raise EPlayerUnsupported.Create('Unsupported WAV subformat GUID');
        if ReadCardinal(Format, 24) > 65535 then
          raise EPlayerUnsupported.Create('Unsupported WAV subformat');
        FormatTag := ReadCardinal(Format, 24);
      end;
      if (FInputChannels < 1) or (FInputChannels > 18) then
        raise EPlayerUnsupported.Create('Unsupported WAV channel count');
      FChannels := Min(2, FInputChannels);
      FEncoding := FormatTag;
      FFloat := FormatTag = 3;
      if FFloat and (FValidBits <> FBits) then
        raise EPlayerFormat.Create('Invalid floating WAV valid bits');
      if FormatTag in [2, 17] then
      begin
        if (FBits <> 4) or (ChunkSize < 20) or (FBlockAlign = 0) then
          raise EPlayerFormat.Create('Invalid WAV ADPCM format');
        if (ReadWord(Format, 16) < 2) or (Int64(ReadWord(Format, 16)) + 18 > ChunkSize) then
          raise EPlayerFormat.Create('Truncated WAV ADPCM extension');
        if (FormatTag = 2) and (FInputChannels > 2) then
          raise EPlayerFormat.Create('MS ADPCM requires mono/stereo');
        FSamplesPerBlock := ReadWord(Format, 18);
        if FSamplesPerBlock <> ADPCMFrames(FBlockAlign) then
          raise EPlayerFormat.Create('WAV ADPCM samples-per-block mismatch');
        if FormatTag = 2 then
        begin
          if ChunkSize < 22 then
            raise EPlayerFormat.Create('Missing MS ADPCM coefficients');
          var Count := ReadWord(Format, 20);
          if (Count = 0) or (Count > 256) or (22 + Count * 4 > Length(Format)) then
            raise EPlayerFormat.Create('Invalid MS ADPCM coefficient count');
          SetLength(FCoefficient1, Count);
          SetLength(FCoefficient2, Count);
          for i := 0 to Count - 1 do
          begin
            FCoefficient1[i] := SmallInt(ReadWord(Format, 22 + i * 4));
            FCoefficient2[i] := SmallInt(ReadWord(Format, 24 + i * 4));
          end;
        end;
      end
      else
      begin
        if not ((FormatTag = 1) and (FBits in [8, 16, 24, 32]))
            and not (FFloat and (FBits in [32, 64]))
            and not ((FormatTag in [6, 7]) and (FBits = 8)) then
          raise EPlayerUnsupported.Create('Unsupported WAV encoding or bit depth');
        if FBlockAlign <> FInputChannels * (FBits div 8) then
          raise EPlayerFormat.Create('Invalid WAV block alignment');
        if ReadCardinal(Format, 8) <> Cardinal(FRate * FBlockAlign) then
          raise EPlayerFormat.Create('Invalid WAV byte rate');
      end;
      FoundFormat := True;
    end
    else if FourCC(Chunk, 0, 'fact') then
    begin
      if ChunkSize < 4 then
        raise EPlayerFormat.Create('Truncated WAV fact chunk');
      SetLength(Format, 4);
      FStream.ReadBuffer(Format[0], 4);
      FactSamples := ReadCardinal(Format, 0);
    end
    else if FourCC(Chunk, 0, 'data') then
    begin
      if FoundData then
        raise EPlayerUnsupported.Create('Multiple WAV data chunks');
      FDataStart := ChunkStart;
      DataSize := ChunkSize;
      FoundData := True;
    end;
    FStream.Position := Next;
  end;
  if not FoundFormat or not FoundData then
    raise EPlayerFormat.Create('WAV has no fmt or data chunk');
  FDataBytes := DataSize;
  if FEncoding in [2, 17] then
  begin
    FFrames := DataSize div FBlockAlign * FSamplesPerBlock;
    if DataSize mod FBlockAlign <> 0 then
      Inc(FFrames, ADPCMFrames(DataSize mod FBlockAlign));
    if FactSamples >= 0 then
    begin
      if FactSamples > FFrames then
        raise EPlayerFormat.Create('WAV fact exceeds ADPCM data');
      FFrames := FactSamples;
    end;
  end
  else
  begin
    if DataSize mod FBlockAlign <> 0 then
      raise EPlayerFormat.Create('Incomplete WAV sample frame');
    FFrames := DataSize div FBlockAlign;
  end;
  if RF64 and (SampleCount64 <> 0) and (SampleCount64 <> FFrames) then
    raise EPlayerFormat.Create('RF64 sample count mismatch');
  BuildMatrix;
  Seek(0);
end;

function TWAVAudioSource.ADPCMFrames(Bytes: Integer): Integer;
var
  Header: Integer;
begin
  Header := FInputChannels * 4;
  if FEncoding = 2 then
    Header := FInputChannels * 7;
  if Bytes < Header then
    raise EPlayerFormat.Create('WAV ADPCM block is smaller than header');
  Result := (Bytes - Header) * 2 div FInputChannels;
  if FEncoding = 2 then
    Inc(Result, 2)
  else
    Inc(Result);
  if Result < 1 then
    raise EPlayerFormat.Create('Empty WAV ADPCM block');
end;

procedure TWAVAudioSource.DecodeADPCMBlock(Block: Int64);
const
  STEPS: array[0..88] of Integer = (
      7,
      8,
      9,
      10,
      11,
      12,
      13,
      14,
      16,
      17,
      19,
      21,
      23,
      25,
      28,
      31,
      34,
      37,
      41,
      45,
      50,
      55,
      60,
      66,
      73,
      80,
      88,
      97,
      107,
      118,
      130,
      143,
      157,
      173,
      190,
      209,
      230,
      253,
      279,
      307,
      337,
      371,
      408,
      449,
      494,
      544,
      598,
      658,
      724,
      796,
      876,
      963,
      1060,
      1166,
      1282,
      1411,
      1552,
      1707,
      1878,
      2066,
      2272,
      2499,
      2749,
      3024,
      3327,
      3660,
      4026,
      4428,
      4871,
      5358,
      5894,
      6484,
      7132,
      7845,
      8630,
      9493,
      10442,
      11487,
      12635,
      13899,
      15289,
      16818,
      18500,
      20350,
      22385,
      24623,
      27086,
      29794,
      32767
  );
  INDEX_CHANGE: array[0..7] of Integer = (-1, -1, -1, -1, 2, 4, 6, 8);
  ADAPTATION: array[0..15] of Integer =
      (230, 230, 230, 230, 307, 409, 512, 614, 768, 614, 512, 409, 307, 230, 230, 230);
var
  Bytes: TBytes;
  Predictor, StepIndex, Delta, Sample1, Sample2, Coefficient: TArray<Integer>;
  LengthValue, Frames, Offset, Value, Nibble, Step, Difference, FrameIndex, GroupBytes: Integer;
  function IMASample(Channel, Code: Integer): SmallInt;
  begin
    Step := STEPS[StepIndex[Channel]];
    Difference := Step shr 3;
    if Code and 1 <> 0 then
      Inc(Difference, Step shr 2);
    if Code and 2 <> 0 then
      Inc(Difference, Step shr 1);
    if Code and 4 <> 0 then
      Inc(Difference, Step);
    if Code and 8 <> 0 then
      Difference := -Difference;
    Predictor[Channel] := EnsureRange(Predictor[Channel] + Difference, -32768, 32767);
    StepIndex[Channel] := EnsureRange(StepIndex[Channel] + INDEX_CHANGE[Code and 7], 0, 88);
    Result := Predictor[Channel];
  end;
  function MSSample(Channel, Code: Integer): SmallInt;
  var
    SignedCode: Integer;
    Prediction: Int64;
  begin
    SignedCode := Code;
    if Code >= 8 then
      Dec(SignedCode, 16);
    Prediction :=
        (Int64(Sample1[Channel]) * FCoefficient1[Coefficient[Channel]]
                + Int64(Sample2[Channel]) * FCoefficient2[Coefficient[Channel]])
            div 256;
    Prediction := Prediction + Int64(SignedCode) * Delta[Channel];
    Value := EnsureRange(Prediction, Int64(-32768), Int64(32767));
    Sample2[Channel] := Sample1[Channel];
    Sample1[Channel] := Value;
    Delta[Channel] := Max(16, ADAPTATION[Code] * Delta[Channel] div 256);
    Result := Value;
  end;
begin
  LengthValue := Min(Int64(FBlockAlign), FDataBytes - Block * FBlockAlign);
  Frames := ADPCMFrames(LengthValue);
  FStream.Position := FDataStart + Block * FBlockAlign;
  SetLength(Bytes, LengthValue);
  FStream.ReadBuffer(Bytes[0], LengthValue);
  SetLength(FBlockCache, Frames * FInputChannels);
  SetLength(Predictor, FInputChannels);
  SetLength(StepIndex, FInputChannels);
  SetLength(Delta, FInputChannels);
  SetLength(Sample1, FInputChannels);
  SetLength(Sample2, FInputChannels);
  SetLength(Coefficient, FInputChannels);
  if FEncoding = 17 then
  begin
    for var Ch := 0 to FInputChannels - 1 do
    begin
      Predictor[Ch] := SmallInt(ReadWord(Bytes, Ch * 4));
      StepIndex[Ch] := Bytes[Ch * 4 + 2];
      if (StepIndex[Ch] > 88) or (Bytes[Ch * 4 + 3] <> 0) then
        raise EPlayerFormat.Create('Invalid WAV IMA predictor');
      FBlockCache[Ch] := Predictor[Ch];
    end;
    Offset := FInputChannels * 4;
    FrameIndex := 1;
    while Offset < LengthValue do
    begin
      GroupBytes := Min(4, (LengthValue - Offset) div FInputChannels);
      if GroupBytes = 0 then
        raise EPlayerFormat.Create('Incomplete WAV IMA channel group');
      if (LengthValue - Offset < 4 * FInputChannels) and (FInputChannels > 1) then
        raise EPlayerFormat.Create('Incomplete WAV IMA channel group');
      for var Ch := 0 to FInputChannels - 1 do
        for var j := 0 to GroupBytes - 1 do
        begin
          FBlockCache[(FrameIndex + j * 2) * FInputChannels + Ch] :=
              IMASample(Ch, Bytes[Offset + Ch * GroupBytes + j] and 15);
          FBlockCache[(FrameIndex + j * 2 + 1) * FInputChannels + Ch] :=
              IMASample(Ch, Bytes[Offset + Ch * GroupBytes + j] shr 4);
        end;
      Inc(Offset, GroupBytes * FInputChannels);
      Inc(FrameIndex, GroupBytes * 2);
    end;
  end
  else
  begin
    for var Ch := 0 to FInputChannels - 1 do
    begin
      Coefficient[Ch] := Bytes[Ch];
      if Coefficient[Ch] >= Length(FCoefficient1) then
        raise EPlayerFormat.Create('Invalid MS ADPCM predictor');
      Delta[Ch] := ReadWord(Bytes, FInputChannels + Ch * 2);
      if Delta[Ch] < 16 then
        Delta[Ch] := 16;
      Sample1[Ch] := SmallInt(ReadWord(Bytes, FInputChannels * 3 + Ch * 2));
      Sample2[Ch] := SmallInt(ReadWord(Bytes, FInputChannels * 5 + Ch * 2));
      FBlockCache[Ch] := Sample2[Ch];
      FBlockCache[FInputChannels + Ch] := Sample1[Ch];
    end;
    Offset := 7 * FInputChannels;
    FrameIndex := 2;
    while Offset < LengthValue do
    begin
      Nibble := Bytes[Offset] shr 4;
      FBlockCache[FrameIndex * FInputChannels] := MSSample(0, Nibble);
      if FInputChannels = 1 then
        Inc(FrameIndex);
      FBlockCache[FrameIndex * FInputChannels + FInputChannels - 1] :=
          MSSample(FInputChannels - 1, Bytes[Offset] and 15);
      Inc(FrameIndex);
      Inc(Offset);
    end;
  end;
  FCacheBlock := Block;
end;

procedure TWAVAudioSource.BuildMatrix;
var
  Ch, BitIndex, MaskChannels: Integer;
  Left, Right, Norm, Sum: Double;
begin
  if (FInputChannels > 2) and (FChannelMask = 0) then
    case FInputChannels of
      3: FChannelMask := $7;
      4: FChannelMask := $33;
      5: FChannelMask := $37;
      6: FChannelMask := $3F;
      7: FChannelMask := $70F;
      8: FChannelMask := $63F;
    else
      raise EPlayerUnsupported.Create('Multichannel WAV requires a speaker mask');
    end;
  if FChannelMask shr 18 <> 0 then
    raise EPlayerUnsupported.Create('Unknown WAV speaker positions');
  if FChannelMask <> 0 then
  begin
    MaskChannels := 0;
    for BitIndex := 0 to 17 do
      Inc(MaskChannels, Ord(FChannelMask and (Cardinal(1) shl BitIndex) <> 0));
    if MaskChannels <> FInputChannels then
      raise EPlayerFormat.Create('WAV speaker mask/channel count mismatch');
  end;
  FNeedsMix := (FInputChannels > 2) or ((FInputChannels = 2) and (FChannelMask <> 0) and (FChannelMask <> 3));
  if not FNeedsMix then
    Exit;
  Ch := 0;
  for BitIndex := 0 to 17 do
    if FChannelMask and (Cardinal(1) shl BitIndex) <> 0 then
    begin
      if Ch >= FInputChannels then
        raise EPlayerFormat.Create('WAV speaker mask/channel count mismatch');
      Left := 0;
      Right := 0;
      case BitIndex of
        0: Left := 1;
        1: Right := 1;
        2, 8:
        begin
          Left := Sqrt(0.5);
          Right := Left;
        end;
        3, 11, 13, 16:
        begin
          Left := 0.5;
          Right := 0.5;
        end;
        4, 6, 9: Left := Sqrt(0.5);
        5, 7, 10: Right := Sqrt(0.5);
        12, 15: Left := 0.5;
        14, 17: Right := 0.5;
      end;
      FMatrix[0, Ch] := Left;
      FMatrix[1, Ch] := Right;
      Inc(Ch);
    end;
  if Ch <> FInputChannels then
    raise EPlayerFormat.Create('WAV speaker mask/channel count mismatch');
  Norm := 1;
  for var c := 0 to 1 do
  begin
    Sum := 0;
    for Ch := 0 to FInputChannels - 1 do
      Sum := Sum + Abs(FMatrix[c, Ch]);
    Norm := Max(Norm, Sum);
  end;
  for var c := 0 to 1 do
    for Ch := 0 to FInputChannels - 1 do
      FMatrix[c, Ch] := FMatrix[c, Ch] / Norm;
end;

function TWAVAudioSource.GetDuration: Int64;
begin
  Result := RescaleTime(FFrames, FRate, PLAYER_TIME_BASE)
end;

procedure TWAVAudioSource.Seek(Time: Int64);
begin
  if Time >= GetDuration then
    FCursor := FFrames
  else
    FCursor := RescaleTime(Max(Int64(0), Time), PLAYER_TIME_BASE, FRate);
  FCacheBlock := -1;
  FBlockCache := nil;
  if FEncoding in [2, 17] then
    FStream.Position := FDataStart + (FCursor div FSamplesPerBlock) * FBlockAlign
  else
    FStream.Position := FDataStart + FCursor * FBlockAlign;
end;

function TWAVAudioSource.ReadFrame(out Frame: TAudioFrame): Boolean;
var
  Bytes: TBytes;
  i, Offset, Value, Width, Code, Segment, Ch: Integer;
  Decoded: TArray<SmallInt>;
  Sum: Double;
  Raw: Cardinal;
  FloatValue: Single;
  DoubleValue: Double;
begin
  Frame := Default(TAudioFrame);
  Frame.Frames := Min(Int64(1024), FFrames - FCursor);
  Result := Frame.Frames > 0;
  if not Result then
    Exit;
  Frame.SampleRate := FRate;
  Frame.Channels := FChannels;
  Frame.SamplePosition := FCursor;
  Frame.PTS := RescaleTime(FCursor, FRate, PLAYER_TIME_BASE);
  if FEncoding in [2, 17] then
  begin
    SetLength(Decoded, Frame.Frames * FInputChannels);
    for i := 0 to Frame.Frames - 1 do
    begin
      var Block := (FCursor + i) div FSamplesPerBlock;
      if FCacheBlock <> Block then
        DecodeADPCMBlock(Block);
      var Index := Integer((FCursor + i) mod FSamplesPerBlock);
      if (Index + 1) * FInputChannels > Length(FBlockCache) then
        raise EPlayerFormat.Create('Truncated WAV ADPCM block');
      for Ch := 0 to FInputChannels - 1 do
        Decoded[i * FInputChannels + Ch] := FBlockCache[Index * FInputChannels + Ch];
    end;
  end
  else
  begin
    SetLength(Bytes, Frame.Frames * FBlockAlign);
    FStream.ReadBuffer(Bytes[0], Length(Bytes));
    SetLength(Decoded, Frame.Frames * FInputChannels);
    Width := FBits div 8;
    if FBigEndian and (Width > 1) then
      for var Sample := 0 to High(Decoded) do
        for var ByteIndex := 0 to Width div 2 - 1 do
        begin
          var Temporary := Bytes[Sample * Width + ByteIndex];
          Bytes[Sample * Width + ByteIndex] := Bytes[Sample * Width + Width - 1 - ByteIndex];
          Bytes[Sample * Width + Width - 1 - ByteIndex] := Temporary;
        end;
    for i := 0 to High(Decoded) do
    begin
      Offset := i * Width;
      if (FEncoding = 1) and (FValidBits < FBits) then
      begin
        Raw := 0;
        for var b := 0 to Width - 1 do
          Raw := Raw or (Cardinal(Bytes[Offset + b]) shl (8 * b));
        if Raw and ((Cardinal(1) shl (FBits - FValidBits)) - 1) <> 0 then
          raise EPlayerFormat.Create('Nonzero WAV padding bits');
      end;
      if FEncoding = 7 then
      begin
        Code := Bytes[Offset] xor $FF;
        Value := ((Code and 15) * 8 + $84) shl ((Code shr 4) and 7);
        if Code and $80 <> 0 then
          Value := $84 - Value
        else
          Dec(Value, $84);
      end
      else if FEncoding = 6 then
      begin
        Code := Bytes[Offset] xor $55;
        Segment := (Code shr 4) and 7;
        Value := (Code and 15) * 16;
        if Segment = 0 then
          Inc(Value, 8)
        else
        begin
          Inc(Value, $108);
          if Segment > 1 then
            Value := Value shl (Segment - 1);
        end;
        if Code and $80 = 0 then
          Value := -Value;
      end
      else if FFloat then
      begin
        if FBits = 32 then
        begin
          Move(Bytes[Offset], FloatValue, 4);
          DoubleValue := FloatValue
        end
        else
          Move(Bytes[Offset], DoubleValue, 8);
        if IsNan(DoubleValue) or IsInfinite(DoubleValue) then
          raise EPlayerFormat.Create('Non-finite WAV sample');
        if DoubleValue >= 1 then
          Value := 32767
        else if DoubleValue <= -1 then
          Value := -32768
        else
          Value := Round(DoubleValue * 32768);
        Value := EnsureRange(Value, -32768, 32767);
      end
      else if FBits = 8 then
        Value := (Integer(Bytes[Offset]) - 128) * 256
      else
      begin
        // Integer PCM is little-endian and left-aligned. Keep its top 16 bits.
        Value := LE16(Bytes, Offset + Width - 2);
        if Value >= 32768 then
          Dec(Value, 65536);
      end;
      Decoded[i] := Value;
    end;
  end;
  if not FNeedsMix then
    Frame.Samples := Decoded
  else
  begin
    SetLength(Frame.Samples, Frame.Frames * 2);
    for i := 0 to Frame.Frames - 1 do
      for var c := 0 to 1 do
      begin
        Sum := 0;
        for Ch := 0 to FInputChannels - 1 do
          Sum := Sum + Decoded[i * FInputChannels + Ch] * FMatrix[c, Ch];
        Frame.Samples[i * 2 + c] := Round(EnsureRange(Sum, -32768.0, 32767.0));
      end;
  end;
  Inc(FCursor, Frame.Frames);
end;

initialization
  TAudioSourceRegistry.RegisterFormat(
      'WAV/PCM/Float',
      function(const Header: TBytes): Boolean
      begin
        Result :=
            (Length(Header) >= 12)
                and (FourCC(Header, 0, 'RIFF') or FourCC(Header, 0, 'RF64') or FourCC(Header, 0, 'RIFX'))
                and FourCC(Header, 8, 'WAVE');
      end,
      function(Stream: TStream): IAudioSource begin Result := TWAVAudioSource.Create(Stream) end
  );

end.
