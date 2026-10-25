unit FMXAudio.Opus.Core.CeltMath;

{
  FMXAudio.Opus.Core.CeltMath.pas - CELT numeric kernels: PVQ enumeration (cwrs), vector
  quantiser helpers (vq), Haar/Hadamard reordering, bit-exact trig helpers,
  low-overlap inverse MDCT and the pitch comb (post) filter.

  Ported from libopus 1.5.2 celt/cwrs.c (SMALL_FOOTPRINT variant), vq.c,
  bands.c (haar/hadamard), mathops.c, mdct.c and celt.c (float build).
  Copyright (c) 2007-2011 Xiph.Org Foundation, Timothy B. Terriberry,
  Jean-Marc Valin; BSD license.

  License of this unit: CC0 1.0 Universal (Public Domain)
  https://creativecommons.org/publicdomain/zero/1.0/
}

{$POINTERMATH ON}
{$Q-}
{$R-}

interface

uses
  System.SysUtils, System.Math, FMXAudio.Opus.Core.EntDec;

const
  SPREAD_NONE = 0;
  SPREAD_LIGHT = 1;
  SPREAD_NORMAL = 2;
  SPREAD_AGGRESSIVE = 3;
  COMBFILTER_MINPERIOD = 15;
  CELT_EPSILON = 1e-15;

function ISqrt32(V: Cardinal): Cardinal;

function CeltLcgRand(Seed: Cardinal): Cardinal; inline;

function FracMul16(A, B: Integer): Integer; inline;

function BitexactCos(X: SmallInt): SmallInt;

function BitexactLog2Tan(ISin, ICos: Integer): Integer;

function CeltExp2(X: Single): Single; inline;

function CeltLog2(X: Single): Single; inline;

// PVQ: decode a pulse vector of N dimensions with K pulses. Returns sum(y^2).
function DecodePulses(Y: PInteger; N, K: Integer; var Dec: TEcDec): Single;
// Number of PVQ codewords V(N,K) and index -> pulse vector (exposed for tests)

function CeltPvqV(N, K: Integer): Cardinal;

function CeltCwrsi(N, K: Integer; I: Cardinal; Y: PInteger): Single;

procedure ExpRotation(X: PSingle; Len, Dir, Stride, K, Spread: Integer);

function AlgUnquant(X: PSingle; N, K, Spread, B: Integer; var Dec: TEcDec; Gain: Single): Cardinal;

procedure RenormaliseVector(X: PSingle; N: Integer; Gain: Single);

procedure Haar1(X: PSingle; N0, Stride: Integer);

procedure DeinterleaveHadamard(X: PSingle; N0, Stride: Integer; Hadamard: Boolean);

procedure InterleaveHadamard(X: PSingle; N0, Stride: Integer; Hadamard: Boolean);

// Inverse MDCT of the 48 kHz / 960 mode (N = 1920 >> shift)
type
  TCeltMdct = record
    N: Integer;
    MaxShift: Integer;
    Trig: TArray<Single>; // per level: N2 entries cos(2pi(i+1/8)/N)
    TrigOffs: array[0..3] of Integer;
    // FFT scratch
    FRe, FIm: TArray<Single>;
    TRe, TIm: TArray<Single>;
    TwRe, TwIm: TArray<TArray<Single>>; // twiddles per level, size N4
    procedure Init(AN, AMaxShift: Integer);
    procedure Backward(InP: PSingle; OutP: PSingle; Window: PSingle; Overlap, Shift, Stride: Integer);
  end;

procedure CombFilter(Y, X: PSingle; T0, T1, N: Integer; G0, G1: Single; Tapset0, Tapset1: Integer; Window: PSingle; Overlap: Integer);

implementation

// ---------------------------------------------------------------------------
// Integer helpers
// ---------------------------------------------------------------------------

function ISqrt32(V: Cardinal): Cardinal;
var
  B, G, T: Cardinal;
  BShift: Integer;
begin
  G := 0;
  BShift := (EcIlog(V) - 1) shr 1;
  B := Cardinal(1) shl BShift;
  repeat
    T := ((G shl 1) + B) shl BShift;
    if T <= V then
    begin
      G := G + B;
      V := V - T;
    end;
    B := B shr 1;
    Dec(BShift);
  until BShift < 0;
  Result := G;
end;

function CeltLcgRand(Seed: Cardinal): Cardinal;
begin
  Result := Cardinal(1664525) * Seed + Cardinal(1013904223);
end;

function FracMul16(A, B: Integer): Integer;
begin
  Result := (16384 + A * B) shr 15; // arithmetic shift of a signed value
  if (16384 + A * B) < 0 then
    Result := -((-(16384 + A * B) + 32767) shr 15);
end;

function BitexactCos(X: SmallInt): SmallInt;
var
  Tmp: Integer;
  X2: Integer;
begin
  Tmp := (4096 + Integer(X) * Integer(X)) shr 13;
  X2 := Tmp;
  X2 := (32767 - X2) + FracMul16(X2, (-7651 + FracMul16(X2, (8277 + FracMul16(-626, X2)))));
  Result := SmallInt(1 + X2);
end;

function BitexactLog2Tan(ISin, ICos: Integer): Integer;
var
  Lc, Ls: Integer;
begin
  Lc := EcIlog(Cardinal(ICos));
  Ls := EcIlog(Cardinal(ISin));
  ICos := ICos shl (15 - Lc);
  ISin := ISin shl (15 - Ls);
  Result :=
    (Ls - Lc) * (1 shl 11)
    + FracMul16(ISin, FracMul16(ISin, -2597) + 7932)
    - FracMul16(ICos, FracMul16(ICos, -2597) + 7932);
end;

function CeltExp2(X: Single): Single;
begin
  Result := Exp(0.6931471805599453094 * X);
end;

function CeltLog2(X: Single): Single;
begin
  Result := 1.442695040888963387 * Ln(X);
end;

// ---------------------------------------------------------------------------
// cwrs (SMALL_FOOTPRINT variant: O(N*K) with O(K) memory)
// ---------------------------------------------------------------------------

procedure UNext(Ui: PCardinal; Len: Cardinal; Ui0: Cardinal);
var
  Ui1: Cardinal;
  j: Cardinal;
begin
  j := 1;
  repeat
    Ui1 := Ui[j] + Ui[j - 1] + Ui0;
    Ui[j - 1] := Ui0;
    Ui0 := Ui1;
    Inc(j);
  until j >= Len;
  Ui[j - 1] := Ui0;
end;

procedure UPrev(Ui: PCardinal; N: Cardinal; Ui0: Cardinal);
var
  Ui1: Cardinal;
  j: Cardinal;
begin
  j := 1;
  repeat
    Ui1 := Ui[j] - Ui[j - 1] - Ui0;
    Ui[j - 1] := Ui0;
    Ui0 := Ui1;
    Inc(j);
  until j >= N;
  Ui[j - 1] := Ui0;
end;

// Compute V(N,K) and fill U[0..K+1] with U(N,i)
function NcwrsURow(N, K: Cardinal; U: PCardinal): Cardinal;
var
  Len, K2: Cardinal;
begin
  Len := K + 2;
  U[0] := 0;
  U[1] := 1;
  K2 := 2;
  repeat
    U[K2] := (K2 shl 1) - 1;
    Inc(K2);
  until K2 >= Len;
  K2 := 2;
  while K2 < N do
  begin
    UNext(U + 1, K + 1, 1);
    Inc(K2);
  end;
  Result := U[K] + U[K + 1];
end;

function Cwrsi(N, K: Integer; i: Cardinal; Y: PInteger; U: PCardinal): Single;
var
  j: Integer;
  P: Cardinal;
  S: Integer;
  Yj: Integer;
  Val: Integer;
begin
  Result := 0;
  j := 0;
  repeat
    P := U[K + 1];
    if i >= P then
    begin
      S := -1;
      i := i - P;
    end
    else
      S := 0;
    Yj := K;
    P := U[K];
    while P > i do
    begin
      Dec(K);
      P := U[K];
    end;
    i := i - P;
    Yj := Yj - K;
    Val := (Yj + S) xor S;
    Y[j] := Val;
    Result := Result + Val * Val;
    UPrev(U, K + 2, 0);
    Inc(j);
  until j >= N;
end;

function CeltPvqV(N, K: Integer): Cardinal;
var
  U: TArray<Cardinal>;
begin
  SetLength(U, K + 2);
  Result := NcwrsURow(N, K, @U[0]);
end;

function CeltCwrsi(N, K: Integer; I: Cardinal; Y: PInteger): Single;
var
  U: TArray<Cardinal>;
begin
  SetLength(U, K + 2);
  NcwrsURow(N, K, @U[0]);
  Result := Cwrsi(N, K, I, Y, @U[0]);
end;

function DecodePulses(Y: PInteger; N, K: Integer; var Dec: TEcDec): Single;
var
  U: TArray<Cardinal>;
  Nc: Cardinal;
begin
  SetLength(U, K + 2);
  Nc := NcwrsURow(N, K, @U[0]);
  Result := Cwrsi(N, K, EcDecUInt(Dec, Nc), Y, @U[0]);
end;

// ---------------------------------------------------------------------------
// vq
// ---------------------------------------------------------------------------

procedure ExpRotation1(X: PSingle; Len, Stride: Integer; C, S: Single);
var
  i: Integer;
  MS: Single;
  X1, X2: Single;
  P: PSingle;
begin
  MS := -S;
  P := X;
  for i := 0 to Len - Stride - 1 do
  begin
    X1 := P[0];
    X2 := P[Stride];
    P[Stride] := C * X2 + S * X1;
    P[0] := C * X1 + MS * X2;
    Inc(P);
  end;
  P := X + (Len - 2 * Stride - 1);
  for i := Len - 2 * Stride - 1 downto 0 do
  begin
    X1 := P[0];
    X2 := P[Stride];
    P[Stride] := C * X2 + S * X1;
    P[0] := C * X1 + MS * X2;
    Dec(P);
  end;
end;

procedure ExpRotation(X: PSingle; Len, Dir, Stride, K, Spread: Integer);
const
  SPREAD_FACTOR: array[0..2] of Integer = (15, 10, 5);
var
  i: Integer;
  C, S: Single;
  Gain: Single;
  Theta: Single;
  Stride2: Integer;
  Factor: Integer;
begin
  if (2 * K >= Len) or (Spread = SPREAD_NONE) then
    Exit;
  Factor := SPREAD_FACTOR[Spread - 1];
  Gain := Len / (Len + Factor * K);
  Theta := 0.5 * Gain * Gain;
  C := Cos(0.5 * Pi * Theta);
  S := Cos(0.5 * Pi * (1.0 - Theta));
  Stride2 := 0;
  if Len >= 8 * Stride then
  begin
    Stride2 := 1;
    while (Stride2 * Stride2 + Stride2) * Stride + (Stride shr 2) < Len do
      Inc(Stride2);
  end;
  Len := Len div Stride;
  for i := 0 to Stride - 1 do
  begin
    if Dir < 0 then
    begin
      if Stride2 <> 0 then
        ExpRotation1(X + i * Len, Len, Stride2, S, C);
      ExpRotation1(X + i * Len, Len, 1, C, S);
    end
    else
    begin
      ExpRotation1(X + i * Len, Len, 1, C, -S);
      if Stride2 <> 0 then
        ExpRotation1(X + i * Len, Len, Stride2, S, -C);
    end;
  end;
end;

procedure NormaliseResidual(Iy: PInteger; X: PSingle; N: Integer; Ryy: Single; Gain: Single);
var
  i: Integer;
  G: Single;
begin
  G := Gain / Sqrt(Ryy);
  for i := 0 to N - 1 do
    X[i] := G * Iy[i];
end;

function ExtractCollapseMask(Iy: PInteger; N, B: Integer): Cardinal;
var
  N0, i, j: Integer;
  Tmp: Integer;
begin
  if B <= 1 then
    Exit(1);
  N0 := N div B;
  Result := 0;
  for i := 0 to B - 1 do
  begin
    Tmp := 0;
    for j := 0 to N0 - 1 do
      Tmp := Tmp or Iy[i * N0 + j];
    if Tmp <> 0 then
      Result := Result or (Cardinal(1) shl i);
  end;
end;

function AlgUnquant(X: PSingle; N, K, Spread, B: Integer; var Dec: TEcDec; Gain: Single): Cardinal;
var
  Iy: TArray<Integer>;
  Ryy: Single;
begin
  SetLength(Iy, N);
  Ryy := DecodePulses(@Iy[0], N, K, Dec);
  NormaliseResidual(@Iy[0], X, N, Ryy, Gain);
  ExpRotation(X, N, -1, B, K, Spread);
  Result := ExtractCollapseMask(@Iy[0], N, B);
end;

procedure RenormaliseVector(X: PSingle; N: Integer; Gain: Single);
var
  i: Integer;
  E: Single;
  G: Single;
begin
  E := CELT_EPSILON;
  for i := 0 to N - 1 do
    E := E + X[i] * X[i];
  G := Gain / Sqrt(E);
  for i := 0 to N - 1 do
    X[i] := X[i] * G;
end;

// ---------------------------------------------------------------------------
// Haar / Hadamard
// ---------------------------------------------------------------------------

procedure Haar1(X: PSingle; N0, Stride: Integer);
var
  i, j: Integer;
  Tmp1, Tmp2: Single;
begin
  N0 := N0 shr 1;
  for i := 0 to Stride - 1 do
    for j := 0 to N0 - 1 do
    begin
      Tmp1 := 0.70710678 * X[Stride * 2 * j + i];
      Tmp2 := 0.70710678 * X[Stride * (2 * j + 1) + i];
      X[Stride * 2 * j + i] := Tmp1 + Tmp2;
      X[Stride * (2 * j + 1) + i] := Tmp1 - Tmp2;
    end;
end;

const
  ORDERY_TABLE: array[0..29] of Integer =
    (1, 0, 3, 0, 2, 1, 7, 0, 4, 3, 6, 1, 5, 2, 15, 0, 8, 7, 12, 3, 11, 4, 14, 1, 9, 6, 13, 2, 10, 5);

procedure DeinterleaveHadamard(X: PSingle; N0, Stride: Integer; Hadamard: Boolean);
var
  i, j, N: Integer;
  Tmp: TArray<Single>;
  Ordery: PInteger;
begin
  N := N0 * Stride;
  SetLength(Tmp, N);
  if Hadamard then
  begin
    Ordery := @ORDERY_TABLE[Stride - 2];
    for i := 0 to Stride - 1 do
      for j := 0 to N0 - 1 do
        Tmp[Ordery[i] * N0 + j] := X[j * Stride + i];
  end
  else
    for i := 0 to Stride - 1 do
      for j := 0 to N0 - 1 do
        Tmp[i * N0 + j] := X[j * Stride + i];
  Move(Tmp[0], X^, N * SizeOf(Single));
end;

procedure InterleaveHadamard(X: PSingle; N0, Stride: Integer; Hadamard: Boolean);
var
  i, j, N: Integer;
  Tmp: TArray<Single>;
  Ordery: PInteger;
begin
  N := N0 * Stride;
  SetLength(Tmp, N);
  if Hadamard then
  begin
    Ordery := @ORDERY_TABLE[Stride - 2];
    for i := 0 to Stride - 1 do
      for j := 0 to N0 - 1 do
        Tmp[j * Stride + i] := X[Ordery[i] * N0 + j];
  end
  else
    for i := 0 to Stride - 1 do
      for j := 0 to N0 - 1 do
        Tmp[j * Stride + i] := X[i * N0 + j];
  Move(Tmp[0], X^, N * SizeOf(Single));
end;

// ---------------------------------------------------------------------------
// Mixed-radix FFT (forward, unscaled), sizes 60/120/240/480
// ---------------------------------------------------------------------------

// Recursive decimation-in-time: Out[k] = sum_r W^(r k) F_r[k mod (n/p)]
procedure FftRec(InRe, InIm: PSingle; InStride: Integer; OutRe, OutIm: PSingle; N: Integer; TwRe, TwIm: PSingle; TwStride: Integer);
var
  P, M, r, k, Q: Integer;
  SubRe, SubIm: TArray<Single>;
  Wr, Wi: Single;
  Ar, Ai: Single;
  Idx: Integer;
begin
  if N = 1 then
  begin
    OutRe[0] := InRe[0];
    OutIm[0] := InIm[0];
    Exit;
  end;
  if (N mod 2) = 0 then
    P := 2
  else if (N mod 3) = 0 then
    P := 3
  else if (N mod 5) = 0 then
    P := 5
  else
    P := N;
  M := N div P;
  SetLength(SubRe, N);
  SetLength(SubIm, N);
  for r := 0 to P - 1 do
    FftRec(
      InRe + r * InStride,
      InIm + r * InStride,
      InStride * P,
      @SubRe[r * M],
      @SubIm[r * M],
      M,
      TwRe,
      TwIm,
      TwStride * P
    );
  for k := 0 to N - 1 do
  begin
    Q := k mod M;
    Ar := 0;
    Ai := 0;
    for r := 0 to P - 1 do
    begin
      Idx := ((r * k) mod N) * TwStride;
      Wr := TwRe[Idx];
      Wi := TwIm[Idx];
      Ar := Ar + SubRe[r * M + Q] * Wr - SubIm[r * M + Q] * Wi;
      Ai := Ai + SubRe[r * M + Q] * Wi + SubIm[r * M + Q] * Wr;
    end;
    OutRe[k] := Ar;
    OutIm[k] := Ai;
  end;
end;

procedure TCeltMdct.Init(AN, AMaxShift: Integer);
var
  Shift, i, N2, N4, NN: Integer;
  Offs: Integer;
begin
  N := AN;
  MaxShift := AMaxShift;
  Offs := 0;
  NN := N;
  N2 := N shr 1;
  SetLength(Trig, N - (N2 shr MaxShift));
  SetLength(TwRe, MaxShift + 1);
  SetLength(TwIm, MaxShift + 1);
  for Shift := 0 to MaxShift do
  begin
    TrigOffs[Shift] := Offs;
    for i := 0 to N2 - 1 do
      Trig[Offs + i] := Cos(2 * Pi * (i + 0.125) / NN);
    N4 := NN shr 2;
    SetLength(TwRe[Shift], N4);
    SetLength(TwIm[Shift], N4);
    for i := 0 to N4 - 1 do
    begin
      TwRe[Shift][i] := Cos(2 * Pi * i / N4);
      TwIm[Shift][i] := -Sin(2 * Pi * i / N4);
    end;
    Inc(Offs, N2);
    N2 := N2 shr 1;
    NN := NN shr 1;
  end;
  SetLength(FRe, N shr 2);
  SetLength(FIm, N shr 2);
  SetLength(TRe, N shr 2);
  SetLength(TIm, N shr 2);
end;

procedure TCeltMdct.Backward(InP: PSingle; OutP: PSingle; Window: PSingle; Overlap, Shift, Stride: Integer);
var
  NN, N2, N4, i: Integer;
  T: PSingle;
  Xp1, Xp2: PSingle;
  Y: PSingle;
  Yr, Yi, Re, Im: Single;
  T0, T1: Single;
  X1, X2: Single;
  Wp1, Wp2: Integer;
  J: Integer;
begin
  NN := N shr Shift;
  T := @Trig[TrigOffs[Shift]];
  N2 := NN shr 1;
  N4 := NN shr 2;

  // Pre-rotate into the FFT input (real/imag swapped: FFT instead of IFFT)
  Xp1 := InP;
  Xp2 := InP + Stride * (N2 - 1);
  for i := 0 to N4 - 1 do
  begin
    Yr := Xp2^ * T[i] + Xp1^ * T[N4 + i];
    Yi := Xp1^ * T[i] - Xp2^ * T[N4 + i];
    FRe[i] := Yi;
    FIm[i] := Yr;
    Inc(Xp1, 2 * Stride);
    Dec(Xp2, 2 * Stride);
  end;

  FftRec(@FRe[0], @FIm[0], 1, @TRe[0], @TIm[0], N4, @TwRe[Shift][0], @TwIm[Shift][0], 1);

  // Post-rotate and de-shuffle (from both ends)
  Y := OutP + (Overlap shr 1);
  for i := 0 to ((N4 + 1) shr 1) - 1 do
  begin
    Re := TIm[i];
    Im := TRe[i];
    T0 := T[i];
    T1 := T[N4 + i];
    Yr := Re * T0 + Im * T1;
    Yi := Re * T1 - Im * T0;
    J := N4 - 1 - i;
    Y[2 * i] := Yr;
    Y[2 * J + 1] := Yi;
    Re := TIm[J];
    Im := TRe[J];
    T0 := T[N4 - i - 1];
    T1 := T[N2 - i - 1];
    Yr := Re * T0 + Im * T1;
    Yi := Re * T1 - Im * T0;
    Y[2 * J] := Yr;
    Y[2 * i + 1] := Yi;
  end;

  // Mirror on both sides for TDAC
  Wp1 := 0;
  Wp2 := Overlap - 1;
  for i := 0 to (Overlap div 2) - 1 do
  begin
    X1 := OutP[Overlap - 1 - i];
    X2 := OutP[i];
    OutP[i] := Window[Wp2] * X2 - Window[Wp1] * X1;
    OutP[Overlap - 1 - i] := Window[Wp1] * X2 + Window[Wp2] * X1;
    Inc(Wp1);
    Dec(Wp2);
  end;
end;

// ---------------------------------------------------------------------------
// Comb filter (pitch post-filter), celt.c
// ---------------------------------------------------------------------------

procedure CombFilterConst(Y, X: PSingle; T, N: Integer; G10, G11, G12: Single);
var
  X0, X1, X2, X3, X4: Single;
  i: Integer;
begin
  X4 := X[-T - 2];
  X3 := X[-T - 1];
  X2 := X[-T];
  X1 := X[-T + 1];
  for i := 0 to N - 1 do
  begin
    X0 := X[i - T + 2];
    Y[i] := X[i] + G10 * X2 + G11 * (X1 + X3) + G12 * (X0 + X4);
    X4 := X3;
    X3 := X2;
    X2 := X1;
    X1 := X0;
  end;
end;

procedure CombFilter(Y, X: PSingle; T0, T1, N: Integer; G0, G1: Single; Tapset0, Tapset1: Integer; Window: PSingle; Overlap: Integer);
const
  GAINS: array[0..2, 0..2] of Single = (
    (0.3066406250, 0.2170410156, 0.1296386719),
    (0.4638671875, 0.2680664062, 0.0),
    (0.7998046875, 0.1000976562, 0.0)
  );
var
  i: Integer;
  G00, G01, G02, G10, G11, G12: Single;
  X0, X1, X2, X3, X4: Single;
  F: Single;
begin
  if (G0 = 0) and (G1 = 0) then
  begin
    if X <> Y then
      Move(X^, Y^, N * SizeOf(Single));
    Exit;
  end;
  T0 := Max(T0, COMBFILTER_MINPERIOD);
  T1 := Max(T1, COMBFILTER_MINPERIOD);
  G00 := G0 * GAINS[Tapset0][0];
  G01 := G0 * GAINS[Tapset0][1];
  G02 := G0 * GAINS[Tapset0][2];
  G10 := G1 * GAINS[Tapset1][0];
  G11 := G1 * GAINS[Tapset1][1];
  G12 := G1 * GAINS[Tapset1][2];
  X1 := X[-T1 + 1];
  X2 := X[-T1];
  X3 := X[-T1 - 1];
  X4 := X[-T1 - 2];
  if (G0 = G1) and (T0 = T1) and (Tapset0 = Tapset1) then
    Overlap := 0;
  for i := 0 to Overlap - 1 do
  begin
    X0 := X[i - T1 + 2];
    F := Window[i] * Window[i];
    Y[i] :=
      X[i]
      + ((1 - F) * G00) * X[i - T0]
      + ((1 - F) * G01) * (X[i - T0 + 1] + X[i - T0 - 1])
      + ((1 - F) * G02) * (X[i - T0 + 2] + X[i - T0 - 2])
      + (F * G10) * X2
      + (F * G11) * (X1 + X3)
      + (F * G12) * (X0 + X4);
    X4 := X3;
    X3 := X2;
    X2 := X1;
    X1 := X0;
  end;
  if G1 = 0 then
  begin
    if X <> Y then
      Move((X + Overlap)^, (Y + Overlap)^, (N - Overlap) * SizeOf(Single));
    Exit;
  end;
  CombFilterConst(Y + Overlap, X + Overlap, T1, N - Overlap, G10, G11, G12);
end;

end.

