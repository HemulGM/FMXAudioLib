unit FMXAudio.WMA.Standard;

// WMA Standard 1/2 scalar decoder adapted from FFmpeg n7.1 wma.c/wmadec.c.
// Copyright (c) 2002-2007 The FFmpeg Project. LGPL-2.1-or-later.

interface

uses
  System.SysUtils, System.Generics.Collections, FMXAudio.Types,
  FMXAudio.Bitstream, FMXAudio.Transform;

type
  TWMAStandardDecoder = class(TInterfacedObject, IAudioDecoder)
  private
    FRate, FChannels, FBitRate, FBlockAlign, FVersion: Integer;
    FFrameBits, FFrameLen, FBlockCount, FByteOffsetBits: Integer;
    FExpVLC, FReservoir, FVariable, FNoise, FResetLengths: Boolean;
    FBlockBits, FPreviousBits, FNextBits, FBlockLen, FBlockPos: Integer;
    FMS: Boolean;
    FCoded, FExpReady: array[0..1] of Boolean;
    FExpSize: array[0..1] of Integer;
    FExp, FCoeffs, FQuant: array[0..1, 0..2047] of Double;
    FFrameOut: array[0..1, 0..4095] of Double;
    FMaxExp: array[0..1] of Double;
    FExpBands: array[0..4] of TArray<Integer>;
    FHighBands: array[0..4] of TArray<Integer>;
    FHighStart, FCoefEnd: array[0..4] of Integer;
    FCoefStart, FNoiseIndex: Integer;
    FNoiseMult: Double;
    FNoiseTable: array[0..8191] of Double;
    FExpTable, FHGain: TVLCTable;
    FCoefTables: array[0..1] of TVLCTable;
    FRuns, FLevels: array[0..1] of TArray<Integer>;
    FTransforms: array[0..4] of TInverseMDCT;
    FWindows: array[0..4] of TFloatSamples;
    FBits: TBitReader;
    FTail: TBytes;
    FTailOffset: Integer;
    FSamplePosition: Int64;
    FOutput: TQueue<TAudioFrame>;
    FFlushed: Boolean;
    procedure InitTables(Flags: Integer);
    procedure DecodeExponents(Channel: Integer);
    procedure DecodeBlock;
    procedure DecodeFrame;
    procedure Emit;
    procedure Window(Channel, Offset: Integer; const Full: TFloatSamples);
  public
    constructor Create;
    destructor Destroy; override;
    procedure Configure(const Track: TTrackInfo);
    procedure Send(const Packet: TMediaPacket);
    function Receive(out Frame: TAudioFrame): Boolean;
    procedure Flush;
    procedure Reset;
    property FrameLength: Integer read FFrameLen;
  end;

implementation

uses
  System.Math, FMXAudio.WMA.Tables, FMXAudio.AAC.Tables;

const
  CRITICAL: array[0..24] of Integer = (
    100, 200, 300, 400, 510, 630, 770, 920,
    1080, 1270, 1480, 1720, 2000, 2320, 2700, 3150,
    3700, 4400, 5300, 6400, 7700, 9500, 12000, 15500,
    24500
  );

function Log2Floor(Value: Integer): Integer;
begin
  Result := -1;
  while Value > 0 do
  begin
    Inc(Result);
    Value := Value shr 1
  end
end;

function LE16(const Data: TBytes; Offset: Integer): Integer;
begin
  Result := Data[Offset] or (Data[Offset + 1] shl 8)
end;

function LE32(const Data: TBytes; Offset: Integer): Cardinal;
begin
  Result := Cardinal(LE16(Data, Offset)) or (Cardinal(LE16(Data, Offset + 2)) shl 16)
end;

constructor TWMAStandardDecoder.Create;
begin
  inherited;
  FOutput := TQueue<TAudioFrame>.Create
end;

destructor TWMAStandardDecoder.Destroy;
var
  i: Integer;
begin
  for i := 0 to 4 do
    FTransforms[i].Free;
  FOutput.Free;
  inherited
end;

procedure TWMAStandardDecoder.Configure(const Track: TTrackInfo);
var
  Flags, Tag, Extra: Integer;
begin
  if Length(Track.CodecConfig) < 18 then
    raise EPlayerFormat.Create('Missing WMA WAVEFORMATEX');
  Tag := LE16(Track.CodecConfig, 0);
  if (Tag <> $160) and (Tag <> $161) then
    raise EPlayerUnsupported.Create('Not WMA Standard');
  FVersion := Tag - $15F;
  FChannels := LE16(Track.CodecConfig, 2);
  FRate := LE32(Track.CodecConfig, 4);
  FBitRate := LE32(Track.CodecConfig, 8) * 8;
  FBlockAlign := LE16(Track.CodecConfig, 12);
  Extra := LE16(Track.CodecConfig, 16);
  if (Extra > Length(Track.CodecConfig) - 18)
    or (FChannels < 1)
    or (FChannels > 2)
    or (FRate <= 0)
    or (FRate > 50000)
    or (FBitRate <= 0)
    or (FBlockAlign <= 0) then
    raise EPlayerFormat.Create('Invalid WMA Standard configuration');
  Flags := 0;
  if (FVersion = 1) and (Extra >= 4) then
    Flags := LE16(Track.CodecConfig, 20);
  if (FVersion = 2) and (Extra >= 6) then
    Flags := LE16(Track.CodecConfig, 22);
  FExpVLC := (Flags and 1) <> 0;
  FReservoir := (Flags and 2) <> 0;
  FVariable := (Flags and 4) <> 0;
  if (FVersion = 2) and (Extra >= 8) and (Flags = $D) then
    FVariable := False;
  if FRate <= 16000 then
    FFrameBits := 9
  else if (FRate <= 22050) or ((FRate <= 32000) and (FVersion = 1)) then
    FFrameBits := 10
  else
    FFrameBits := 11;
  FFrameLen := 1 shl FFrameBits;
  InitTables(Flags);
  Reset;
end;

procedure TWMAStandardDecoder.InitTables(Flags: Integer);
var
  i, k, N, A, B, Pos, Last, BlockLen, Rate1, Table, Code, Symbol: Integer;
  BPS, BPS1, HighFrequency, Norm: Double;
  Seed: Cardinal;
  Codes: TArray<Cardinal>;
  Bits: TArray<Byte>;
  BandTable: TArray<Integer>;

  procedure Coef(Index: Integer; const C: array of Cardinal; const L: array of Byte; const Levels: array of Word);
  var
    i, j, At, Value: Integer;
  begin
    FCoefTables[Index].Build(C, L);
    SetLength(FRuns[Index], Length(C));
    SetLength(FLevels[Index], Length(C));
    At := 2;
    Value := 1;
    for i := 0 to High(Levels) do
    begin
      for j := 0 to Levels[i] - 1 do
      begin
        if At >= Length(C) then
          raise EPlayerError.Create('Invalid WMA coefficient table');
        FRuns[Index][At] := j;
        FLevels[Index][At] := Value;
        Inc(At);
      end;
      Inc(Value);
    end;
    if At <> Length(C) then
      raise EPlayerError.Create('Incomplete WMA coefficient table');
  end;

begin
  FBlockCount := 1;
  if FVariable then
  begin
    N := ((Flags shr 3) and 3) + 1;
    if FBitRate div FChannels >= 32000 then
      Inc(N, 2);
    FBlockCount := Min(N, FFrameBits - 7) + 1;
  end;
  BPS := FBitRate / (FChannels * FRate);
  BPS1 := BPS;
  FByteOffsetBits := Log2Floor(Trunc(BPS * FFrameLen / 8 + 0.5)) + 2;
  if FChannels = 2 then
    BPS1 := BPS * 1.6;
  HighFrequency := FRate * 0.5;
  FNoise := True;
  Rate1 := FRate;
  if FVersion = 2 then
  begin
    if Rate1 >= 44100 then
      Rate1 := 44100
    else if Rate1 >= 22050 then
      Rate1 := 22050
    else if Rate1 >= 16000 then
      Rate1 := 16000
    else if Rate1 >= 11025 then
      Rate1 := 11025
    else if Rate1 >= 8000 then
      Rate1 := 8000;
  end;
  case Rate1 of
    44100:
      if BPS1 >= 0.61 then
        FNoise := False
      else
        HighFrequency := HighFrequency * 0.4;
    22050:
      if BPS1 >= 1.16 then
        FNoise := False
      else if BPS1 >= 0.72 then
        HighFrequency := HighFrequency * 0.7
      else
        HighFrequency := HighFrequency * 0.6;
    16000:
      if BPS > 0.5 then
        HighFrequency := HighFrequency * 0.5
      else
        HighFrequency := HighFrequency * 0.3;
    11025:
      HighFrequency := HighFrequency * 0.7;
    8000:
      if BPS <= 0.625 then
        HighFrequency := HighFrequency * 0.5
      else if BPS > 0.75 then
        FNoise := False
      else
        HighFrequency := HighFrequency * 0.65;
  else
    if BPS >= 0.8 then
      HighFrequency := HighFrequency * 0.75
    else if BPS >= 0.6 then
      HighFrequency := HighFrequency * 0.6
    else
      HighFrequency := HighFrequency * 0.5;
  end;
  FCoefStart := 0;
  if FVersion = 1 then
    FCoefStart := 3;
  for k := 0 to FBlockCount - 1 do
  begin
    BlockLen := FFrameLen shr k;
    BandTable := nil;
    A := FFrameBits - 7 - k;
    if (FVersion = 2) and (A < 3) then
    begin
      if FRate >= 44100 then
      begin
        N := EXPONENT_BAND_44100[A, 0];
        SetLength(BandTable, N);
        for i := 0 to N - 1 do
          BandTable[i] := EXPONENT_BAND_44100[A, i + 1]
      end
      else if FRate >= 32000 then
      begin
        N := EXPONENT_BAND_32000[A, 0];
        SetLength(BandTable, N);
        for i := 0 to N - 1 do
          BandTable[i] := EXPONENT_BAND_32000[A, i + 1]
      end
      else if FRate >= 22050 then
      begin
        N := EXPONENT_BAND_22050[A, 0];
        SetLength(BandTable, N);
        for i := 0 to N - 1 do
          BandTable[i] := EXPONENT_BAND_22050[A, i + 1]
      end;
    end;
    if Length(BandTable) = 0 then
    begin
      Last := 0;
      for i := 0 to 24 do
      begin
        if FVersion = 1 then
          Pos := (BlockLen * 2 * CRITICAL[i] + FRate div 2) div FRate
        else
          Pos := ((BlockLen * 2 * CRITICAL[i] + FRate * 2) div (4 * FRate)) * 4;
        Pos := Min(Pos, BlockLen);
        if (Pos > Last) or (FVersion = 1) then
          BandTable := BandTable + [Pos - Last];
        Last := Pos;
        if Pos >= BlockLen then
          Break;
      end;
    end;
    FExpBands[k] := BandTable;
    FCoefEnd[k] := (FFrameLen - (FFrameLen * 9 div 100)) shr k;
    FHighStart[k] := Trunc(BlockLen * 2 * HighFrequency / FRate + 0.5);
    FHighBands[k] := nil;
    Pos := 0;
    for i := 0 to High(BandTable) do
    begin
      A := Max(Pos, FHighStart[k]);
      Inc(Pos, BandTable[i]);
      B := Min(Pos, FCoefEnd[k]);
      if B > A then
        FHighBands[k] := FHighBands[k] + [B - A];
    end;
    FreeAndNil(FTransforms[k]);
    FTransforms[k] := TInverseMDCT.Create(BlockLen);
    FWindows[k] := AACWindow(BlockLen, False);
  end;
  FExpTable.Build(FF_AAC_SCALEFACTOR_CODE, FF_AAC_SCALEFACTOR_BITS);
  if FNoise then
  begin
    if FExpVLC then
      FNoiseMult := 0.02
    else
      FNoiseMult := 0.04;
    Seed := 1;
    Norm := Sqrt(3) * FNoiseMult / 2147483648.0;
    for i := 0 to 8191 do
    begin
      Seed := Cardinal((UInt64(Seed) * 314159 + 1) and $FFFFFFFF);
      FNoiseTable[i] := Integer(Seed) * Norm
    end;
    SetLength(Codes, 37);
    SetLength(Bits, 37);
    Code := 0;
    for i := 0 to 36 do
    begin
      Symbol := FF_WMA_HGAIN_HUFFTAB[i, 0];
      N := FF_WMA_HGAIN_HUFFTAB[i, 1];
      Codes[Symbol] := Cardinal(Code) shr (32 - N);
      Bits[Symbol] := N;
      Code := Integer(Cardinal((UInt64(Cardinal(Code)) + (UInt64(1) shl (32 - N))) and $FFFFFFFF));
    end;
    FHGain.Build(Codes, Bits);
  end;
  Table := 2;
  if FRate >= 32000 then
    if BPS1 < 0.72 then
      Table := 0
    else if BPS1 < 1.16 then
      Table := 1;
  case Table of
    0:
      begin
        Coef(0, COEF0_HUFFCODES, COEF0_HUFFBITS, LEVELS0);
        Coef(1, COEF1_HUFFCODES, COEF1_HUFFBITS, LEVELS1)
      end;
    1:
      begin
        Coef(0, COEF2_HUFFCODES, COEF2_HUFFBITS, LEVELS2);
        Coef(1, COEF3_HUFFCODES, COEF3_HUFFBITS, LEVELS3)
      end;
    2:
      begin
        Coef(0, COEF4_HUFFCODES, COEF4_HUFFBITS, LEVELS4);
        Coef(1, COEF5_HUFFCODES, COEF5_HUFFBITS, LEVELS5)
      end;
  end;
end;

procedure TWMAStandardDecoder.Reset;
begin
  FOutput.Clear;
  FTail := nil;
  FTailOffset := 0;
  FFlushed := False;
  FSamplePosition := -Int64(FFrameLen) * 2;
  FResetLengths := True;
  FBlockBits := FFrameBits;
  FPreviousBits := FFrameBits;
  FNextBits := FFrameBits;
  FillChar(FFrameOut, SizeOf(FFrameOut), 0);
  FillChar(FExp, SizeOf(FExp), 0);
  FillChar(FExpReady, SizeOf(FExpReady), 0);
  FillChar(FExpSize, SizeOf(FExpSize), 0);
  FMaxExp[0] := 1;
  FMaxExp[1] := 1;
  FNoiseIndex := 0;
end;

procedure TWMAStandardDecoder.DecodeExponents(Channel: Integer);
var
  At, Band, i, Last, Index, j: Integer;
  V, P, Q, W: Double;
  LSP: array[0..9] of Double;
begin
  FMaxExp[Channel] := 0;
  if FExpVLC then
  begin
    At := 0;
    Band := 0;
    Last := 36;
    if FVersion = 1 then
    begin
      Last := FBits.ReadBits(5) + 10;
      V := Power(10, Last / 16.0);
      for i := 0 to FExpBands[FFrameBits - FBlockBits][0] - 1 do
      begin
        FExp[Channel, At] := V;
        Inc(At)
      end;
      Band := 1;
      FMaxExp[Channel] := V;
    end;
    while At < FBlockLen do
    begin
      Inc(Last, FBits.ReadVLC(FExpTable) - 60);
      if (Last < -60) or (Last > 95) then
        raise EPlayerFormat.Create('Invalid WMA exponent');
      V := Power(10, Last / 16.0);
      FMaxExp[Channel] := Max(FMaxExp[Channel], V);
      if Band >= Length(FExpBands[FFrameBits - FBlockBits]) then
        raise EPlayerFormat.Create('WMA exponent band overflow');
      for i := 0 to FExpBands[FFrameBits - FBlockBits][Band] - 1 do
      begin
        if At >= FBlockLen then
          raise EPlayerFormat.Create('WMA exponent overflow');
        FExp[Channel, At] := V;
        Inc(At)
      end;
      Inc(Band);
    end;
  end
  else
  begin
    for i := 0 to 9 do
    begin
      Index := 4;
      if (i = 0) or (i >= 8) then
        Index := 3;
      LSP[i] := FF_WMA_LSP_CODEBOOK[i, FBits.ReadBits(Index)];
    end;
    for i := 0 to FBlockLen - 1 do
    begin
      W := 2 * Cos(Pi * i / FFrameLen);
      P := 0.5;
      Q := 0.5;
      for j := 0 to 4 do
      begin
        Q := Q * (W - LSP[j * 2]);
        P := P * (W - LSP[j * 2 + 1])
      end;
      V := P * P * (2 - W) + Q * Q * (2 + W);
      V := Power(Max(V, 1E-100), -0.25);
      FExp[Channel, i] := V;
      FMaxExp[Channel] := Max(FMaxExp[Channel], V);
    end;
  end;
end;

procedure TWMAStandardDecoder.Window(Channel, Offset: Integer; const Full: TFloatSamples);
var
  N, i, BeginAt, B: Integer;
begin
  if FBlockBits <= FPreviousBits then
  begin
    B := FFrameBits - FBlockBits;
    for i := 0 to FBlockLen - 1 do
      FFrameOut[Channel, Offset + i] := FFrameOut[Channel, Offset + i] + Full[i] * FWindows[B][i];
  end
  else
  begin
    N := 1 shl FPreviousBits;
    BeginAt := (FBlockLen - N) div 2;
    B := FFrameBits - FPreviousBits;
    for i := 0 to N - 1 do
      FFrameOut[Channel, Offset + BeginAt + i] :=
        FFrameOut[Channel, Offset + BeginAt + i] + Full[BeginAt + i] * FWindows[B][i];
    for i := 0 to BeginAt - 1 do
      FFrameOut[Channel, Offset + BeginAt + N + i] := Full[BeginAt + N + i];
  end;
  Inc(Offset, FBlockLen);
  if FBlockBits <= FNextBits then
  begin
    B := FFrameBits - FBlockBits;
    for i := 0 to FBlockLen - 1 do
      FFrameOut[Channel, Offset + i] := Full[FBlockLen + i] * FWindows[B][FBlockLen - 1 - i];
  end
  else
  begin
    N := 1 shl FNextBits;
    BeginAt := (FBlockLen - N) div 2;
    B := FFrameBits - FNextBits;
    for i := 0 to BeginAt - 1 do
      FFrameOut[Channel, Offset + i] := Full[FBlockLen + i];
    for i := 0 to N - 1 do
      FFrameOut[Channel, Offset + BeginAt + i] := Full[FBlockLen + BeginAt + i] * FWindows[B][N - 1 - i];
    for i := 0 to BeginAt - 1 do
      FFrameOut[Channel, Offset + BeginAt + N + i] := 0;
  end;
end;

procedure TWMAStandardDecoder.DecodeBlock;
var
  N, V, A, Ch, BSize, Gain, EscapeBits, i, j, K, At, Code, Run, Level, Table, ExpOff, QuantOff, LastBand, ESize: Integer;
  Counts: array[0..1] of Integer;
  HighCoded: array[0..1, 0..15] of Boolean;
  HighValue: array[0..1, 0..15] of Integer;
  ExpPower: array[0..15] of Double;
  Norm, Mult, Mult1, E2, Value, Left, Right: Double;
  Full, Coefs: TFloatSamples;

  function NextNoise: Double;
  begin
    Result := FNoiseTable[FNoiseIndex];
    FNoiseIndex := (FNoiseIndex + 1) and 8191
  end;

  function ExpIndex(Index: Integer): Integer;
  begin
    Result := Index shl BSize shr ESize;
    if (Result < 0) or (Result >= FFrameLen) then
      raise EPlayerFormat.Create('Invalid WMA exponent index')
  end;

begin
  if FVariable then
  begin
    N := Log2Floor(FBlockCount - 1) + 1;
    if FResetLengths then
    begin
      FResetLengths := False;
      V := FBits.ReadBits(N);
      if V >= FBlockCount then
        raise EPlayerFormat.Create('Invalid WMA previous block');
      FPreviousBits := FFrameBits - V;
      V := FBits.ReadBits(N);
      if V >= FBlockCount then
        raise EPlayerFormat.Create('Invalid WMA block');
      FBlockBits := FFrameBits - V;
    end
    else
    begin
      FPreviousBits := FBlockBits;
      FBlockBits := FNextBits
    end;
    V := FBits.ReadBits(N);
    if V >= FBlockCount then
      raise EPlayerFormat.Create('Invalid WMA next block');
    FNextBits := FFrameBits - V;
  end
  else
  begin
    FPreviousBits := FFrameBits;
    FBlockBits := FFrameBits;
    FNextBits := FFrameBits
  end;
  BSize := FFrameBits - FBlockBits;
  FBlockLen := 1 shl FBlockBits;
  if (BSize < 0) or (BSize >= FBlockCount) or (FBlockPos + FBlockLen > FFrameLen) then
    raise EPlayerFormat.Create('Invalid WMA block length');
  FMS := False;
  if FChannels = 2 then
    FMS := FBits.ReadBit;
  V := 0;
  for Ch := 0 to FChannels - 1 do
  begin
    FCoded[Ch] := FBits.ReadBit;
    V := V or Ord(FCoded[Ch])
  end;
  if V <> 0 then
  begin
    Gain := 1;
    repeat
      A := FBits.ReadBits(7);
      Inc(Gain, A);
      if Gain > 10000 then
        raise EPlayerFormat.Create('Invalid WMA gain')
    until A <> 127;
    if Gain < 15 then
      EscapeBits := 13
    else if Gain < 32 then
      EscapeBits := 12
    else if Gain < 40 then
      EscapeBits := 11
    else if Gain < 45 then
      EscapeBits := 10
    else
      EscapeBits := 9;
    for Ch := 0 to FChannels - 1 do
      Counts[Ch] := FCoefEnd[BSize] - FCoefStart;
    FillChar(HighCoded, SizeOf(HighCoded), 0);
    FillChar(HighValue, SizeOf(HighValue), 0);
    if FNoise then
    begin
      for Ch := 0 to FChannels - 1 do
        if FCoded[Ch] then
          for i := 0 to High(FHighBands[BSize]) do
          begin
            HighCoded[Ch, i] := FBits.ReadBit;
            if HighCoded[Ch, i] then
              Dec(Counts[Ch], FHighBands[BSize][i])
          end;
      for Ch := 0 to FChannels - 1 do
        if FCoded[Ch] then
        begin
          V := Low(Integer);
          for i := 0 to High(FHighBands[BSize]) do
            if HighCoded[Ch, i] then
            begin
              if V = Low(Integer) then
                V := Integer(FBits.ReadBits(7)) - 19
              else
                Inc(V, FBits.ReadVLC(FHGain) - 18);
              HighValue[Ch, i] := V;
            end;
        end;
    end;
    if (FBlockBits = FFrameBits) or FBits.ReadBit then
      for Ch := 0 to FChannels - 1 do
        if FCoded[Ch] then
        begin
          DecodeExponents(Ch);
          FExpSize[Ch] := BSize;
          FExpReady[Ch] := True
        end;
    for Ch := 0 to FChannels - 1 do
    begin
      if FCoded[Ch] then
      begin
        if not FExpReady[Ch] then
          raise EPlayerFormat.Create('Missing WMA exponents');
        Table := Ord((Ch = 1) and FMS);
        FillChar(FQuant[Ch], SizeOf(FQuant[Ch]), 0);
        At := 0;
        while At < Counts[Ch] do
        begin
          Code := FBits.ReadVLC(FCoefTables[Table]);
          if Code = 1 then
            Break;
          if Code = 0 then
          begin
            Level := FBits.ReadBits(EscapeBits);
            Run := FBits.ReadBits(FFrameBits)
          end
          else
          begin
            Level := FLevels[Table][Code];
            Run := FRuns[Table][Code]
          end;
          Inc(At, Run);
          if At >= Counts[Ch] then
            raise EPlayerFormat.Create('WMA coefficient RLE overflow');
          if not FBits.ReadBit then
            Level := -Level;
          FQuant[Ch, At] := Level;
          Inc(At);
        end;
      end;
      if (FVersion = 1) and (FChannels = 2) then
        FBits.Align;
    end;
    Norm := 2.0 / FBlockLen;
    if FVersion = 1 then
      Norm := Norm * Sqrt(FBlockLen / 2);
    for Ch := 0 to FChannels - 1 do
      if FCoded[Ch] then
      begin
        ESize := FExpSize[Ch];
        Mult := Power(10, Gain * 0.05) / FMaxExp[Ch] * Norm;
        FillChar(FCoeffs[Ch], SizeOf(FCoeffs[Ch]), 0);
        if not FNoise then
          for i := 0 to Counts[Ch] - 1 do
            FCoeffs[Ch, FCoefStart + i] := FQuant[Ch, i] * FExp[Ch, ExpIndex(i)] * Mult
        else
        begin
          for i := 0 to FCoefStart - 1 do
            FCoeffs[Ch, i] := NextNoise * FExp[Ch, ExpIndex(i)] * Mult;
          ExpOff := ExpIndex(FHighStart[BSize]);
          LastBand := 0;
          for j := 0 to High(FHighBands[BSize]) do
          begin
            N := FHighBands[BSize][j];
            if HighCoded[Ch, j] then
            begin
              E2 := 0;
              for i := 0 to N - 1 do
              begin
                Value := FExp[Ch, ExpOff + ExpIndex(i)];
                E2 := E2 + Value * Value
              end;
              ExpPower[j] := E2 / N;
              LastBand := j;
            end;
            Inc(ExpOff, ExpIndex(N));
          end;
          ExpOff := ExpIndex(FCoefStart);
          QuantOff := 0;
          At := FCoefStart;
          for j := -1 to High(FHighBands[BSize]) do
          begin
            if j < 0 then
              N := FHighStart[BSize] - FCoefStart
            else
              N := FHighBands[BSize][j];
            if (j >= 0) and HighCoded[Ch, j] then
            begin
              Mult1 :=
                Sqrt(ExpPower[j] / Max(ExpPower[LastBand], 1E-100))
                * Power(10, HighValue[Ch, j] * 0.05)
                / (FMaxExp[Ch] * FNoiseMult)
                * Norm;
              for i := 0 to N - 1 do
              begin
                FCoeffs[Ch, At] := NextNoise * FExp[Ch, ExpOff + ExpIndex(i)] * Mult1;
                Inc(At)
              end;
            end
            else
              for i := 0 to N - 1 do
              begin
                FCoeffs[Ch, At] := (FQuant[Ch, QuantOff] + NextNoise) * FExp[Ch, ExpOff + ExpIndex(i)] * Mult;
                Inc(At);
                Inc(QuantOff)
              end;
            Inc(ExpOff, ExpIndex(N));
          end;
          K := ExpOff - ((1 shl BSize) + (1 shl ESize) - 1) div (1 shl ESize);
          Mult1 := Mult * FExp[Ch, K];
          for i := FCoefEnd[BSize] to FBlockLen - 1 do
            FCoeffs[Ch, i] := NextNoise * Mult1;
        end;
      end;
    if FMS and FCoded[1] then
    begin
      if not FCoded[0] then
      begin
        FillChar(FCoeffs[0], SizeOf(FCoeffs[0]), 0);
        FCoded[0] := True
      end;
      for i := 0 to FBlockLen - 1 do
      begin
        Left := FCoeffs[0, i];
        Right := FCoeffs[1, i];
        FCoeffs[0, i] := Left + Right;
        FCoeffs[1, i] := Left - Right
      end;
    end;
  end;
  SetLength(Coefs, FBlockLen);
  SetLength(Full, FBlockLen * 2);
  for Ch := 0 to FChannels - 1 do
  begin
    if FCoded[Ch] then
    begin
      for i := 0 to FBlockLen - 1 do
        Coefs[i] := FCoeffs[Ch, i];
      FTransforms[BSize].Execute(Coefs, 0, Full)
    end
    else if not (FMS and (Ch = 1)) then
      FillChar(Full[0], Length(Full) * SizeOf(Double), 0);
    Window(Ch, FFrameLen div 2 + FBlockPos - FBlockLen div 2, Full);
  end;
  Inc(FBlockPos, FBlockLen);
end;

procedure TWMAStandardDecoder.Emit;
var
  Frame: TAudioFrame;
  i, Ch: Integer;
begin
  Frame := Default(TAudioFrame);
  Frame.SamplePosition := FSamplePosition;
  Frame.PTS := RescaleTime(FSamplePosition, FRate, PLAYER_TIME_BASE);
  Frame.SampleRate := FRate;
  Frame.Channels := FChannels;
  Frame.Frames := FFrameLen;
  SetLength(Frame.Samples, FFrameLen * FChannels);
  for i := 0 to FFrameLen - 1 do
    for Ch := 0 to FChannels - 1 do
      Frame.Samples[i * FChannels + Ch] := Round(EnsureRange(-FFrameOut[Ch, i], -32768.0, 32767.0));
  Inc(FSamplePosition, FFrameLen);
  FOutput.Enqueue(Frame);
end;

procedure TWMAStandardDecoder.DecodeFrame;
var
  Ch: Integer;
begin
  FBlockPos := 0;
  repeat
    DecodeBlock
  until FBlockPos = FFrameLen;
  Emit;
  for Ch := 0 to FChannels - 1 do
    Move(FFrameOut[Ch, FFrameLen], FFrameOut[Ch, 0], FFrameLen * SizeOf(Double));
end;

procedure TWMAStandardDecoder.Send(const Packet: TMediaPacket);
var
  Data, Combined: TBytes;
  Frames, Offset, HeaderBits, i, Whole, Remaining, EndBit: Integer;
  Reader: TBitReader;
begin
  if FFrameLen = 0 then
    raise EPlayerError.Create('Configure WMA first');
  if FOutput.Count <> 0 then
    raise EPlayerError.Create('Drain WMA output first');
  if Length(Packet.Data) < FBlockAlign then
    raise EPlayerFormat.Create('Truncated WMA packet');
  Data := Copy(Packet.Data, 0, FBlockAlign);
  FBits.Init(Data);
  if not FReservoir then
  begin
    DecodeFrame;
    Exit
  end;
  FBits.Skip(4);
  Frames := FBits.ReadBits(4);
  if Length(FTail) = 0 then
    Dec(Frames);
  if Frames < 0 then
    raise EPlayerFormat.Create('Invalid WMA superframe count');
  if Frames = 0 then
  begin
    if Length(FTail) + Length(Data) > 32768 then
      raise EPlayerFormat.Create('WMA reservoir overflow');
    FTail := FTail + Copy(Data, 1, Length(Data) - 1);
    Exit;
  end;
  Offset := FBits.ReadBits(FByteOffsetBits + 3);
  HeaderBits := FBits.Position;
  if Offset > FBits.Remaining then
    raise EPlayerFormat.Create('Invalid WMA reservoir offset');
  if Length(FTail) > 0 then
  begin
    Combined := Copy(FTail);
    Whole := Offset div 8;
    Remaining := Offset and 7;
    SetLength(Combined, Length(FTail) + (Offset + 7) div 8);
    for i := 0 to Whole - 1 do
      Combined[Length(FTail) + i] := FBits.ReadBits(8);
    if Remaining > 0 then
      Combined[High(Combined)] := FBits.ReadBits(Remaining) shl (8 - Remaining);
    Reader := FBits;
    FBits.Init(Combined);
    FBits.Skip(FTailOffset);
    DecodeFrame;
    FBits := Reader;
    Dec(Frames);
  end;
  FBits.Init(Data);
  FBits.Skip(HeaderBits + Offset);
  FResetLengths := True;
  for i := 0 to Frames - 1 do
    DecodeFrame;
  EndBit := FBits.Position;
  FTail := Copy(Data, EndBit div 8, Length(Data) - EndBit div 8);
  FTailOffset := EndBit and 7;
end;

function TWMAStandardDecoder.Receive(out Frame: TAudioFrame): Boolean;
begin
  Result := FOutput.Count > 0;
  if Result then
    Frame := FOutput.Dequeue
  else
    Frame := Default(TAudioFrame)
end;

procedure TWMAStandardDecoder.Flush;
begin
  if not FFlushed then
  begin
    FFlushed := True;
    Emit;
    FTail := nil
  end
end;

end.

