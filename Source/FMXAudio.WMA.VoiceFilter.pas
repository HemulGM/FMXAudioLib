unit FMXAudio.WMA.VoiceFilter;
// Scalar Delphi WMA Voice postfilter, from FFmpeg n7.1 wmavoice.c.
// Copyright 2009 Ronald S. Bultje. LGPL-2.1-or-later.

interface

uses
  System.SysUtils;

type
  TVoiceFilterFloats = TArray<Single>;

  TWMAVoicePostfilter = class
  private
    FOrder, FHistory, FMinPitch, FMaxPitch, FStrength, FDC, FCacheSize: Integer;
    FTilt: Boolean;
    FZero, FSynth, FCache, FDenoise: TVoiceFilterFloats;
    FAGC: Single;
    FDCMem: array[0..1] of Single;
    FCos, FSin: array[0..510] of Single;
    FReal, FImag: array[0..64, 0..127] of Single;
    FDCT, FDST: array[0..63, 0..63] of Single;
    procedure RDFT(const Input: TVoiceFilterFloats; out Output: TVoiceFilterFloats; Inverse: Boolean);
    procedure Response(const Input: TVoiceFilterFloats; FCB, Length: Integer);
    procedure Wiener(var Signal: TVoiceFilterFloats; const LPC: TVoiceFilterFloats; FCB: Integer);
  public
    constructor Create(Order, History, MinPitch, MaxPitch: Integer; Flags: Cardinal);
    procedure Reset;
    procedure Process(const Synth: TVoiceFilterFloats; Offset: Integer; const LPC: TVoiceFilterFloats; FCB, Pitch: Integer; var PCM: TVoiceFilterFloats; Destination: Integer);
  end;

implementation

uses
  System.Math, FMXAudio.Types, FMXAudio.WMA.VoiceTables;

constructor TWMAVoicePostfilter.Create(Order, History, MinPitch, MaxPitch: Integer; Flags: Cardinal);
var
  i, j: Integer;
begin
  inherited Create;
  FOrder := Order;
  FHistory := History;
  FMinPitch := MinPitch;
  FMaxPitch := MaxPitch;
  FStrength := (Flags shr 2) and 15;
  FTilt := (Flags and $40) <> 0;
  FDC := (Flags shr 7) and 15;
  if FStrength >= 12 then
    raise EPlayerFormat.Create('Invalid WMA Voice denoise strength');
  SetLength(FZero, History + 80);
  SetLength(FSynth, Order + 130);
  SetLength(FCache, 160);
  SetLength(FDenoise, 130);
  for i := 0 to 255 do
  begin
    FCos[i] := Sin(Pi * (i + 0.5) / 512);
    FSin[i + 255] := FCos[i]
  end;
  for i := 0 to 254 do
  begin
    FSin[i] := -FSin[510 - i];
    FCos[510 - i] := FCos[i]
  end;
  for i := 0 to 64 do
    for j := 0 to 127 do
    begin
      FReal[i, j] := Cos(2 * Pi * i * j / 128);
      FImag[i, j] := -Sin(2 * Pi * i * j / 128)
    end;
  for i := 0 to 63 do
    for j := 0 to 63 do
    begin
      FDCT[i, j] := 2 * Cos(Pi * i * j / 63) / 64;
      if (j = 0) or (j = 63) then
        FDCT[i, j] := FDCT[i, j] * 0.5;
      FDST[i, j] := 2 * Sin(Pi * (i + 1) * (j + 1) / 65) / 64;
    end;
  Reset;
end;

procedure TWMAVoicePostfilter.Reset;
begin
  FillChar(FZero[0], Length(FZero) * 4, 0);
  FillChar(FSynth[0], Length(FSynth) * 4, 0);
  FillChar(FCache[0], Length(FCache) * 4, 0);
  FillChar(FDenoise[0], Length(FDenoise) * 4, 0);
  FAGC := 0;
  FCacheSize := 0;
  FillChar(FDCMem, SizeOf(FDCMem), 0);
end;

procedure TWMAVoicePostfilter.RDFT(const Input: TVoiceFilterFloats; out Output: TVoiceFilterFloats; Inverse: Boolean);
var
  i, j: Integer;
  R, Im: Double;
begin
  if not Inverse then
  begin
    SetLength(Output, 130);
    for i := 0 to 64 do
    begin
      R := 0;
      Im := 0;
      for j := 0 to 127 do
      begin
        R := R + Input[j] * FReal[i, j];
        Im := Im + Input[j] * FImag[i, j]
      end;
      Output[i * 2] := R;
      Output[i * 2 + 1] := Im;
    end;
  end
  else
  begin
    SetLength(Output, 130);
    for j := 0 to 127 do
    begin
      R := Input[0] + Input[128] * FReal[64, j];
      for i := 1 to 63 do
        R := R + 2 * (Input[i * 2] * FReal[i, j] + Input[i * 2 + 1] * FImag[i, j]);
      Output[j] := R;
    end;
  end;
end;

function Dot(const A, B: TVoiceFilterFloats; AStart, BStart, Count: Integer): Single;
begin
  Result := 0;
  for var i := 0 to Count - 1 do
    Result := Result + A[AStart + i] * B[BStart + i]
end;

function Tilt(const LPC: TVoiceFilterFloats; Count: Integer): Single;
begin
  Result := (LPC[0] + Dot(LPC, LPC, 0, 1, Count - 1)) / (1 + Dot(LPC, LPC, 0, 0, Count))
end;

procedure TiltSamples(var Samples: TVoiceFilterFloats; Count: Integer; Tilt: Single);
begin
  for var i := Count - 1 downto 1 do
    Samples[i] := Samples[i] - Tilt * Samples[i - 1]
end;

procedure TWMAVoicePostfilter.Response(const Input: TVoiceFilterFloats; FCB, Length: Integer);
var
  Spectrum, LogPower, Angles, Phase, Coeff, ResultPCM: TVoiceFilterFloats;
  n, j, Index, A, B: Integer;
  X, Y: Double;
  MinV, MaxV, Last, RangeV, GainMul, AngleMul, Pwr, Sq, V: Single;
  Sum: Double;
begin
  RDFT(Input, Spectrum, False);
  SetLength(LogPower, 130);
  SetLength(Angles, 130);
  SetLength(Phase, 130);
  Coeff := Copy(FDenoise);
  MinV := 15;
  MaxV := -15;
  Last := Log10(Max(Sqr(Spectrum[64]), Single(1E-30)));
  MinV := Min(MinV, Last);
  MaxV := Max(MaxV, Last);
  for n := 1 to 63 do
  begin
    V := Log10(Max(Sqr(Spectrum[n * 2]) + Sqr(Spectrum[n * 2 + 1]), Single(1E-30)));
    LogPower[n] := V;
    MinV := Min(MinV, V);
    MaxV := Max(MaxV, V);
  end;
  LogPower[0] := Log10(Max(Sqr(Spectrum[0]), Single(1E-30)));
  MinV := Min(MinV, LogPower[0]);
  MaxV := Max(MaxV, LogPower[0]);
  RangeV := Max(MaxV - MinV, Single(1E-20));
  LogPower[64] := Last;
  if FCB = 1 then
    GainMul := RangeV * (5 / 13)
  else
    GainMul := RangeV * (5 / 14.7);
  AngleMul := GainMul * (8 * Ln(10) / Pi);
  for n := 0 to 64 do
  begin
    Index := EnsureRange(Round((MaxV - LogPower[n]) * 64 / RangeV - 1), 0, 63);
    Pwr := WMAVOICE_DENOISE_POWER_TABLE[FStrength * 64 + Index];
    LogPower[n] := AngleMul * Pwr;
    Index := Trunc(Max(0.0, (Pwr * GainMul - 0.0295) * 70.570526123));
    if Index > 127 then
      Coeff[n] := WMAVOICE_ENERGY_TABLE[127] * Power(1.0331663, Index - 127)
    else
      Coeff[n] := WMAVOICE_ENERGY_TABLE[Index];
  end;
  for n := 0 to 63 do
  begin
    Sum := 0;
    for j := 0 to 63 do
      Sum := Sum + LogPower[j] * FDCT[n, j];
    Angles[n] := Sum;
  end;
  for n := 0 to 63 do
  begin
    Sum := 0;
    for j := 0 to 63 do
      Sum := Sum + Angles[j] * FDST[n, j];
    Phase[n] := Sum;
  end;
  // Preserve the scalar DST-I scratch value consumed by the Voice mapping.
  Sum := 0;
  for j := 0 to 64 do
  begin
    A := j * 2;
    B := A + 1;
    X := 0;
    Y := 0;
    if (A > 0) and (A < 65) then
      X := -Angles[A - 1]
    else if A > 65 then
      X := Angles[129 - A];
    if (B > 0) and (B < 65) then
      Y := -Angles[B - 1]
    else if B > 65 then
      Y := Angles[129 - B];
    Sum := Sum + Y * Cos(2 * Pi * 64 * j / 65) - X * Sin(2 * Pi * 64 * j / 65);
  end;
  Phase[64] := Sum;
  Index := 255 + EnsureRange(Trunc(Phase[64]), -255, 255);
  Coeff[0] := Coeff[0] * FCos[Index];
  Index := 255 + EnsureRange(Trunc(Phase[64] - 2 * Phase[63]), -255, 255);
  Last := Coeff[64] * FCos[Index];
  n := 63;
  repeat
    Index := 255 + EnsureRange(Trunc(-Phase[64] - 2 * Phase[n - 1]), -255, 255);
    Coeff[n * 2 + 1] := Coeff[n] * FSin[Index];
    Coeff[n * 2] := Coeff[n] * FCos[Index];
    Dec(n);
    if n = 0 then
      Break;
    Index := 255 + EnsureRange(Trunc(Phase[64] - 2 * Phase[n - 1]), -255, 255);
    Coeff[n * 2 + 1] := Coeff[n] * FSin[Index];
    Coeff[n * 2] := Coeff[n] * FCos[Index];
    Dec(n);
  until n < 1;
  Coeff[64] := Last;
  RDFT(Coeff, ResultPCM, True);
  FillChar(ResultPCM[Length], (128 - Length) * 4, 0);
  if FTilt then
  begin
    ResultPCM[Length - 1] := 0;
    TiltSamples(ResultPCM, Length, -1.8 * Tilt(ResultPCM, Length - 1));
  end;
  Sq := Dot(ResultPCM, ResultPCM, 0, 0, Length);
  if Sq > 0 then
    Sq := Sqrt(1 / Sq) / 64
  else
    Sq := 0;
  for n := 0 to Length - 1 do
    ResultPCM[n] := ResultPCM[n] * Sq;
  FDenoise := ResultPCM;
end;

procedure TWMAVoicePostfilter.Wiener(var Signal: TVoiceFilterFloats; const LPC: TVoiceFilterFloats; FCB: Integer);
var
  Coeff, Spec, Filter, Output: TVoiceFilterFloats;
  n, Limit, Length: Integer;
  V1, V2: Single;
begin
  Length := 47;
  if FCB <> 0 then
  begin
    SetLength(Coeff, 130);
    Coeff[0] := 1;
    for n := 0 to FOrder - 1 do
      Coeff[n + 1] := LPC[n];
    TiltSamples(Coeff, FOrder + 2, 0.7 * Tilt(LPC, FOrder));
    Response(Coeff, FCB, Length);
    FillChar(Signal[80], 48 * 4, 0);
    RDFT(Signal, Spec, False);
    RDFT(FDenoise, Filter, False);
    Spec[0] := Spec[0] * Filter[0];
    Spec[1] := Spec[1] * Filter[1];
    for n := 1 to 64 do
    begin
      V1 := Spec[n * 2];
      V2 := Spec[n * 2 + 1];
      Spec[n * 2] := V1 * Filter[n * 2] - V2 * Filter[n * 2 + 1];
      Spec[n * 2 + 1] := V2 * Filter[n * 2] + V1 * Filter[n * 2 + 1];
    end;
    RDFT(Spec, Output, True);
    Signal := Output;
  end;
  if FCacheSize > 0 then
  begin
    Limit := Min(FCacheSize, 80);
    for n := 0 to Limit - 1 do
      Signal[n] := Signal[n] + FCache[n];
    Dec(FCacheSize, Limit);
    if FCacheSize > 0 then
      Move(FCache[80], FCache[0], FCacheSize * 4);
  end;
  if FCB <> 0 then
  begin
    Limit := Min(Length, FCacheSize);
    for n := 0 to Limit - 1 do
      FCache[n] := FCache[n] + Signal[80 + n];
    if Limit < Length then
    begin
      Move(Signal[80 + Limit], FCache[Limit], (Length - Limit) * 4);
      FCacheSize := Length
    end;
  end;
end;

procedure TWMAVoicePostfilter.Process(const Synth: TVoiceFilterFloats; Offset: Integer; const LPC: TVoiceFilterFloats; FCB, Pitch: Integer; var PCM: TVoiceFilterFloats; Destination: Integer);
var
  n, j, Lag, Best: Integer;
  V, Optimal, Energy, Weight, SpeechEnergy, FilterEnergy, Gain, Tmp: Single;
  Input, Signal: TVoiceFilterFloats;
begin
  SetLength(Input, 80);
  for n := 0 to 79 do
  begin
    V := Synth[Offset + n];
    for j := 1 to FOrder do
      V := V + LPC[j - 1] * Synth[Offset + n - j];
    FZero[FHistory + n] := V;
    Input[n] := V;
  end;
  if FCB >= 2 then
  begin
    Optimal := 0;
    Best := -1;
    for Lag := Max(FMinPitch, Pitch - 3) to Min(FMaxPitch, Pitch + 3) do
    begin
      V := Dot(FZero, FZero, FHistory, FHistory - Lag, 80);
      if V > Optimal then
      begin
        Optimal := V;
        Best := Lag
      end
    end;
    if Best >= 0 then
    begin
      Energy := Dot(FZero, FZero, FHistory - Best, FHistory - Best, 80);
      if Energy > 0 then
      begin
        if Optimal <= Energy then
          Weight := Energy / (Energy + 0.6 * Optimal)
        else
          Weight := 0.625;
        for n := 0 to 79 do
          Input[n] := FZero[FHistory - Best + n] + Weight * (Input[n] - FZero[FHistory - Best + n]);
      end;
    end;
  end;
  for n := 0 to 79 do
  begin
    V := Input[n];
    for j := 1 to FOrder do
      V := V - LPC[j - 1] * FSynth[FOrder + n - j];
    FSynth[FOrder + n] := V;
  end;
  SetLength(Signal, 130);
  Move(FSynth[FOrder], Signal[0], 80 * 4);
  Move(FSynth[80], FSynth[0], FOrder * 4);
  Wiener(Signal, LPC, FCB);
  SpeechEnergy := 0;
  FilterEnergy := 0;
  for n := 0 to 79 do
  begin
    SpeechEnergy := SpeechEnergy + Abs(Synth[Offset + n]);
    FilterEnergy := FilterEnergy + Abs(Signal[n])
  end;
  Gain := 0;
  if FilterEnergy <> 0 then
    Gain := 0.01 * SpeechEnergy / FilterEnergy;
  for n := 0 to 79 do
  begin
    FAGC := 0.99 * FAGC + Gain;
    V := Signal[n] * FAGC;
    if FDC > 8 then
    begin
      Tmp := 0.93980580475 * V + 1.9330735188 * FDCMem[0] - 0.93589198496 * FDCMem[1];
      V := Tmp - 1.99997 * FDCMem[0] + FDCMem[1];
      FDCMem[1] := FDCMem[0];
      FDCMem[0] := Tmp;
    end;
    PCM[Destination + n] := V;
  end;
  Move(FZero[80], FZero[0], FHistory * 4);
end;

end.

