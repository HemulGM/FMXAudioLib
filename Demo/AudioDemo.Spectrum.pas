unit AudioDemo.Spectrum;

// FFT analysis ported from RetroMul / RetroTune.Spectrum.

interface

const
  TUNE_FFT_SIZE = 1024;
  TUNE_SPECTRUM_BANDS = 64;
  TUNE_SPECTRUM_MODES = 3;

type
  TTunePCMWindow = array[0..TUNE_FFT_SIZE - 1] of Single;

  TTuneStereoWindow = record
    Left, Right: TTunePCMWindow;
  end;

  TTuneStereoLevels = record
    // Linear full-scale amplitude; correlation -1..+1, zero for silence.
    RMS, Peak: array[0..1] of Single;
    Correlation: Single;
  end;

  TTuneSpectrum = array[0..TUNE_SPECTRUM_BANDS - 1] of Single;

// Hann-windowed FFT, logarithmic frequency bands, normalized -72..0 dBFS.
// This module has no UI/decoder dependencies and accepts any PCM sample rate.
procedure AnalyzeSpectrum(const Samples: TTunePCMWindow; SampleRate: Integer; out Bands: TTuneSpectrum);

procedure AnalyzeStereo(const Samples: TTuneStereoWindow; out Levels: TTuneStereoLevels);

implementation

uses
  System.Math;

procedure AnalyzeStereo(const Samples: TTuneStereoWindow; out Levels: TTuneStereoLevels);
var
  L, R, SumL, SumR, Cross: Double;
begin
  Levels := Default(TTuneStereoLevels);
  SumL := 0;
  SumR := 0;
  Cross := 0;
  for var i := 0 to TUNE_FFT_SIZE - 1 do
  begin
    L := Samples.Left[i];
    R := Samples.Right[i];
    SumL := SumL + L * L;
    SumR := SumR + R * R;
    Cross := Cross + L * R;
    Levels.Peak[0] := Max(Levels.Peak[0], Abs(L));
    Levels.Peak[1] := Max(Levels.Peak[1], Abs(R));
  end;
  Levels.RMS[0] := Sqrt(SumL / TUNE_FFT_SIZE);
  Levels.RMS[1] := Sqrt(SumR / TUNE_FFT_SIZE);
  if (SumL > 0) and (SumR > 0) then
    Levels.Correlation := EnsureRange(Cross / Sqrt(SumL * SumR), -1.0, 1.0);
end;

procedure AnalyzeSpectrum(const Samples: TTunePCMWindow; SampleRate: Integer; out Bands: TTuneSpectrum);
var
  Re, Im: array[0..TUNE_FFT_SIZE - 1] of Double;
  i, J, Bit, Len, Half, Base, k, FirstBin, LastBin, Band: Integer;
  Temp, Angle, Wr, Wi, Tr, Ti, StepR, StepI, Power, LowHz, HighHz, MaxHz: Double;
begin
  Bands := Default(TTuneSpectrum);
  if SampleRate <= 0 then
    Exit;
  FillChar(Im, SizeOf(Im), 0);
  for i := 0 to TUNE_FFT_SIZE - 1 do
    Re[i] := Samples[i] * (0.5 - 0.5 * Cos(2 * Pi * i / (TUNE_FFT_SIZE - 1)));
  J := 0;
  for i := 1 to TUNE_FFT_SIZE - 1 do
  begin
    Bit := TUNE_FFT_SIZE shr 1;
    while (J and Bit) <> 0 do
    begin
      J := J xor Bit;
      Bit := Bit shr 1;
    end;
    J := J xor Bit;
    if i < J then
    begin
      Temp := Re[i];
      Re[i] := Re[J];
      Re[J] := Temp;
    end;
  end;
  Len := 2;
  while Len <= TUNE_FFT_SIZE do
  begin
    Half := Len div 2;
    Angle := -2 * Pi / Len;
    StepR := Cos(Angle);
    StepI := Sin(Angle);
    Base := 0;
    while Base < TUNE_FFT_SIZE do
    begin
      Wr := 1;
      Wi := 0;
      for k := 0 to Half - 1 do
      begin
        i := Base + k;
        J := i + Half;
        Tr := Wr * Re[J] - Wi * Im[J];
        Ti := Wr * Im[J] + Wi * Re[J];
        Re[J] := Re[i] - Tr;
        Im[J] := Im[i] - Ti;
        Re[i] := Re[i] + Tr;
        Im[i] := Im[i] + Ti;
        Temp := Wr * StepR - Wi * StepI;
        Wi := Wr * StepI + Wi * StepR;
        Wr := Temp;
      end;
      Inc(Base, Len);
    end;
    Len := Len * 2;
  end;
  MaxHz := Min(20000.0, SampleRate / 2.0);
  LowHz := Min(30.0, MaxHz / 2);
  for Band := 0 to TUNE_SPECTRUM_BANDS - 1 do
  begin
    HighHz := Min(30.0, MaxHz / 2) * System.Math.Power(MaxHz / Min(30.0, MaxHz / 2), (Band + 1) / TUNE_SPECTRUM_BANDS);
    FirstBin := EnsureRange(Floor(LowHz * TUNE_FFT_SIZE / SampleRate), 1, TUNE_FFT_SIZE div 2);
    LastBin := EnsureRange(Ceil(HighHz * TUNE_FFT_SIZE / SampleRate), FirstBin, TUNE_FFT_SIZE div 2);
    Power := 0;
    for i := FirstBin to LastBin do
      Power := Max(Power, Sqr(Re[i]) + Sqr(Im[i]));
    // Hann coherent gain is ~0.5, so sine peak amplitude = magnitude * 4/N.
    Power := Sqrt(Power) * 4 / TUNE_FFT_SIZE;
    Bands[Band] := EnsureRange((20 * Log10(Max(Power, 0.000001)) + 72) / 72, 0.0, 1.0);
    LowHz := HighHz;
  end;
end;

end.
