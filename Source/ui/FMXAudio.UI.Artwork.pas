unit FMXAudio.UI.Artwork;

interface

uses
  System.SysUtils, System.Classes;

const
  AUDIO_ARTWORK_MAX_BYTES = 16 * 1024 * 1024;

// Reads local embedded PNG/JPEG without decoding audio or changing Stream.Position.
// Front cover is preferred; malformed/unsupported tags produce no artwork.
function ReadAudioArtwork(Stream: TStream): TBytes;

function TryReadAudioArtwork(const FileName: string; out Data: TBytes): Boolean;

implementation

uses
  System.Math, System.NetEncoding;

const
  MAX_TAG = 32 * 1024 * 1024;
  MAX_READ = 64 * 1024 * 1024;

type
  TArtworkReader = class
  private
    FStream: TStream;
    FData: TBytes;
    FScore, FBoxes: Integer;
    FRead: Int64;
    function ReadBytes(Count: Int64): TBytes;
    procedure Offer(const Bytes: TBytes; Offset, Count, PictureType: Integer);
    procedure Picture(const Bytes: TBytes);
    procedure Comments(const Bytes: TBytes; Offset: Integer);
    procedure ID3(EndPosition: Int64);
    procedure FLAC;
    procedure MP4(EndPosition: Int64; Depth: Integer; InCover: Boolean);
    procedure Ogg;
    procedure RIFF(BigEndian: Boolean);
    procedure APE;
    procedure ASF(EndPosition: Int64; Depth: Integer);
    procedure ASFAttributes(const Bytes: TBytes; Extended: Boolean);
  public
    constructor Create(Stream: TStream);
    function Execute: TBytes;
  end;

function Fits(const B: TBytes; P, N: Int64): Boolean;
begin
  Result := (P >= 0) and (N >= 0) and (P <= Length(B)) and (N <= Length(B) - P);
end;

function Match(const B: TBytes; P: Integer; const Text: AnsiString): Boolean;
begin
  Result := Fits(B, P, Length(Text));
  if Result then
    for var I := 1 to Length(Text) do
      if B[P + I - 1] <> Ord(Text[I]) then
        Exit(False);
end;

function Number(const B: TBytes; P, N: Integer; BigEndian: Boolean): UInt64;
begin
  if not Fits(B, P, N) or (N > 8) then
    raise EReadError.Create('Truncated artwork tag');
  Result := 0;
  for var I := 0 to N - 1 do
    if BigEndian then
      Result := (Result shl 8) or B[P + I]
    else
      Result := Result or (UInt64(B[P + I]) shl (I * 8));
end;

function SyncSafe(const B: TBytes; P: Integer): Integer;
begin
  if not Fits(B, P, 4) then
    raise EReadError.Create('Truncated ID3 length');
  Result := 0;
  for var I := 0 to 3 do
  begin
    if B[P + I] >= 128 then
      raise EReadError.Create('Invalid ID3 length');
    Result := (Result shl 7) or B[P + I];
  end;
end;

function Unsync(const Bytes: TBytes): TBytes;
var
  I, N: Integer;
begin
  SetLength(Result, Length(Bytes));
  I := 0;
  N := 0;
  while I < Length(Bytes) do
  begin
    Result[N] := Bytes[I];
    Inc(N);
    if (Bytes[I] = $FF) and (I + 1 < Length(Bytes)) and (Bytes[I + 1] = 0) then
      Inc(I);
    Inc(I);
  end;
  SetLength(Result, N);
end;

// UTF-16 terminators are aligned to the start of the description, not the tag.
function AfterText(const B: TBytes; P: Integer; Wide: Boolean): Integer;
var
  Step: Integer;
begin
  Step := 1 + Ord(Wide);
  while Fits(B, P, Step) do
  begin
    if (B[P] = 0) and (not Wide or (B[P + 1] = 0)) then
      Exit(P + Step);
    Inc(P, Step);
  end;
  Result := Length(B);
end;

constructor TArtworkReader.Create(Stream: TStream);
begin
  inherited Create;
  FStream := Stream;
end;

function TArtworkReader.ReadBytes(Count: Int64): TBytes;
begin
  if (Count < 0) or (Count > MAX_TAG) or (Count > FStream.Size - FStream.Position) or (FRead + Count > MAX_READ) then
    raise EReadError.Create('Artwork tag exceeds bounds');
  Inc(FRead, Count);
  SetLength(Result, Count);
  if Count > 0 then
    FStream.ReadBuffer(Result[0], Count);
end;

procedure TArtworkReader.Offer(const Bytes: TBytes; Offset, Count, PictureType: Integer);
var
  Score: Integer;
begin
  if not Fits(Bytes, Offset, Count) or (Count > AUDIO_ARTWORK_MAX_BYTES) then
    Exit;
  if not ((Count >= 8) and Match(Bytes, Offset, #137'PNG'#13#10#26#10))
    and not ((Count >= 3) and (Bytes[Offset] = $FF) and (Bytes[Offset + 1] = $D8)
    and (Bytes[Offset + 2] = $FF)) then
    Exit;
  if PictureType = 3 then
    Score := 100
  else if PictureType in [1, 2] then
    Score := 1
  else
    Score := 10;
  if Score <= FScore then
    Exit;
  FData := Copy(Bytes, Offset, Count);
  FScore := Score;
end;

procedure TArtworkReader.Picture(const Bytes: TBytes);
var
  P: Int64;
  PictureType: Integer;
begin
  // FLAC PICTURE / Vorbis METADATA_BLOCK_PICTURE, all integers big endian.
  PictureType := Number(Bytes, 0, 4, True);
  P := 8 + Int64(Number(Bytes, 4, 4, True)); // MIME
  P := P + 4 + Int64(Number(Bytes, P, 4, True)); // Description
  if not Fits(Bytes, P, 20) then
    Exit; // width, height, depth, colors, data size
  Offer(Bytes, P + 20, Number(Bytes, P + 16, 4, True), PictureType);
end;

procedure TArtworkReader.Comments(const Bytes: TBytes; Offset: Integer);
var
  P, N, Count: Int64;
  Text, Key: string;
  EqualAt: Integer;
  Decoded: TBytes;
begin
  P := Offset + 4 + Int64(Number(Bytes, Offset, 4, False));
  Count := Number(Bytes, P, 4, False);
  Inc(P, 4);
  if Count > 100000 then
    Exit;
  for var I := 1 to Count do
  begin
    N := Number(Bytes, P, 4, False);
    Inc(P, 4);
    if not Fits(Bytes, P, N) then
      Exit;
    // Decode base64 only for the two artwork fields.
    EqualAt := 0;
    while (EqualAt < Min(N, 64)) and (Bytes[P + EqualAt] <> Ord('=')) do
      Inc(EqualAt);
    Key := TEncoding.ASCII.GetString(Bytes, P, EqualAt);
    if (EqualAt < N) and (Bytes[P + EqualAt] = Ord('='))
      and (SameText(Key, 'METADATA_BLOCK_PICTURE') or SameText(Key, 'COVERART')) then
    begin
      Text := TEncoding.ASCII.GetString(Bytes, P + EqualAt + 1, N - EqualAt - 1);
      try
        Decoded := TNetEncoding.Base64.DecodeStringToBytes(Text);
        if SameText(Key, 'METADATA_BLOCK_PICTURE') then
          Picture(Decoded)
        else
          Offer(Decoded, 0, Length(Decoded), 0);
      except
        on E: EConvertError do
          ; // A later comment can still contain a valid cover.
        on E: EReadError do
          ;
      end;
    end;
    Inc(P, N);
  end;
end;

procedure TArtworkReader.ID3(EndPosition: Int64);
var
  H, Tag, Frame: TBytes;
  Version, Flags, P, HeaderSize, N, FormatFlags, Start, Encoding, PictureType: Integer;
  TagEnd: Int64;
  IsPicture: Boolean;
begin
  H := ReadBytes(10);
  if not Match(H, 0, 'ID3') or not (H[3] in [2, 3, 4]) then
    Exit;
  Version := H[3];
  Flags := H[5];
  N := SyncSafe(H, 6);
  TagEnd := FStream.Position + N;
  if (TagEnd > EndPosition) or (N > MAX_TAG) then
    Exit;
  Tag := ReadBytes(N);
  // v2.3 frame sizes describe the de-unsynchronised tag. v2.4 sizes describe
  // stored frame data, so de-unsynchronise each frame after reading its size.
  if (Version < 4) and ((Flags and $80) <> 0) then
    Tag := Unsync(Tag);
  if (Version = 2) and ((Flags and $40) <> 0) then
    Exit; // Compressed tag.
  P := 0;
  if (Version >= 3) and ((Flags and $40) <> 0) then
  begin
    if Version = 4 then
      P := SyncSafe(Tag, 0)
    else
      P := 4 + Int64(Number(Tag, 0, 4, True));
    if P < 4 then
      Exit;
  end;
  HeaderSize := 10;
  if Version = 2 then
    HeaderSize := 6;
  while Fits(Tag, P, HeaderSize) do
  begin
    if Tag[P] = 0 then
      Break;
    FormatFlags := 0;
    if Version = 2 then
    begin
      N := Number(Tag, P + 3, 3, True);
      IsPicture := Match(Tag, P, 'PIC');
    end
    else
    begin
      if Version = 4 then
        N := SyncSafe(Tag, P + 4)
      else
        N := Number(Tag, P + 4, 4, True);
      FormatFlags := Tag[P + 9];
      IsPicture := Match(Tag, P, 'APIC');
    end;
    Inc(P, HeaderSize);
    if not Fits(Tag, P, N) or (N = 0) then
      Break;
    if IsPicture then
    begin
      if ((Version = 3) and ((FormatFlags and $C0) <> 0))
        or ((Version = 4) and ((FormatFlags and $0C) <> 0)) then
        IsPicture := False;
      if IsPicture then
      begin
        Frame := Copy(Tag, P, N);
        if (Version = 4) and (((FormatFlags and 2) <> 0) or ((Flags and $80) <> 0)) then
          Frame := Unsync(Frame);
        Start := 0;
        if ((Version = 3) and ((FormatFlags and $20) <> 0))
          or ((Version = 4) and ((FormatFlags and $40) <> 0)) then
          Inc(Start);
        if (Version = 4) and ((FormatFlags and 1) <> 0) then
          Inc(Start, 4);
        if Fits(Frame, Start, 1) then
        begin
          Encoding := Frame[Start];
          Inc(Start);
          if Version = 2 then
            Inc(Start, 3)
          else
            Start := AfterText(Frame, Start, False);
          if (Encoding in [0..3]) and Fits(Frame, Start, 1) then
          begin
            PictureType := Frame[Start];
            Start := AfterText(Frame, Start + 1, Encoding in [1, 2]);
            Offer(Frame, Start, Length(Frame) - Start, PictureType);
          end;
        end;
      end;
    end;
    Inc(P, N);
  end;
  FStream.Position := TagEnd;
  if (Version = 4) and ((Flags and $10) <> 0) and (EndPosition - TagEnd >= 10) then
    FStream.Position := TagEnd + 10;
end;

procedure TArtworkReader.FLAC;
var
  H, B: TBytes;
  N: Integer;
begin
  repeat
    H := ReadBytes(4);
    N := Number(H, 1, 3, True);
    if N > FStream.Size - FStream.Position then
      Exit;
    case H[0] and $7F of
      6:
        begin
          B := ReadBytes(N);
          Picture(B);
        end;
      4:
        begin
          B := ReadBytes(N);
          Comments(B, 0);
        end;
    else
      FStream.Seek(N, soCurrent);
    end;
  until ((H[0] and $80) <> 0) or (FScore = 100);
end;

procedure TArtworkReader.MP4(EndPosition: Int64; Depth: Integer; InCover: Boolean);
var
  H, B: TBytes;
  Start, BoxEnd, Size: Int64;
  Size64: UInt64;
begin
  if Depth > 8 then
    Exit;
  while EndPosition - FStream.Position >= 8 do
  begin
    Inc(FBoxes);
    if FBoxes > 100000 then
      Exit;
    Start := FStream.Position;
    H := ReadBytes(8);
    Size := Number(H, 0, 4, True);
    if Size = 1 then
    begin
      B := ReadBytes(8);
      Size64 := Number(B, 0, 8, True);
      if Size64 > UInt64(EndPosition - Start) then
        Exit;
      Size := Size64;
    end
    else if Size = 0 then
      Size := EndPosition - Start;
    if (Size < FStream.Position - Start) or (Size > EndPosition - Start) then
      Exit;
    BoxEnd := Start + Size;
    if InCover and Match(H, 4, 'data') and (BoxEnd - FStream.Position >= 8)
      and (BoxEnd - FStream.Position - 8 <= AUDIO_ARTWORK_MAX_BYTES) then
    begin
      ReadBytes(8); // Type and locale; verify actual PNG/JPEG signature below.
      B := ReadBytes(BoxEnd - FStream.Position);
      Offer(B, 0, Length(B), 3);
    end
    else if Match(H, 4, 'moov') or Match(H, 4, 'udta') or Match(H, 4, 'ilst')
      or Match(H, 4, 'covr') then
      MP4(BoxEnd, Depth + 1, Match(H, 4, 'covr'))
    else if Match(H, 4, 'meta') and (BoxEnd - FStream.Position >= 4) then
    begin
      FStream.Seek(4, soCurrent);
      MP4(BoxEnd, Depth + 1, False);
    end;
    FStream.Position := BoxEnd;
    if FScore = 100 then
      Exit;
  end;
end;

procedure TArtworkReader.Ogg;
var
  H, Lacing, B, Packet: TBytes;
  Buffer: TMemoryStream;
  Serial: Cardinal;
  Selected, Speex, OggFLAC: Boolean;
  PacketCount, Size, P: Integer;
begin
  Buffer := TMemoryStream.Create;
  try
    Selected := False;
    Serial := 0;
    PacketCount := 0;
    Speex := False;
    OggFLAC := False;
    for var Page := 0 to 1023 do
    begin
      H := ReadBytes(27);
      if not Match(H, 0, 'OggS') or (H[4] <> 0) then
        Exit;
      Lacing := ReadBytes(H[26]);
      Size := 0;
      for var Segment in Lacing do
        Inc(Size, Segment);
      B := ReadBytes(Size);
      if not Selected then
      begin
        Serial := Number(H, 14, 4, False);
        Selected := True;
      end;
      if Number(H, 14, 4, False) <> Serial then
        Continue;
      if (Buffer.Size = 0) and ((H[5] and 1) <> 0) then
        Exit;
      P := 0;
      for var Segment in Lacing do
      begin
        if Buffer.Size + Segment > MAX_TAG then
          Exit;
        if Segment > 0 then
          Buffer.WriteBuffer(B[P], Segment);
        Inc(P, Segment);
        if Segment = 255 then
          Continue;
        SetLength(Packet, Buffer.Size);
        if Length(Packet) > 0 then
          Move(Buffer.Memory^, Packet[0], Length(Packet));
        Buffer.Size := 0;
        Inc(PacketCount);
        if PacketCount = 1 then
        begin
          Speex := Match(Packet, 0, 'Speex   ');
          OggFLAC := Match(Packet, 0, #127'FLAC');
        end;
        if Match(Packet, 0, #3'vorbis') then
        begin
          Comments(Packet, 7);
          Exit;
        end;
        if Match(Packet, 0, 'OpusTags') then
        begin
          Comments(Packet, 8);
          Exit;
        end;
        if OggFLAC and (PacketCount > 1) and (Length(Packet) >= 4) then
        begin
          if (Packet[0] and $7F) = 6 then
            Picture(Copy(Packet, 4, Length(Packet) - 4));
          if (Packet[0] and $7F) = 4 then
            Comments(Packet, 4);
          if ((Packet[0] and $80) <> 0) or (FScore = 100) then
            Exit;
        end;
        if Speex and (PacketCount = 2) and (Length(Packet) >= 8) then
        begin
          // Speex uses the same vendor/comments layout without a signature.
          Comments(Packet, 0);
          Exit;
        end;
        if (not OggFLAC and (PacketCount >= 3)) or (PacketCount >= 128) then
          Exit;
      end;
    end;
  finally
    Buffer.Free;
  end;
end;

procedure TArtworkReader.ASFAttributes(const Bytes: TBytes; Extended: Boolean);
var
  Count, P, NameSize, ValueSize, ValueType, Start: Int64;
  Name: string;
  B: TBytes;
begin
  Count := Number(Bytes, 0, 2, False);
  P := 2;
  for var I := 1 to Count do
  begin
    if Extended then
    begin
      NameSize := Number(Bytes, P, 2, False);
      Inc(P, 2);
      if not Fits(Bytes, P, NameSize) or Odd(NameSize) then
        Exit;
      Name := TEncoding.Unicode.GetString(Bytes, P, NameSize).TrimRight([#0]);
      Inc(P, NameSize);
      ValueType := Number(Bytes, P, 2, False);
      ValueSize := Number(Bytes, P + 2, 2, False);
      Inc(P, 4);
    end
    else
    begin
      NameSize := Number(Bytes, P + 4, 2, False);
      ValueType := Number(Bytes, P + 6, 2, False);
      ValueSize := Number(Bytes, P + 8, 4, False);
      Inc(P, 12);
      if not Fits(Bytes, P, NameSize) or Odd(NameSize) then
        Exit;
      Name := TEncoding.Unicode.GetString(Bytes, P, NameSize).TrimRight([#0]);
      Inc(P, NameSize);
    end;
    if not Fits(Bytes, P, ValueSize) then
      Exit;
    if (ValueType = 1) and SameText(Name, 'WM/Picture') then
    begin
      B := Copy(Bytes, P, ValueSize);
      ValueSize := Number(B, 1, 4, False);
      Start := AfterText(B, AfterText(B, 5, True), True);
      Offer(B, Start, ValueSize, B[0]);
      ValueSize := Length(B);
    end;
    Inc(P, ValueSize);
  end;
end;

procedure TArtworkReader.ASF(EndPosition: Int64; Depth: Integer);
const
  Header: TGUID = '{75B22630-668E-11CF-A6D9-00AA0062CE6C}';
  Extension: TGUID = '{5FBF03B5-A92E-11CF-8EE3-00C00C205365}';
  Extended: TGUID = '{D2D0A440-E307-11D2-97F0-00A0C95EA850}';
  Metadata: TGUID = '{C5F8CBEA-5BAF-4877-8467-AA8C44FA4CCA}';
  LibraryID: TGUID = '{44231C94-9498-49D1-A141-1D134E457054}';
var
  H, B: TBytes;
  ID: TGUID;
  Start, ObjectEnd: Int64;
  Size: UInt64;
begin
  if Depth > 4 then
    Exit;
  while EndPosition - FStream.Position >= 24 do
  begin
    Inc(FBoxes);
    if FBoxes > 100000 then
      Exit;
    Start := FStream.Position;
    H := ReadBytes(24);
    Move(H[0], ID, 16);
    Size := Number(H, 16, 8, False);
    if (Size < 24) or (Size > UInt64(EndPosition - Start)) then
      Exit;
    ObjectEnd := Start + Int64(Size);
    if IsEqualGUID(ID, Header) and (Size >= 30) then
    begin
      ReadBytes(6);
      ASF(ObjectEnd, Depth + 1);
    end
    else if IsEqualGUID(ID, Extension) and (Size >= 46) then
    begin
      ReadBytes(22);
      ASF(ObjectEnd, Depth + 1);
    end
    else if IsEqualGUID(ID, Extended) or IsEqualGUID(ID, Metadata) or IsEqualGUID(ID, LibraryID) then
    begin
      B := ReadBytes(ObjectEnd - FStream.Position);
      ASFAttributes(B, IsEqualGUID(ID, Extended));
    end;
    FStream.Position := ObjectEnd;
    if FScore = 100 then
      Exit;
  end;
end;

procedure TArtworkReader.RIFF(BigEndian: Boolean);
var
  H: TBytes;
  N: Int64;
begin
  ReadBytes(12);
  while FStream.Size - FStream.Position >= 8 do
  begin
    H := ReadBytes(8);
    N := Number(H, 4, 4, BigEndian);
    if N > FStream.Size - FStream.Position then
      Exit;
    var EndPosition := FStream.Position + N;
    if Match(H, 0, 'ID3 ') or Match(H, 0, 'id3 ') then
      ID3(EndPosition);
    FStream.Position := EndPosition + (N and 1);
    if FScore = 100 then
      Exit;
  end;
end;

procedure TArtworkReader.APE;
var
  H, B: TBytes;
  Footer, N, Count, P, ValueSize, Flags, Start: Int64;
  Key: string;
begin
  Footer := FStream.Size - 32;
  if Footer < 0 then
    Exit;
  if FStream.Size >= 128 then
  begin
    FStream.Position := FStream.Size - 128;
    H := ReadBytes(3);
    if Match(H, 0, 'TAG') then
      Dec(Footer, 128);
  end;
  if Footer < 0 then
    Exit;
  FStream.Position := Footer;
  H := ReadBytes(32);
  if not Match(H, 0, 'APETAGEX') then
    Exit;
  N := Number(H, 12, 4, False);
  Count := Number(H, 16, 4, False);
  if (N < 32) or (N > MAX_TAG) or (N > Footer + 32) or (Count > 100000) then
    Exit;
  FStream.Position := Footer + 32 - N;
  B := ReadBytes(N - 32);
  P := 0;
  for var I := 1 to Count do
  begin
    ValueSize := Number(B, P, 4, False);
    Flags := Number(B, P + 4, 4, False);
    Inc(P, 8);
    Start := P;
    P := AfterText(B, P, False);
    if not Fits(B, P, ValueSize) then
      Exit;
    Key := TEncoding.ASCII.GetString(B, Start, P - Start - 1);
    if ((Flags shr 1) and 3 = 1) and (SameText(Key, 'Cover Art (Front)')
      or SameText(Key, 'Cover Art (Back)')) then
    begin
      Start := AfterText(B, P, False); // Filename, zero terminated.
      Offer(B, Start, P + ValueSize - Start, IfThen(SameText(Key, 'Cover Art (Front)'), 3, 4));
    end;
    Inc(P, ValueSize);
  end;
end;

function TArtworkReader.Execute: TBytes;
var
  H: TBytes;
  Start: Int64;
begin
  try
    FStream.Position := 0;
    H := ReadBytes(Min(Int64(12), FStream.Size));
    FStream.Position := 0;
    if Match(H, 0, 'ID3') then
      ID3(FStream.Size);
    Start := FStream.Position;
    H := ReadBytes(Min(Int64(12), FStream.Size - Start));
    FStream.Position := Start;
    if Match(H, 0, 'fLaC') then
    begin
      FStream.Seek(4, soCurrent);
      FLAC;
    end
    else if Match(H, 0, 'OggS') then
      Ogg
    else if Match(H, 4, 'ftyp') or Match(H, 4, 'moov') or Match(H, 4, 'free') then
      MP4(FStream.Size, 0, False)
    else if Match(H, 0, 'RIFF') and Match(H, 8, 'WAVE') then
      RIFF(False)
    else if Match(H, 0, 'FORM') and (Match(H, 8, 'AIFF') or Match(H, 8, 'AIFC')) then
      RIFF(True);
    if Match(H, 0, #$30#$26#$B2#$75#$8E#$66#$CF#$11) then
      ASF(FStream.Size, 0);
    if FScore < 100 then
      APE;
  except
    on E: EReadError do
      ;
    on E: ERangeError do
      ;
    on E: EConvertError do
      ;
  end;
  Result := FData;
end;

function ReadAudioArtwork(Stream: TStream): TBytes;
var
  Saved: Int64;
  Reader: TArtworkReader;
begin
  if Stream = nil then
    Exit(nil);
  Saved := Stream.Position;
  Reader := TArtworkReader.Create(Stream);
  try
    Result := Reader.Execute;
  finally
    Reader.Free;
    Stream.Position := Saved;
  end;
end;

function TryReadAudioArtwork(const FileName: string; out Data: TBytes): Boolean;
var
  Stream: TFileStream;
begin
  Data := nil;
  try
    if not FileExists(FileName) then
      Exit(False);
    Stream := TFileStream.Create(FileName, fmOpenRead or fmShareDenyNone);
    try
      Data := ReadAudioArtwork(Stream);
    finally
      Stream.Free;
    end;
  except
    on E: EStreamError do
      Data := nil;
    on E: EOSError do
      Data := nil;
  end;
  Result := Length(Data) > 0;
end;

end.

