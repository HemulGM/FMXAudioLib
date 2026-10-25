unit FMXAudio.WMA.Voice;
// Delphi port of FFmpeg n7.1 wmavoice.c, copyright 2009 Ronald S. Bultje.
// LGPL-2.1-or-later; see Licenses/COPYING.LGPLv2.1.
{$Q-}
{$R-}

interface

uses
  System.SysUtils, System.Generics.Collections, FMXAudio.Types,
  FMXAudio.Bitstream, FMXAudio.WMA.VoiceFilter;

type
  TVoiceFloats = TArray<Single>;

  TVoiceLSP = TArray<Double>;

  TWMAVoiceDecoder = class(TInterfacedObject, IAudioDecoder)
  private
    type
      TDescription = record
        Blocks, LogBlocks, ACB, FCB, Pairs: Integer
      end;

      TPulses = record
        Count, Lag: Integer;
        NoRepeat: Cardinal;
        X: array[0..15] of Integer;
        Y: array[0..15] of Single;
      end;
  private
    FRate, FAlign, FSpillBits, FHistory, FOrder, FQMode, FDefaultMode, FMinPitch, FMaxPitch, FPitchBits: Integer;
    FBlockPitchBits, FBlockPitchRange, FDeltaBits, FDeltaRange, FLastPitch, FLastACB, FPitchDiff, FFrameCount: Integer;
    FConv: array[0..3] of Integer;
    FVBM: array[0..24] of Integer;
    FVLC: TVLCTable;
    FBits: TBitReader;
    FResidual, FAPF, FAWExtended: Boolean;
    FAWRange, FAWNext: Integer;
    FAWCount, FAWOffset: array[0..1] of Integer;
    FSilence: Single;
    FPrevLSP: TVoiceLSP;
    FExcHistory, FSynthHistory: TVoiceFloats;
    FPostfilter: TWMAVoicePostfilter;
    FGain: array[0..5] of Single;
    FTail: TBytes;
    FTailBits: Integer;
    FPosition: Int64;
    FOutput: TQueue<TAudioFrame>;
    procedure Independent(out Values: TVoiceLSP);
    procedure Residual(out LSP, A1, A2: TVoiceLSP);
    procedure AWCoordinates(const Pitch: array of Integer);
    procedure AWSet1(Block: Integer; var Pulses: TPulses);
    function AWSet2(Block: Integer; var Pulses: TPulses): Boolean;
    function Rng(Block, Size: Integer): Integer;
    procedure SynthesizeBlock(Block, Size, Pitch, Offset: Integer; const Desc: TDescription; var Exc: TVoiceFloats);
    procedure SynthesizeFrame(FrameIndex: Integer; const LSP, Previous: TVoiceLSP; var Exc, Synth, PCM: TVoiceFloats);
    procedure Superframe;
    procedure Append(var Bits: TBitReader; Count: Integer);
  public
    constructor Create;
    destructor Destroy; override;
    procedure Configure(const Track: TTrackInfo);
    procedure Send(const Packet: TMediaPacket);
    function Receive(out Frame: TAudioFrame): Boolean;
    procedure Flush;
    procedure Reset;
  end;

implementation

uses
  System.Math, FMXAudio.WMA.VoiceTables;

const
  DESCRIPTIONS: array[0..16] of TWMAVoiceDecoder.TDescription = (
    (Blocks: 1; LogBlocks: 0; ACB: 0; FCB: 0; Pairs: 0),
    (Blocks: 2; LogBlocks: 1; ACB: 0; FCB: 1; Pairs: 0),
    (Blocks: 2; LogBlocks: 1; ACB: 1; FCB: 2; Pairs: 0),
    (Blocks: 2; LogBlocks: 1; ACB: 1; FCB: 3; Pairs: 2),
    (Blocks: 2; LogBlocks: 1; ACB: 1; FCB: 3; Pairs: 5),
    (Blocks: 4; LogBlocks: 2; ACB: 1; FCB: 3; Pairs: 0),
    (Blocks: 4; LogBlocks: 2; ACB: 1; FCB: 3; Pairs: 2),
    (Blocks: 4; LogBlocks: 2; ACB: 1; FCB: 3; Pairs: 5),
    (Blocks: 2; LogBlocks: 1; ACB: 2; FCB: 3; Pairs: 0),
    (Blocks: 2; LogBlocks: 1; ACB: 2; FCB: 3; Pairs: 2),
    (Blocks: 2; LogBlocks: 1; ACB: 2; FCB: 3; Pairs: 5),
    (Blocks: 4; LogBlocks: 2; ACB: 2; FCB: 3; Pairs: 0),
    (Blocks: 4; LogBlocks: 2; ACB: 2; FCB: 3; Pairs: 2),
    (Blocks: 4; LogBlocks: 2; ACB: 2; FCB: 3; Pairs: 5),
    (Blocks: 8; LogBlocks: 3; ACB: 2; FCB: 3; Pairs: 0),
    (Blocks: 8; LogBlocks: 3; ACB: 2; FCB: 3; Pairs: 2),
    (Blocks: 8; LogBlocks: 3; ACB: 2; FCB: 3; Pairs: 5)
  );

function CeilLog(Value: Integer): Integer;
begin
  Result := 0;
  Dec(Value);
  while Value > 0 do
  begin
    Value := Value shr 1;
    Inc(Result)
  end
end;

function ASR(Value, Count: Integer): Integer; inline;
begin
  if Value < 0 then
    Result := not ((not Value) shr Count)
  else
    Result := Value shr Count
end;

function LE(const Data: TBytes; Offset, Count: Integer): Cardinal;
begin
  if (Offset < 0) or (Offset > Length(Data) - Count) then
    raise EPlayerFormat.Create('Missing WMA Voice configuration');
  Result := 0;
  for var i := 0 to Count - 1 do
    Result := Result or (Cardinal(Data[Offset + i]) shl (8 * i));
end;

constructor TWMAVoiceDecoder.Create;
begin
  inherited;
  FOutput := TQueue<TAudioFrame>.Create
end;

destructor TWMAVoiceDecoder.Destroy;
begin
  FPostfilter.Free;
  FOutput.Free;
  inherited
end;

procedure TWMAVoiceDecoder.Configure(const Track: TTrackInfo);
const
  LENGTHS: array[0..21] of Byte = (2, 2, 2, 4, 4, 4, 6, 6, 6, 8, 8, 8, 10, 10, 10, 12, 12, 12, 14, 14, 14, 14);
var
  Flags: Cardinal;
  Codes: array[0..21] of Cardinal;
  Code: Cardinal;
  Count: array[0..7] of Integer;
  i, V, RangeValue: Integer;
begin
  if LE(Track.CodecConfig, 0, 2) <> $0a then
    raise EPlayerUnsupported.Create('Not WMA Voice');
  if LE(Track.CodecConfig, 16, 2) <> 46 then
    raise EPlayerFormat.Create('Invalid WMA Voice extradata size');
  FRate := LE(Track.CodecConfig, 4, 4);
  FAlign := LE(Track.CodecConfig, 12, 2);
  if (FAlign < 1) or (FAlign > 1048576) then
    raise EPlayerFormat.Create('Invalid WMA Voice block alignment');
  Flags := LE(Track.CodecConfig, 36, 4);
  FAPF := (Flags and 1) <> 0;
  FQMode := Ord((Flags and $2000) <> 0);
  FDefaultMode := Ord((Flags and $4000) <> 0);
  FOrder := 10;
  if (Flags and $1000) <> 0 then
    FOrder := 16;
  FSpillBits := 3 + CeilLog(FAlign);
  FBits.Init(Copy(Track.CodecConfig, 40, 24));
  FillChar(Count, SizeOf(Count), 0);
  for i := 0 to 24 do
    FVBM[i] := -1;
  for i := 0 to 16 do
  begin
    V := FBits.ReadBits(3);
    if Count[V] > 3 then
      raise EPlayerFormat.Create('Invalid WMA Voice mode tree');
    FVBM[V * 3 + Count[V]] := i;
    Inc(Count[V]);
  end;
  Code := 0;
  for i := 0 to 21 do
  begin
    Codes[i] := Code shr (32 - LENGTHS[i]);
    Inc(Code, Cardinal(1) shl (32 - LENGTHS[i]))
  end;
  FVLC.Build(Codes, LENGTHS);
  FMinPitch := ((FRate shl 8) div 400 + 50) shr 8;
  FMaxPitch := ((FRate shl 8) * 37 div 2000 + 50) shr 8;
  RangeValue := FMaxPitch - FMinPitch;
  FHistory := FMaxPitch + 8;
  if (FMinPitch < 1) or (FHistory > 416) or (RangeValue <= 0) then
    raise EPlayerFormat.Create('Invalid WMA Voice sample rate');
  FPitchBits := CeilLog(RangeValue);
  FConv[0] := FMinPitch;
  FConv[1] := (RangeValue * 25) shr 6;
  FConv[2] := (RangeValue * 44) shr 6;
  FConv[3] := FMaxPitch - 1;
  FDeltaRange := (RangeValue shr 3) and not 15;
  if FDeltaRange <= 0 then
    raise EPlayerFormat.Create('Invalid WMA Voice delta pitch');
  FDeltaBits := 1 + CeilLog(FDeltaRange);
  FBlockPitchRange := FConv[2] + FConv[3] + 1 + 2 * (FConv[1] - 2 * FMinPitch);
  FBlockPitchBits := CeilLog(FBlockPitchRange);
  FreeAndNil(FPostfilter);
  if FAPF then
    FPostfilter := TWMAVoicePostfilter.Create(FOrder, FHistory, FMinPitch, FMaxPitch, Flags);
  SetLength(FPrevLSP, FOrder);
  SetLength(FExcHistory, FHistory);
  SetLength(FSynthHistory, FOrder);
  Reset;
end;

procedure TWMAVoiceDecoder.Reset;
begin
  if FPostfilter <> nil then
    FPostfilter.Reset;
  FOutput.Clear;
  FTail := nil;
  FTailBits := 0;
  FFrameCount := 0;
  FPosition := 0;
  FLastPitch := 40;
  FLastACB := 0;
  for var i := 0 to FOrder - 1 do
    FPrevLSP[i] := Pi * (i + 1) / (FOrder + 1);
  if FHistory > 0 then
    FillChar(FExcHistory[0], FHistory * 4, 0);
  if FOrder > 0 then
    FillChar(FSynthHistory[0], FOrder * 4, 0);
  FillChar(FGain, SizeOf(FGain), 0);
end;

procedure Dequant(var Dest: TVoiceLSP; DestStart, Num: Integer; const Values, Sizes: array of Integer; const Table: array of Byte; const Mul, Base: array of Double);
var
  i, j, Offset: Integer;
begin
  if Length(Dest) < DestStart + Num then
    SetLength(Dest, DestStart + Num);
  for i := 0 to Num - 1 do
    Dest[DestStart + i] := 0;
  Offset := 0;
  for i := 0 to High(Values) do
  begin
    for j := 0 to Num - 1 do
      Dest[DestStart + j] := Dest[DestStart + j] + Base[i] + Mul[i] * Table[Offset + Values[i] * Num + j];
    Inc(Offset, Sizes[i] * Num);
  end;
end;

procedure TWMAVoiceDecoder.Independent(out Values: TVoiceLSP);
var
  V: array[0..4] of Integer;
begin
  V[0] := FBits.ReadBits(8);
  V[1] := FBits.ReadBits(6);
  if FOrder = 10 then
  begin
    V[2] := FBits.ReadBits(5);
    V[3] := FBits.ReadBits(5);
    Dequant(
      Values,
      0,
      10,
      [V[0], V[1], V[2], V[3]],
      [256, 64, 32, 32],
      WMAVOICE_DQ_LSP10I,
      [5.2187144800e-3, 1.4626986422e-3, 9.6179549166e-4, 1.1325736225e-3],
      [Pi * (-2.15522e-1), Pi * (-6.1646e-2), Pi * (-3.3486e-2), Pi * (-5.7408e-2)]
    );
  end
  else
  begin
    V[2] := FBits.ReadBits(7);
    V[3] := FBits.ReadBits(6);
    V[4] := FBits.ReadBits(7);
    Dequant(
      Values,
      0,
      5,
      [V[0], V[1]],
      [256, 64],
      WMAVOICE_DQ_LSP16I1,
      [3.3439586280e-3, 6.9908173703e-4],
      [Pi * (-1.27576e-1), Pi * (-2.4292e-2)]
    );
    Dequant(
      Values,
      5,
      5,
      [V[2], V[3]],
      [128, 64],
      WMAVOICE_DQ_LSP16I2,
      [3.3216608306e-3, 1.0334960326e-3],
      [Pi * (-1.28094e-1), Pi * (-3.2128e-2)]
    );
    Dequant(Values, 10, 6, [V[4]], [128], WMAVOICE_DQ_LSP16I3, [3.1899104283e-3], [Pi * (-1.29816e-1)]);
  end;
end;

procedure TWMAVoiceDecoder.Residual(out LSP, A1, A2: TVoiceLSP);
var
  V: array[0..2] of Integer;
  Interpol, i: Integer;
  Previous, Delta, M0, M1: Double;
begin
  Independent(LSP);
  Interpol := FBits.ReadBits(5);
  V[0] := FBits.ReadBits(7);
  if FOrder = 10 then
  begin
    V[1] := FBits.ReadBits(6);
    V[2] := FBits.ReadBits(6)
  end
  else
  begin
    V[1] := FBits.ReadBits(7);
    V[2] := FBits.ReadBits(7)
  end;
  SetLength(A1, FOrder * 2);
  for i := 0 to FOrder - 1 do
  begin
    if FOrder = 10 then
      Previous := FPrevLSP[i] - WMAVOICE_MEAN_LSF10[FDefaultMode * 10 + i]
    else
      Previous := FPrevLSP[i] - WMAVOICE_MEAN_LSF16[FDefaultMode * 16 + i];
    Delta := Previous - LSP[i];
    if FOrder = 10 then
    begin
      if FQMode = 0 then
      begin
        M0 := WMAVOICE_LSP10_INTERCOEFF_A[Interpol * 20 + i];
        M1 := WMAVOICE_LSP10_INTERCOEFF_A[Interpol * 20 + 10 + i]
      end
      else
      begin
        M0 := WMAVOICE_LSP10_INTERCOEFF_B[Interpol * 20 + i];
        M1 := WMAVOICE_LSP10_INTERCOEFF_B[Interpol * 20 + 10 + i]
      end;
    end
    else
    begin
      if FQMode = 0 then
      begin
        M0 := WMAVOICE_LSP16_INTERCOEFF_A[Interpol * 32 + i];
        M1 := WMAVOICE_LSP16_INTERCOEFF_A[Interpol * 32 + 16 + i]
      end
      else
      begin
        M0 := WMAVOICE_LSP16_INTERCOEFF_B[Interpol * 32 + i];
        M1 := WMAVOICE_LSP16_INTERCOEFF_B[Interpol * 32 + 16 + i]
      end;
    end;
    A1[i] := M0 * Delta + LSP[i];
    A1[FOrder + i] := M1 * Delta + LSP[i];
  end;
  if FOrder = 10 then
    Dequant(
      A2,
      0,
      20,
      V,
      [128, 64, 64],
      WMAVOICE_DQ_LSP10R,
      [2.5807601174e-3, 1.2354460219e-3, 1.1763821673e-3],
      [Pi * (-1.07448e-1), Pi * (-5.2706e-2), Pi * (-5.1634e-2)]
    )
  else
  begin
    Dequant(A2, 0, 10, [V[0]], [128], WMAVOICE_DQ_LSP16R1, [1.2232979501e-3], [Pi * (-5.5830e-2)]);
    Dequant(A2, 10, 10, [V[1]], [128], WMAVOICE_DQ_LSP16R2, [1.4062241527e-3], [Pi * (-5.2908e-2)]);
    Dequant(A2, 20, 12, [V[2]], [128], WMAVOICE_DQ_LSP16R3, [1.6114744851e-3], [Pi * (-5.4776e-2)]);
  end;
end;

procedure TWMAVoiceDecoder.AWCoordinates(const Pitch: array of Integer);
const
  STARTS: array[0..93] of Integer = (
    -11, -9, -7, -5, -3, -1, 1, 3, 5, 7, 9, 11, 13, 15, 18, 17,
    19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 35,
    37, 39, 41, 43, 45, 47, 49, 51, 53, 55, 57, 59, 61, 63, 65, 67,
    69, 71, 73, 75, 77, 79, 81, 83, 85, 87, 89, 91, 93, 95, 97, 99,
    101, 103, 105, 107, 109, 111, 113, 115, 117, 119, 121, 123, 125, 127, 129, 131,
    133, 135, 137, 139, 141, 143, 145, 147, 149, 151, 153, 155, 157, 159
  );
var
  Bits, Offset: Integer;
begin
  Bits := FBits.ReadBits(6);
  FAWExtended := Bits >= 54;
  if FAWExtended then
    Inc(Bits, (Bits - 54) * 3 + Integer(FBits.ReadBits(2)));
  if Bits > High(STARTS) then
    raise EPlayerFormat.Create('Invalid WMA Voice AW offset');
  FAWRange := 16;
  if Min(Pitch[0], Pitch[1]) > 32 then
    FAWRange := 24;
  Offset := STARTS[Bits];
  while Offset < 0 do
    Inc(Offset, Pitch[0]);
  FAWCount[0] := (Pitch[0] - 1 + 80 - Offset) div Pitch[0];
  FAWOffset[0] := Offset - FAWRange div 2;
  Inc(Offset, FAWCount[0] * Pitch[0]);
  FAWCount[1] := (Pitch[1] - 1 + 160 - Offset) div Pitch[1];
  FAWOffset[1] := Offset - (160 + FAWRange) div 2;
  if STARTS[Bits] < 80 then
  begin
    while FAWOffset[1] - Pitch[1] + FAWRange > 0 do
      Dec(FAWOffset[1], Pitch[1]);
    if STARTS[Bits] < 0 then
      while FAWOffset[0] - Pitch[0] + FAWRange > 0 do
        Dec(FAWOffset[0], Pitch[0]);
  end;
end;

procedure TWMAVoiceDecoder.AWSet1(Block: Integer; var Pulses: TPulses);
var
  Value, n, VMask, IMask, Shift, NPulses, Num2, Delta, Index: Integer;
  V: Single;
begin
  n := 12;
  if FAWExtended and (Block = 0) then
    Dec(n, 2);
  Value := FBits.ReadBits(n);
  if FAWCount[Block] > 0 then
  begin
    if FAWRange = 24 then
    begin
      NPulses := 3;
      VMask := 8;
      IMask := 7;
      Shift := 4
    end
    else
    begin
      NPulses := 4;
      VMask := 4;
      IMask := 3;
      Shift := 3
    end;
    for n := NPulses - 1 downto 0 do
    begin
      Index := Pulses.Count;
      Pulses.Y[Index] := 1;
      if (Value and VMask) <> 0 then
        Pulses.Y[Index] := -1;
      Pulses.X[Index] := (Value and IMask) * NPulses + n + FAWOffset[Block];
      while Pulses.X[Index] < 0 do
        Inc(Pulses.X[Index], Pulses.Lag);
      if Pulses.X[Index] < 80 then
        Inc(Pulses.Count);
      Value := Value shr Shift;
    end;
  end
  else
  begin
    Num2 := (Value and $1ff) shr 1;
    if Num2 < 79 then
    begin
      Delta := 1;
      Index := Num2 + 1
    end
    else if Num2 < 156 then
    begin
      Delta := 3;
      Index := Num2 + 1 - 77
    end
    else if Num2 < 231 then
    begin
      Delta := 5;
      Index := Num2 + 1 - 152
    end
    else
    begin
      Delta := 7;
      Index := Num2 + 1 - 225
    end;
    V := 1;
    if (Value and $200) <> 0 then
      V := -1;
    n := Pulses.Count;
    Pulses.NoRepeat := Pulses.NoRepeat or (3 shl n);
    Pulses.X[n] := Index - Delta;
    Pulses.Y[n] := V;
    Pulses.X[n + 1] := Index;
    if (Value and 1) <> 0 then
      Pulses.Y[n + 1] := -V
    else
      Pulses.Y[n + 1] := V;
    Inc(Pulses.Count, 2);
  end;
end;

function TWMAVoiceDecoder.AWSet2(Block: Integer; var Pulses: TPulses): Boolean;
var
  Mask: array[0..8] of Word;
  PulseOff, Start, Index, RangeValue, i, Exclude, Shift, MaskAt, AIndex, StartOff, n: Integer;
begin
  PulseOff := FAWOffset[Block];
  StartOff := 0;
  if FAWCount[Block] > 0 then
    while PulseOff + FAWRange < 1 do
      Inc(PulseOff, Pulses.Lag);
  if FAWCount[0] > 0 then
  begin
    if Block = 0 then
      RangeValue := 32
    else
    begin
      RangeValue := 8;
      if FAWCount[Block] > 0 then
        PulseOff := FAWNext
    end;
  end
  else
    RangeValue := 16;
  Start := 0;
  if FAWCount[Block] > 0 then
    Start := PulseOff - RangeValue div 2;
  FillChar(Mask, SizeOf(Mask), 0);
  for i := 2 to 6 do
    Mask[i] := $ffff;
  if FAWCount[Block] > 0 then
  begin
    Index := PulseOff;
    while Index < 80 do
    begin
      MaskAt := ASR(Index, 4) + 2;
      Shift := 16 - (Index and 15);
      Exclude := FAWRange;
      if (MaskAt < 0) or (MaskAt > 7) then
        raise EPlayerFormat.Create('Invalid WMA Voice AW mask');
      Mask[MaskAt] := Mask[MaskAt] and Word(Cardinal($ffff) shl Shift);
      Inc(MaskAt);
      Dec(Exclude, Shift);
      if Exclude >= 16 then
      begin
        Mask[MaskAt] := 0;
        Inc(MaskAt);
        Mask[MaskAt] := Mask[MaskAt] and ($ffff shr (Exclude - 16))
      end
      else
        Mask[MaskAt] := Mask[MaskAt] and ($ffff shr Exclude);
      Inc(Index, Pulses.Lag);
    end;
  end;
  n := 4;
  if FAWCount[0] > 0 then
    n := 5 - 2 * Block;
  AIndex := FBits.ReadBits(n);
  n := 0;
  while n <= AIndex do
  begin
    Index := Start;
    while Index < 0 do
      Inc(Index, Pulses.Lag);
    if Index >= 80 then
    begin
      Index := -1;
      for i := 0 to 4 do
        if Mask[i + 2] <> 0 then
        begin
          Index := i * 16 + 15;
          RangeValue := Mask[i + 2];
          while RangeValue > 1 do
          begin
            Dec(Index);
            RangeValue := RangeValue shr 1
          end;
          Break;
        end;
      if Index < 0 then
        Exit(False);
    end;
    i := Index shr 4;
    if (Mask[i + 2] and ($8000 shr (Index and 15))) <> 0 then
    begin
      Mask[i + 2] := Mask[i + 2] and not ($8000 shr (Index and 15));
      Inc(n);
      StartOff := Index
    end;
    Inc(Start);
  end;
  i := Pulses.Count;
  Pulses.X[i] := StartOff;
  Pulses.Y[i] := 1;
  if FBits.ReadBit then
    Pulses.Y[i] := -1;
  Inc(Pulses.Count);
  n := (80 - StartOff) mod Pulses.Lag;
  FAWNext := 0;
  if n <> 0 then
    FAWNext := Pulses.Lag - n;
  Result := True;
end;

function TWMAVoiceDecoder.Rng(Block, Size: Integer): Integer;
const
  DIVS: array[0..8, 0..1] of Cardinal = (
    (8332, 2147483649),
    (4545, 0),
    (3124, 2952790016),
    (2380, 3067833795),
    (1922, 3799394150),
    (1612, 3186588659),
    (1388, 3221225496),
    (1219, 1676084800),
    (1086, 3641385345)
  );
var
  X, Y, Z: Cardinal;
begin
  X := Block * 1877 + FFrameCount;
  if X >= $ffff then
    Dec(X, $ffff);
  Y := X - 9 * Cardinal((UInt64(477218589) * X) shr 32);
  Z := Word(X * DIVS[Y, 0] + Cardinal((UInt64(X) * DIVS[Y, 1]) shr 32));
  Result := Integer(Z) mod (1000 - Size);
end;

procedure Interpolate(var Exc: TVoiceFloats; Offset, Input, Precision, Frac, FilterLength, Count: Integer; const Coeff: array of Single);
var
  n, i, Index: Integer;
  V: Single;
begin
  for n := 0 to Count - 1 do
  begin
    Index := 0;
    V := 0;
    for i := 0 to FilterLength - 1 do
    begin
      V := V + Exc[Input + n + i] * Coeff[Index + Frac];
      Inc(Index, Precision);
      V := V + Exc[Input + n - i - 1] * Coeff[Index - Frac];
    end;
    Exc[Offset + n] := V;
  end;
end;

procedure TWMAVoiceDecoder.SynthesizeBlock(Block, Size, Pitch, Offset: Integer; const Desc: TDescription; var Exc: TVoiceFloats);
const
  GAIN_COEFF: array[0..5] of Single = (0.8169, -0.06545, 0.1726, 0.0185, -0.0359, 0.0458);
var
  Pulses: TPulses;
  Fixed: TVoiceFloats;
  n, i, Index, Weight, Position, Pos1, Pos2, Width, Count, AbsIndex, Pitch16, Lag, Index16, Next16: Integer;
  V, PredError, ACBGain, FCBGain: Single;
begin
  if Desc.ACB = 0 then
  begin
    if Desc.FCB = 0 then
    begin
      Index := Rng(Block, Size);
      V := FSilence
    end
    else
    begin
      Index := FBits.ReadBits(8);
      V := WMAVOICE_GAIN_UNIVERSAL[FBits.ReadBits(6)]
    end;
    FillChar(FGain, SizeOf(FGain), 0);
    for n := 0 to Size - 1 do
      Exc[Offset + n] := WMAVOICE_STD_CODEBOOK[Index + n] * V;
    Exit;
  end;
  Pulses := Default(TPulses);
  Pulses.Lag := Pitch shr 2;
  if Pulses.Lag < 1 then
    raise EPlayerFormat.Create('Invalid WMA Voice pitch lag');
  SetLength(Fixed, Size);
  if Desc.FCB = 2 then
  begin
    AWSet1(Block, Pulses);
    if not AWSet2(Block, Pulses) then
    begin
      Index := Rng(Block, Size);
      for n := 0 to Size - 1 do
        Exc[Offset + n] := WMAVOICE_STD_CODEBOOK[Index + n] * FSilence;
      FBits.Skip(8);
      Exit;
    end;
  end
  else
  begin
    Width := 5 - Desc.LogBlocks;
    Pulses.NoRepeat := $ffffffff;
    for n := 0 to 4 do
    begin
      V := -1;
      if FBits.ReadBit then
        V := 1;
      Pos1 := FBits.ReadBits(Width);
      i := Pulses.Count;
      Pulses.X[i] := n + 5 * Pos1;
      Pulses.Y[i] := V;
      Inc(Pulses.Count);
      if n < Desc.Pairs then
      begin
        Pos2 := FBits.ReadBits(Width);
        i := Pulses.Count;
        Pulses.X[i] := n + 5 * Pos2;
        if Pos1 < Pos2 then
          Pulses.Y[i] := -V
        else
          Pulses.Y[i] := V;
        Inc(Pulses.Count);
      end;
    end;
  end;
  for i := 0 to Pulses.Count - 1 do
  begin
    Position := Pulses.X[i];
    if Position < 0 then
      raise EPlayerFormat.Create('Negative WMA Voice fixed pulse');
    while Position < Size do
    begin
      Fixed[Position] := Fixed[Position] + Pulses.Y[i];
      if (Pulses.NoRepeat and (Cardinal(1) shl i)) <> 0 then
        Break;
      Inc(Position, Pulses.Lag);
    end;
  end;
  Index := FBits.ReadBits(7);
  V := 0;
  for n := 0 to 5 do
    V := V + FGain[n] * GAIN_COEFF[n];
  FCBGain := Exp(V - 5.2409161640 + WMAVOICE_GAIN_CODEBOOK_FCB[Index]);
  ACBGain := WMAVOICE_GAIN_CODEBOOK_ACB[Index];
  PredError := EnsureRange(WMAVOICE_GAIN_CODEBOOK_FCB[Index], -2.9957322736, 1.6094379124);
  Weight := 8 shr Desc.LogBlocks;
  Move(FGain[0], FGain[Weight], (6 - Weight) * 4);
  for n := 0 to Weight - 1 do
    FGain[n] := PredError;
  if Desc.ACB = 1 then
  begin
    n := 0;
    while n < Size do
    begin
      AbsIndex := Block * Size + n;
      Pitch16 := (FLastPitch shl 16) + FPitchDiff * AbsIndex;
      Lag := ASR(Pitch16 + $6fff, 16);
      Index16 := ((Lag shl 16) - Pitch16) * 8 + $58000;
      Index := ASR(Index16, 16);
      if FPitchDiff <> 0 then
      begin
        if FPitchDiff > 0 then
          Next16 := Index16 and not $ffff
        else
          Next16 := (Index16 + $10000) and not $ffff;
        Count := EnsureRange((Index16 - Next16) div FPitchDiff div 8, 1, Size - n);
      end
      else
        Count := Size;
      if (Index < 0) or (Index > 16) then
        raise EPlayerFormat.Create('Invalid WMA Voice interpolation phase');
      Interpolate(Exc, Offset + n, Offset + n - Lag, 17, Index, 9, Count, WMAVOICE_IPOL1_COEFFS);
      Inc(n, Count);
    end;
  end
  else
  begin
    Lag := Pitch shr 2;
    Index := Pitch and 3;
    if Index <> 0 then
      Interpolate(Exc, Offset, Offset - Lag, 4, Index, 8, Size, WMAVOICE_IPOL2_COEFFS)
    else
      for n := 0 to Size - 1 do
        Exc[Offset + n] := Exc[Offset + n - Lag];
  end;
  for n := 0 to Size - 1 do
    Exc[Offset + n] := ACBGain * Exc[Offset + n] + FCBGain * Fixed[n];
end;

procedure LSPToLPC(const LSP: TVoiceLSP; out LPC: TVoiceFloats);
var
  P, Q: array[0..8] of Double;
  i, Half: Integer;
  PA, QA: Double;

  procedure Poly(var Values: array of Double; Start: Integer);
  var
    i, j: Integer;
    V: Double;
  begin
    Values[0] := 1;
    Values[1] := -2 * LSP[Start];
    for i := 2 to Half do
    begin
      V := -2 * LSP[Start + 2 * (i - 1)];
      Values[i] := V * Values[i - 1] + 2 * Values[i - 2];
      for j := i - 1 downto 2 do
        Values[j] := Values[j] + Values[j - 1] * V + Values[j - 2];
      Values[1] := Values[1] + V;
    end;
  end;

begin
  Half := Length(LSP) div 2;
  Poly(P, 0);
  Poly(Q, 1);
  SetLength(LPC, Length(LSP));
  for i := Half - 1 downto 0 do
  begin
    PA := P[i + 1] + P[i];
    QA := Q[i + 1] - Q[i];
    LPC[i] := 0.5 * (PA + QA);
    LPC[Length(LPC) - 1 - i] := 0.5 * (PA - QA)
  end;
end;

procedure Stabilize(var LSP: TVoiceLSP);
var
  i, j: Integer;
  V: Double;
begin
  LSP[0] := Max(LSP[0], 0.0015 * Pi);
  for i := 1 to High(LSP) do
    LSP[i] := Max(LSP[i], LSP[i - 1] + 0.0125 * Pi);
  LSP[High(LSP)] := Min(LSP[High(LSP)], 0.9985 * Pi);
  for i := 1 to High(LSP) do
  begin
    V := LSP[i];
    j := i - 1;
    while (j >= 0) and (LSP[j] > V) do
    begin
      LSP[j + 1] := LSP[j];
      Dec(j)
    end;
    LSP[j + 1] := V;
  end;
end;

procedure TWMAVoiceDecoder.SynthesizeFrame(FrameIndex: Integer; const LSP, Previous: TVoiceLSP; var Exc, Synth, PCM: TVoiceFloats);
var
  Desc: TDescription;
  Pitch: array[0..7] of Integer;
  Index, n, i, j, Size, CurPitch, LastBlock, BlockPitch, Pitch4, T1, T2, T3, Offset: Integer;
  Values: TVoiceLSP;
  LPC: TVoiceFloats;
  FAC: Double;
  V: Single;
begin
  Index := FVBM[FBits.ReadVLC(FVLC)];
  if Index < 0 then
    raise EPlayerFormat.Create('Invalid WMA Voice frame type');
  Desc := DESCRIPTIONS[Index];
  Size := 160 div Desc.Blocks;
  Pitch[0] := MaxInt;
  CurPitch := 0;
  LastBlock := 0;
  if Desc.ACB = 1 then
  begin
    CurPitch := Min(FMinPitch + Integer(FBits.ReadBits(FPitchBits)), FMaxPitch - 1);
    if (FLastACB = 0) or (20 * Abs(CurPitch - FLastPitch) > CurPitch + FLastPitch) then
      FLastPitch := CurPitch;
    for n := 0 to Desc.Blocks - 1 do
      Pitch[n] :=
        ((n * 2 + 1) * CurPitch + (Desc.Blocks * 2 - n * 2 - 1) * FLastPitch + Desc.Blocks) shr (Desc.LogBlocks + 1);
    FPitchDiff := (CurPitch - FLastPitch) * 65536 div 160;
  end;
  case Desc.FCB of
    0:
      FSilence := WMAVOICE_GAIN_SILENCE[FBits.ReadBits(8)];
    2:
      AWCoordinates(Pitch)
  end;
  for n := 0 to Desc.Blocks - 1 do
  begin
    Pitch4 := 0;
    if Desc.ACB = 2 then
    begin
      T1 := (FConv[1] - FConv[0]) * 4;
      T2 := (FConv[2] - FConv[1]) * 2;
      T3 := FConv[3] - FConv[2] + 1;
      if n = 0 then
        BlockPitch := FBits.ReadBits(FBlockPitchBits)
      else
        BlockPitch := LastBlock - FDeltaRange + Integer(FBits.ReadBits(FDeltaBits));
      LastBlock := EnsureRange(BlockPitch, FDeltaRange, FBlockPitchRange - FDeltaRange);
      if BlockPitch < T1 then
        Pitch4 := FConv[0] * 4 + BlockPitch
      else
      begin
        Dec(BlockPitch, T1);
        if BlockPitch < T2 then
          Pitch4 := FConv[1] * 4 + BlockPitch * 2
        else
        begin
          Dec(BlockPitch, T2);
          if BlockPitch < T3 then
            Pitch4 := (FConv[2] + BlockPitch) * 4
          else
            Pitch4 := FConv[3] * 4
        end;
      end;
      Pitch[n] := Pitch4 shr 2;
    end
    else if Desc.ACB = 1 then
      Pitch4 := Pitch[n] * 4;
    Offset := FrameIndex * 160 + n * Size;
    SynthesizeBlock(n, Size, Pitch4, FHistory + Offset, Desc, Exc);
    FAC := (n + 0.5) / Desc.Blocks;
    SetLength(Values, FOrder);
    for i := 0 to FOrder - 1 do
      Values[i] := Cos(Previous[i] + FAC * (LSP[i] - Previous[i]));
    LSPToLPC(Values, LPC);
    for i := 0 to Size - 1 do
    begin
      V := Exc[FHistory + Offset + i];
      for j := 1 to FOrder do
        V := V - LPC[j - 1] * Synth[FOrder + Offset + i - j];
      Synth[FOrder + Offset + i] := V;
    end;
  end;
  if FPostfilter <> nil then
  begin
    for i := 0 to FOrder - 1 do
      Values[i] := Cos(0.5 * (Previous[i] + LSP[i]));
    LSPToLPC(Values, LPC);
    FPostfilter.Process(Synth, FOrder + FrameIndex * 160, LPC, Desc.FCB, Pitch[0], PCM, FrameIndex * 160);
    for i := 0 to FOrder - 1 do
      Values[i] := Cos(LSP[i]);
    LSPToLPC(Values, LPC);
    FPostfilter.Process(Synth, FOrder + FrameIndex * 160 + 80, LPC, Desc.FCB, Pitch[0], PCM, FrameIndex * 160 + 80);
  end
  else
    for i := 0 to 159 do
      PCM[FrameIndex * 160 + i] := Synth[FOrder + FrameIndex * 160 + i];
  Inc(FFrameCount);
  if FFrameCount >= $ffff then
    Dec(FFrameCount, $ffff);
  FLastACB := Desc.ACB;
  case Desc.ACB of
    0:
      FLastPitch := 0;
    1:
      FLastPitch := CurPitch;
    2:
      FLastPitch := Pitch[Desc.Blocks - 1]
  end;
end;

procedure TWMAVoiceDecoder.Superframe;
var
  LSP: array[0..2] of TVoiceLSP;
  A1, A2: TVoiceLSP;
  Exc, Synth, PCM: TVoiceFloats;
  i, n, Count: Integer;
  Mean: Double;
  Frame: TAudioFrame;
begin
  if not FBits.ReadBit then
    raise EPlayerUnsupported.CreateFmt('WMA Pro embedded in WMA Voice requires a separate bitstream mapping (sample %d, bit %d)', [FPosition, FBits.Position]);
  Count := 480;
  if FBits.ReadBit then
    Count := FBits.ReadBits(12);
  if Count > 480 then
    raise EPlayerFormat.Create('Invalid WMA Voice superframe length');
  SetLength(Exc, FHistory + 480 + 12);
  SetLength(Synth, FOrder + 480);
  SetLength(PCM, 480);
  Move(FExcHistory[0], Exc[0], FHistory * 4);
  Move(FSynthHistory[0], Synth[0], FOrder * 4);
  if FResidual then
  begin
    Residual(LSP[2], A1, A2);
    SetLength(LSP[0], FOrder);
    SetLength(LSP[1], FOrder);
    for i := 0 to FOrder - 1 do
    begin
      if FOrder = 10 then
        Mean := WMAVOICE_MEAN_LSF10[FDefaultMode * 10 + i]
      else
        Mean := WMAVOICE_MEAN_LSF16[FDefaultMode * 16 + i];
      LSP[0][i] := Mean + A1[i] - A2[i * 2];
      LSP[1][i] := Mean + A1[FOrder + i] - A2[i * 2 + 1];
      LSP[2][i] := LSP[2][i] + Mean;
    end;
    for n := 0 to 2 do
      Stabilize(LSP[n]);
  end;
  for n := 0 to 2 do
  begin
    if not FResidual then
    begin
      Independent(LSP[n]);
      for i := 0 to FOrder - 1 do
      begin
        if FOrder = 10 then
          Mean := WMAVOICE_MEAN_LSF10[FDefaultMode * 10 + i]
        else
          Mean := WMAVOICE_MEAN_LSF16[FDefaultMode * 16 + i];
        LSP[n][i] := LSP[n][i] + Mean;
      end;
      Stabilize(LSP[n]);
    end;
    if n = 0 then
      SynthesizeFrame(n, LSP[n], FPrevLSP, Exc, Synth, PCM)
    else
      SynthesizeFrame(n, LSP[n], LSP[n - 1], Exc, Synth, PCM);
  end;
  if FBits.ReadBit then
  begin
    n := FBits.ReadBits(4);
    FBits.Skip(10 * (n + 1))
  end;
  FPrevLSP := Copy(LSP[2]);
  Move(Synth[480], FSynthHistory[0], FOrder * 4);
  Move(Exc[480], FExcHistory[0], FHistory * 4);
  if Count > 0 then
  begin
    Frame := Default(TAudioFrame);
    Frame.SampleRate := FRate;
    Frame.Channels := 1;
    Frame.Frames := Count;
    Frame.SamplePosition := FPosition;
    Frame.PTS := RescaleTime(FPosition, FRate, PLAYER_TIME_BASE);
    SetLength(Frame.Samples, Count);
    for i := 0 to Count - 1 do
    begin
      if IsNan(PCM[i]) or IsInfinite(PCM[i]) then
        raise EPlayerFormat.Create('Invalid WMA Voice synthesis');
      Frame.Samples[i] := Round(EnsureRange(PCM[i] * 32768, -32768.0, 32767.0));
    end;
    Inc(FPosition, Count);
    FOutput.Enqueue(Frame);
  end;
end;

procedure TWMAVoiceDecoder.Append(var Bits: TBitReader; Count: Integer);
var
  i, At: Integer;
begin
  if (Count < 0) or (Count > Bits.Remaining) or (FTailBits + Count > 2048) then
    raise EPlayerFormat.Create('Invalid WMA Voice packet cache');
  SetLength(FTail, (FTailBits + Count + 7) div 8);
  for i := 0 to Count - 1 do
  begin
    At := FTailBits + i;
    if Bits.ReadBit then
      FTail[At shr 3] := FTail[At shr 3] or (1 shl (7 - (At and 7)))
  end;
  Inc(FTailBits, Count);
end;

procedure TWMAVoiceDecoder.Send(const Packet: TMediaPacket);
var
  Bits: TBitReader;
  Count, N, Spill, i: Integer;
begin
  if Length(Packet.Data) <> FAlign then
    raise EPlayerFormat.Create('Invalid WMA Voice packet size');
  Bits.Init(Packet.Data);
  Bits.Skip(4);
  FResidual := Bits.ReadBit;
  Count := 0;
  repeat
    N := Bits.ReadBits(6);
    Inc(Count, N)
  until N <> 63;
  Spill := Bits.ReadBits(FSpillBits);
  if Spill > Bits.Remaining then
    raise EPlayerFormat.Create('Invalid WMA Voice spillover');
  if FTailBits > 0 then
  begin
    Append(Bits, Spill);
    FBits.Init(FTail);
    Superframe;
    FTail := nil;
    FTailBits := 0;
  end
  else
    Bits.Skip(Spill);
  for i := 1 to Count - 1 do
  begin
    FBits := Bits;
    Superframe;
    Bits := FBits
  end;
  if Count > 0 then
    Append(Bits, Bits.Remaining);
end;

function TWMAVoiceDecoder.Receive(out Frame: TAudioFrame): Boolean;
begin
  Result := FOutput.Count > 0;
  if Result then
    Frame := FOutput.Dequeue
  else
    Frame := Default(TAudioFrame)
end;

procedure TWMAVoiceDecoder.Flush;
begin
  if FTailBits > 0 then
  begin
    FBits.Init(FTail);
    Superframe;
    FTail := nil;
    FTailBits := 0
  end;
end;

end.

