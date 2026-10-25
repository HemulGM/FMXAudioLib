unit FMXAudio.Codec.FLACBitReader;

{
  FMXAudio.Codec.FLACBitReader.pas - FLAC-specific bit-reader helpers

  Thin layer on top of FMXAudio.Codec.AudioBitReader that adds:
    - UTF-8 encoded integer reading (FLAC frame/sample numbers, up to 36 bits)
    - CRC-8/CRC-16 accumulation during reading
    - Convenience re-exports of commonly used FMXAudio.Codec.AudioBitReader functions

  All FLAC bitstream data is MSB-first (boMSBFirst).

  License: CC0 1.0 Universal (Public Domain)
  https://creativecommons.org/publicdomain/zero/1.0/
}

{$POINTERMATH ON}

interface

uses
  FMXAudio.Codec.AudioTypes, FMXAudio.Codec.AudioBitReader,
  FMXAudio.Codec.AudioCRC;

// Read N bits MSB-first and advance.
function FBrRead(var Br: TAudioBitReader; N: Integer): Cardinal; inline;

// Read signed N-bit value MSB-first.
function FBrReadSigned(var Br: TAudioBitReader; N: Integer): Int64; inline;

// Skip N bits.
procedure FBrSkip(var Br: TAudioBitReader; N: Integer); inline;

// Align to byte boundary.
procedure FBrAlign(var Br: TAudioBitReader); inline;

// Read unary (count leading zeros, consume terminating 1).
function FBrUnary(var Br: TAudioBitReader): Cardinal; inline;

// Read Rice-signed residual with parameter K.
function FBrRiceSigned(var Br: TAudioBitReader; K: Integer): Int64; inline;

function FLACReadUTF8Int(Buf: PByte; var BytePos: Integer; BufLen: Integer; out Value: Int64): Boolean;

// Read one byte from Buf at BytePos, update Crc8, advance BytePos.
function FBrReadByteCRC8(Buf: PByte; var BytePos: Integer; var Crc8: Byte): Byte;

// Read one byte, update Crc16.
function FBrReadByteCRC16(Buf: PByte; var BytePos: Integer; var Crc16: Word): Byte;

implementation

function FBrRead(var Br: TAudioBitReader; N: Integer): Cardinal;
begin
  Result := BrReadMSB(Br, N);
end;

function FBrReadSigned(var Br: TAudioBitReader; N: Integer): Int64;
begin
  if N = 0 then
    Exit(0);
  if N <= 32 then
    Exit(BrReadSignedMSB(Br, N));
  if N <> 33 then
  begin
    Br.Pos := Br.Limit + 1;
    Exit(0)
  end;
  Result := BrReadMSB(Br, 1);
  Result := (Result shl 32) or BrReadMSB(Br, 32);
  if (Result and (Int64(1) shl 32)) <> 0 then
    Dec(Result, Int64(1) shl 33);
end;

procedure FBrSkip(var Br: TAudioBitReader; N: Integer);
begin
  BrSkip(Br, N);
end;

procedure FBrAlign(var Br: TAudioBitReader);
begin
  BrByteAlign(Br);
end;

function FBrUnary(var Br: TAudioBitReader): Cardinal;
begin
  Result := BrReadUnary(Br);
end;

function FBrRiceSigned(var Br: TAudioBitReader; K: Integer): Int64;
var
  Value: UInt64;
begin
  Value := UInt64(BrReadUnary(Br)) shl K;
  if K > 0 then
    Value := Value or BrReadMSB(Br, K);
  Result := Int64(Value shr 1);
  if Odd(Value) then
    Result := -Result - 1;
end;

function FLACReadUTF8Int(Buf: PByte; var BytePos: Integer; BufLen: Integer; out Value: Int64): Boolean;
var
  First: Byte;
  ExtraBytes: Integer;
  i: Integer;
  B: Byte;
begin
  Result := False;
  Value := 0;

  if BytePos >= BufLen then
    Exit;
  First := (Buf + BytePos)^;
  Inc(BytePos);

  if (First and $80) = 0 then
  begin
    // 0xxxxxxx — 7 bits, 1 byte
    Value := First;
    Result := True;
    Exit;
  end;

  // Determine byte count from leading ones:
  // 110xxxxx = 2 bytes (11 bits)
  // 1110xxxx = 3 bytes (16 bits)
  // 11110xxx = 4 bytes (21 bits)
  // 111110xx = 5 bytes (26 bits)
  // 1111110x = 6 bytes (31 bits)
  // 11111110 = 7 bytes (36 bits)
  if (First and $FE) = $FC then
    ExtraBytes := 5 // 1111110x
  else if First = $FE then
    ExtraBytes := 6 // 11111110 (36-bit)
  else if (First and $FC) = $F8 then
    ExtraBytes := 4 // 111110xx
  else if (First and $F8) = $F0 then
    ExtraBytes := 3 // 11110xxx
  else if (First and $F0) = $E0 then
    ExtraBytes := 2 // 1110xxxx
  else if (First and $E0) = $C0 then
    ExtraBytes := 1 // 110xxxxx
  else
    Exit; // invalid leading byte

  if BytePos + ExtraBytes > BufLen then
    Exit;

  // Extract data bits from the first byte
  case ExtraBytes of
    1:
      Value := First and $1F;
    2:
      Value := First and $0F;
    3:
      Value := First and $07;
    4:
      Value := First and $03;
    5:
      Value := First and $01;
    6:
      Value := 0; // 11111110: no data bits in first byte
  end;

  // Read continuation bytes (each contributes 6 bits)
  for i := 1 to ExtraBytes do
  begin
    B := (Buf + BytePos)^;
    Inc(BytePos);
    if (B and $C0) <> $80 then
      Exit; // not a continuation byte
    Value := (Value shl 6) or (B and $3F);
  end;

  case ExtraBytes of
    1:
      Result := Value >= $80;
    2:
      Result := Value >= $800;
    3:
      Result := Value >= $10000;
    4:
      Result := Value >= $200000;
    5:
      Result := Value >= $4000000;
    6:
      Result := Value >= $80000000;
  end;
end;

function FBrReadByteCRC8(Buf: PByte; var BytePos: Integer; var Crc8: Byte): Byte;
begin
  Result := (Buf + BytePos)^;
  Inc(BytePos);
  Crc8 := Crc8Update(Crc8, @Result, 1);
end;

function FBrReadByteCRC16(Buf: PByte; var BytePos: Integer; var Crc16: Word): Byte;
begin
  Result := (Buf + BytePos)^;
  Inc(BytePos);
  Crc16 := Crc16Update(Crc16, @Result, 1);
end;

end.

