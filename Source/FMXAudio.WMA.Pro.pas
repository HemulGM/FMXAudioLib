unit FMXAudio.WMA.Pro;
// Delphi decoder adapted from FFmpeg n7.1 wmaprodec.c and wma.c.
// Copyright 2007 Baptiste Coudurier, Benjamin Larsson, Ulion;
// Copyright 2008-2009 Sascha Sommer. LGPL-2.1-or-later.

interface

uses
  System.SysUtils, FMXAudio.Types, FMXAudio.Bitstream, FMXAudio.Transform,
  FMXAudio.WMA.Packet;

type
  TWMAProDecoder = class(TWMAPacketDecoder)
  private
    type
      TChannel = record
        Lengths, Offsets: array[0..31] of Integer;
        Num, Cur, Decoded, Previous, VectorCount, Quant, ScaleStep, MaxScale, SFIndex, SFTable: Integer;
        Coded, Grouped, ReuseScale: Boolean;
        Saved: array[0..1, 0..28] of Integer;
        Scale: array[0..28] of Integer;
        Coeff, PCM: TFloatSamples;
      end;

      TGroup = record
        Count: Integer;
        Transform: Boolean;
        Channel: array[0..7] of Integer;
        Bands: array[0..28] of Boolean;
        Matrix: array[0..63] of Double;
      end;
  private
    FChannel: array[0..7] of TChannel;
    FGroups: array[0..7] of TGroup;
    FGroupCount: Integer;
    FBands: array[0..7] of Integer;
    FBandsOffset: array[0..7, 0..28] of Integer;
    FScaleOffset: array[0..7, 0..7, 0..28] of Integer;
    FLFECutoff: array[0..7] of Integer;
    FTransforms: array[0..7] of TInverseMDCT;
    FWindows: array[0..7] of TFloatSamples;
    FVLC: array[0..6] of TVLCTable;
    FSymbols: array[0..6] of TArray<Integer>;
    FMaxSub, FMinSub, FSubBits, FLFE, FTable, FSubLen, FNumBands, FGroupChannels: Integer;
    FCurrent: array[0..7] of Integer;
    FMaxBit, FVectorCount, FSkip: Boolean;
    procedure InitTables;
    function VLC(Table: Integer): Integer;
    function Signed(Count: Integer): Integer;
    function LargeValue: Cardinal;
    procedure TileHeader;
    procedure ChannelTransform;
    procedure ScaleFactors;
    procedure Coefficients(Channel: Integer);
    procedure InverseTransform;
    function Subframe: Boolean;
  protected
    function DecodeFrame: Boolean; override;
  public
    destructor Destroy; override;
    procedure Configure(const Track: TTrackInfo); override;
    procedure Reset; override;
    procedure Flush; override;
  end;

implementation

uses
  System.Math, FMXAudio.WMA.ProTables;

function Log2(Value: Integer): Integer;
begin
  Result := 0;
  while Value > 1 do
  begin
    Value := Value shr 1;
    Inc(Result)
  end
end;

function LE(const Data: TBytes; Offset, Count: Integer): Cardinal;
begin
  if (Offset < 0) or (Offset > Length(Data) - Count) then
    raise EPlayerFormat.Create('Missing WMA Pro configuration');
  Result := 0;
  for var i := 0 to Count - 1 do
    Result := Result or (Cardinal(Data[Offset + i]) shl (8 * i));
end;

procedure TWMAProDecoder.InitTables;

  procedure Build(Index: Integer; const Lengths, Symbols: array of Integer; Bias: Integer);
  var
    Codes: TArray<Cardinal>;
    Sizes: TBytes;
    Code: UInt64;
    i: Integer;
  begin
    SetLength(Codes, Length(Lengths));
    SetLength(Sizes, Length(Lengths));
    SetLength(FSymbols[Index], Length(Lengths));
    Code := 0;
    for i := 0 to High(Lengths) do
    begin
      if (Lengths[i] < 1) or (Lengths[i] > 32) or (Code > UInt64(High(Cardinal))) then
        raise EPlayerFormat.Create('Invalid WMA Pro Huffman lengths');
      Codes[i] := Code shr (32 - Lengths[i]);
      Sizes[i] := Lengths[i];
      Inc(Code, UInt64(1) shl (32 - Lengths[i]));
      FSymbols[Index][i] := Symbols[i] + Bias;
    end;
    FVLC[Index].Build(Codes, Sizes);
  end;

  procedure Pairs(Index: Integer; const P: array of Integer; Bias: Integer);
  var
    L, S: TArray<Integer>;
    i: Integer;
  begin
    SetLength(L, Length(P) div 2);
    SetLength(S, Length(L));
    for i := 0 to High(L) do
    begin
      S[i] := P[i * 2];
      L[i] := P[i * 2 + 1]
    end;
    Build(Index, L, S, Bias);
  end;

begin
  Pairs(0, SCALE_TABLE, -60);
  Pairs(1, SCALE_RL_TABLE, 0);
  Build(2, COEF0_LENS, COEF0_SYMS, 0);
  Pairs(3, COEF1_TABLE, 0);
  Build(4, VEC4_LENS, VEC4_SYMS, -1);
  Pairs(5, VEC2_TABLE, -1);
  Pairs(6, VEC1_TABLE, 0);
end;

procedure TWMAProDecoder.Configure(const Track: TTrackInfo);
var
  Bits, i, j, b, v, Offset, SubLen, Mask, Count: Integer;
begin
  if LE(Track.CodecConfig, 0, 2) <> $162 then
    raise EPlayerUnsupported.Create('Not WMA Pro');
  FRate := LE(Track.CodecConfig, 4, 4);
  FChannels := LE(Track.CodecConfig, 2, 2);
  FAlign := LE(Track.CodecConfig, 12, 2);
  FDepth := LE(Track.CodecConfig, 18, 2);
  FFlags := LE(Track.CodecConfig, 32, 2);
  Mask := LE(Track.CodecConfig, 20, 4);
  if (FChannels < 1)
    or (FChannels > 8)
    or (FRate <= 0)
    or (FRate > 192000)
    or (FDepth < 1)
    or (FDepth > 32)
    or (FAlign <= 0) then
    raise EPlayerFormat.Create('Invalid WMA Pro configuration');
  FProHeader := True;
  FPacketLengthBits := Log2(FAlign) + 4;
  FLenPrefix := (FFlags and $40) <> 0;
  FDRC := (FFlags and $80) <> 0;
  if FRate <= 16000 then
    Bits := 9
  else if FRate <= 22050 then
    Bits := 10
  else if FRate <= 48000 then
    Bits := 11
  else if FRate <= 96000 then
    Bits := 12
  else
    Bits := 13;
  case FFlags and 6 of
    2:
      Inc(Bits);
    4:
      Dec(Bits);
    6:
      Dec(Bits, 2)
  end;
  if Bits > 13 then
    raise EPlayerUnsupported.Create('WMA Pro frame exceeds 8192 samples');
  FFrameSize := 1 shl Bits;
  Count := (FFlags and $38) shr 3;
  FMaxSub := 1 shl Count;
  FMinSub := FFrameSize div FMaxSub;
  FSubBits := Log2(Count) + 1;
  FMaxBit := FMaxSub in [4, 16];
  if (FMaxSub > 32) or (FMinSub < 64) then
    raise EPlayerFormat.Create('Invalid WMA Pro block sizes');
  FLFE := -1;
  if (Mask and 8) <> 0 then
    for i := 0 to 3 do
      if (Mask and (1 shl i)) <> 0 then
        Inc(FLFE);
  for i := 0 to Count do
  begin
    SubLen := FFrameSize shr i;
    b := 1;
    FBandsOffset[i, 0] := 0;
    for j := 0 to High(CRITICAL_FREQ) do
    begin
      Offset := ((SubLen * 2 * CRITICAL_FREQ[j]) div FRate + 2) and not 3;
      if Offset > FBandsOffset[i, b - 1] then
      begin
        FBandsOffset[i, b] := Offset;
        Inc(b)
      end;
      if Offset >= SubLen then
        Break;
    end;
    FBandsOffset[i, b - 1] := SubLen;
    FBands[i] := b - 1;
    FLFECutoff[i] := EnsureRange((440 * SubLen + 3 * (FRate shr 1) - 1) div FRate, 4, SubLen);
  end;
  for i := 0 to Count do
    for b := 0 to FBands[i] - 1 do
    begin
      Offset := ((FBandsOffset[i, b] + FBandsOffset[i, b + 1] - 1) shl i) shr 1;
      for j := 0 to Count do
      begin
        v := 0;
        while (v < FBands[j] - 1) and ((FBandsOffset[j, v + 1] shl j) < Offset) do
          Inc(v);
        FScaleOffset[i, j, b] := v;
      end;
    end;
  for i := 0 to 7 do
  begin
    FreeAndNil(FTransforms[i]);
    FTransforms[i] := TInverseMDCT.Create(64 shl i);
    FWindows[i] := AACWindow(64 shl i, False);
  end;
  for i := 0 to FChannels - 1 do
    SetLength(FChannel[i].PCM, FFrameSize * 3 div 2);
  InitTables;
  Reset;
end;

destructor TWMAProDecoder.Destroy;
begin
  for var i := 0 to 7 do
    FTransforms[i].Free;
  inherited
end;

procedure TWMAProDecoder.Reset;
begin
  inherited;
  FSkip := True;
  for var c := 0 to FChannels - 1 do
  begin
    FChannel[c].Previous := FFrameSize;
    if Length(FChannel[c].PCM) > 0 then
      FillChar(FChannel[c].PCM[0], Length(FChannel[c].PCM) * 8, 0);
    FillChar(FChannel[c].Saved, SizeOf(FChannel[c].Saved), 0);
  end;
end;

function TWMAProDecoder.VLC(Table: Integer): Integer;
begin
  Result := FSymbols[Table][FBits.ReadVLC(FVLC[Table])]
end;

function TWMAProDecoder.Signed(Count: Integer): Integer;
begin
  Result := FBits.ReadBits(Count);
  if (Result and (1 shl (Count - 1))) <> 0 then
    Dec(Result, 1 shl Count);
end;

function TWMAProDecoder.LargeValue: Cardinal;
var
  Bits: Integer;
begin
  Bits := 8;
  if FBits.ReadBit then
  begin
    Inc(Bits, 8);
    if FBits.ReadBit then
    begin
      Inc(Bits, 8);
      if FBits.ReadBit then
        Inc(Bits, 7)
    end
  end;
  Result := FBits.ReadBits(Bits);
end;

procedure TWMAProDecoder.TileHeader;
var
  Num: array[0..7] of Integer;
  Has: array[0..7] of Boolean;
  c, i, MinLength, Channels, TileSize, Offset, Shift: Integer;
  Fixed, InUse: Boolean;
begin
  FillChar(Num, SizeOf(Num), 0);
  Fixed := FMaxSub = 1;
  if not Fixed then
    Fixed := FBits.ReadBit;
  MinLength := 0;
  Channels := FChannels;
  for c := 0 to FChannels - 1 do
    FChannel[c].Num := 0;
  repeat
    InUse := False;
    for c := 0 to FChannels - 1 do
    begin
      Has[c] := False;
      if Num[c] = MinLength then
      begin
        Has[c] := Fixed or (Channels = 1) or (MinLength = FFrameSize - FMinSub);
        if not Has[c] then
          Has[c] := FBits.ReadBit;
        InUse := InUse or Has[c];
      end;
    end;
    if not InUse then
      raise EPlayerFormat.Create('Empty WMA Pro subframe');
    TileSize := FMinSub;
    if MinLength <> FFrameSize - FMinSub then
    begin
      Shift := 0;
      if FMaxBit then
      begin
        if FBits.ReadBit then
          Shift := 1 + Integer(FBits.ReadBits(FSubBits - 1))
      end
      else
        Shift := FBits.ReadBits(FSubBits);
      TileSize := FFrameSize shr Shift;
    end;
    if TileSize < FMinSub then
      raise EPlayerFormat.Create('Invalid WMA Pro subframe');
    Inc(MinLength, TileSize);
    for c := 0 to FChannels - 1 do
      if Has[c] then
      begin
        i := FChannel[c].Num;
        if (i >= 32) or (Num[c] > FFrameSize - TileSize) then
          raise EPlayerFormat.Create('Invalid WMA Pro tile size');
        FChannel[c].Lengths[i] := TileSize;
        Inc(Num[c], TileSize);
        Inc(FChannel[c].Num);
      end
      else if Num[c] <= MinLength then
      begin
        if Num[c] < MinLength then
        begin
          Channels := 0;
          MinLength := Num[c]
        end;
        Inc(Channels);
      end;
  until MinLength >= FFrameSize;
  for c := 0 to FChannels - 1 do
  begin
    Offset := 0;
    for i := 0 to FChannel[c].Num - 1 do
    begin
      FChannel[c].Offsets[i] := Offset;
      Inc(Offset, FChannel[c].Lengths[i])
    end;
    FChannel[c].Cur := 0;
    FChannel[c].Decoded := 0;
    FChannel[c].ReuseScale := False;
  end;
end;

procedure TWMAProDecoder.ChannelTransform;
const
  DEFAULT_OFFSET: array[0..6] of Integer = (0, 0, 1, 5, 14, 30, 55);
var
  Remaining, G, i, j, C, Offset, N, x, y, Rotation: Integer;
  V1, V2, SinV, CosV: Double;
  Angles: array[0..27] of Integer;
  Group: ^TGroup;
begin
  FGroupCount := 0;
  if FChannels = 1 then
    Exit;
  if FBits.ReadBit then
    raise EPlayerUnsupported.Create('Reserved WMA Pro channel transform');
  Remaining := FGroupChannels;
  while Remaining > 0 do
  begin
    if FGroupCount >= FGroupChannels then
      raise EPlayerFormat.Create('Invalid WMA Pro group count');
    G := FGroupCount;
    Group := @FGroups[G];
    Group.Count := 0;
    Group.Transform := False;
    for i := 0 to FGroupChannels - 1 do
    begin
      C := FCurrent[i];
      if not FChannel[C].Grouped then
        if (Remaining <= 2) or FBits.ReadBit then
        begin
          Group.Channel[Group.Count] := C;
          Inc(Group.Count);
          FChannel[C].Grouped := True
        end;
    end;
    N := Group.Count;
    if N = 0 then
      raise EPlayerFormat.Create('Empty WMA Pro group');
    FillChar(Group.Matrix, SizeOf(Group.Matrix), 0);
    if N = 2 then
    begin
      if FBits.ReadBit then
      begin
        if FBits.ReadBit then
          raise EPlayerUnsupported.Create('Reserved WMA Pro stereo transform')
      end
      else
      begin
        Group.Transform := True;
        V1 := 1;
        if FChannels <> 2 then
          V1 := 0.70703125;
        Group.Matrix[0] := V1;
        Group.Matrix[1] := -V1;
        Group.Matrix[2] := V1;
        Group.Matrix[3] := V1;
      end;
    end
    else if N > 2 then
      if FBits.ReadBit then
      begin
        Group.Transform := True;
        if FBits.ReadBit then
        begin
          for i := 0 to N * (N - 1) div 2 - 1 do
            Angles[i] := FBits.ReadBits(6);
          for i := 0 to N - 1 do
            if FBits.ReadBit then
              Group.Matrix[N * i + i] := 1
            else
              Group.Matrix[N * i + i] := -1;
          Offset := 0;
          for i := 1 to N - 1 do
          begin
            for x := 0 to i - 1 do
              for y := 0 to i do
              begin
                Rotation := Angles[Offset + x];
                SinV := Sin(Rotation * Pi / 64);
                CosV := Cos(Rotation * Pi / 64);
                V1 := Group.Matrix[x * N + y];
                V2 := Group.Matrix[i * N + y];
                Group.Matrix[y + x * N] := V1 * SinV - V2 * CosV;
                Group.Matrix[y + i * N] := V1 * CosV + V2 * SinV;
              end;
            Inc(Offset, i);
          end;
        end
        else
        begin
          if N > 6 then
            raise EPlayerUnsupported.Create('No default WMA Pro transform above six coupled channels');
          for i := 0 to N * N - 1 do
            Group.Matrix[i] := DEFAULT_DECORRELATION_MATRICES[DEFAULT_OFFSET[N] + i];
        end;
      end;
    if Group.Transform then
    begin
      if not FBits.ReadBit then
        for j := 0 to FNumBands - 1 do
          Group.Bands[j] := FBits.ReadBit
      else
        for j := 0 to FNumBands - 1 do
          Group.Bands[j] := True;
    end;
    Dec(Remaining, N);
    Inc(FGroupCount);
  end;
end;

procedure TWMAProDecoder.ScaleFactors;
var
  C, i, b, Dest, Val, Index, Skip: Integer;
  Negative: Boolean;
  Ch: ^TChannel;
begin
  for i := 0 to FGroupChannels - 1 do
  begin
    C := FCurrent[i];
    Ch := @FChannel[C];
    Dest := 1 - Ch.SFIndex;
    if Ch.ReuseScale then
      for b := 0 to FNumBands - 1 do
        Ch.Saved[Dest, b] := Ch.Saved[Ch.SFIndex, FScaleOffset[FTable, Ch.SFTable, b]];
    if (Ch.Cur = 0) or FBits.ReadBit then
    begin
      if not Ch.ReuseScale then
      begin
        Ch.ScaleStep := FBits.ReadBits(2) + 1;
        Val := 45 div Ch.ScaleStep;
        for b := 0 to FNumBands - 1 do
        begin
          Inc(Val, VLC(0));
          Ch.Saved[Dest, b] := Val
        end;
      end
      else
      begin
        b := 0;
        while b < FNumBands do
        begin
          Index := VLC(1);
          if Index = 0 then
          begin
            Val := FBits.ReadBits(14);
            Skip := (Val and $3f) shr 1;
            Negative := (Val and 1) = 0;
            Val := Val shr 6;
          end
          else if Index = 1 then
            Break
          else
          begin
            Skip := SCALE_RL_RUN[Index];
            Val := SCALE_RL_LEVEL[Index];
            Negative := not FBits.ReadBit
          end;
          Inc(b, Skip);
          if b >= FNumBands then
            raise EPlayerFormat.Create('WMA Pro scale RLE overflow');
          if Negative then
            Val := -Val;
          Inc(Ch.Saved[Dest, b], Val);
          Inc(b);
        end;
      end;
      Ch.SFIndex := Dest;
      Ch.SFTable := FTable;
      Ch.ReuseScale := True;
    end;
    Ch.MaxScale := Ch.Saved[Dest, 0];
    for b := 0 to FNumBands - 1 do
    begin
      Ch.Scale[b] := Ch.Saved[Dest, b];
      Ch.MaxScale := Max(Ch.MaxScale, Ch.Scale[b])
    end;
  end;
end;

procedure TWMAProDecoder.Coefficients(Channel: Integer);
var
  Table, At, Zeros, i, J, Index, Run: Integer;
  Values: array[0..3] of Double;
  RL: Boolean;
  Level: Double;
  Ch: ^TChannel;
begin
  Ch := @FChannel[Channel];
  Table := FBits.ReadBits(1);
  At := 0;
  Zeros := 0;
  RL := False;
  SetLength(Ch.Coeff, FSubLen);
  FillChar(Ch.Coeff[0], FSubLen * 8, 0);
  while (FVectorCount or not RL) and (At + 3 < Ch.VectorCount) do
  begin
    Index := VLC(4);
    if Index >= 0 then
      for i := 0 to 3 do
        Values[i] := (Index shr (12 - i * 4)) and 15
    else
    begin
      for i := 0 to 1 do
      begin
        J := i * 2;
        Index := VLC(5);
        if Index >= 0 then
        begin
          Values[J] := Index shr 4;
          Values[J + 1] := Index and 15
        end
        else
          for var k := J to J + 1 do
          begin
            Index := VLC(6);
            Values[k] := Index;
            if Index = Length(VEC1_TABLE) div 2 - 1 then
              Values[k] := Values[k] + LargeValue;
          end;
      end;
    end;
    for i := 0 to 3 do
    begin
      if Values[i] <> 0 then
      begin
        if not FBits.ReadBit then
          Values[i] := -Values[i];
        Ch.Coeff[At] := Values[i];
        Zeros := 0;
      end
      else
      begin
        Inc(Zeros);
        RL := RL or (Zeros > (FSubLen shr 8))
      end;
      Inc(At);
    end;
  end;
  while At < FSubLen do
  begin
    Index := VLC(2 + Table);
    if Index = 1 then
      Break;
    if Index = 0 then
    begin
      Level := LargeValue;
      Run := 0;
      if FBits.ReadBit then
        if not FBits.ReadBit then
          Run := FBits.ReadBits(2) + 1
        else if not FBits.ReadBit then
          Run := FBits.ReadBits(Log2(FSubLen)) + 4
        else
          raise EPlayerFormat.Create('Invalid WMA Pro coefficient escape');
    end
    else if Table = 0 then
    begin
      Run := COEF0_RUN[Index];
      Level := COEF0_LEVEL[Index]
    end
    else
    begin
      Run := COEF1_RUN[Index];
      Level := COEF1_LEVEL[Index]
    end;
    Inc(At, Run);
    if At >= FSubLen then
      raise EPlayerFormat.Create('WMA Pro coefficient RLE overflow');
    if not FBits.ReadBit then
      Level := -Level;
    Ch.Coeff[At] := Level;
    Inc(At);
  end;
end;

procedure TWMAProDecoder.InverseTransform;
var
  g, b, i, c, j, k, Count: Integer;
  Data: array[0..7] of Double;
  Sum: Double;
  Group: ^TGroup;
begin
  for g := 0 to FGroupCount - 1 do
  begin
    Group := @FGroups[g];
    if not Group.Transform then
      Continue;
    Count := Group.Count;
    for b := 0 to FNumBands - 1 do
      for i := FBandsOffset[FTable, b] to Min(FSubLen, FBandsOffset[FTable, b + 1]) - 1 do
        if Group.Bands[b] then
        begin
          for c := 0 to Count - 1 do
            Data[c] := FChannel[Group.Channel[c]].Coeff[i];
          for c := 0 to Count - 1 do
          begin
            Sum := 0;
            for j := 0 to Count - 1 do
              Sum := Sum + Data[j] * Group.Matrix[c * Count + j];
            FChannel[Group.Channel[c]].Coeff[i] := Sum;
          end;
        end
        else if FChannels = 2 then
          for k := 0 to 1 do
            FChannel[Group.Channel[k]].Coeff[i] := FChannel[Group.Channel[k]].Coeff[i] * (181 / 128);
  end;
end;

function TWMAProDecoder.Subframe: Boolean;
var
  Offset, Remaining, Cur, c, i, j, b, FillBits, N, Quant, Step, Extra, Sign, ModifierLen, WinLen, HalfLen, Start, TIdx: Integer;
  Transmit: Boolean;
  Mult, Scale, V0, V1, W0, W1: Double;
  Input, Full: TFloatSamples;
begin
  Offset := FFrameSize;
  FSubLen := FFrameSize;
  Remaining := FFrameSize * FChannels;
  FGroupChannels := 0;
  for c := 0 to FChannels - 1 do
  begin
    FChannel[c].Grouped := False;
    if Offset > FChannel[c].Decoded then
    begin
      Offset := FChannel[c].Decoded;
      Cur := FChannel[c].Cur;
      if Cur >= FChannel[c].Num then
        raise EPlayerFormat.Create('Missing WMA Pro subframe');
      FSubLen := FChannel[c].Lengths[Cur];
    end;
  end;
  for c := 0 to FChannels - 1 do
  begin
    Cur := FChannel[c].Cur;
    Dec(Remaining, FChannel[c].Decoded);
    if (Cur < FChannel[c].Num) and (FChannel[c].Decoded = Offset) and (FChannel[c].Lengths[Cur] = FSubLen) then
    begin
      FCurrent[FGroupChannels] := c;
      Inc(FGroupChannels);
      Dec(Remaining, FSubLen);
      Inc(FChannel[c].Decoded, FSubLen);
    end;
  end;
  Result := Remaining = 0;
  FTable := Log2(FFrameSize div FSubLen);
  FNumBands := FBands[FTable];
  Inc(Offset, FFrameSize div 2);
  if FBits.ReadBit then
  begin
    FillBits := FBits.ReadBits(2);
    if FillBits = 0 then
    begin
      N := FBits.ReadBits(4);
      FillBits := FBits.ReadBits(N) + 1
    end;
    FBits.Skip(FillBits);
  end;
  if FBits.ReadBit then
    raise EPlayerUnsupported.Create('Reserved WMA Pro subframe bit');
  ChannelTransform;
  Transmit := False;
  for i := 0 to FGroupChannels - 1 do
  begin
    c := FCurrent[i];
    FChannel[c].Coded := FBits.ReadBit;
    Transmit := Transmit or FChannel[c].Coded;
    SetLength(FChannel[c].Coeff, FSubLen);
    FillChar(FChannel[c].Coeff[0], FSubLen * 8, 0);
  end;
  if Transmit then
  begin
    FVectorCount := FBits.ReadBit;
    N := Log2((FSubLen + 3) div 4) + 1;
    for i := 0 to FGroupChannels - 1 do
    begin
      c := FCurrent[i];
      FChannel[c].VectorCount := FSubLen;
      if FVectorCount then
        FChannel[c].VectorCount := FBits.ReadBits(N) * 4;
      if FChannel[c].VectorCount > FSubLen then
        raise EPlayerFormat.Create('WMA Pro vector count overflow');
    end;
    Quant := (90 * FDepth) shr 4;
    Step := Signed(6);
    Inc(Quant, Step);
    if (Step = -32) or (Step = 31) then
    begin
      Sign := 1;
      if Step = -32 then
        Sign := -1;
      Extra := 0;
      repeat
        Step := FBits.ReadBits(5);
        Inc(Extra, Step)
      until Step <> 31;
      Inc(Quant, Extra * Sign);
    end;
    ModifierLen := 0;
    if FGroupChannels > 1 then
      ModifierLen := FBits.ReadBits(3);
    for i := 0 to FGroupChannels - 1 do
    begin
      c := FCurrent[i];
      FChannel[c].Quant := Quant;
      if FGroupChannels > 1 then
        if FBits.ReadBit then
          Inc(FChannel[c].Quant, Integer(FBits.ReadBits(ModifierLen)) + 1);
    end;
    ScaleFactors;
  end;
  for i := 0 to FGroupChannels - 1 do
  begin
    c := FCurrent[i];
    if FChannel[c].Coded then
      Coefficients(c)
  end;
  if Transmit then
    InverseTransform;
  Scale := 2.0 / FSubLen / Power(2, FDepth - 1);
  for i := 0 to FGroupChannels - 1 do
  begin
    c := FCurrent[i];
    if Transmit then
    begin
      Input := Copy(FChannel[c].Coeff);
      for b := 0 to FNumBands - 1 do
      begin
        N := FChannel[c].Quant - (FChannel[c].MaxScale - FChannel[c].Scale[b]) * FChannel[c].ScaleStep;
        if (N > 2000) or (N < -2000) then
          raise EPlayerFormat.Create('Invalid WMA Pro quantization exponent');
        Mult := Power(10, N / 20);
        for j := FBandsOffset[FTable, b] to Min(FSubLen, FBandsOffset[FTable, b + 1]) - 1 do
          Input[j] := Input[j] * Mult;
      end;
      FTransforms[Log2(FSubLen) - 6].Execute(Input, 0, Full);
      for j := 0 to FSubLen - 1 do
        FChannel[c].PCM[Offset + j] := -Full[FSubLen div 2 + j] * Scale;
    end
    else
      FillChar(FChannel[c].PCM[Offset], FSubLen * 8, 0);
    WinLen := FChannel[c].Previous;
    Start := Offset - WinLen div 2;
    if FSubLen < WinLen then
    begin
      Inc(Start, (WinLen - FSubLen) div 2);
      WinLen := FSubLen
    end;
    TIdx := Log2(WinLen) - 6;
    HalfLen := WinLen div 2;
    for j := 0 to HalfLen - 1 do
    begin
      V0 := FChannel[c].PCM[Start + j];
      V1 := FChannel[c].PCM[Start + WinLen - 1 - j];
      W0 := FWindows[TIdx][j];
      W1 := FWindows[TIdx][WinLen - 1 - j];
      FChannel[c].PCM[Start + j] := V0 * W1 - V1 * W0;
      FChannel[c].PCM[Start + WinLen - 1 - j] := V0 * W0 + V1 * W1;
    end;
    FChannel[c].Previous := FSubLen;
    Inc(FChannel[c].Cur);
  end;
end;

function TWMAProDecoder.DecodeFrame: Boolean;
var
  Start, Declared, i, c, TrimStart, TrimEnd, Count: Integer;
  Frame: TAudioFrame;
  V: Double;
begin
  Start := FBits.Position;
  Declared := 0;
  if FLenPrefix then
    Declared := FBits.ReadBits(FPacketLengthBits);
  TileHeader;
  if FChannels > 1 then
    if FBits.ReadBit then
      if FBits.ReadBit then
        FBits.Skip(4 * FChannels * FChannels);
  if FDRC then
    FBits.Skip(8);
  TrimStart := 0;
  TrimEnd := 0;
  if FBits.ReadBit then
  begin
    i := Log2(FFrameSize * 2);
    if FBits.ReadBit then
      TrimStart := FBits.ReadBits(i);
    if FBits.ReadBit then
      TrimEnd := FBits.ReadBits(i);
  end;
  while not Subframe do
    ;
  if not FSkip then
  begin
    Count := FFrameSize - TrimStart - TrimEnd;
    if Count < 0 then
      raise EPlayerFormat.Create('Invalid WMA Pro frame trimming');
    if Count > 0 then
    begin
      Frame := Default(TAudioFrame);
      Frame.SampleRate := FRate;
      Frame.Channels := FChannels;
      Frame.Frames := Count;
      Frame.SamplePosition := FPosition;
      Frame.PTS := RescaleTime(FPosition, FRate, PLAYER_TIME_BASE);
      SetLength(Frame.Samples, Count * FChannels);
      for i := 0 to Count - 1 do
        for c := 0 to FChannels - 1 do
        begin
          V := FChannel[c].PCM[i + TrimStart];
          if IsNan(V) or IsInfinite(V) then
            raise EPlayerFormat.Create('Invalid WMA Pro synthesis');
          Frame.Samples[i * FChannels + c] := Round(EnsureRange(V * 32768, -32768.0, 32767.0));
        end;
      FOutput.Enqueue(Frame);
      Inc(FPosition, Count);
    end;
  end;
  FSkip := False;
  for c := 0 to FChannels - 1 do
    Move(FChannel[c].PCM[FFrameSize], FChannel[c].PCM[0], (FFrameSize div 2) * 8);
  if FLenPrefix then
  begin
    if Declared <> FBits.Position - Start + 2 then
      raise EPlayerFormat.CreateFmt('WMA Pro frame length mismatch: declared %d, decoded %d, at %d', [Declared, FBits.Position - Start + 2, Start]);
    FBits.Skip(1);
  end
  else
    while (FBits.Position < FTailBits) and not FBits.ReadBit do
    ;
  Result := FBits.ReadBit;
end;

procedure TWMAProDecoder.Flush;
begin
  FTail := nil;
  FTailBits := 0
end;

end.

