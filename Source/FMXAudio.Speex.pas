//
// Copyright (C) 2003 Jean-Marc Valin
// Copyright (C) 1999-2003 Wimba S.A., All Rights Reserved.
// Copyright (C) 2008 Filip Navara
// Copyright (C) 2009-2010 Christoph Frцschl
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions
// are met:
//
// - Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//
// - Redistributions in binary form must reproduce the above copyright
// notice, this list of conditions and the following disclaimer in the
// documentation and/or other materials provided with the distribution.
//
// - Neither the name of the Xiph.org Foundation nor the names of its
// contributors may be used to endorse or promote products derived from
// this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// ``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE FOUNDATION OR
// CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
// EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
// PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
// PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF
// LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING
// NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
// SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
//

unit FMXAudio.Speex;

// Decoder-only Delphi port of NSpeex/JSpeex. No managed runtime or native library.
// Ogg is handled separately. Bad packets fail before publishing partial PCM.
{$Q-}
{$R-}

interface

uses
  System.SysUtils,
  FMXAudio.Bitstream;

type
  TSpeexSamples = TArray<Single>;

  TSpeexDecoder = class
  private
    FMode, FSize, FOrder, FSubSize, FExcIndex: Integer;
    FFirst: Boolean;
    FLow: TSpeexDecoder;
    FExc, FInnov, FOldLSP, FLPC, FMem, FHigh, FLowPCM, FQMF0, FQMF1, FPrevHigh: TSpeexSamples;
    FPi, FRMS: array[0..3] of Single;
    FRng: Cardinal;
    FVocOffset: Integer;
    FVocM1, FVocM2, FVocMean: Single;
    FBalance, FRatio, FSmoothLeft, FSmoothRight: Single;
    FHP0, FHP1: Single;
    FWideLow: Boolean;
    function Noise: Single;
    function Narrow(var Bits: TBitReader; out PCM: TSpeexSamples): Boolean;
    function Wide(var Bits: TBitReader; out PCM: TSpeexSamples): Boolean;
    procedure Inband(var Bits: TBitReader);
    procedure LSP(var Bits: TBitReader; Mode: Integer; out Values: TSpeexSamples);
    procedure Interpolate(const Values: TSpeexSamples; Sub: Integer; Margin: Single);
    procedure Shape(var Bits: TBitReader; var Values: TSpeexSamples; Offset, Size, Kind: Integer);
    function Excitation: TSpeexSamples;
    function Innovation: TSpeexSamples;
  public
    constructor Create(Mode: Integer);
    destructor Destroy; override;
    function Decode(var Bits: TBitReader; out PCM: TSpeexSamples): Boolean;
    procedure Stereo(var PCM: TSpeexSamples);
    property FrameSize: Integer read FSize;
  end;

implementation

uses
  System.Math,
  FMXAudio.Types,
  FMXAudio.Speex.Tables;

procedure IIR(
    const Input: TSpeexSamples;
    InputOffset: Integer;
    const LPC: TSpeexSamples;
    var Output: TSpeexSamples;
    OutputOffset, Count: Integer;
    var Mem: TSpeexSamples
);
var
  i, j, Order: Integer;
  V: Single;
begin
  Order := Length(LPC) - 1;
  for i := 0 to Count - 1 do
  begin
    V := Input[InputOffset + i] + Mem[0];
    Output[OutputOffset + i] := V;
    for j := 0 to Order - 2 do
      Mem[j] := Mem[j + 1] - LPC[j + 1] * V;
    Mem[Order - 1] := -LPC[Order] * V;
  end;
end;

procedure LSPToLPC(const Values: TSpeexSamples; out LPC: TSpeexSamples);
var
  PW: array[0..41] of Single;
  i, j, N, M: Integer;
  X1, X2, Y1, Y2: Single;
begin
  FillChar(PW, SizeOf(PW), 0);
  M := Length(Values) div 2;
  N := 0;
  SetLength(LPC, Length(Values) + 1);
  X1 := 1;
  X2 := 1;
  for j := 0 to High(LPC) do
  begin
    for i := 0 to M - 1 do
    begin
      N := 4 * i;
      Y1 := X1 - 2 * Values[i * 2] * PW[N] + PW[N + 1];
      Y2 := X2 - 2 * Values[i * 2 + 1] * PW[N + 2] + PW[N + 3];
      PW[N + 1] := PW[N];
      PW[N + 3] := PW[N + 2];
      PW[N] := X1;
      PW[N + 2] := X2;
      X1 := Y1;
      X2 := Y2;
    end;
    Y1 := X1 + PW[N + 4];
    Y2 := X2 - PW[N + 5];
    LPC[j] := (Y1 + Y2) * 0.5;
    PW[N + 4] := X1;
    PW[N + 5] := X2;
    X1 := 0;
    X2 := 0;
  end;
end;

procedure QMF(
    const Input: TSpeexSamples;
    const Coeff: array of Single;
    var Mem: TSpeexSamples;
    out Output: TSpeexSamples
);
var
  i, j, N: Integer;
  X: TSpeexSamples;
  V: Single;
begin
  N := Length(Input);
  SetLength(X, N + 31);
  SetLength(Output, N * 2);
  Move(Mem[0], X[0], 31 * SizeOf(Single));
  Move(Input[0], X[31], N * SizeOf(Single));
  for i := 0 to N - 1 do
    for j := 0 to 1 do
    begin
      V := 0;
      for var k := 0 to 31 do
        V := V + Coeff[2 * k + j] * X[31 + i - k];
      Output[2 * i + j] := V;
    end;
  Move(X[N], Mem[0], 31 * SizeOf(Single));
end;

function Dot(const X, Y: TSpeexSamples; A, B, N: Integer): Single;
begin
  Result := 0;
  for var i := 0 to N - 1 do
    Result := Result + X[A + i] * Y[B + i];
end;

procedure PitchInterpolate(const Exc: TSpeexSamples; Offset, Pitch: Integer; out Output: TSpeexSamples);
const
  COEFF: array[0..2, 0..6] of Single = (
      (-0.011915, 0.046995, -0.152373, 0.614108, 0.614108, -0.152373, 0.046995),
      (-0.0324855, 0.0859768, -0.2042986, 0.9640297, 0.2086420, -0.0302054, -0.0063646),
      (-0.0063646, -0.0302054, 0.2086420, 0.9640297, -0.2042986, 0.0859768, -0.0324855)
  );
var
  Corr: array[0..3, 0..6] of Single;
  i, j, k, BestI, BestJ: Integer;
  MaxCorr, V: Single;
begin
  for i := 0 to 6 do
    Corr[0, i] := Dot(Exc, Exc, Offset, Offset - Pitch - 3 + i, 80);
  for i := 0 to 2 do
    for j := 0 to 6 do
    begin
      V := 0;
      for k := Max(0, 3 - j) to Min(7, 10 - j) - 1 do
        V := V + COEFF[i, k] * Corr[0, j + k - 3];
      Corr[i + 1, j] := V;
    end;
  BestI := 0;
  BestJ := 0;
  MaxCorr := Corr[0, 0];
  for i := 0 to 3 do
    for j := 0 to 6 do
      if Corr[i, j] > MaxCorr then
      begin
        MaxCorr := Corr[i, j];
        BestI := i;
        BestJ := j
      end;
  SetLength(Output, 80);
  for i := 0 to 79 do
  begin
    V := 0;
    if BestI = 0 then
      V := Exc[Offset + i - (Pitch - BestJ + 3)]
    else
      for k := 0 to 6 do
        V := V + Exc[Offset + i - (Pitch - BestJ + 3) + k - 3] * COEFF[BestI - 1, k];
    Output[i] := V;
  end;
end;

procedure Comb(
    const Exc: TSpeexSamples;
    Offset, Pitch: Integer;
    Strength: Single;
    var PCM: TSpeexSamples;
    Dest: Integer
);
var
  A, B: TSpeexSamples;
  EA, EB, E, CorrA, CorrB, PG1, PG2, C1, C2, G1, G2, GainA, GainB, OldE, NewE, Scale: Single;
  i: Integer;
begin
  PitchInterpolate(Exc, Offset, Pitch, A);
  if Pitch > 40 then
    PitchInterpolate(Exc, Offset, Pitch * 2, B)
  else
    PitchInterpolate(Exc, Offset, -Pitch, B);
  EA := Sqrt(1000 + Dot(A, A, 0, 0, 80));
  EB := Sqrt(1000 + Dot(B, B, 0, 0, 80));
  E := Sqrt(1 + Dot(Exc, Exc, Offset, Offset, 80));
  CorrA := Max(0.0, Dot(A, Exc, 0, Offset, 80));
  CorrB := Max(0.0, Dot(B, Exc, 0, Offset, 80));
  PG1 := Min(1.0, CorrA / (E * EA));
  PG2 := Min(1.0, CorrB / (E * EB));
  C1 := 0.4 * Strength + 0.07;
  C2 := 0.5 + 1.72 * (C1 - 0.07);
  G1 := C1 / Max(C1, 1 - C2 * PG1 * PG1);
  G2 := C1 / Max(C1, 1 - C2 * PG2 * PG2);
  if Pitch > 40 then
  begin
    GainA := 0.7 * G1 * E / EA;
    GainB := 0.3 * G2 * E / EB
  end
  else
  begin
    GainA := 0.6 * G1 * E / EA;
    GainB := 0.6 * G2 * E / EB
  end;
  for i := 0 to 79 do
    PCM[Dest + i] := Exc[Offset + i] + GainA * A[i] + GainB * B[i];
  NewE := Max(1.0, Sqrt(Dot(PCM, PCM, Dest, Dest, 80) / 80));
  OldE := Max(1.0, Sqrt(Dot(Exc, Exc, Offset, Offset, 80) / 80));
  Scale := Min(OldE, NewE) / NewE;
  for i := 0 to 79 do
    PCM[Dest + i] := PCM[Dest + i] * Scale;
end;

constructor TSpeexDecoder.Create(Mode: Integer);
begin
  inherited Create;
  if not (Mode in [0..2]) then
    raise EPlayerFormat.Create('Invalid Speex mode');
  FMode := Mode;
  FFirst := True;
  FRng := 1000;
  FBalance := 1;
  FRatio := 0.5;
  FSmoothLeft := 1;
  FSmoothRight := 1;
  if Mode = 0 then
  begin
    FSize := 160;
    FOrder := 10;
    FSubSize := 40;
    FExcIndex := 334
  end
  else
  begin
    FLow := TSpeexDecoder.Create(Mode - 1);
    FLow.FWideLow := True;
    FSize := FLow.FrameSize * 2;
    FOrder := 8;
    FSubSize := FSize div 8;
    FExcIndex := 0;
  end;
  SetLength(FExc, 640);
  SetLength(FInnov, FSize);
  SetLength(FOldLSP, FOrder);
  SetLength(FLPC, FOrder + 1);
  FLPC[0] := 1;
  SetLength(FMem, FOrder);
  SetLength(FPrevHigh, FSubSize);
  SetLength(FHigh, FSize div 2);
  SetLength(FQMF0, 31);
  SetLength(FQMF1, 31);
end;

destructor TSpeexDecoder.Destroy;
begin
  FLow.Free;
  inherited
end;

function TSpeexDecoder.Noise: Single;
var
  Raw: Cardinal;
  V: Single;
begin
  FRng := 1664525 * FRng + 1013904223;
  // Per-decoder state is essential: seeking and simultaneous voices are deterministic.
  Raw := $3f800000 or (FRng and $007fffff);
  Move(Raw, V, 4);
  Result := 3.4642 * (V - 1.5);
end;

procedure TSpeexDecoder.Inband(var Bits: TBitReader);
const
  SIZES: array[0..15] of Integer = (1, 1, 4, 4, 4, 4, 4, 4, 8, 8, 16, 16, 32, 32, 64, 64);
  RATIOS: array[0..3] of Single = (0.25, 0.315, 0.397, 0.5);
var
  Kind, Sign, Value: Integer;
begin
  Kind := Bits.ReadBits(4);
  if Kind = 9 then
  begin
    Sign := 1;
    if Bits.ReadBit then
      Sign := -1;
    Value := Bits.ReadBits(5);
    FBalance := Exp(Sign * 0.25 * Value);
    FRatio := RATIOS[Bits.ReadBits(2)];
  end
  else
    Bits.Skip(SIZES[Kind]);
end;

procedure UnpackLSP(
    var Bits: TBitReader;
    var Values: TSpeexSamples;
    const Table: array of Integer;
    Scale: Single;
    Count, Start: Integer
);
var
  Index, i: Integer;
begin
  Index := Integer(Bits.ReadBits(6)) * Count;
  if Index + Count > Length(Table) then
    raise EPlayerFormat.Create('Invalid Speex LSP index');
  for i := 0 to Count - 1 do
    Values[Start + i] := Values[Start + i] + Scale * Table[Index + i];
end;

procedure TSpeexDecoder.LSP(var Bits: TBitReader; Mode: Integer; out Values: TSpeexSamples);
var
  i: Integer;
begin
  SetLength(Values, FOrder);
  if FMode > 0 then
  begin
    for i := 0 to FOrder - 1 do
      Values[i] := 0.3125 * i + 0.75;
    UnpackLSP(Bits, Values, HIGH_LSP_CDBK, 1 / 256, FOrder, 0);
    UnpackLSP(Bits, Values, HIGH_LSP_CDBK2, 1 / 512, FOrder, 0);
  end
  else
  begin
    for i := 0 to FOrder - 1 do
      Values[i] := 0.25 * i + 0.25;
    UnpackLSP(Bits, Values, CDBK_NB, 1 / 256, 10, 0);
    UnpackLSP(Bits, Values, CDBK_NB_LOW1, 1 / 512, 5, 0);
    if Mode in [5..7] then
      UnpackLSP(Bits, Values, CDBK_NB_LOW2, 1 / 1024, 5, 0);
    UnpackLSP(Bits, Values, CDBK_NB_HIGH1, 1 / 512, 5, 5);
    if Mode in [5..7] then
      UnpackLSP(Bits, Values, CDBK_NB_HIGH2, 1 / 1024, 5, 5);
  end;
end;

function SpeexCos(X: Single): Single;
const
  C1: Single = 0.9999932946;
  C2: Single = -0.4999124376;
  C3: Single = 0.0414877472;
  C4: Single = -0.0012712095;
var
  Negative: Boolean;
  V: Single;
begin
  // Match libspeex's float polynomial, including intermediate rounding.
  // Substituting the RTL cosine changes the quantized LPC feedback poles.
  Negative := X >= Pi / 2;
  if Negative then
    X := Pi - X;
  X := X * X;
  V := C4 * X;
  V := C3 + V;
  V := X * V;
  V := C2 + V;
  V := X * V;
  V := C1 + V;
  if Negative then
    V := -V;
  Result := V;
end;

procedure TSpeexDecoder.Interpolate(const Values: TSpeexSamples; Sub: Integer; Margin: Single);
var
  V: TSpeexSamples;
  i: Integer;
  A, Sign: Single;
begin
  SetLength(V, FOrder);
  A := (Sub + 1) / 4;
  for i := 0 to FOrder - 1 do
    if FFirst then
      V[i] := Values[i]
    else
      V[i] := (1 - A) * FOldLSP[i] + A * Values[i];
  V[0] := Max(V[0], Margin);
  V[FOrder - 1] := Min(V[FOrder - 1], Pi - Margin);
  for i := 1 to FOrder - 2 do
  begin
    V[i] := Max(V[i], V[i - 1] + Margin);
    if V[i] > V[i + 1] - Margin then
      V[i] := 0.5 * (V[i] + V[i + 1] - Margin);
  end;
  for i := 0 to FOrder - 1 do
    V[i] := SpeexCos(V[i]);
  LSPToLPC(V, FLPC);
  FPi[Sub] := 0;
  Sign := 1;
  for i := 0 to FOrder do
  begin
    if FMode = 0 then
      FPi[Sub] := FPi[Sub] + Sign * FLPC[i]
    else
      FPi[Sub] := FPi[Sub] + FLPC[i];
    Sign := -Sign;
  end;
end;

procedure TSpeexDecoder.Shape(var Bits: TBitReader; var Values: TSpeexSamples; Offset, Size, Kind: Integer);
var
  Width, Count, NBits, i, j, ID, Sign: Integer;
  Table: TArray<Integer>;
  Signed: Boolean;
begin
  Signed := False;
  case Kind of
    1:
    begin
      for i := 0 to Size - 1 do
        Values[Offset + i] := Values[Offset + i] + Noise;
      Exit
    end;
    2:
    begin
      Width := 10;
      NBits := 4;
      Table := TArray<Integer>.Create();
      SetLength(Table, Length(EXC_10_16_TABLE));
      Move(EXC_10_16_TABLE, Table[0], Length(Table) * 4)
    end;
    3:
    begin
      Width := 10;
      NBits := 5;
      SetLength(Table, Length(EXC_10_32_TABLE));
      Move(EXC_10_32_TABLE, Table[0], Length(Table) * 4)
    end;
    4:
    begin
      Width := 8;
      NBits := 7;
      SetLength(Table, Length(EXC_8_128_TABLE));
      Move(EXC_8_128_TABLE, Table[0], Length(Table) * 4)
    end;
    5, 7:
    begin
      Width := 5;
      NBits := 6;
      SetLength(Table, Length(EXC_5_64_TABLE));
      Move(EXC_5_64_TABLE, Table[0], Length(Table) * 4)
    end;
    6:
    begin
      Width := 5;
      NBits := 8;
      SetLength(Table, Length(EXC_5_256_TABLE));
      Move(EXC_5_256_TABLE, Table[0], Length(Table) * 4)
    end;
    8:
    begin
      Width := 20;
      NBits := 5;
      SetLength(Table, Length(EXC_20_32_TABLE));
      Move(EXC_20_32_TABLE, Table[0], Length(Table) * 4)
    end;
    10:
    begin
      Width := 10;
      NBits := 5;
      SetLength(Table, Length(HEXC_10_32_TABLE));
      Move(HEXC_10_32_TABLE, Table[0], Length(Table) * 4)
    end;
    11:
    begin
      Width := 8;
      NBits := 7;
      Signed := True;
      SetLength(Table, Length(HEXC_TABLE));
      Move(HEXC_TABLE, Table[0], Length(Table) * 4)
    end;
  else
    raise EPlayerFormat.Create('Invalid Speex innovation mode')
  end;
  Count := Size div Width;
  for i := 0 to Count - 1 do
  begin
    Sign := 1;
    if Signed and Bits.ReadBit then
      Sign := -1;
    ID := Bits.ReadBits(NBits);
    for j := 0 to Width - 1 do
      Values[Offset + i * Width + j] := Values[Offset + i * Width + j] + Sign * (1 / 32) * Table[ID * Width + j];
  end;
end;

function TSpeexDecoder.Narrow(var Bits: TBitReader; out PCM: TSpeexSamples): Boolean;
const
  SIDE_SIZE: array[0..7] of Integer = (4, 36, 112, 192, 352, -1, -1, -1);
  SUB_G1: array[0..1] of Single = (-0.35, 0.05);
  SUB_G3: array[0..7] of Single =
      (-2.794750, -1.810660, -1.169850, -0.848119, -0.587190, -0.329818, -0.063266, 0.282826);
var
  Mode, i, j, K, Sub, Pitch, OLPitch, Index, Offset, PP, A, B, Layers, BestPitch: Integer;
  OLCoef, OLGain, Energy, V, G, IGain, BestGain, Tmp: Single;
  Values, Extra, Work: TSpeexSamples;
  Gains: array[0..2] of Single;
  Past: array[0..2, 0..39] of Single;
begin
  PCM := nil;
  Result := False;
  BestPitch := 40;
  BestGain := 0;
  repeat
    if Bits.Remaining < 5 then
      Exit;
    Layers := 0;
    while Bits.ReadBit do
    begin
      Inc(Layers);
      if Layers > 2 then
        raise EPlayerFormat.Create('Too many Speex sidebands');
      Mode := Bits.ReadBits(3);
      if SIDE_SIZE[Mode] < 0 then
        raise EPlayerFormat.Create('Invalid Speex sideband');
      Bits.Skip(SIDE_SIZE[Mode] - 4);
    end;
    Mode := Bits.ReadBits(4);
    if Mode = 15 then
      Exit;
    if Mode = 14 then
      Inband(Bits)
    else if Mode = 13 then
    begin
      i := Bits.ReadBits(4);
      Bits.Skip(5 + 8 * i)
    end
    else if Mode > 8 then
      raise EPlayerFormat.Create('Invalid Speex narrowband mode');
  until Mode <= 8;
  SetLength(PCM, 160);
  Move(FExc[160], FExc[0], 340 * SizeOf(Single));
  if Mode = 0 then
  begin
    IGain := 0;
    for i := 0 to 159 do
      IGain := IGain + Sqr(FExc[FExcIndex + i]);
    IGain := Sqrt(IGain / 160);
    SetLength(Work, FOrder + 1);
    V := 1;
    for i := 0 to FOrder do
    begin
      Work[i] := V * FLPC[i];
      V := V * 0.93
    end;
    for i := 0 to 159 do
      FExc[FExcIndex + i] := IGain * Noise;
    IIR(FExc, FExcIndex, Work, PCM, 0, 160, FMem);
    FFirst := True;
    Exit(True);
  end;
  LSP(Bits, Mode, Values);
  OLPitch := 0;
  OLCoef := 0;
  if Mode in [1, 2, 8] then
    OLPitch := 17 + Integer(Bits.ReadBits(7));
  if Mode in [1, 8] then
    OLCoef := Bits.ReadBits(4) * (1 / 15);
  OLGain := Exp(Bits.ReadBits(5) / 3.5);
  if Mode = 1 then
    Bits.Skip(4);
  for Sub := 0 to 3 do
  begin
    Offset := FExcIndex + Sub * 40;
    FillChar(FExc[Offset], 40 * SizeOf(Single), 0);
    if Mode in [1, 8] then
    begin
      Pitch := OLPitch;
      G := Min(OLCoef, 0.99);
      for i := 0 to 39 do
        FExc[Offset + i] := FExc[Offset + i - Pitch] * G;
    end
    else
    begin
      if Mode = 2 then
      begin
        Pitch := OLPitch;
        Index := Bits.ReadBits(5)
      end
      else
      begin
        Pitch := 17 + Integer(Bits.ReadBits(7));
        if Mode >= 5 then
          Index := Bits.ReadBits(7)
        else
          Index := Bits.ReadBits(5)
      end;
      if Pitch > 144 then
        raise EPlayerFormat.Create('Invalid Speex pitch lag');
      for i := 0 to 2 do
        if Mode >= 5 then
          Gains[i] := GAIN_CDBK_NB[Index * 3 + i] * (1 / 64) + 0.5
        else
          Gains[i] := GAIN_CDBK_LBR[Index * 3 + i] * (1 / 64) + 0.5;
      for i := 0 to 2 do
      begin
        PP := Pitch + 1 - i;
        A := Min(40, PP);
        B := Min(40, PP + Pitch);
        for j := 0 to A - 1 do
          Past[i, j] := FExc[Offset + j - PP];
        for j := A to B - 1 do
          Past[i, j] := FExc[Offset + j - PP - Pitch];
        for j := B to 39 do
          Past[i, j] := 0;
      end;
      for i := 0 to 39 do
        FExc[Offset + i] := Gains[0] * Past[2, i] + Gains[1] * Past[1, i] + Gains[2] * Past[0, i];
    end;
    // libspeex sanitizes adaptive excitation before adding innovation.
    // Periodic signals can otherwise drive the pitch feedback without bound.
    for i := 0 to 39 do
      if IsNan(FExc[Offset + i]) then
        FExc[Offset + i] := 0
      else
        FExc[Offset + i] := EnsureRange(FExc[Offset + i], -32000.0, 32000.0);
    if Mode in [1, 8] then
      Tmp := OLCoef
    else
    begin
      Tmp := Abs(Gains[1]);
      for i in [0, 2] do
        if Gains[i] > 0 then
          Tmp := Tmp + Gains[i]
        else
          Tmp := Tmp - 0.5 * Gains[i];
    end;
    if ((Tmp > BestGain)
            and (Abs(2 * BestPitch - Pitch) >= 3)
            and (Abs(3 * BestPitch - Pitch) >= 4)
            and (Abs(4 * BestPitch - Pitch) >= 5))
        or ((Tmp > 0.6 * BestGain)
            and ((Abs(BestPitch - 2 * Pitch) < 3)
                or (Abs(BestPitch - 3 * Pitch) < 4)
                or (Abs(BestPitch - 4 * Pitch) < 5)))
        or ((0.67 * Tmp > BestGain)
            and ((Abs(2 * BestPitch - Pitch) < 3)
                or (Abs(3 * BestPitch - Pitch) < 4)
                or (Abs(4 * BestPitch - Pitch) < 5))) then
    begin
      BestPitch := Pitch;
      BestGain := Max(BestGain, Tmp)
    end;
    Energy := OLGain;
    if Mode in [3, 4] then
      Energy := Energy * Exp(SUB_G1[Bits.ReadBits(1)])
    else if Mode in [5..7] then
      Energy := Energy * Exp(SUB_G3[Bits.ReadBits(3)]);
    K := Sub * 40;
    FillChar(FInnov[K], 40 * SizeOf(Single), 0);
    Shape(Bits, FInnov, K, 40, Mode);
    for i := 0 to 39 do
      FInnov[K + i] := FInnov[K + i] * Energy;
    if Mode = 1 then
    begin
      FillChar(FExc[Offset], 40 * SizeOf(Single), 0);
      G := EnsureRange(1.5 * (OLCoef - 0.2), 0.0, 1.0);
      while FVocOffset < 40 do
      begin
        if FVocOffset >= 0 then
          FExc[Offset + FVocOffset] := Sqrt(2 * OLPitch) * G * OLGain;
        Inc(FVocOffset, OLPitch);
      end;
      Dec(FVocOffset, 40);
      for i := 0 to 39 do
      begin
        V := FExc[Offset + i];
        FExc[Offset + i] := 0.7 * V + 0.3 * FVocM1 + (1 - 0.85 * G) * FInnov[K + i] - 0.15 * G * FVocM2;
        FVocM1 := V;
        FVocM2 := FInnov[K + i];
        FVocMean := 0.8 * FVocMean + 0.2 * FExc[Offset + i];
        FExc[Offset + i] := FExc[Offset + i] - FVocMean;
      end;
    end
    else
      for i := 0 to 39 do
        FExc[Offset + i] := FExc[Offset + i] + FInnov[K + i];
    if Mode = 7 then
    begin
      SetLength(Extra, 40);
      FillChar(Extra[0], 160, 0);
      Shape(Bits, Extra, 0, 40, 7);
      for i := 0 to 39 do
      begin
        V := Extra[i] * Energy / 2.2;
        FExc[Offset + i] := FExc[Offset + i] + V;
        FInnov[K + i] := FInnov[K + i] + V
      end;
    end;
  end;
  for Sub := 0 to 3 do
  begin
    FRMS[Sub] := 0;
    for i := 0 to 39 do
      FRMS[Sub] := FRMS[Sub] + Sqr(FExc[FExcIndex + Sub * 40 + i]);
    FRMS[Sub] := Sqrt(FRMS[Sub] / 40);
  end;
  case Mode of
    2: G := 0.6;
    3: G := 0.55;
    4: G := 0.45;
    5: G := 0.25;
    6: G := 0.15;
    7: G := 0.05;
    8: G := 0.5;
  else
    G := 0
  end;
  if G > 0 then
  begin
    Comb(FExc, FExcIndex - 40, BestPitch, G, PCM, 0);
    Comb(FExc, FExcIndex + 40, BestPitch, G, PCM, 80)
  end
  else
    Move(FExc[FExcIndex - 40], PCM[0], 160 * SizeOf(Single));
  for Sub := 0 to 3 do
  begin
    IIR(PCM, Sub * 40, FLPC, PCM, Sub * 40, 40, FMem);
    Interpolate(Values, Sub, 0.002);
  end;
  for i := 0 to 159 do
  begin
    V := PCM[i];
    if FWideLow then
    begin
      G := 0.98645 * V + FHP0;
      FHP0 := FHP1 - 1.97277 * V + 1.97226 * G;
      FHP1 := 0.98645 * V - 0.97332 * G
    end
    else
    begin
      G := 0.96446 * V + FHP0;
      FHP0 := FHP1 - 1.92879 * V + 1.92683 * G;
      FHP1 := 0.96446 * V - 0.93071 * G
    end;
    PCM[i] := G;
  end;
  FOldLSP := Copy(Values);
  FFirst := False;
  Result := True;
end;

function TSpeexDecoder.Excitation: TSpeexSamples;
var
  i: Integer;
begin
  if FMode = 0 then
    Exit(Copy(FExc, FExcIndex, 160));
  SetLength(Result, FSize);
  for i := 0 to FSize div 2 - 1 do
    Result[2 * i] := FExc[i];
end;

function TSpeexDecoder.Innovation: TSpeexSamples;
begin
  if FMode = 0 then
    Result := FInnov
  else
    Result := Excitation
end;

function TSpeexDecoder.Wide(var Bits: TBitReader; out PCM: TSpeexSamples): Boolean;
const
  GAINS: array[0..15] of Single = (
      0.97979,
      1.28384,
      1.68223,
      2.20426,
      2.88829,
      3.78458,
      4.95900,
      6.49787,
      8.51428,
      11.15642,
      14.61846,
      19.15484,
      25.09895,
      32.88761,
      43.09325,
      56.46588
  );
var
  Mode, Sub, i, K, ShapeKind: Integer;
  V, RH, RL, Ratio, Energy, Gain, Scale, Fold: Single;
  Values, LowExc, LowInnov, Extra, Y0, Y1, NewLPC: TSpeexSamples;
begin
  Result := FLow.Decode(Bits, FLowPCM);
  if not Result then
    Exit;
  Mode := 0;
  if Bits.Remaining > 0 then
  begin
    // Do not consume the next narrowband frame when this sideband is absent.
    var Peek := Bits;
    if Peek.ReadBit then
    begin
      Bits.ReadBits(1);
      Mode := Bits.ReadBits(3)
    end;
  end;
  if (Mode > 4) or ((FMode = 2) and (Mode > 1)) then
    raise EPlayerFormat.Create('Invalid Speex wideband mode');
  FillChar(FExc[0], (FSize div 2) * SizeOf(Single), 0);
  if Mode = 0 then
  begin
    IIR(FExc, 0, FLPC, FHigh, 0, FSize div 2, FMem);
    FFirst := True
  end
  else
  begin
    LowExc := FLow.Excitation;
    LowInnov := FLow.Innovation;
    LSP(Bits, Mode, Values);
    for Sub := 0 to 3 do
    begin
      K := Sub * FSubSize;
      NewLPC := Copy(FLPC);
      Interpolate(Values, Sub, 0.05);
      RH := 0;
      V := 1;
      for i := 0 to FOrder do
      begin
        RH := RH + V * FLPC[i];
        V := -V
      end;
      RL := FLow.FPi[Sub];
      Ratio := (RL + 0.01) / (RH + 0.01);
      if Mode = 1 then
      begin
        Gain := Exp((Integer(Bits.ReadBits(5)) - 10) / 8) / Ratio;
        if FMode = 1 then
          Fold := 0.9
        else
          Fold := 0.7;
        for i := 0 to FSubSize - 1 do
          if Odd(i) then
            FExc[K + i] := -Fold * Gain * LowInnov[K + i]
          else
            FExc[K + i] := Fold * Gain * LowInnov[K + i];
      end
      else
      begin
        Gain := 0.87360 * GAINS[Bits.ReadBits(4)];
        Energy := FLow.FRMS[Sub];
        if FSubSize = 80 then
          Gain := Gain * 1.4142;
        Scale := Gain * Energy / Ratio;
        if Mode = 2 then
          ShapeKind := 10
        else
          ShapeKind := 11;
        Shape(Bits, FExc, K, FSubSize, ShapeKind);
        for i := 0 to FSubSize - 1 do
          FExc[K + i] := FExc[K + i] * Scale;
        if Mode = 4 then
        begin
          SetLength(Extra, FSubSize);
          FillChar(Extra[0], FSubSize * 4, 0);
          Shape(Bits, Extra, 0, FSubSize, ShapeKind);
          for i := 0 to FSubSize - 1 do
            FExc[K + i] := FExc[K + i] + Extra[i] * Scale / 2.5;
        end;
      end;
      IIR(FPrevHigh, 0, NewLPC, FHigh, K, FSubSize, FMem);
      Move(FExc[K], FPrevHigh[0], FSubSize * SizeOf(Single));
      FRMS[Sub] := 0;
      for i := 0 to FSubSize - 1 do
        FRMS[Sub] := FRMS[Sub] + Sqr(FExc[K + i]);
      FRMS[Sub] := Sqrt(FRMS[Sub] / FSubSize);
    end;
    FOldLSP := Copy(Values);
    FFirst := False;
  end;
  QMF(FLowPCM, H0, FQMF0, Y0);
  QMF(FHigh, H1, FQMF1, Y1);
  SetLength(PCM, FSize);
  for i := 0 to FSize - 1 do
    PCM[i] := 2 * (Y0[i] - Y1[i]);
end;

function TSpeexDecoder.Decode(var Bits: TBitReader; out PCM: TSpeexSamples): Boolean;
begin
  if FMode = 0 then
    Result := Narrow(Bits, PCM)
  else
    Result := Wide(Bits, PCM);
end;

procedure TSpeexDecoder.Stereo(var PCM: TSpeexSamples);
var
  i, N: Integer;
  Total, Sum, L, R, Balance, Ratio, V: Single;
  NB: TSpeexDecoder;
begin
  NB := Self;
  while NB.FLow <> nil do
    NB := NB.FLow;
  Balance := NB.FBalance;
  Ratio := NB.FRatio;
  N := Length(PCM);
  Total := 0;
  for i := N - 1 downto 0 do
    Total := Total + Sqr(PCM[i]);
  Sum := Total / Ratio;
  L := Sqrt((Sum * Balance / (1 + Balance)) / (Total + 0.01));
  R := Sqrt((Sum - Sum * Balance / (1 + Balance)) / (Total + 0.01));
  SetLength(PCM, N * 2);
  for i := N - 1 downto 0 do
  begin
    V := PCM[i];
    FSmoothLeft := 0.98 * FSmoothLeft + 0.02 * L;
    FSmoothRight := 0.98 * FSmoothRight + 0.02 * R;
    PCM[2 * i] := FSmoothLeft * V;
    PCM[2 * i + 1] := FSmoothRight * V;
  end;
end;

end.
