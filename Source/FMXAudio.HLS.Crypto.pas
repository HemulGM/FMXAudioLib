unit FMXAudio.HLS.Crypto;

interface
uses
  System.SysUtils;
type
  TAES128 = class
  private
    FExpanded: array[0..175] of Byte;
    FInverse: array[0..255] of Byte;
    procedure Block(const Input; var Output);
  public
    constructor Create(const Key: TBytes);
    function CBC(
        const Data, IV: TBytes;
        Padding: Boolean = False;
        CryptBlocks: Integer = 0;
        SkipBlocks: Integer = 0
    ): TBytes;
  end;
implementation
uses
  FMXAudio.Types;
function Multiply(A, B: Byte): Byte;
begin
  Result := 0;
  for var i := 0 to 7 do
  begin
    if B and 1 <> 0 then
      Result := Result xor A;
    if A and $80 <> 0 then
      A := (A shl 1) xor $1B
    else
      A := A shl 1;
    B := B shr 1;
  end;
end;

constructor TAES128.Create(const Key: TBytes);
var
  SBox: array[0..255] of Byte;
  Temp: array[0..15] of Byte;
  Power, Value, RCon, A: Byte;
  Offset: Integer;
begin
  inherited Create;
  if Length(Key) <> 16 then
    raise EPlayerFormat.Create('AES-128 key must have 16 bytes');
  for var i := 0 to 255 do
  begin
    Value := 0;
    if i <> 0 then
    begin
      Value := 1;
      Power := i;
      for var j := 0 to 7 do
      begin
        if (254 shr j) and 1 <> 0 then
          Value := Multiply(Value, Power);
        Power := Multiply(Power, Power);
      end;
    end;
    A := Value;
    for var j := 1 to 4 do
      A := A xor Byte((Value shl j) or (Value shr (8 - j)));
    A := A xor $63;
    SBox[i] := A;
    FInverse[A] := i;
  end;
  Move(Key[0], FExpanded[0], 16);
  RCon := 1;
  Offset := 16;
  while Offset < 176 do
  begin
    for var i := 0 to 3 do
      Temp[i] := FExpanded[Offset - 4 + i];
    if Offset mod 16 = 0 then
    begin
      A := Temp[0];
      Temp[0] := SBox[Temp[1]] xor RCon;
      Temp[1] := SBox[Temp[2]];
      Temp[2] := SBox[Temp[3]];
      Temp[3] := SBox[A];
      RCon := Multiply(RCon, 2);
    end;
    for var i := 0 to 3 do
    begin
      FExpanded[Offset] := FExpanded[Offset - 16] xor Temp[i];
      Inc(Offset);
    end;
  end;
end;
procedure TAES128.Block(const Input; var Output);
var
  State, Temp: array[0..15] of Byte;
  Round: Integer;
  A, B, C, D: Byte;
begin
  Move(Input, State[0], 16);
  for var i := 0 to 15 do
    State[i] := State[i] xor FExpanded[160 + i];
  for Round := 9 downto 0 do
  begin
    Temp := State;
    for var r := 0 to 3 do
      for var j := 0 to 3 do
        State[j * 4 + r] := FInverse[Temp[((j - r + 4) mod 4) * 4 + r]];
    for var i := 0 to 15 do
      State[i] := State[i] xor FExpanded[Round * 16 + i];
    if Round <> 0 then
      for var i := 0 to 3 do
      begin
        A := State[i * 4];
        B := State[i * 4 + 1];
        C := State[i * 4 + 2];
        D := State[i * 4 + 3];
        State[i * 4] := Multiply(A, 14) xor Multiply(B, 11) xor Multiply(C, 13) xor Multiply(D, 9);
        State[i * 4 + 1] := Multiply(A, 9) xor Multiply(B, 14) xor Multiply(C, 11) xor Multiply(D, 13);
        State[i * 4 + 2] := Multiply(A, 13) xor Multiply(B, 9) xor Multiply(C, 14) xor Multiply(D, 11);
        State[i * 4 + 3] := Multiply(A, 11) xor Multiply(B, 13) xor Multiply(C, 9) xor Multiply(D, 14);
      end;
  end;
  Move(State[0], Output, 16);
end;
function TAES128.CBC(const Data, IV: TBytes; Padding: Boolean; CryptBlocks, SkipBlocks: Integer): TBytes;
var
  Chain: array[0..15] of Byte;
  Offset, Phase, Pad: Integer;
begin
  if (Length(IV) <> 16) or (CryptBlocks < 0) or (SkipBlocks < 0) or ((CryptBlocks = 0) and (SkipBlocks <> 0)) then
    raise EPlayerFormat.Create('Invalid AES IV/pattern');
  if Padding and ((Length(Data) = 0) or (Length(Data) mod 16 <> 0)) then
    raise EPlayerFormat.Create('Invalid AES CBC ciphertext size');
  Result := Copy(Data);
  Move(IV[0], Chain[0], 16);
  Offset := 0;
  Phase := 0;
  while Offset + 16 <= Length(Data) do
  begin
    if (CryptBlocks = 0) or (Phase < CryptBlocks) then
    begin
      Block(Data[Offset], Result[Offset]);
      for var i := 0 to 15 do
        Result[Offset + i] := Result[Offset + i] xor Chain[i];
      Move(Data[Offset], Chain[0], 16);
    end;
    Inc(Offset, 16);
    if CryptBlocks <> 0 then
      Phase := (Phase + 1) mod (CryptBlocks + SkipBlocks);
  end;
  if Padding then
  begin
    Pad := Result[High(Result)];
    if (Pad < 1) or (Pad > 16) then
      raise EPlayerFormat.Create('Invalid AES CBC padding');
    for var i := Length(Result) - Pad to High(Result) do
      if Result[i] <> Pad then
        raise EPlayerFormat.Create('Invalid AES CBC padding');
    SetLength(Result, Length(Result) - Pad);
  end;
end;
end.
