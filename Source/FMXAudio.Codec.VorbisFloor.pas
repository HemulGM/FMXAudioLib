unit FMXAudio.Codec.VorbisFloor;

{
  FMXAudio.Codec.VorbisFloor.pas - Vorbis floor type 1 decode (spec section 7.2)

  Two stages, mirroring the specification:
    1. VorbisFloor1Decode   - packet decode (7.2.3) + amplitude value synthesis (7.2.4).
                              Produces FinalY[] and Step2Flag[] in X-list order.
    2. VorbisFloor1Render   - curve synthesis (7.2.4, second half): walks the
                              points in sorted X order, draws Bresenham lines and
                              multiplies the target spectrum by the inverse-dB
                              amplitude (floor1_inverse_dB_table).

  Floor type 0 LSP decoding and Bark-axis curve synthesis follow Vorbis I 6.2.

  License: CC0 1.0 Universal (Public Domain)
  https://creativecommons.org/publicdomain/zero/1.0/
}

{$POINTERMATH ON}

interface

uses
  System.SysUtils, System.Math, FMXAudio.Codec.AudioTypes,
  FMXAudio.Codec.AudioBitReader, FMXAudio.Codec.VorbisTypes,
  FMXAudio.Codec.VorbisCodebook;

const
  VORBIS_INVERSE_DB_TABLE: array[0..255] of Single = (
    1.0649863e-07, 1.1341951e-07, 1.2079015e-07, 1.2863978e-07,
    1.3699951e-07, 1.4590251e-07, 1.5538408e-07, 1.6548181e-07,
    1.7623575e-07, 1.8768855e-07, 1.9988561e-07, 2.1287530e-07,
    2.2670913e-07, 2.4144197e-07, 2.5713223e-07, 2.7384213e-07,
    2.9163793e-07, 3.1059021e-07, 3.3077411e-07, 3.5226968e-07,
    3.7516214e-07, 3.9954229e-07, 4.2550680e-07, 4.5315863e-07,
    4.8260743e-07, 5.1396998e-07, 5.4737065e-07, 5.8294187e-07,
    6.2082472e-07, 6.6116941e-07, 7.0413592e-07, 7.4989464e-07,
    7.9862701e-07, 8.5052630e-07, 9.0579828e-07, 9.6466216e-07,
    1.0273513e-06, 1.0941144e-06, 1.1652161e-06, 1.2409384e-06,
    1.3215816e-06, 1.4074654e-06, 1.4989305e-06, 1.5963394e-06,
    1.7000785e-06, 1.8105592e-06, 1.9282195e-06, 2.0535261e-06,
    2.1869758e-06, 2.3290978e-06, 2.4804557e-06, 2.6416497e-06,
    2.8133190e-06, 2.9961443e-06, 3.1908506e-06, 3.3982101e-06,
    3.6190449e-06, 3.8542308e-06, 4.1047004e-06, 4.3714470e-06,
    4.6555282e-06, 4.9580707e-06, 5.2802740e-06, 5.6234160e-06,
    5.9888572e-06, 6.3780469e-06, 6.7925283e-06, 7.2339451e-06,
    7.7040476e-06, 8.2047000e-06, 8.7378876e-06, 9.3057248e-06,
    9.9104632e-06, 1.0554501e-05, 1.1240392e-05, 1.1970856e-05,
    1.2748789e-05, 1.3577278e-05, 1.4459606e-05, 1.5399272e-05,
    1.6400004e-05, 1.7465768e-05, 1.8600792e-05, 1.9809576e-05,
    2.1096914e-05, 2.2467911e-05, 2.3928002e-05, 2.5482978e-05,
    2.7139006e-05, 2.8902651e-05, 3.0780908e-05, 3.2781225e-05,
    3.4911534e-05, 3.7180282e-05, 3.9596466e-05, 4.2169667e-05,
    4.4910090e-05, 4.7828601e-05, 5.0936773e-05, 5.4246931e-05,
    5.7772202e-05, 6.1526565e-05, 6.5524908e-05, 6.9783085e-05,
    7.4317983e-05, 7.9147585e-05, 8.4291040e-05, 8.9768747e-05,
    9.5602426e-05, 0.00010181521, 0.00010843174, 0.00011547824,
    0.00012298267, 0.00013097477, 0.00013948625, 0.00014855085,
    0.00015820453, 0.00016848555, 0.00017943469, 0.00019109536,
    0.00020351382, 0.00021673929, 0.00023082423, 0.00024582449,
    0.00026179955, 0.00027881276, 0.00029693158, 0.00031622787,
    0.00033677814, 0.00035866388, 0.00038197188, 0.00040679456,
    0.00043323036, 0.00046138411, 0.00049136745, 0.00052329927,
    0.00055730621, 0.00059352311, 0.00063209358, 0.00067317058,
    0.00071691700, 0.00076350630, 0.00081312324, 0.00086596457,
    0.00092223983, 0.00098217216, 0.0010459992, 0.0011139742,
    0.0011863665, 0.0012634633, 0.0013455702, 0.0014330129,
    0.0015261382, 0.0016253153, 0.0017309374, 0.0018434235,
    0.0019632195, 0.0020908006, 0.0022266726, 0.0023713743,
    0.0025254795, 0.0026895994, 0.0028643847, 0.0030505286,
    0.0032487691, 0.0034598925, 0.0036847358, 0.0039241906,
    0.0041792066, 0.0044507950, 0.0047400328, 0.0050480668,
    0.0053761186, 0.0057254891, 0.0060975636, 0.0064938176,
    0.0069158225, 0.0073652516, 0.0078438871, 0.0083536271,
    0.0088964928, 0.009474637, 0.010090352, 0.010746080,
    0.011444421, 0.012188144, 0.012980198, 0.013823725,
    0.014722068, 0.015678791, 0.016697687, 0.017782797,
    0.018938423, 0.020169149, 0.021479854, 0.022875735,
    0.024362330, 0.025945531, 0.027631618, 0.029427276,
    0.031339626, 0.033376252, 0.035545228, 0.037855157,
    0.040315199, 0.042935108, 0.045725273, 0.048696758,
    0.051861348, 0.055231591, 0.058820850, 0.062643361,
    0.066714279, 0.071049749, 0.075666962, 0.080584227,
    0.085821044, 0.091398179, 0.097337747, 0.10366330,
    0.11039993, 0.11757434, 0.12521498, 0.13335215,
    0.14201813, 0.15124727, 0.16107617, 0.17154380,
    0.18269168, 0.19456402, 0.20720788, 0.22067342,
    0.23501402, 0.25028656, 0.26655159, 0.28387361,
    0.30232132, 0.32196786, 0.34289114, 0.36517414,
    0.38890521, 0.41417847, 0.44109412, 0.46975890,
    0.50028648, 0.53279791, 0.56742212, 0.60429640,
    0.64356699, 0.68538959, 0.72993007, 0.77736504,
    0.82788260, 0.88168307, 0.9389798, 1.0
  );

function VorbisFloor0Decode(const F: TVorbisFloor0; var CBs: TArray<TVorbisCodebook>; var Br: TAudioBitReader; out LSP: TArray<Single>; out Amplitude: Double): Boolean;

procedure VorbisFloor0Render(const F: TVorbisFloor0; const LSP: TArray<Single>; Amplitude: Double; N2: Integer; Target: PSingle);

// Decode the floor 1 data of one channel from the packet.
// Returns False when the floor is "unused" (channel is silent this frame)
// or when the packet ends prematurely (spec: treat as unused).
function VorbisFloor1Decode(const F: TVorbisFloor1; var CBs: TArray<TVorbisCodebook>; var Br: TAudioBitReader; var FinalY: TArray<Integer>; var Step2Flag: TArray<Boolean>): Boolean;

// Multiply Target[0..N2-1] by the rendered floor curve.
procedure VorbisFloor1Render(const F: TVorbisFloor1; const FinalY: TArray<Integer>; const Step2Flag: TArray<Boolean>; N2: Integer; Target: PSingle);

// render_point (spec 9.2.6)
function VorbisRenderPoint(X0, Y0, X1, Y1, X: Integer): Integer;

implementation

function VorbisFloor0Decode(const F: TVorbisFloor0; var CBs: TArray<TVorbisCodebook>; var Br: TAudioBitReader; out LSP: TArray<Single>; out Amplitude: Double): Boolean;
var
  Raw: Double;
  Bits, Shift, N, Book, i, j: Integer;
  Last: Single;
  Vector: TArray<Single>;
begin
  Result := False;
  LSP := nil;
  Amplitude := 0;
  Raw := 0;
  Bits := F.AmplitudeBits;
  Shift := 0;
  if (Bits <= 0) or (BrBitsLeft(Br) < Bits) then
    Exit;
  while Bits > 0 do
  begin
    N := Min(Bits, 32);
    Raw := Raw + Double(BrRead(Br, N)) * Power(2, Shift);
    Inc(Shift, N);
    Dec(Bits, N);
  end;
  if Raw = 0 then
    Exit;
  Amplitude := Raw * F.AmplitudeOffset / (Power(2, F.AmplitudeBits) - 1);
  Bits := VorbisILog(F.NumberOfBooks);
  if BrBitsLeft(Br) < Bits then
    Exit;
  Book := BrRead(Br, Bits);
  if Book >= F.NumberOfBooks then
    Exit;
  Book := F.BookList[Book];
  if (Book < 0) or (Book >= Length(CBs)) or (CBs[Book].Dimensions <= 0) then
    Exit;
  SetLength(LSP, F.Order);
  SetLength(Vector, CBs[Book].Dimensions);
  Last := 0;
  i := 0;
  while i < F.Order do
  begin
    if not VorbisCodebookDecodeVQ(CBs[Book], Br, @Vector[0]) then
      Exit;
    for j := 0 to Length(Vector) - 1 do
    begin
      if i >= F.Order then
        Break;
      LSP[i] := Vector[j] + Last;
      Inc(i);
    end;
    Last := LSP[i - 1];
  end;
  Result := True;
end;

function Bark(Frequency: Double): Double;
begin
  Result :=
    13.1 * ArcTan(0.00074 * Frequency) + 2.24 * ArcTan(0.0000000185 * Frequency * Frequency) + 0.0001 * Frequency;
end;

procedure VorbisFloor0Render(const F: TVorbisFloor0; const LSP: TArray<Single>; Amplitude: Double; N2: Integer; Target: PSingle);
var
  CosLSP: TArray<Double>;
  Scale, W, P, Q, Gain: Double;
  i, j, Map, PreviousMap: Integer;
begin
  SetLength(CosLSP, F.Order);
  for j := 0 to F.Order - 1 do
    CosLSP[j] := 2 * Cos(LSP[j]);
  Scale := F.BarkMapSize / Bark(F.Rate * 0.5);
  PreviousMap := -1;
  Gain := 0;
  for i := 0 to N2 - 1 do
  begin
    Map := Min(F.BarkMapSize - 1, Floor(Bark(F.Rate * 0.5 * i / N2) * Scale));
    if Map <> PreviousMap then
    begin
      W := 2 * Cos(Pi * Map / F.BarkMapSize);
      P := 0.5;
      Q := 0.5;
      j := 1;
      while j < F.Order do
      begin
        Q := Q * (W - CosLSP[j - 1]);
        P := P * (W - CosLSP[j]);
        Inc(j, 2)
      end;
      if Odd(F.Order) then
      begin
        Q := Q * (W - CosLSP[F.Order - 1]);
        Q := Q * Q;
        P := P * P * (4 - W * W)
      end
      else
      begin
        Q := Q * Q * (2 + W);
        P := P * P * (2 - W)
      end;
      Gain :=
        Exp(
        EnsureRange(0.1151292546497023 * (Amplitude / Sqrt(Max(1E-300, P + Q)) - F.AmplitudeOffset), -700.0, 80.0)
      );
      PreviousMap := Map;
    end;
    Target[i] := Target[i] * Gain;
  end;
end;

function VorbisRenderPoint(X0, Y0, X1, Y1, X: Integer): Integer;
var
  Dy, Adx, Ady, Err, Off: Integer;
begin
  Dy := Y1 - Y0;
  Adx := X1 - X0;
  Ady := Abs(Dy);
  Err := Ady * (X - X0);
  Off := Err div Adx;
  if Dy < 0 then
    Result := Y0 - Off
  else
    Result := Y0 + Off;
end;

// render_line (spec 9.2.7). Multiplies Target[x] for x in [X0, X1).
procedure RenderLine(X0, Y0, X1, Y1, N: Integer; Target: PSingle);
var
  Dy, Adx, Ady, Base, x, Y, Err, Sy: Integer;
begin
  Dy := Y1 - Y0;
  Adx := X1 - X0;
  Ady := Abs(Dy);
  Base := Dy div Adx; // truncates toward zero, as in the spec
  if Dy < 0 then
    Sy := Base - 1
  else
    Sy := Base + 1;
  Ady := Ady - Abs(Base) * Adx;
  if X1 > N then
    X1 := N;
  x := X0;
  Y := Y0;
  Err := 0;
  if x < X1 then
  begin
    Target[x] := Target[x] * VORBIS_INVERSE_DB_TABLE[Y and 255];
    Inc(x);
    while x < X1 do
    begin
      Inc(Err, Ady);
      if Err >= Adx then
      begin
        Dec(Err, Adx);
        Inc(Y, Sy);
      end
      else
        Inc(Y, Base);
      Target[x] := Target[x] * VORBIS_INVERSE_DB_TABLE[Y and 255];
      Inc(x);
    end;
  end;
end;

function VorbisFloor1Decode(const F: TVorbisFloor1; var CBs: TArray<TVorbisCodebook>; var Br: TAudioBitReader; var FinalY: TArray<Integer>; var Step2Flag: TArray<Boolean>): Boolean;
const
  RANGE_LIST: array[0..3] of Integer = (256, 128, 86, 64);
var
  Range, YBits: Integer;
  Values: Integer;
  Offset: Integer;
  j, k: Integer;
  PClass, CDim: Integer;
  CBits, CSub: Integer;
  CVal, Book: Integer;
  Temp: Integer;
  Low, High: Integer;
  Pred, Val: Integer;
  HighRoom, LowRoom, Room: Integer;
begin
  Result := False;
  Values := F.XListCount;
  if Length(FinalY) < Values then
    SetLength(FinalY, Values);
  if Length(Step2Flag) < Values then
    SetLength(Step2Flag, Values);

  if Br.Pos >= Br.Limit then
    Exit;
  if BrRead(Br, 1) = 0 then
    Exit; // floor unused

  Range := RANGE_LIST[F.Multiplier - 1];
  YBits := VorbisILog(Range) - 1;
  FinalY[0] := BrRead(Br, YBits);
  FinalY[1] := BrRead(Br, YBits);
  Offset := 2;

  // ---- 7.2.3 packet decode ----
  for j := 0 to F.Partitions - 1 do
  begin
    PClass := F.PartitionClassList[j];
    CDim := F.Classes[PClass].Dimensions;
    CBits := F.Classes[PClass].SubClasses;
    CSub := (1 shl CBits) - 1;
    CVal := 0;
    if CBits > 0 then
    begin
      CVal := VorbisCodebookDecode(CBs[F.Classes[PClass].MasterBook], Br);
      if CVal < 0 then
        Exit;
    end;
    for k := 0 to CDim - 1 do
    begin
      Book := F.Classes[PClass].SubClassBooks[CVal and CSub];
      CVal := CVal shr CBits;
      if Book >= 0 then
      begin
        Temp := VorbisCodebookDecode(CBs[Book], Br);
        if Temp < 0 then
          Exit;
        FinalY[Offset] := Temp;
      end
      else
        FinalY[Offset] := 0;
      Inc(Offset);
    end;
  end;

  // ---- 7.2.4 amplitude value synthesis ----
  Step2Flag[0] := True;
  Step2Flag[1] := True;
  for j := 2 to Values - 1 do
  begin
    Low := F.LowNeighbor[j];
    High := F.HighNeighbor[j];
    Pred := VorbisRenderPoint(F.XList[Low], FinalY[Low], F.XList[High], FinalY[High], F.XList[j]);
    Val := FinalY[j];
    HighRoom := Range - Pred;
    LowRoom := Pred;
    if HighRoom < LowRoom then
      Room := HighRoom * 2
    else
      Room := LowRoom * 2;
    if Val <> 0 then
    begin
      Step2Flag[Low] := True;
      Step2Flag[High] := True;
      Step2Flag[j] := True;
      if Val >= Room then
      begin
        if HighRoom > LowRoom then
          FinalY[j] := Val - LowRoom + Pred
        else
          FinalY[j] := Pred - Val + HighRoom - 1;
      end
      else
      begin
        if (Val and 1) <> 0 then
          FinalY[j] := Pred - ((Val + 1) shr 1)
        else
          FinalY[j] := Pred + (Val shr 1);
      end;
    end
    else
    begin
      Step2Flag[j] := False;
      FinalY[j] := Pred;
    end;
  end;

  Result := True;
end;

procedure VorbisFloor1Render(const F: TVorbisFloor1; const FinalY: TArray<Integer>; const Step2Flag: TArray<Boolean>; N2: Integer; Target: PSingle);
var
  q, j: Integer;
  Lx, Ly: Integer;
  Hx, Hy: Integer;
  Amp: Single;
begin
  Lx := 0;
  Ly := FinalY[0] * F.Multiplier;
  for q := 1 to F.XListCount - 1 do
  begin
    j := F.XSorted[q];
    if Step2Flag[j] then
    begin
      Hy := FinalY[j] * F.Multiplier;
      Hx := F.XList[j];
      if Lx <> Hx then
        RenderLine(Lx, Ly, Hx, Hy, N2, Target);
      Lx := Hx;
      Ly := Hy;
    end;
  end;
  if Lx < N2 then
  begin
    Amp := VORBIS_INVERSE_DB_TABLE[Ly and 255];
    for j := Lx to N2 - 1 do
      Target[j] := Target[j] * Amp;
  end;
end;

end.

