unit FMXAudio.Codec.FLACStreamDecoder;

{
  FMXAudio.Codec.FLACStreamDecoder.pas - FLAC stream reader and decoder

  Reads a FLAC stream (file or TStream) from the fLaC magic through all
  metadata blocks, then decodes audio frames one block at a time.

  Public API:

    var D := TFLACStreamDecoder.Create;
    if D.Open('track.flac') then
    begin
      WriteLn(D.StreamInfo.SampleRate);
      while D.Decode(Buffer) = adrOK do
        ProcessBuffer(Buffer);
    end;
    D.Free;

  Seeking:
    SeekToSample(N) works only if:
      a) The file has a SEEKTABLE metadata block, OR
      b) The stream is seekable and we scan from the beginning

  License: CC0 1.0 Universal (Public Domain)
  https://creativecommons.org/publicdomain/zero/1.0/
}

{$POINTERMATH ON}

interface

uses
  System.SysUtils, System.Classes, System.Hash, FMXAudio.Codec.AudioTypes,
  FMXAudio.Codec.AudioCRC, FMXAudio.Codec.FLACTypes,
  FMXAudio.Codec.FLACFrameDecoder;

type
  TFLACStreamDecoder = class
  private
    FStream: TStream;
    FOwnsStream: Boolean;
    FStreamInfo: TFLACStreamInfo;
    FSeekTable: array of TFLACSeekPoint;
    FFirstFrameOffset: Int64; // stream offset of first audio frame
    FReady: Boolean;
    FSamplesDecoded: Int64;
    FHash: THashMD5;
    FHashActive, FMD5Verified: Boolean;
    FChannelMask: Cardinal;
    FHasChannelMask: Boolean;

    // Read-ahead frame buffer
    FFrameBuf: TBytes;
    FFrameBufSize: Integer; // valid bytes in FFrameBuf

    function ParseComments(BlockLen: Cardinal): Boolean;
    procedure ResetHash;
    procedure UpdateHash(const Samples: TFLACRawSamples; Count: Integer);
    function FinishHash: Boolean;

    function ReadMetadataBlocks: Boolean;
    function ParseStreamInfo(BlockLen: Cardinal): Boolean;
    function ParseSeekTable(BlockLen: Cardinal): Boolean;
    function SkipMetaBlock(BlockLen: Cardinal): Boolean;
    function FillFrameBuffer: Boolean;

  public
    constructor Create;
    destructor Destroy; override;

    function Open(const FileName: string): Boolean; overload;
    function Open(AStream: TStream; OwnsStream: Boolean = False): Boolean; overload;
    procedure Close;

    // Decode the next block of audio samples.
    function Decode(var Buffer: TAudioBuffer): TAudioDecodeResult;

    // Seek to the nearest seek point at or before SampleIndex.
    // Returns False if seeking is not supported.
    function SeekToSample(SampleIndex: Int64): Boolean;

    property StreamInfo: TFLACStreamInfo read FStreamInfo;
    property Ready: Boolean read FReady;
    property SamplesDecoded: Int64 read FSamplesDecoded;
    property MD5Verified: Boolean read FMD5Verified;
    property ChannelMask: Cardinal read FChannelMask;
    property HasChannelMask: Boolean read FHasChannelMask;
  end;

implementation

// ---------------------------------------------------------------------------
// Frame buffer management constants
// ---------------------------------------------------------------------------

const
  // Initial and refill chunk size. 512 KB is comfortably larger than any
  // realistic FLAC frame (even 32-bit 8-channel 65535-sample blocks ~2 MB
  // uncompressed, but heavily compressed in practice).
  FRAME_BUF_CHUNK = 512 * 1024;
  // A frame size in STREAMINFO has 24 bits. Cover the entire representable
  // range, including inefficient but valid Rice-coded frames.
  FRAME_BUF_MAX = 16 * 1024 * 1024;

// ---------------------------------------------------------------------------
// Constructor / Destructor
// ---------------------------------------------------------------------------

constructor TFLACStreamDecoder.Create;
begin
  inherited Create;
  FStream := nil;
  FOwnsStream := False;
  FReady := False;
  FSamplesDecoded := 0;
end;

destructor TFLACStreamDecoder.Destroy;
begin
  Close;
  inherited Destroy;
end;

// ---------------------------------------------------------------------------
// Open
// ---------------------------------------------------------------------------

function TFLACStreamDecoder.Open(const FileName: string): Boolean;
var
  S: TFileStream;
begin
  Result := False;
  try
    S := TFileStream.Create(FileName, FmOpenRead or FmShareDenyWrite);
  except
    Exit;
  end;
  Result := Open(S, True);
  if not Result then
    Close;
end;

function TFLACStreamDecoder.Open(AStream: TStream; OwnsStream: Boolean): Boolean;
var
  Magic: array[0..3] of Byte;
begin
  Close;
  FChannelMask := 0;
  FHasChannelMask := False;
  FStream := AStream;
  FOwnsStream := OwnsStream;

  if FStream = nil then
    Exit(False);

  // Verify magic 'fLaC'
  if FStream.Read(Magic, 4) <> 4 then
    Exit(False);
  if (Magic[0] <> FLAC_MAGIC[0])
    or (Magic[1] <> FLAC_MAGIC[1])
    or (Magic[2] <> FLAC_MAGIC[2])
    or (Magic[3] <> FLAC_MAGIC[3]) then
    Exit(False);

  if not ReadMetadataBlocks then
    Exit(False);

  FFirstFrameOffset := FStream.Position;
  for var Point in FSeekTable do
    if Point.SampleNumber <> -1 then
      if (Point.StreamOffset >= FStream.Size - FFirstFrameOffset)
        or ((FStreamInfo.TotalSamples > 0) and (Point.SampleNumber >= FStreamInfo.TotalSamples)) then
        Exit(False);
  FSamplesDecoded := 0;
  SetLength(FFrameBuf, FRAME_BUF_CHUNK);
  FFrameBufSize := 0;

  ResetHash;
  FReady := True;
  Result := True;
end;

procedure TFLACStreamDecoder.ResetHash;
begin
  FHash := THashMD5.Create;
  FHashActive := False;
  FMD5Verified := False;
  for var Value in FStreamInfo.MD5 do
    FHashActive := FHashActive or (Value <> 0);
end;

procedure TFLACStreamDecoder.UpdateHash(const Samples: TFLACRawSamples; Count: Integer);
var
  Data: TBytes;
  Width, Offset: Integer;
  Value: Int64;
begin
  Width := (FStreamInfo.BitsPerSample + 7) div 8;
  SetLength(Data, Count * FStreamInfo.Channels * Width);
  Offset := 0;
  // RFC 9639: original, interleaved signed LE samples, sign-extended to bytes.
  // Hash before floating conversion, downmix or PCM16 quantization.
  for var i := 0 to Count - 1 do
    for var Ch := 0 to FStreamInfo.Channels - 1 do
    begin
      Value := Samples[Ch][i];
      for var b := 0 to Width - 1 do
      begin
        Data[Offset] := Byte(UInt64(Value) shr (b * 8));
        Inc(Offset);
      end;
    end;
  FHash.Update(Data);
end;

function TFLACStreamDecoder.FinishHash: Boolean;
var
  Digest: TBytes;
begin
  Result := True;
  if not FHashActive then
    Exit;
  Digest := FHash.HashAsBytes;
  Result := CompareMem(@Digest[0], @FStreamInfo.MD5[0], 16);
  FHashActive := False;
  FMD5Verified := Result;
end;

procedure TFLACStreamDecoder.Close;
begin
  FReady := False;
  FHashActive := False;
  FMD5Verified := False;
  if FOwnsStream then
    FreeAndNil(FStream)
  else
    FStream := nil;
  FOwnsStream := False;
  FFrameBuf := nil;
  FFrameBufSize := 0;
  FSeekTable := nil;
  FSamplesDecoded := 0;
  FillChar(FStreamInfo, SizeOf(FStreamInfo), 0);
end;

// ---------------------------------------------------------------------------
// Metadata parsing
// ---------------------------------------------------------------------------

function TFLACStreamDecoder.ParseStreamInfo(BlockLen: Cardinal): Boolean;
var
  Buf: TBytes;
  V20, V3, V5: Cardinal;
  V36Lo, V36Hi: Cardinal;
begin
  Result := False;
  if BlockLen <> 34 then
    Exit;

  SetLength(Buf, BlockLen);
  if FStream.Read(Buf[0], BlockLen) <> Integer(BlockLen) then
    Exit;

  // min/max block size (2 + 2 bytes)
  FStreamInfo.MinBlockSize := Word(Buf[0] shl 8 or Buf[1]);
  FStreamInfo.MaxBlockSize := Word(Buf[2] shl 8 or Buf[3]);

  // min/max frame size (3 + 3 bytes)
  FStreamInfo.MinFrameSize := Cardinal(Buf[4]) shl 16 or Cardinal(Buf[5]) shl 8 or Buf[6];
  FStreamInfo.MaxFrameSize := Cardinal(Buf[7]) shl 16 or Cardinal(Buf[8]) shl 8 or Buf[9];

  // Sample rate (20 bits), channels-1 (3 bits), BPS-1 (5 bits), total samples (36 bits)
  // Bytes 10-17 (8 bytes = 64 bits): 20+3+5+36 = 64 bits exactly
  V20 := (Cardinal(Buf[10]) shl 12) or (Cardinal(Buf[11]) shl 4) or (Buf[12] shr 4);
  FStreamInfo.SampleRate := V20;

  V3 := (Buf[12] shr 1) and $07;
  FStreamInfo.Channels := Byte(V3 + 1);

  V5 := ((Buf[12] and $01) shl 4) or (Buf[13] shr 4);
  FStreamInfo.BitsPerSample := Byte(V5 + 1);

  V36Hi := Buf[13] and $0F;
  V36Lo := (Cardinal(Buf[14]) shl 24) or (Cardinal(Buf[15]) shl 16) or (Cardinal(Buf[16]) shl 8) or Buf[17];
  FStreamInfo.TotalSamples := (Int64(V36Hi) shl 32) or V36Lo;

  // MD5 (16 bytes starting at offset 18)
  Move(Buf[18], FStreamInfo.MD5[0], 16);

  Result := True;
end;

function TFLACStreamDecoder.ParseSeekTable(BlockLen: Cardinal): Boolean;
var
  NumPoints: Integer;
  i: Integer;
  Buf: TBytes;
  Off: Integer;
  LastSample: Int64;
  Placeholder: Boolean;
begin
  Result := False;
  if (BlockLen mod 18) <> 0 then
    Exit(False);
  NumPoints := BlockLen div 18;
  if NumPoints = 0 then
    Exit(True);

  SetLength(Buf, BlockLen);
  if FStream.Read(Buf[0], BlockLen) <> Integer(BlockLen) then
    Exit;

  SetLength(FSeekTable, NumPoints);
  Off := 0;
  LastSample := -1;
  Placeholder := False;
  for i := 0 to NumPoints - 1 do
  begin
    // 8-byte sample number
    FSeekTable[i].SampleNumber :=
      (Int64(Buf[Off]) shl 56)
      or (Int64(Buf[Off + 1]) shl 48)
      or (Int64(Buf[Off + 2]) shl 40)
      or (Int64(Buf[Off + 3]) shl 32)
      or (Int64(Buf[Off + 4]) shl 24)
      or (Int64(Buf[Off + 5]) shl 16)
      or (Int64(Buf[Off + 6]) shl 8)
      or Int64(Buf[Off + 7]);

    // 8-byte stream offset
    FSeekTable[i].StreamOffset :=
      (Int64(Buf[Off + 8]) shl 56)
      or (Int64(Buf[Off + 9]) shl 48)
      or (Int64(Buf[Off + 10]) shl 40)
      or (Int64(Buf[Off + 11]) shl 32)
      or (Int64(Buf[Off + 12]) shl 24)
      or (Int64(Buf[Off + 13]) shl 16)
      or (Int64(Buf[Off + 14]) shl 8)
      or Int64(Buf[Off + 15]);

    // 2-byte frame samples
    FSeekTable[i].FrameSamples := Word(Buf[Off + 16] shl 8 or Buf[Off + 17]);

    if FSeekTable[i].SampleNumber = -1 then
      Placeholder := True
    else
    begin
      if Placeholder
        or (FSeekTable[i].SampleNumber <= LastSample)
        or (FSeekTable[i].StreamOffset < 0)
        or (FSeekTable[i].FrameSamples = 0) then
        Exit;
      LastSample := FSeekTable[i].SampleNumber;
    end;
    Inc(Off, 18);
  end;

  Result := True;
end;

function TFLACStreamDecoder.SkipMetaBlock(BlockLen: Cardinal): Boolean;
begin
  if BlockLen > FStream.Size - FStream.Position then
    Exit(False);
  Result := FStream.Seek(BlockLen, SoCurrent) >= 0;
end;

function TFLACStreamDecoder.ParseComments(BlockLen: Cardinal): Boolean;
var
  Data: TBytes;
  Position, Count, LengthValue: Integer;
  Text, MaskText: string;
  Mask: UInt64;

  function ReadLength(out Value: Integer): Boolean;
  var
    N: Cardinal;
  begin
    Result := Position <= Length(Data) - 4;
    if not Result then
      Exit;
    N :=
      Cardinal(Data[Position])
      or (Cardinal(Data[Position + 1]) shl 8)
      or (Cardinal(Data[Position + 2]) shl 16)
      or (Cardinal(Data[Position + 3]) shl 24);
    Inc(Position, 4);
    Result := N <= Cardinal(Length(Data) - Position);
    Value := N;
  end;

begin
  Result := False;
  SetLength(Data, BlockLen);
  if FStream.Read(Data[0], BlockLen) <> Integer(BlockLen) then
    Exit;
  Position := 0;
  if not ReadLength(LengthValue) then
    Exit;
  Inc(Position, LengthValue);
  if not ReadLength(Count) then
    Exit;
  if Count > (Length(Data) - Position) div 4 then
    Exit;
  for var i := 1 to Count do
  begin
    if not ReadLength(LengthValue) then
      Exit;
    Text := TEncoding.UTF8.GetString(Data, Position, LengthValue);
    Inc(Position, LengthValue);
    if SameText(Copy(Text, 1, Length('WAVEFORMATEXTENSIBLE_CHANNEL_MASK=')), 'WAVEFORMATEXTENSIBLE_CHANNEL_MASK=') then
    begin
      MaskText := Copy(Text, Length('WAVEFORMATEXTENSIBLE_CHANNEL_MASK=') + 1, MaxInt);
      if SameText(Copy(MaskText, 1, 2), '0x') then
        MaskText := '$' + Copy(MaskText, 3, MaxInt);
      if not TryStrToUInt64(MaskText, Mask) or (Mask > $3FFFF) then
        Exit;
      if FHasChannelMask and (FChannelMask <> Mask) then
        Exit;
      FChannelMask := Mask;
      FHasChannelMask := True;
    end;
  end;
  if Position <> Length(Data) then
    Exit;
  if FChannelMask <> 0 then
  begin
    Count := 0;
    for var i := 0 to 17 do
      Inc(Count, Ord(FChannelMask and (Cardinal(1) shl i) <> 0));
    if Count > FStreamInfo.Channels then
      Exit;
  end;
  Result := True;
end;

function TFLACStreamDecoder.ReadMetadataBlocks: Boolean;
var
  Hdr: array[0..3] of Byte;
  LastBlock: Boolean;
  BlockType: Byte;
  BlockLen: Cardinal;
  GotStreamInfo: Boolean;
begin
  Result := False;
  GotStreamInfo := False;

  repeat
    if FStream.Read(Hdr, 4) <> 4 then
      Exit;

    LastBlock := (Hdr[0] shr 7) = 1;
    BlockType := Hdr[0] and $7F;
    BlockLen := (Cardinal(Hdr[1]) shl 16) or (Cardinal(Hdr[2]) shl 8) or Hdr[3];

    if (BlockLen > FStream.Size - FStream.Position) or (BlockType = 127) then
      Exit;
    if not GotStreamInfo and (BlockType <> FLAC_META_STREAMINFO) then
      Exit;
    case BlockType of
      FLAC_META_STREAMINFO:
        begin
          if GotStreamInfo then
            Exit;
          if not ParseStreamInfo(BlockLen) then
            Exit;
          if (FStreamInfo.MinBlockSize < 16) or (FStreamInfo.MaxBlockSize < FStreamInfo.MinBlockSize) then
            Exit;
          GotStreamInfo := True;
        end;
      FLAC_META_SEEKTABLE:
        if not ParseSeekTable(BlockLen) then
          Exit;
      FLAC_META_VORBIS_COMMENT:
        if (BlockLen < 8) or not ParseComments(BlockLen) then
          Exit;
    else
      // PADDING, APPLICATION, VORBIS_COMMENT, CUESHEET, PICTURE — skip
      if not SkipMetaBlock(BlockLen) then
        Exit;
    end;
  until LastBlock;

  Result := GotStreamInfo;
end;

// ---------------------------------------------------------------------------
// Frame buffer helpers
// ---------------------------------------------------------------------------

function TFLACStreamDecoder.FillFrameBuffer: Boolean;
var
  ReadLen: Integer;
  Got: Integer;
begin
  Result := False;

  // Grow buffer if needed
  if Length(FFrameBuf) < FRAME_BUF_CHUNK then
    SetLength(FFrameBuf, FRAME_BUF_CHUNK);

  // How much room is available?
  ReadLen := Length(FFrameBuf) - FFrameBufSize;
  if ReadLen <= 0 then
  begin
    // Buffer full — shouldn't happen normally; try growing
    if Length(FFrameBuf) >= FRAME_BUF_MAX then
      Exit;
    SetLength(FFrameBuf, Length(FFrameBuf) * 2);
    ReadLen := Length(FFrameBuf) - FFrameBufSize;
  end;

  Got := FStream.Read(FFrameBuf[FFrameBufSize], ReadLen);
  if Got <= 0 then
    Exit;
  Inc(FFrameBufSize, Got);
  Result := True;
end;

// ---------------------------------------------------------------------------
// Decode
// ---------------------------------------------------------------------------

function TFLACStreamDecoder.Decode(var Buffer: TAudioBuffer): TAudioDecodeResult;
var
  FrameBytes: Integer;
  Header: TFLACFrameHeader;
  FirstSample: Int64;
  Raw: TFLACRawSamples;
  RawPointer: PFLACRawSamples;
begin
  Buffer := nil;
  if not FReady then
    Exit(AdrError);
  if FFrameBufSize = 0 then
    if not FillFrameBuffer then
    begin
      if ((FStreamInfo.TotalSamples > 0) and (FSamplesDecoded <> FStreamInfo.TotalSamples)) or not FinishHash then
        Exit(AdrCorrupted);
      Exit(AdrEndOfStream);
    end;
  RawPointer := nil;
  if FHashActive then
    RawPointer := @Raw;
  repeat
    if FLACDecodeFrame(@FFrameBuf[0], FFrameBufSize, FStreamInfo, Header, Buffer, FrameBytes, RawPointer) then
    begin
      if (Header.SampleRate <> FStreamInfo.SampleRate)
        or (Header.Channels <> FStreamInfo.Channels)
        or (Header.BitsPerSample <> FStreamInfo.BitsPerSample)
        or (Header.BlockSize > FStreamInfo.MaxBlockSize) then
        Exit(AdrCorrupted);
      if Header.BlockingStrategy = 1 then
        FirstSample := Header.SampleOrFrameNumber
      else
        FirstSample := Header.SampleOrFrameNumber * FStreamInfo.MaxBlockSize;
      if (FirstSample <> FSamplesDecoded)
        or ((FStreamInfo.TotalSamples > 0) and (FSamplesDecoded + Header.BlockSize > FStreamInfo.TotalSamples)) then
        Exit(AdrCorrupted);
      Dec(FFrameBufSize, FrameBytes);
      if FFrameBufSize > 0 then
        Move(FFrameBuf[FrameBytes], FFrameBuf[0], FFrameBufSize);
      if FHashActive then
        UpdateHash(Raw, Header.BlockSize);
      Inc(FSamplesDecoded, Header.BlockSize);
      if (FStreamInfo.TotalSamples > 0) and (FSamplesDecoded = FStreamInfo.TotalSamples) then
      begin
        if (FFrameBufSize <> 0) or (FStream.Position <> FStream.Size) or not FinishHash then
          Exit(AdrCorrupted);
      end
      else if (FFrameBufSize = 0) and (FStream.Position = FStream.Size) then
      begin
        if ((FStreamInfo.TotalSamples > 0) and (FSamplesDecoded <> FStreamInfo.TotalSamples)) or not FinishHash then
          Exit(AdrCorrupted);
      end;
      Exit(AdrOK);
    end;
    // Never resynchronise by dropping bytes: that can turn corrupt input into
    // a silent gap and report success. Read more only for a split input frame.
    if (FStreamInfo.MaxFrameSize > 0) and (FFrameBufSize >= Integer(FStreamInfo.MaxFrameSize)) then
      Exit(AdrCorrupted);
    if not FillFrameBuffer then
      Exit(AdrCorrupted);
  until False;
end;

// ---------------------------------------------------------------------------
// Seek
// ---------------------------------------------------------------------------

function TFLACStreamDecoder.SeekToSample(SampleIndex: Int64): Boolean;
var
  i: Integer;
  BestPoint: Integer;
  BestSample: Int64;
  StreamOff: Int64;
begin
  Result := False;
  if not FReady then
    Exit;

  // Use seek table if available
  BestPoint := -1;
  BestSample := -1;

  for i := 0 to High(FSeekTable) do
  begin
    var SP := FSeekTable[i].SampleNumber;
    if (SP <> Int64($FFFFFFFFFFFFFFFF)) and (SP <= SampleIndex) then
    begin
      if SP > BestSample then
      begin
        BestSample := SP;
        BestPoint := i;
      end;
    end;
  end;

  if BestPoint >= 0 then
    StreamOff := FFirstFrameOffset + FSeekTable[BestPoint].StreamOffset
  else
    StreamOff := FFirstFrameOffset; // seek from beginning

  try
    FStream.Seek(StreamOff, SoBeginning);
  except
    Exit;
  end;

  FFrameBufSize := 0;
  FSamplesDecoded := BestSample;
  if BestSample < 0 then
    FSamplesDecoded := 0;
  if FSamplesDecoded = 0 then
    ResetHash
  else
  begin
    FHashActive := False;
    FMD5Verified := False;
  end;

  // If SampleIndex > seek point, we must decode frames until we reach it.
  // For Phase 2 implementation we stop at the seek point and let the caller
  // handle the intra-block offset. Full sample-accurate seek can be added later.

  Result := True;
end;

end.

