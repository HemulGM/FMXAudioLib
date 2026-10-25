unit FMXAudio.WMA.Lossless;
// Decoder-only Delphi adaptation of FFmpeg n7.1 wmalosslessdec.c.
// Copyright (c) 2007 Baptiste Coudurier, Benjamin Larsson, Ulion
// Copyright (c) 2008-2011 Sascha Sommer, Benjamin Larsson
// Copyright (c) 2011 Andreas Öman; 2011-2012 Mashiat Sarker Shakkhar
// LGPL-2.1-or-later. See Licenses/COPYING.LGPLv2.1.
{$Q-}
{$R-}

interface

uses
  System.SysUtils, System.Generics.Collections, FMXAudio.Types,
  FMXAudio.Bitstream, FMXAudio.WMA.Packet;

type
  TWMALosslessDecoder = class(TWMAPacketDecoder)
  private
    type
      TLMS = record
        Order, Scaling, Recent: Integer;
        Coeff: array[0..271] of SmallInt;
        Prev: array[0..527] of Integer;
        Updates: array[0..527] of SmallInt;
      end;

      TChannel = record
        Lengths, Offsets: array[0..31] of Integer;
        Num, Cur, Decoded, TransientCounter: Integer;
        Coded, Transient: Boolean;
        TransientPos: Integer;
        Average: Cardinal;
        LMSTotal, UpdateSpeed: Integer;
        LMS: array[0..8] of TLMS;
        Residues: TArray<Integer>;
        ACPrev: array[0..15] of Integer;
      end;
  private
    FMaxSub, FMinSub: Integer;
    FChannel: array[0..7] of TChannel;
    FV3, FAC, FInter, FMCLMS, FSeekable: Boolean;
    FACOrder, FACScaling, FMCOrder, FMCScaling, FMCRecent, FMeanScale, FQuantStep: Integer;
    FACCoeff: array[0..15] of SmallInt;
    FMCCoeff: array[0..16383] of SmallInt;
    FMCCurrent: array[0..63] of SmallInt;
    FMCPrev, FMCUpdates: array[0..511] of Integer;
    function Signed(Count: Integer): Integer;
    procedure TileHeader;
    procedure FilterHeader;
    procedure Residues(Channel, Count: Integer);
    procedure CDLMS(Channel, Count: Integer);
    procedure MCLMS(Count: Integer);
    procedure ACFilter(Count: Integer);
    procedure ClearFilters;
  protected
    function DecodeFrame: Boolean; override;
  public
    procedure Configure(const Track: TTrackInfo); override;
    procedure Reset; override;
  end;

implementation

uses
  System.Math;

function ASR(Value: Integer; Count: Integer): Integer; inline;
begin
  if Value < 0 then
    Result := not ((not Value) shr Count)
  else
    Result := Value shr Count
end;

function Sign(Value: Integer): Integer; inline;
begin
  if Value > 0 then
    Result := 1
  else if Value < 0 then
    Result := -1
  else
    Result := 0
end;

function Log2(Value: Integer): Integer;
begin
  Result := 0;
  while Value > 1 do
  begin
    Inc(Result);
    Value := Value shr 1
  end
end;

function CeilLog(Value: Integer): Integer;
begin
  Result := 0;
  Dec(Value);
  while Value > 0 do
  begin
    Inc(Result);
    Value := Value shr 1
  end
end;

function LE(const Data: TBytes; Offset, Count: Integer): Cardinal;
begin
  if (Offset < 0) or (Offset > Length(Data) - Count) then
    raise EPlayerFormat.Create('Missing WMA Lossless configuration');
  Result := 0;
  for var i := 0 to Count - 1 do
    Result := Result or (Cardinal(Data[Offset + i]) shl (8 * i));
end;

procedure TWMALosslessDecoder.Configure(const Track: TTrackInfo);
var
  FrameBits: Integer;
begin
  if LE(Track.CodecConfig, 0, 2) <> $163 then
    raise EPlayerUnsupported.Create('Not WMA Lossless');
  FChannels := LE(Track.CodecConfig, 2, 2);
  FRate := LE(Track.CodecConfig, 4, 4);
  FAlign := LE(Track.CodecConfig, 12, 2);
  if (FChannels < 1)
    or (FChannels > 8)
    or (FRate <= 0)
    or (FRate > 192000)
    or (FAlign <= 0)
    or (LE(Track.CodecConfig, 16, 2) < 18) then
    raise EPlayerFormat.Create('Invalid WMA Lossless configuration');
  FDepth := LE(Track.CodecConfig, 18, 2);
  FFlags := LE(Track.CodecConfig, 32, 2);
  if not (FDepth in [16, 24]) then
    raise EPlayerUnsupported.Create('WMA Lossless requires 16 or 24 bit samples');
  if FRate <= 16000 then
    FrameBits := 9
  else if FRate <= 22050 then
    FrameBits := 10
  else if FRate <= 48000 then
    FrameBits := 11
  else if FRate <= 96000 then
    FrameBits := 12
  else
    FrameBits := 13;
  case FFlags and 6 of
    2:
      Inc(FrameBits);
    4:
      Dec(FrameBits);
    6:
      Dec(FrameBits, 2)
  end;
  FFrameSize := 1 shl FrameBits;
  FPacketLengthBits := Log2(FAlign) + 4;
  FMaxSub := 1 shl ((FFlags and $38) shr 3);
  FMinSub := FFrameSize div FMaxSub;
  if (FMaxSub > 32) or (FMinSub = 0) then
    raise EPlayerFormat.Create('Invalid WMA Lossless tile count');
  FLenPrefix := (FFlags and $40) <> 0;
  FDRC := (FFlags and $80) <> 0;
  FV3 := (FFlags and $100) <> 0;
  for var c := 0 to FChannels - 1 do
    SetLength(FChannel[c].Residues, FFrameSize);
  Reset;
end;

procedure TWMALosslessDecoder.ClearFilters;
begin
  FillChar(FACCoeff, SizeOf(FACCoeff), 0);
  FillChar(FMCCoeff, SizeOf(FMCCoeff), 0);
  FillChar(FMCCurrent, SizeOf(FMCCurrent), 0);
  FillChar(FMCPrev, SizeOf(FMCPrev), 0);
  FillChar(FMCUpdates, SizeOf(FMCUpdates), 0);
  for var c := 0 to FChannels - 1 do
  begin
    FillChar(FChannel[c].ACPrev, SizeOf(FChannel[c].ACPrev), 0);
    FillChar(FChannel[c].LMS, SizeOf(FChannel[c].LMS), 0);
    FChannel[c].Average := 0;
  end;
end;

procedure TWMALosslessDecoder.Reset;
begin
  inherited;
  ClearFilters;
  for var c := 0 to FChannels - 1 do
  begin
    FChannel[c].LMSTotal := 0;
    FChannel[c].UpdateSpeed := 0;
    FChannel[c].TransientCounter := 0
  end;
end;

function TWMALosslessDecoder.Signed(Count: Integer): Integer;
begin
  if (Count <= 0) or (Count > 32) then
    raise EPlayerFormat.Create('Invalid WMA signed field');
  Result := Integer(FBits.ReadBits(Count));
  if Count < 32 then
    Result := ASR(Result shl (32 - Count), 32 - Count);
end;

procedure TWMALosslessDecoder.TileHeader;
var
  Num: array[0..7] of Integer;
  Has: array[0..7] of Boolean;
  c, i, MinLength, Channels, TileSize, Offset: Integer;
  Fixed, InUse: Boolean;
begin
  FillChar(Num, SizeOf(Num), 0);
  Fixed := FBits.ReadBit or (FMaxSub = 1);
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
      raise EPlayerFormat.Create('Empty WMA Lossless tile');
    TileSize := FMinSub;
    if MinLength <> FFrameSize - FMinSub then
      TileSize := FMinSub * (Integer(FBits.ReadBits(CeilLog(FMaxSub))) + 1);
    Inc(MinLength, TileSize);
    for c := 0 to FChannels - 1 do
    begin
      if Has[c] then
      begin
        i := FChannel[c].Num;
        if (i >= 32) or (Num[c] > FFrameSize - TileSize) then
          raise EPlayerFormat.Create('Invalid WMA Lossless tile size');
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
  end;
end;

procedure TWMALosslessDecoder.FilterHeader;
var
  c, i, j, N, Count, BitCount, Scaling: Integer;
  SendCoeff: Boolean;
begin
  ClearFilters;
  if FBits.ReadBit then
    raise EPlayerUnsupported.Create('WMA Lossless arithmetic entropy coding is not supported');
  FAC := FBits.ReadBit;
  FInter := FBits.ReadBit;
  FMCLMS := FBits.ReadBit;
  if FAC then
  begin
    FACOrder := FBits.ReadBits(4) + 1;
    FACScaling := FBits.ReadBits(4);
    for i := 0 to FACOrder - 1 do
      FACCoeff[i] := FBits.ReadBits(FACScaling) + 1;
  end;
  if FMCLMS then
  begin
    FMCOrder := (FBits.ReadBits(4) + 1) * 2;
    FMCScaling := FBits.ReadBits(4);
    if FBits.ReadBit then
    begin
      BitCount := FBits.ReadBits(CeilLog(FMCScaling + 1)) + 2;
      for i := 0 to FMCOrder * FChannels * FChannels - 1 do
        FMCCoeff[i] := FBits.ReadBits(BitCount);
      for c := 0 to FChannels - 1 do
        for i := 0 to c - 1 do
          FMCCurrent[c * FChannels + i] := FBits.ReadBits(BitCount);
    end;
  end;
  SendCoeff := FBits.ReadBit;
  for c := 0 to FChannels - 1 do
  begin
    FChannel[c].LMSTotal := FBits.ReadBits(3) + 1;
    for i := 0 to FChannel[c].LMSTotal - 1 do
    begin
      N := (FBits.ReadBits(7) + 1) * 8;
      if N > 256 then
        raise EPlayerFormat.Create('Invalid WMA Lossless LMS order');
      FChannel[c].LMS[i].Order := N;
    end;
    for i := 0 to FChannel[c].LMSTotal - 1 do
      FChannel[c].LMS[i].Scaling := FBits.ReadBits(4);
    if SendCoeff then
      for i := 0 to FChannel[c].LMSTotal - 1 do
      begin
        N := FChannel[c].LMS[i].Order;
        Scaling := FChannel[c].LMS[i].Scaling;
        Count := FBits.ReadBits(CeilLog(N)) + 1;
        BitCount := FBits.ReadBits(CeilLog(Scaling + 1)) + 2;
        if Count > N then
          raise EPlayerFormat.Create('Invalid WMA LMS coefficient count');
        for j := 0 to Count - 1 do
          FChannel[c].LMS[i].Coeff[j] := ASR(Integer(FBits.ReadBits(BitCount)) shl (32 - BitCount), 32 - Scaling - 2);
      end;
    for i := 0 to FChannel[c].LMSTotal - 1 do
      FChannel[c].LMS[i].Recent := FChannel[c].LMS[i].Order;
    FChannel[c].TransientCounter := FFrameSize;
    FChannel[c].Transient := True;
    FChannel[c].TransientPos := 0;
  end;
  FMeanScale := FBits.ReadBits(3);
  FQuantStep := FBits.ReadBits(8) + 1;
  FMCRecent := FMCOrder * FChannels;
end;

procedure TWMALosslessDecoder.Residues(Channel, Count: Integer);
var
  i, BitCount: Integer;
  Q, R, Mean: Cardinal;
begin
  FChannel[Channel].Transient := FBits.ReadBit;
  if FChannel[Channel].Transient then
  begin
    FChannel[Channel].TransientPos := FBits.ReadBits(Log2(Count));
    if FChannel[Channel].TransientPos <> 0 then
      FChannel[Channel].Transient := False;
    FChannel[Channel].TransientCounter := Max(FChannel[Channel].TransientCounter, FFrameSize div 2);
  end
  else if FChannel[Channel].TransientCounter <> 0 then
    FChannel[Channel].Transient := True;
  i := 0;
  if FSeekable then
  begin
    Mean := FBits.ReadBits(FDepth);
    FChannel[Channel].Average := Mean shl (FMeanScale + 1);
    BitCount := FDepth;
    if FInter then
      Inc(BitCount);
    FChannel[Channel].Residues[0] := Signed(BitCount);
    i := 1;
  end;
  while i < Count do
  begin
    Q := 0;
    while FBits.ReadBit do
    begin
      Inc(Q);
      if Q > 262144 then
        raise EPlayerFormat.Create('Invalid WMA residue quotient')
    end;
    if Q >= 32 then
      Inc(Q, FBits.ReadBits(Integer(FBits.ReadBits(5)) + 1));
    Mean := (FChannel[Channel].Average + (Cardinal(1) shl FMeanScale)) shr (FMeanScale + 1);
    R := Q;
    if Mean > 1 then
    begin
      BitCount := CeilLog(Integer(Mean));
      R := (Q shl BitCount) + FBits.ReadBits(BitCount)
    end;
    FChannel[Channel].Average := R + FChannel[Channel].Average - (FChannel[Channel].Average shr FMeanScale);
    FChannel[Channel].Residues[i] := Integer((R shr 1) xor Cardinal(-Integer(R and 1)));
    Inc(i);
  end;
end;

procedure TWMALosslessDecoder.CDLMS(Channel, Count: Integer);
var
  l, i, j, N, Recent, Input, Residue, SignR, Speed, OldSpeed, RangeValue: Integer;
  Pred: Cardinal;
  State: ^TLMS;
begin
  if FSeekable then
    Speed := 16
  else
    Speed := 8;
  OldSpeed := FChannel[Channel].UpdateSpeed;
  for l := FChannel[Channel].LMSTotal - 1 downto 0 do
  begin
    State := @FChannel[Channel].LMS[l];
    N := State.Order;
    if OldSpeed <> Speed then
      for j := 0 to N - 1 do
      begin
        i := j;
        if FV3 then
          Inc(i, State.Recent);
        if Speed = 16 then
          State.Updates[i] := State.Updates[i] * 2
        else
          State.Updates[i] := State.Updates[i] div 2;
      end;
    for i := 0 to Count - 1 do
    begin
      Pred := (Cardinal(1) shl State.Scaling) shr 1;
      Recent := State.Recent;
      Residue := FChannel[Channel].Residues[i];
      SignR := Sign(Residue);
      for j := 0 to N - 1 do
      begin
        Pred := Pred + Cardinal(Int64(State.Coeff[j]) * State.Prev[Recent + j]);
        State.Coeff[j] := State.Coeff[j] + State.Updates[Recent + j] * SignR;
      end;
      Input := Residue + ASR(Integer(Pred), State.Scaling);
      if Recent > 0 then
        Dec(Recent)
      else
      begin
        Move(State.Prev[0], State.Prev[N], N * SizeOf(Integer));
        Move(State.Updates[0], State.Updates[N], N * SizeOf(SmallInt));
        Recent := N - 1;
      end;
      RangeValue := 1 shl (FDepth - 1);
      State.Prev[Recent] := EnsureRange(Input, -RangeValue, RangeValue - 1);
      State.Updates[Recent] := Sign(Input) * Speed;
      j := Recent + (N shr 4);
      State.Updates[j] := ASR(State.Updates[j], 2);
      j := Recent + (N shr 3);
      State.Updates[j] := ASR(State.Updates[j], 1);
      State.Recent := Recent;
      FillChar(State.Updates[Recent + N], (Length(State.Updates) - Recent - N) * SizeOf(SmallInt), 0);
      FChannel[Channel].Residues[i] := Input;
    end;
  end;
  FChannel[Channel].UpdateSpeed := Speed;
end;

procedure TWMALosslessDecoder.MCLMS(Count: Integer);
var
  i, c, j, N, Error, RangeValue: Integer;
  Pred: array[0..7] of Integer;
  Value: Cardinal;
begin
  N := FMCOrder * FChannels;
  RangeValue := 1 shl (FDepth - 1);
  for i := 0 to Count - 1 do
  begin
    FillChar(Pred, SizeOf(Pred), 0);
    for c := 0 to FChannels - 1 do
      if FChannel[c].Coded then
      begin
        Value := 0;
        for j := 0 to N - 1 do
          Value := Value + Cardinal(Int64(FMCPrev[FMCRecent + j]) * FMCCoeff[c * N + j]);
        for j := 0 to c - 1 do
          Value := Value + Cardinal(Int64(FChannel[j].Residues[i]) * FMCCurrent[c * FChannels + j]);
        Pred[c] := ASR(Integer(Value + ((Cardinal(1) shl FMCScaling) shr 1)), FMCScaling);
        Inc(FChannel[c].Residues[i], Pred[c]);
      end;
    for c := 0 to FChannels - 1 do
    begin
      Error := Sign(FChannel[c].Residues[i] - Pred[c]);
      for j := 0 to N - 1 do
        FMCCoeff[c * N + j] := FMCCoeff[c * N + j] + FMCUpdates[FMCRecent + j] * Error;
      for j := 0 to c - 1 do
        FMCCurrent[c * FChannels + j] := FMCCurrent[c * FChannels + j] + Sign(FChannel[j].Residues[i]) * Error;
    end;
    for c := FChannels - 1 downto 0 do
    begin
      Dec(FMCRecent);
      FMCPrev[FMCRecent] := EnsureRange(FChannel[c].Residues[i], -RangeValue, RangeValue - 1);
      FMCUpdates[FMCRecent] := Sign(FChannel[c].Residues[i]);
    end;
    if FMCRecent = 0 then
    begin
      Move(FMCPrev[0], FMCPrev[N], N * 4);
      Move(FMCUpdates[0], FMCUpdates[N], N * 4);
      FMCRecent := N;
    end;
  end;
end;

procedure TWMALosslessDecoder.ACFilter(Count: Integer);
var
  c, i, j, Source: Integer;
  Pred: Cardinal;
begin
  for c := 0 to FChannels - 1 do
  begin
    for i := 0 to Count - 1 do
    begin
      Pred := 0;
      for j := 0 to FACOrder - 1 do
      begin
        if i <= j then
          Source := FChannel[c].ACPrev[j - i]
        else
          Source := FChannel[c].Residues[i - j - 1];
        Pred := Pred + Cardinal(Int64(Source) * FACCoeff[j]);
      end;
      Inc(FChannel[c].Residues[i], ASR(Integer(Pred), FACScaling));
    end;
    for j := FACOrder - 1 downto 0 do
      if Count <= j then
        FChannel[c].ACPrev[j] := FChannel[c].ACPrev[j - Count]
      else
        FChannel[c].ACPrev[j] := FChannel[c].Residues[Count - j - 1];
  end;
end;

function TWMALosslessDecoder.DecodeFrame: Boolean;
var
  Start, Declared, OutCount, Offset, TileSize, Remaining, c, j, N, Padding, BitsPerSample, Cur: Integer;
  Has: array[0..7] of Boolean;
  Raw: Boolean;
  Frame: TAudioFrame;
  Planar: array[0..7] of TArray<Integer>;
begin
  Start := FBits.Position;
  Declared := 0;
  if FLenPrefix then
    Declared := FBits.ReadBits(FPacketLengthBits);
  TileHeader;
  if FDRC then
    FBits.Skip(8);
  OutCount := FFrameSize;
  if FBits.ReadBit then
  begin
    N := Log2(FFrameSize * 2);
    if FBits.ReadBit then
      FBits.Skip(N);
    if FBits.ReadBit then
      Dec(OutCount, FBits.ReadBits(N));
    if OutCount <= 0 then
      raise EPlayerFormat.Create('Invalid WMA Lossless end skip');
  end;
  for c := 0 to FChannels - 1 do
    SetLength(Planar[c], FFrameSize);
  repeat
    Offset := FFrameSize;
    TileSize := FFrameSize;
    Remaining := FFrameSize * FChannels;
    for c := 0 to FChannels - 1 do
      if Offset > FChannel[c].Decoded then
      begin
        Offset := FChannel[c].Decoded;
        Cur := FChannel[c].Cur;
        if Cur >= FChannel[c].Num then
          raise EPlayerFormat.Create('Missing WMA tile');
        TileSize := FChannel[c].Lengths[Cur];
      end;
    for c := 0 to FChannels - 1 do
    begin
      Dec(Remaining, FChannel[c].Decoded);
      Has[c] := False;
      Cur := FChannel[c].Cur;
      if (Cur < FChannel[c].Num) and (FChannel[c].Decoded = Offset) and (FChannel[c].Lengths[Cur] = TileSize) then
      begin
        Has[c] := True;
        Dec(Remaining, TileSize);
        Inc(FChannel[c].Decoded, TileSize)
      end;
    end;
    FSeekable := FBits.ReadBit;
    if FSeekable then
      FilterHeader;
    Raw := FBits.ReadBit;
    if not Raw and (FChannel[0].LMS[0].Order = 0) then
      raise EPlayerFormat.Create('WMA Lossless has no filter state');
    for c := 0 to FChannels - 1 do
    begin
      FChannel[c].Coded := True;
      if not Raw then
        FChannel[c].Coded := FBits.ReadBit
    end;
    if not Raw and FV3 and FBits.ReadBit then
      raise EPlayerUnsupported.Create('WMA Lossless inverse LPC coding is not supported');
    Padding := 0;
    if FBits.ReadBit then
      Padding := FBits.ReadBits(5);
    if Padding > FDepth then
      raise EPlayerFormat.Create('Invalid WMA PCM padding');
    if Raw then
    begin
      BitsPerSample := FDepth - Padding;
      for c := 0 to FChannels - 1 do
        for j := 0 to TileSize - 1 do
          FChannel[c].Residues[j] := Signed(BitsPerSample);
    end
    else
    begin
      for c := 0 to FChannels - 1 do
        if FChannel[c].Coded then
        begin
          Residues(c, TileSize);
          CDLMS(c, TileSize)
        end
        else
          FillChar(FChannel[c].Residues[0], TileSize * 4, 0);
      if FMCLMS then
        MCLMS(TileSize);
      if FInter and (FChannels = 2) and (FChannel[0].Coded or FChannel[1].Coded) then
        for j := 0 to TileSize - 1 do
        begin
          Dec(FChannel[0].Residues[j], ASR(FChannel[1].Residues[j], 1));
          Inc(FChannel[1].Residues[j], FChannel[0].Residues[j]);
        end;
      if FAC then
        ACFilter(TileSize);
      if FQuantStep <> 1 then
        for c := 0 to FChannels - 1 do
          for j := 0 to TileSize - 1 do
            FChannel[c].Residues[j] := FChannel[c].Residues[j] * FQuantStep;
    end;
    for c := 0 to FChannels - 1 do
      if Has[c] then
      begin
        for j := 0 to TileSize - 1 do
          Planar[c][Offset + j] := FChannel[c].Residues[j] shl Padding;
        Inc(FChannel[c].Cur);
      end;
  until Remaining = 0;
  if FLenPrefix then
  begin
    if Declared <> FBits.Position - Start + 2 then
      raise EPlayerFormat.Create('WMA Lossless frame length mismatch');
    FBits.Skip(1);
  end;
  Result := FBits.ReadBit;
  Frame := Default(TAudioFrame);
  Frame.SampleRate := FRate;
  Frame.Channels := FChannels;
  Frame.SamplePosition := FPosition;
  Frame.PTS := RescaleTime(FPosition, FRate, PLAYER_TIME_BASE);
  Frame.Frames := OutCount;
  SetLength(Frame.Samples, OutCount * FChannels);
  for j := 0 to OutCount - 1 do
    for c := 0 to FChannels - 1 do
      Frame.Samples[j * FChannels + c] := ASR(Planar[c][j], FDepth - 16);
  Inc(FPosition, OutCount);
  FOutput.Enqueue(Frame);
end;

end.

