unit FMXAudio.Codec.AudioCRC;

{$POINTERMATH ON}

interface

function Crc8Init: Byte; inline;

function Crc8Update(Crc: Byte; Data: PByte; Len: Integer): Byte;

function Crc8Calc(Data: PByte; Len: Integer): Byte;

function Crc16Init: Word; inline;

function Crc16Update(Crc: Word; Data: PByte; Len: Integer): Word;

function Crc16Calc(Data: PByte; Len: Integer): Word;

function CRC32OggInit: Cardinal; inline;

function CRC32OggUpdate(Crc: Cardinal; Data: PByte; Len: Integer): Cardinal;

function CRC32OggCalc(Data: PByte; Len: Integer): Cardinal;

implementation

var
  Table8: array[0..255] of Byte;
  Table16: array[0..255] of Word;
  Table32Ogg: array[0..255] of Cardinal;

procedure BuildTable8;
var
  i, j: Integer;
  Crc: Byte;
begin
  for i := 0 to 255 do
  begin
    Crc := Byte(i);
    for j := 0 to 7 do
      if (Crc and $80) <> 0 then
        Crc := Byte((Crc shl 1) xor $07)
      else
        Crc := Byte(Crc shl 1);
    Table8[i] := Crc;
  end;
end;

procedure BuildTable16;
// FLAC CRC-16: poly 0x8005, MSB-first (no reflection)
var
  i, j: Integer;
  Crc: Word;
begin
  for i := 0 to 255 do
  begin
    Crc := Word(i shl 8);
    for j := 0 to 7 do
      if (Crc and $8000) <> 0 then
        Crc := Word((Crc shl 1) xor $8005)
      else
        Crc := Word(Crc shl 1);
    Table16[i] := Crc;
  end;
end;

procedure BuildTable32Ogg;
// Ogg CRC-32: poly 0x04C11DB7, MSB-first (no reflection), init 0
var
  i, j: Integer;
  Crc: Cardinal;
begin
  for i := 0 to 255 do
  begin
    Crc := Cardinal(i) shl 24;
    for j := 0 to 7 do
      if (Crc and $80000000) <> 0 then
        Crc := Cardinal((Crc shl 1) xor $04C11DB7)
      else
        Crc := Cardinal(Crc shl 1);
    Table32Ogg[i] := Crc;
  end;
end;

function Crc8Init: Byte;
begin
  Result := 0;
end;

function Crc8Update(Crc: Byte; Data: PByte; Len: Integer): Byte;
var
  i: Integer;
begin
  for i := 0 to Len - 1 do
  begin
    Crc := Table8[Crc xor Data^];
    Inc(Data);
  end;
  Result := Crc;
end;

function Crc8Calc(Data: PByte; Len: Integer): Byte;
begin
  Result := Crc8Update(Crc8Init, Data, Len);
end;

function Crc16Init: Word;
begin
  Result := 0;
end;

function Crc16Update(Crc: Word; Data: PByte; Len: Integer): Word;
var
  i: Integer;
begin
  for i := 0 to Len - 1 do
  begin
    Crc := Word((Crc shl 8) xor Table16[(Crc shr 8) xor Data^]);
    Inc(Data);
  end;
  Result := Crc;
end;

function Crc16Calc(Data: PByte; Len: Integer): Word;
begin
  Result := Crc16Update(Crc16Init, Data, Len);
end;

function CRC32OggInit: Cardinal;
begin
  Result := 0;
end;

function CRC32OggUpdate(Crc: Cardinal; Data: PByte; Len: Integer): Cardinal;
var
  i: Integer;
begin
  for i := 0 to Len - 1 do
  begin
    Crc := Cardinal((Crc shl 8) xor Table32Ogg[(Crc shr 24) xor Data^]);
    Inc(Data);
  end;
  Result := Crc;
end;

function CRC32OggCalc(Data: PByte; Len: Integer): Cardinal;
begin
  Result := CRC32OggUpdate(CRC32OggInit, Data, Len);
end;

initialization
  BuildTable8;
  BuildTable16;
  BuildTable32Ogg;

end.

