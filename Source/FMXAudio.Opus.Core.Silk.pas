unit FMXAudio.Opus.Core.Silk;

{
  FMXAudio.Opus.Core.Silk.pas - SILK decoder (RFC 6716 section 4.2)

  Port of libopus 1.5.2 silk/ decoder: dec_API.c, decode_frame.c,
  decode_indices.c, decode_parameters.c, decode_pulses.c, shell_coder.c,
  code_signs.c, decode_pitch.c, decode_core.c, NLSF_decode.c, NLSF_unpack.c,
  gain_quant.c, stereo_decode_pred.c, stereo_MS_to_LR.c, PLC.c, CNG.c,
  decoder_set_fs.c, init_decoder.c, resampler.c, resampler_private_up2_HQ.c,
  resampler_private_IIR_FIR.c. Copyright (c) 2006-2011 Skype Limited,
  Xiph.Org Foundation; BSD license. Fixed-point, bit-exact with the reference.

  Output: interleaved int16 at 48 kHz (API sample rate fixed to 48000).

  License of this unit: CC0 1.0 Universal (Public Domain)
  https://creativecommons.org/publicdomain/zero/1.0/
}

{$POINTERMATH ON}
{$Q-}
{$R-}

interface

uses
  System.SysUtils, System.Math, FMXAudio.Opus.Core.EntDec,
  FMXAudio.Opus.Core.SilkTables, FMXAudio.Opus.Core.SilkMath;

const
  SILK_FLAG_DECODE_NORMAL = 0;
  SILK_FLAG_PACKET_LOST = 1;
  SILK_FLAG_DECODE_LBRR = 2;
  SILK_API_FS_HZ = 48000;

type
  TSilkDecControl = record
    NChannelsAPI: Integer;
    NChannelsInternal: Integer;
    InternalSampleRate: Integer;
    PayloadSizeMs: Integer;
    PrevPitchLag: Integer;
  end;

  TSilkNLSFCB = record
    NVectors: Integer;
    Order: Integer;
    QuantStepSizeQ16: Integer;
    InvQuantStepSizeQ6: Integer;
    Cb1NlsfQ8: PByte;
    Cb1WghtQ9: PSmallInt;
    Cb1ICDF: PByte;
    PredQ8: PByte;
    EcSel: PByte;
    EcICDF: PByte;
    DeltaMinQ15: PSmallInt;
  end;

  PSilkNLSFCB = ^TSilkNLSFCB;

  TSilkResamplerState = record
    SIIR: array[0..5] of Integer;
    SFIR16: array[0..35] of SmallInt;
    DelayBuf: array[0..47] of SmallInt;
    ResamplerFunction: Integer; // 0 copy, 1 up2 HQ, 2 IIR_FIR
    BatchSize: Integer;
    InvRatioQ16: Integer;
    FsInKHz: Integer;
    FsOutKHz: Integer;
    InputDelay: Integer;
  end;

  TSideInfoIndices = record
    GainsIndices: array[0..SILK_MAX_NB_SUBFR - 1] of ShortInt;
    LTPIndex: array[0..SILK_MAX_NB_SUBFR - 1] of ShortInt;
    NLSFIndices: array[0..SILK_MAX_LPC_ORDER] of ShortInt;
    LagIndex: SmallInt;
    ContourIndex: ShortInt;
    SignalType: ShortInt;
    QuantOffsetType: ShortInt;
    NLSFInterpCoefQ2: ShortInt;
    PERIndex: ShortInt;
    LtpScaleIndex: ShortInt;
    Seed: ShortInt;
  end;

  TSilkDecoderControl = record
    PitchL: array[0..SILK_MAX_NB_SUBFR - 1] of Integer;
    GainsQ16: array[0..SILK_MAX_NB_SUBFR - 1] of Integer;
    PredCoefQ12: array[0..1, 0..SILK_MAX_LPC_ORDER - 1] of SmallInt;
    LTPCoefQ14: array[0..SILK_LTP_ORDER * SILK_MAX_NB_SUBFR - 1] of SmallInt;
    LtpScaleQ14: Integer;
  end;

  TSilkPLC = record
    PitchLQ8: Integer;
    LTPCoefQ14: array[0..SILK_LTP_ORDER - 1] of SmallInt;
    PrevLPCQ12: array[0..SILK_MAX_LPC_ORDER - 1] of SmallInt;
    LastFrameLost: Integer;
    RandSeed: Integer;
    RandScaleQ14: SmallInt;
    ConcEnergy: Integer;
    ConcEnergyShift: Integer;
    PrevLTPScaleQ14: SmallInt;
    PrevGainQ16: array[0..1] of Integer;
    FsKHz: Integer;
    NbSubfr: Integer;
    SubfrLength: Integer;
  end;

  TSilkCNG = record
    CngExcBufQ14: array[0..SILK_MAX_FRAME_LENGTH - 1] of Integer;
    CngSmthNlsfQ15: array[0..SILK_MAX_LPC_ORDER - 1] of SmallInt;
    CngSynthState: array[0..SILK_MAX_LPC_ORDER - 1] of Integer;
    CngSmthGainQ16: Integer;
    RandSeed: Integer;
    FsKHz: Integer;
  end;

  TSilkChannelState = record
    PrevGainQ16: Integer;
    ExcQ14: array[0..SILK_MAX_FRAME_LENGTH - 1] of Integer;
    SLPCQ14Buf: array[0..SILK_MAX_LPC_ORDER - 1] of Integer;
    OutBuf: array[0..SILK_MAX_FRAME_LENGTH + 2 * SILK_MAX_SUB_FRAME_LENGTH - 1] of SmallInt;
    LagPrev: Integer;
    LastGainIndex: ShortInt;
    FsKHz: Integer;
    FsAPIHz: Integer;
    NbSubfr: Integer;
    FrameLength: Integer;
    SubfrLength: Integer;
    LtpMemLength: Integer;
    LpcOrder: Integer;
    PrevNLSFQ15: array[0..SILK_MAX_LPC_ORDER - 1] of SmallInt;
    FirstFrameAfterReset: Integer;
    PitchLagLowBitsICDF: PByte;
    PitchContourICDF: PByte;
    NFramesDecoded: Integer;
    NFramesPerPacket: Integer;
    EcPrevSignalType: Integer;
    EcPrevLagIndex: SmallInt;
    VadFlags: array[0..SILK_MAX_FRAMES_PER_PACKET - 1] of Integer;
    LbrrFlag: Integer;
    LbrrFlags: array[0..SILK_MAX_FRAMES_PER_PACKET - 1] of Integer;
    ResamplerState: TSilkResamplerState;
    PsNLSFCb: PSilkNLSFCB;
    Indices: TSideInfoIndices;
    SCNG: TSilkCNG;
    LossCnt: Integer;
    PrevSignalType: Integer;
    SPLC: TSilkPLC;
  end;

  PSilkChannelState = ^TSilkChannelState;

  TSilkStereoDecState = record
    PredPrevQ13: array[0..1] of SmallInt;
    SMid: array[0..1] of SmallInt;
    SSide: array[0..1] of SmallInt;
  end;

  TSilkDecoder = class
  private
    FChannel: array[0..1] of TSilkChannelState;
    FStereo: TSilkStereoDecState;
    FnChannelsAPI, FnChannelsInternal: Integer;
    FPrevDecodeOnlyMiddle: Integer;
  public
    constructor Create;
    procedure Reset;
    // silk_Decode: decodes one SILK frame (10/20 ms) into SamplesOut
    // (interleaved int16 at 48 kHz, nChannelsAPI channels).
    function Decode(var Ctl: TSilkDecControl; LostFlag: Integer; NewPacketFlag: Boolean; var Rd: TEcDec; SamplesOut: PSmallInt; out NSamplesOut: Integer): Integer;
  end;

var
  // Debug hook: when assigned, receives channel 0 decoded samples at the
  // internal rate (int16) before resampling.
  SilkDebugStream: TObject = nil;
  SilkDebugWrite: procedure(P: Pointer; Bytes: Integer) = nil;

implementation

var
  NlsfCbNbMb: TSilkNLSFCB;
  NlsfCbWb: TSilkNLSFCB;

// ---------------------------------------------------------------------------
// Resampler (decoder side: 8/12/16 kHz -> 48 kHz)
// ---------------------------------------------------------------------------

const
  RESAMPLER_MAX_BATCH_SIZE_MS = 10;
  RESAMPLER_ORDER_FIR_12 = 8;
  DELAY_MATRIX_DEC: array[0..2, 0..4] of ShortInt = (
    (4, 0, 2, 0, 0),
    (0, 9, 4, 7, 4),
    (0, 3, 12, 7, 7)
  );

function RateID(R: Integer): Integer;
begin
  Result := (((R shr 12) - Ord(R > 16000)) shr Ord(R > 24000)) - 1;
end;

function SilkResamplerInit(var s: TSilkResamplerState; FsHzIn, FsHzOut: Integer): Integer;
var
  Up2x: Integer;
begin
  FillChar(s, SizeOf(s), 0);
  if (FsHzIn <> 8000) and (FsHzIn <> 12000) and (FsHzIn <> 16000) then
    Exit(-1);
  if (FsHzOut <> 8000) and (FsHzOut <> 12000) and (FsHzOut <> 16000) and (FsHzOut <> 24000) and (FsHzOut <> 48000) then
    Exit(-1);
  s.InputDelay := DELAY_MATRIX_DEC[RateID(FsHzIn)][RateID(FsHzOut)];
  s.FsInKHz := FsHzIn div 1000;
  s.FsOutKHz := FsHzOut div 1000;
  s.BatchSize := s.FsInKHz * RESAMPLER_MAX_BATCH_SIZE_MS;
  Up2x := 0;
  if FsHzOut > FsHzIn then
  begin
    if FsHzOut = FsHzIn * 2 then
      s.ResamplerFunction := 1
    else
    begin
      s.ResamplerFunction := 2;
      Up2x := 1;
    end;
  end
  else if FsHzOut < FsHzIn then
    Exit(-1) // downsampling is not needed by the decoder (API rate 48 kHz)
  else
    s.ResamplerFunction := 0;
  s.InvRatioQ16 := ((FsHzIn shl (14 + Up2x)) div FsHzOut) shl 2;
  while SilkSMULWW(s.InvRatioQ16, FsHzOut) < (FsHzIn shl Up2x) do
    Inc(s.InvRatioQ16);
  Result := 0;
end;

procedure ResamplerUp2HQ(S: PInteger; OutP: PSmallInt; InP: PSmallInt; Len: Integer);
var
  k: Integer;
  In32, Out321, Out322, Y, X: Integer;
begin
  for k := 0 to Len - 1 do
  begin
    In32 := Integer(InP[k]) shl 10;
    Y := In32 - S[0];
    X := SilkSMULWB(Y, SILK_RESAMPLER_UP2_HQ_0[0]);
    Out321 := S[0] + X;
    S[0] := In32 + X;
    Y := Out321 - S[1];
    X := SilkSMULWB(Y, SILK_RESAMPLER_UP2_HQ_0[1]);
    Out322 := S[1] + X;
    S[1] := Out321 + X;
    Y := Out322 - S[2];
    X := SilkSMLAWB(Y, Y, SILK_RESAMPLER_UP2_HQ_0[2]);
    Out321 := S[2] + X;
    S[2] := Out322 + X;
    OutP[2 * k] := SmallInt(SilkSat16(SilkRShiftRound(Out321, 10)));
    Y := In32 - S[3];
    X := SilkSMULWB(Y, SILK_RESAMPLER_UP2_HQ_1[0]);
    Out321 := S[3] + X;
    S[3] := In32 + X;
    Y := Out321 - S[4];
    X := SilkSMULWB(Y, SILK_RESAMPLER_UP2_HQ_1[1]);
    Out322 := S[4] + X;
    S[4] := Out321 + X;
    Y := Out322 - S[5];
    X := SilkSMLAWB(Y, Y, SILK_RESAMPLER_UP2_HQ_1[2]);
    Out321 := S[5] + X;
    S[5] := Out322 + X;
    OutP[2 * k + 1] := SmallInt(SilkSat16(SilkRShiftRound(Out321, 10)));
  end;
end;

function IIRFIRInterpol(OutP: PSmallInt; Buf: PSmallInt; MaxIndexQ16, IndexIncrementQ16: Integer): PSmallInt;
var
  IndexQ16, ResQ15, TableIndex: Integer;
  BufPtr: PSmallInt;
  T1, T2: PSmallInt;
begin
  IndexQ16 := 0;
  while IndexQ16 < MaxIndexQ16 do
  begin
    TableIndex := SilkSMULWB(IndexQ16 and $FFFF, 12);
    BufPtr := Buf + (IndexQ16 shr 16);
    T1 := @SILK_RESAMPLER_FRAC_FIR_12[TableIndex * 4];
    T2 := @SILK_RESAMPLER_FRAC_FIR_12[(11 - TableIndex) * 4];
    ResQ15 := SilkSMULBB(BufPtr[0], T1[0]);
    ResQ15 := SilkSMLABB(ResQ15, BufPtr[1], T1[1]);
    ResQ15 := SilkSMLABB(ResQ15, BufPtr[2], T1[2]);
    ResQ15 := SilkSMLABB(ResQ15, BufPtr[3], T1[3]);
    ResQ15 := SilkSMLABB(ResQ15, BufPtr[4], T2[3]);
    ResQ15 := SilkSMLABB(ResQ15, BufPtr[5], T2[2]);
    ResQ15 := SilkSMLABB(ResQ15, BufPtr[6], T2[1]);
    ResQ15 := SilkSMLABB(ResQ15, BufPtr[7], T2[0]);
    OutP^ := SmallInt(SilkSat16(SilkRShiftRound(ResQ15, 15)));
    Inc(OutP);
    Inc(IndexQ16, IndexIncrementQ16);
  end;
  Result := OutP;
end;

procedure ResamplerIIRFIR(var S: TSilkResamplerState; OutP: PSmallInt; InP: PSmallInt; InLen: Integer);
var
  Buf: array[0..2 * 160 + RESAMPLER_ORDER_FIR_12 - 1] of SmallInt;
  NSamplesIn, MaxIndexQ16, IndexIncrementQ16: Integer;
begin
  Move(S.SFIR16[0], Buf[0], RESAMPLER_ORDER_FIR_12 * SizeOf(SmallInt));
  IndexIncrementQ16 := S.InvRatioQ16;
  while True do
  begin
    NSamplesIn := Min(InLen, S.BatchSize);
    ResamplerUp2HQ(@S.SIIR[0], @Buf[RESAMPLER_ORDER_FIR_12], InP, NSamplesIn);
    MaxIndexQ16 := NSamplesIn shl (16 + 1);
    OutP := IIRFIRInterpol(OutP, @Buf[0], MaxIndexQ16, IndexIncrementQ16);
    Inc(InP, NSamplesIn);
    Dec(InLen, NSamplesIn);
    if InLen > 0 then
      Move(Buf[NSamplesIn shl 1], Buf[0], RESAMPLER_ORDER_FIR_12 * SizeOf(SmallInt))
    else
      Break;
  end;
  Move(Buf[NSamplesIn shl 1], S.SFIR16[0], RESAMPLER_ORDER_FIR_12 * SizeOf(SmallInt));
end;

function SilkResampler(var S: TSilkResamplerState; OutP: PSmallInt; InP: PSmallInt; InLen: Integer): Integer;
var
  NSamples: Integer;
begin
  NSamples := S.FsInKHz - S.InputDelay;
  Move(InP^, S.DelayBuf[S.InputDelay], NSamples * SizeOf(SmallInt));
  case S.ResamplerFunction of
    1:
      begin
        ResamplerUp2HQ(@S.SIIR[0], OutP, @S.DelayBuf[0], S.FsInKHz);
        ResamplerUp2HQ(@S.SIIR[0], OutP + S.FsOutKHz, InP + NSamples, InLen - S.FsInKHz);
      end;
    2:
      begin
        ResamplerIIRFIR(S, OutP, @S.DelayBuf[0], S.FsInKHz);
        ResamplerIIRFIR(S, OutP + S.FsOutKHz, InP + NSamples, InLen - S.FsInKHz);
      end;
  else
    Move(S.DelayBuf[0], OutP^, S.FsInKHz * SizeOf(SmallInt));
    Move((InP + NSamples)^, (OutP + S.FsOutKHz)^, (InLen - S.FsInKHz) * SizeOf(SmallInt));
  end;
  Move((InP + (InLen - S.InputDelay))^, S.DelayBuf[0], S.InputDelay * SizeOf(SmallInt));
  Result := 0;
end;

// ---------------------------------------------------------------------------
// CNG / PLC reset, decoder reset, set_fs
// ---------------------------------------------------------------------------

procedure SilkCNGReset(var P: TSilkChannelState);
var
  i, NLSFStepQ15, NLSFAccQ15: Integer;
begin
  NLSFStepQ15 := SILK_INT16_MAX div (P.LpcOrder + 1);
  NLSFAccQ15 := 0;
  for i := 0 to P.LpcOrder - 1 do
  begin
    NLSFAccQ15 := NLSFAccQ15 + NLSFStepQ15;
    P.SCNG.CngSmthNlsfQ15[i] := SmallInt(NLSFAccQ15);
  end;
  P.SCNG.CngSmthGainQ16 := 0;
  P.SCNG.RandSeed := 3176576;
end;

procedure SilkPLCReset(var P: TSilkChannelState);
begin
  P.SPLC.PitchLQ8 := P.FrameLength shl (8 - 1);
  P.SPLC.PrevGainQ16[0] := 1 shl 16;
  P.SPLC.PrevGainQ16[1] := 1 shl 16;
  P.SPLC.SubfrLength := 20;
  P.SPLC.NbSubfr := 2;
end;

procedure SilkResetDecoder(var P: TSilkChannelState);
begin
  // Everything from prev_gain_Q16 onwards is cleared (the whole record here)
  FillChar(P, SizeOf(P), 0);
  P.FirstFrameAfterReset := 1;
  P.PrevGainQ16 := 65536;
  SilkCNGReset(P);
  SilkPLCReset(P);
end;

function SilkDecoderSetFs(var P: TSilkChannelState; FsKHz, FsAPIHz: Integer): Integer;
var
  FrameLength: Integer;
begin
  Result := 0;
  P.SubfrLength := SILK_SUB_FRAME_LENGTH_MS * FsKHz;
  FrameLength := P.NbSubfr * P.SubfrLength;
  if (P.FsKHz <> FsKHz) or (P.FsAPIHz <> FsAPIHz) then
  begin
    Result := Result + SilkResamplerInit(P.ResamplerState, FsKHz * 1000, FsAPIHz);
    P.FsAPIHz := FsAPIHz;
  end;
  if (P.FsKHz <> FsKHz) or (FrameLength <> P.FrameLength) then
  begin
    if FsKHz = 8 then
    begin
      if P.NbSubfr = SILK_MAX_NB_SUBFR then
        P.PitchContourICDF := @SILK_PITCH_CONTOUR_NB_ICDF[0]
      else
        P.PitchContourICDF := @SILK_PITCH_CONTOUR_10_MS_NB_ICDF[0];
    end
    else
    begin
      if P.NbSubfr = SILK_MAX_NB_SUBFR then
        P.PitchContourICDF := @SILK_PITCH_CONTOUR_ICDF[0]
      else
        P.PitchContourICDF := @SILK_PITCH_CONTOUR_10_MS_ICDF[0];
    end;
    if P.FsKHz <> FsKHz then
    begin
      P.LtpMemLength := SILK_LTP_MEM_LENGTH_MS * FsKHz;
      if (FsKHz = 8) or (FsKHz = 12) then
      begin
        P.LpcOrder := SILK_MIN_LPC_ORDER;
        P.PsNLSFCb := @NlsfCbNbMb;
      end
      else
      begin
        P.LpcOrder := SILK_MAX_LPC_ORDER;
        P.PsNLSFCb := @NlsfCbWb;
      end;
      if FsKHz = 16 then
        P.PitchLagLowBitsICDF := @SILK_UNIFORM8_ICDF[0]
      else if FsKHz = 12 then
        P.PitchLagLowBitsICDF := @SILK_UNIFORM6_ICDF[0]
      else
        P.PitchLagLowBitsICDF := @SILK_UNIFORM4_ICDF[0];
      P.FirstFrameAfterReset := 1;
      P.LagPrev := 100;
      P.LastGainIndex := 10;
      P.PrevSignalType := SILK_TYPE_NO_VOICE_ACTIVITY;
      FillChar(P.OutBuf, SizeOf(P.OutBuf), 0);
      FillChar(P.SLPCQ14Buf, SizeOf(P.SLPCQ14Buf), 0);
    end;
    P.FsKHz := FsKHz;
    P.FrameLength := FrameLength;
  end;
end;

// ---------------------------------------------------------------------------
// decode_indices / decode_pulses / decode_parameters
// ---------------------------------------------------------------------------

procedure SilkNLSFUnpack(EcIx: PSmallInt; PredQ8: PByte; const CB: TSilkNLSFCB; CB1Index: Integer);
var
  i: Integer;
  Entry: Byte;
  EcSelPtr: PByte;
begin
  EcSelPtr := CB.EcSel + (CB1Index * CB.Order div 2);
  i := 0;
  while i < CB.Order do
  begin
    Entry := EcSelPtr^;
    Inc(EcSelPtr);
    EcIx[i] := SmallInt(((Entry shr 1) and 7) * (2 * SILK_NLSF_QUANT_MAX_AMPLITUDE + 1));
    PredQ8[i] := CB.PredQ8[i + (Entry and 1) * (CB.Order - 1)];
    EcIx[i + 1] := SmallInt(((Entry shr 5) and 7) * (2 * SILK_NLSF_QUANT_MAX_AMPLITUDE + 1));
    PredQ8[i + 1] := CB.PredQ8[i + ((Entry shr 4) and 1) * (CB.Order - 1) + 1];
    Inc(i, 2);
  end;
end;

procedure SilkDecodeIndices(var P: TSilkChannelState; var Rd: TEcDec; FrameIndex: Integer; DecodeLBRR: Boolean; CondCoding: Integer);
var
  i, k, Ix: Integer;
  DecodeAbsoluteLagIndex, DeltaLagIndex: Integer;
  EcIx: array[0..SILK_MAX_LPC_ORDER - 1] of SmallInt;
  PredQ8: array[0..SILK_MAX_LPC_ORDER - 1] of Byte;
begin
  if DecodeLBRR or (P.VadFlags[FrameIndex] <> 0) then
    Ix := EcDecIcdf(Rd, @SILK_TYPE_OFFSET_VAD_ICDF[0], 8) + 2
  else
    Ix := EcDecIcdf(Rd, @SILK_TYPE_OFFSET_NO_VAD_ICDF[0], 8);
  P.Indices.SignalType := ShortInt(Ix shr 1);
  P.Indices.QuantOffsetType := ShortInt(Ix and 1);

  if CondCoding = SILK_CODE_CONDITIONALLY then
    P.Indices.GainsIndices[0] := ShortInt(EcDecIcdf(Rd, @SILK_DELTA_GAIN_ICDF[0], 8))
  else
  begin
    P.Indices.GainsIndices[0] := ShortInt(EcDecIcdf(Rd, @SILK_GAIN_ICDF[P.Indices.SignalType * 8], 8) shl 3);
    P.Indices.GainsIndices[0] := P.Indices.GainsIndices[0] + ShortInt(EcDecIcdf(Rd, @SILK_UNIFORM8_ICDF[0], 8));
  end;
  for i := 1 to P.NbSubfr - 1 do
    P.Indices.GainsIndices[i] := ShortInt(EcDecIcdf(Rd, @SILK_DELTA_GAIN_ICDF[0], 8));

  P.Indices.NLSFIndices[0] :=
    ShortInt(EcDecIcdf(Rd, P.PsNLSFCb^.Cb1ICDF + ((P.Indices.SignalType shr 1) * P.PsNLSFCb^.NVectors), 8));
  SilkNLSFUnpack(@EcIx[0], @PredQ8[0], P.PsNLSFCb^, P.Indices.NLSFIndices[0]);
  for i := 0 to P.PsNLSFCb^.Order - 1 do
  begin
    Ix := EcDecIcdf(Rd, P.PsNLSFCb^.EcICDF + EcIx[i], 8);
    if Ix = 0 then
      Ix := Ix - EcDecIcdf(Rd, @SILK_NLSF_EXT_ICDF[0], 8)
    else if Ix = 2 * SILK_NLSF_QUANT_MAX_AMPLITUDE then
      Ix := Ix + EcDecIcdf(Rd, @SILK_NLSF_EXT_ICDF[0], 8);
    P.Indices.NLSFIndices[i + 1] := ShortInt(Ix - SILK_NLSF_QUANT_MAX_AMPLITUDE);
  end;

  if P.NbSubfr = SILK_MAX_NB_SUBFR then
    P.Indices.NLSFInterpCoefQ2 := ShortInt(EcDecIcdf(Rd, @SILK_NLSF_INTERPOLATION_FACTOR_ICDF[0], 8))
  else
    P.Indices.NLSFInterpCoefQ2 := 4;

  if P.Indices.SignalType = SILK_TYPE_VOICED then
  begin
    DecodeAbsoluteLagIndex := 1;
    if (CondCoding = SILK_CODE_CONDITIONALLY) and (P.EcPrevSignalType = SILK_TYPE_VOICED) then
    begin
      DeltaLagIndex := EcDecIcdf(Rd, @SILK_PITCH_DELTA_ICDF[0], 8);
      if DeltaLagIndex > 0 then
      begin
        DeltaLagIndex := DeltaLagIndex - 9;
        P.Indices.LagIndex := SmallInt(P.EcPrevLagIndex + DeltaLagIndex);
        DecodeAbsoluteLagIndex := 0;
      end;
    end;
    if DecodeAbsoluteLagIndex <> 0 then
    begin
      P.Indices.LagIndex := SmallInt(EcDecIcdf(Rd, @SILK_PITCH_LAG_ICDF[0], 8) * (P.FsKHz shr 1));
      P.Indices.LagIndex := P.Indices.LagIndex + SmallInt(EcDecIcdf(Rd, P.PitchLagLowBitsICDF, 8));
    end;
    P.EcPrevLagIndex := P.Indices.LagIndex;
    P.Indices.ContourIndex := ShortInt(EcDecIcdf(Rd, P.PitchContourICDF, 8));
    P.Indices.PERIndex := ShortInt(EcDecIcdf(Rd, @SILK_LTP_PER_INDEX_ICDF[0], 8));
    for k := 0 to P.NbSubfr - 1 do
    begin
      case P.Indices.PERIndex of
        0:
          P.Indices.LTPIndex[k] := ShortInt(EcDecIcdf(Rd, @SILK_LTP_GAIN_ICDF_0[0], 8));
        1:
          P.Indices.LTPIndex[k] := ShortInt(EcDecIcdf(Rd, @SILK_LTP_GAIN_ICDF_1[0], 8));
      else
        P.Indices.LTPIndex[k] := ShortInt(EcDecIcdf(Rd, @SILK_LTP_GAIN_ICDF_2[0], 8));
      end;
    end;
    if CondCoding = SILK_CODE_INDEPENDENTLY then
      P.Indices.LtpScaleIndex := ShortInt(EcDecIcdf(Rd, @SILK_LTPSCALE_ICDF[0], 8))
    else
      P.Indices.LtpScaleIndex := 0;
  end;
  P.EcPrevSignalType := P.Indices.SignalType;
  P.Indices.Seed := ShortInt(EcDecIcdf(Rd, @SILK_UNIFORM4_ICDF[0], 8));
end;

procedure DecodeSplit(out PChild1, PChild2: SmallInt; var Rd: TEcDec; P: Integer; ShellTable: PByte);
begin
  if P > 0 then
  begin
    PChild1 := SmallInt(EcDecIcdf(Rd, ShellTable + SILK_SHELL_CODE_TABLE_OFFSETS[P], 8));
    PChild2 := SmallInt(P - PChild1);
  end
  else
  begin
    PChild1 := 0;
    PChild2 := 0;
  end;
end;

procedure SilkShellDecoder(Pulses0: PSmallInt; var Rd: TEcDec; Pulses4: Integer);
var
  Pulses3: array[0..1] of SmallInt;
  Pulses2: array[0..3] of SmallInt;
  Pulses1: array[0..7] of SmallInt;
  T0, T1, T2, T3: PByte;
begin
  T0 := @SILK_SHELL_CODE_TABLE0[0];
  T1 := @SILK_SHELL_CODE_TABLE1[0];
  T2 := @SILK_SHELL_CODE_TABLE2[0];
  T3 := @SILK_SHELL_CODE_TABLE3[0];
  DecodeSplit(Pulses3[0], Pulses3[1], Rd, Pulses4, T3);
  DecodeSplit(Pulses2[0], Pulses2[1], Rd, Pulses3[0], T2);
  DecodeSplit(Pulses1[0], Pulses1[1], Rd, Pulses2[0], T1);
  DecodeSplit(Pulses0[0], Pulses0[1], Rd, Pulses1[0], T0);
  DecodeSplit(Pulses0[2], Pulses0[3], Rd, Pulses1[1], T0);
  DecodeSplit(Pulses1[2], Pulses1[3], Rd, Pulses2[1], T1);
  DecodeSplit(Pulses0[4], Pulses0[5], Rd, Pulses1[2], T0);
  DecodeSplit(Pulses0[6], Pulses0[7], Rd, Pulses1[3], T0);
  DecodeSplit(Pulses2[2], Pulses2[3], Rd, Pulses3[1], T2);
  DecodeSplit(Pulses1[4], Pulses1[5], Rd, Pulses2[2], T1);
  DecodeSplit(Pulses0[8], Pulses0[9], Rd, Pulses1[4], T0);
  DecodeSplit(Pulses0[10], Pulses0[11], Rd, Pulses1[5], T0);
  DecodeSplit(Pulses1[6], Pulses1[7], Rd, Pulses2[3], T1);
  DecodeSplit(Pulses0[12], Pulses0[13], Rd, Pulses1[6], T0);
  DecodeSplit(Pulses0[14], Pulses0[15], Rd, Pulses1[7], T0);
end;

procedure SilkDecodeSigns(var Rd: TEcDec; Pulses: PSmallInt; Length: Integer; SignalType, QuantOffsetType: Integer; SumPulses: PInteger);
var
  i, j, P: Integer;
  Icdf: array[0..1] of Byte;
  QPtr: PSmallInt;
  IcdfPtr: PByte;
begin
  Icdf[1] := 0;
  QPtr := Pulses;
  i := 7 * (QuantOffsetType + (SignalType shl 1));
  IcdfPtr := @SILK_SIGN_ICDF[i];
  Length := (Length + SILK_SHELL_CODEC_FRAME_LENGTH div 2) shr SILK_LOG2_SHELL_CODEC_FRAME_LENGTH;
  for i := 0 to Length - 1 do
  begin
    P := SumPulses[i];
    if P > 0 then
    begin
      Icdf[0] := IcdfPtr[Min(P and $1F, 6)];
      for j := 0 to SILK_SHELL_CODEC_FRAME_LENGTH - 1 do
        if QPtr[j] > 0 then
          QPtr[j] := SmallInt(QPtr[j] * ((EcDecIcdf(Rd, @Icdf[0], 8) shl 1) - 1));
    end;
    Inc(QPtr, SILK_SHELL_CODEC_FRAME_LENGTH);
  end;
end;

procedure SilkDecodePulses(var Rd: TEcDec; Pulses: PSmallInt; SignalType, QuantOffsetType, FrameLength: Integer);
var
  i, j, k, Iter, AbsQ, NLS, RateLevelIndex: Integer;
  SumPulses, NLShifts: array[0..SILK_MAX_NB_SHELL_BLOCKS - 1] of Integer;
  PulsesPtr: PSmallInt;
  CdfPtr: PByte;
begin
  RateLevelIndex := EcDecIcdf(Rd, @SILK_RATE_LEVELS_ICDF[(SignalType shr 1) * 9], 8);
  Iter := FrameLength shr SILK_LOG2_SHELL_CODEC_FRAME_LENGTH;
  if Iter * SILK_SHELL_CODEC_FRAME_LENGTH < FrameLength then
    Inc(Iter);
  CdfPtr := @SILK_PULSES_PER_BLOCK_ICDF[RateLevelIndex * 18];
  for i := 0 to Iter - 1 do
  begin
    NLShifts[i] := 0;
    SumPulses[i] := EcDecIcdf(Rd, CdfPtr, 8);
    while SumPulses[i] = SILK_MAX_PULSES + 1 do
    begin
      Inc(NLShifts[i]);
      SumPulses[i] :=
        EcDecIcdf(Rd, @SILK_PULSES_PER_BLOCK_ICDF[(SILK_N_RATE_LEVELS - 1) * 18 + Ord(NLShifts[i] = 10)], 8);
    end;
  end;
  for i := 0 to Iter - 1 do
  begin
    if SumPulses[i] > 0 then
      SilkShellDecoder(Pulses + i * SILK_SHELL_CODEC_FRAME_LENGTH, Rd, SumPulses[i])
    else
      FillChar((Pulses + i * SILK_SHELL_CODEC_FRAME_LENGTH)^, SILK_SHELL_CODEC_FRAME_LENGTH * SizeOf(SmallInt), 0);
  end;
  for i := 0 to Iter - 1 do
  begin
    if NLShifts[i] > 0 then
    begin
      NLS := NLShifts[i];
      PulsesPtr := Pulses + i * SILK_SHELL_CODEC_FRAME_LENGTH;
      for k := 0 to SILK_SHELL_CODEC_FRAME_LENGTH - 1 do
      begin
        AbsQ := PulsesPtr[k];
        for j := 0 to NLS - 1 do
        begin
          AbsQ := AbsQ shl 1;
          AbsQ := AbsQ + EcDecIcdf(Rd, @SILK_LSB_ICDF[0], 8);
        end;
        PulsesPtr[k] := SmallInt(AbsQ);
      end;
      SumPulses[i] := SumPulses[i] or (NLS shl 5);
    end;
  end;
  SilkDecodeSigns(Rd, Pulses, FrameLength, SignalType, QuantOffsetType, @SumPulses[0]);
end;

procedure SilkGainsDequant(GainQ16: PInteger; Ind: PShortInt; var PrevInd: ShortInt; Conditional: Boolean; NbSubfr: Integer);
const
  OFFSET = ( ( SILK_MIN_QGAIN_DB * 128) div 6 + 16 * 128);
  INV_SCALE_Q16 = ( ( 65536 * (((SILK_MAX_QGAIN_DB - SILK_MIN_QGAIN_DB) * 128) div 6)) div (SILK_N_LEVELS_QGAIN - 1));
var
  k, IndTmp, DoubleStepSizeThreshold: Integer;
  Pi: Integer;
begin
  Pi := PrevInd;
  for k := 0 to NbSubfr - 1 do
  begin
    if (k = 0) and (not Conditional) then
      Pi := Max(Ind[k], Pi - 16)
    else
    begin
      IndTmp := Ind[k] + SILK_MIN_DELTA_GAIN_QUANT;
      DoubleStepSizeThreshold := 2 * SILK_MAX_DELTA_GAIN_QUANT - SILK_N_LEVELS_QGAIN + Pi;
      if IndTmp > DoubleStepSizeThreshold then
        Pi := Pi + ((IndTmp shl 1) - DoubleStepSizeThreshold)
      else
        Pi := Pi + IndTmp;
    end;
    Pi := SilkLimit(Pi, 0, SILK_N_LEVELS_QGAIN - 1);
    GainQ16[k] := SilkLog2Lin(Min(SilkSMULWB(INV_SCALE_Q16, Pi) + OFFSET, 3967));
  end;
  PrevInd := ShortInt(Pi);
end;

procedure SilkNLSFResidualDequant(XQ10: PSmallInt; Indices: PShortInt; PredCoefQ8: PByte; QuantStepSizeQ16: Integer; Order: Integer);
var
  i, OutQ10, PredQ10: Integer;
begin
  OutQ10 := 0;
  for i := Order - 1 downto 0 do
  begin
    PredQ10 := Sar32(SilkSMULBB(OutQ10, SmallInt(PredCoefQ8[i])), 8);
    OutQ10 := Integer(Indices[i]) shl 10;
    if OutQ10 > 0 then
      OutQ10 := OutQ10 - 102 // SILK_FIX_CONST(NLSF_QUANT_LEVEL_ADJ=0.1, 10)
    else if OutQ10 < 0 then
      OutQ10 := OutQ10 + 102;
    OutQ10 := SilkSMLAWB(PredQ10, OutQ10, QuantStepSizeQ16);
    XQ10[i] := SmallInt(OutQ10);
  end;
end;

procedure SilkNLSFDecode(PNLSFQ15: PSmallInt; NLSFIndices: PShortInt; const CB: TSilkNLSFCB);
var
  i: Integer;
  PredQ8: array[0..SILK_MAX_LPC_ORDER - 1] of Byte;
  EcIx: array[0..SILK_MAX_LPC_ORDER - 1] of SmallInt;
  ResQ10: array[0..SILK_MAX_LPC_ORDER - 1] of SmallInt;
  NLSFQ15Tmp: Integer;
  PCBElement: PByte;
  PCBWghtQ9: PSmallInt;
begin
  SilkNLSFUnpack(@EcIx[0], @PredQ8[0], CB, NLSFIndices[0]);
  SilkNLSFResidualDequant(@ResQ10[0], NLSFIndices + 1, @PredQ8[0], CB.QuantStepSizeQ16, CB.Order);
  PCBElement := CB.Cb1NlsfQ8 + (NLSFIndices[0] * CB.Order);
  PCBWghtQ9 := CB.Cb1WghtQ9 + (NLSFIndices[0] * CB.Order);
  for i := 0 to CB.Order - 1 do
  begin
    NLSFQ15Tmp := ((Integer(ResQ10[i]) shl 14) div PCBWghtQ9[i]) + (Integer(PCBElement[i]) shl 7);
    PNLSFQ15[i] := SmallInt(SilkLimit(NLSFQ15Tmp, 0, 32767));
  end;
  SilkNLSFStabilize(PNLSFQ15, CB.DeltaMinQ15, CB.Order);
end;

procedure SilkDecodePitch(LagIndex: SmallInt; ContourIndex: ShortInt; PitchLags: PInteger; FsKHz, NbSubfr: Integer);
var
  Lag, k, MinLag, MaxLag, CbkSize: Integer;
  LagCB: PShortInt;
begin
  if FsKHz = 8 then
  begin
    if NbSubfr = SILK_PE_MAX_NB_SUBFR then
    begin
      LagCB := @SILK_CB_LAGS_STAGE2[0];
      CbkSize := SILK_PE_NB_CBKS_STAGE2_EXT;
    end
    else
    begin
      LagCB := @SILK_CB_LAGS_STAGE2_10_MS[0];
      CbkSize := SILK_PE_NB_CBKS_STAGE2_10_MS;
    end;
  end
  else
  begin
    if NbSubfr = SILK_PE_MAX_NB_SUBFR then
    begin
      LagCB := @SILK_CB_LAGS_STAGE3[0];
      CbkSize := SILK_PE_NB_CBKS_STAGE3_MAX;
    end
    else
    begin
      LagCB := @SILK_CB_LAGS_STAGE3_10_MS[0];
      CbkSize := SILK_PE_NB_CBKS_STAGE3_10_MS;
    end;
  end;
  MinLag := SILK_PE_MIN_LAG_MS * FsKHz;
  MaxLag := SILK_PE_MAX_LAG_MS * FsKHz;
  Lag := MinLag + LagIndex;
  for k := 0 to NbSubfr - 1 do
  begin
    PitchLags[k] := Lag + LagCB[k * CbkSize + ContourIndex];
    PitchLags[k] := SilkLimit(PitchLags[k], MinLag, MaxLag);
  end;
end;

procedure SilkDecodeParameters(var P: TSilkChannelState; var Ctl: TSilkDecoderControl; CondCoding: Integer);
var
  i, k, Ix: Integer;
  PNLSFQ15, PNLSF0Q15: array[0..SILK_MAX_LPC_ORDER - 1] of SmallInt;
  CbkPtrQ7: PShortInt;
begin
  SilkGainsDequant(
    @Ctl.GainsQ16[0],
    @P.Indices.GainsIndices[0],
    P.LastGainIndex,
    CondCoding = SILK_CODE_CONDITIONALLY,
    P.NbSubfr
  );
  SilkNLSFDecode(@PNLSFQ15[0], @P.Indices.NLSFIndices[0], P.PsNLSFCb^);
  SilkNLSF2A(@Ctl.PredCoefQ12[1][0], @PNLSFQ15[0], P.LpcOrder);
  if P.FirstFrameAfterReset = 1 then
    P.Indices.NLSFInterpCoefQ2 := 4;
  if P.Indices.NLSFInterpCoefQ2 < 4 then
  begin
    for i := 0 to P.LpcOrder - 1 do
      PNLSF0Q15[i] :=
        SmallInt(P.PrevNLSFQ15[i] + Sar32(Integer(P.Indices.NLSFInterpCoefQ2) * (PNLSFQ15[i] - P.PrevNLSFQ15[i]), 2));
    SilkNLSF2A(@Ctl.PredCoefQ12[0][0], @PNLSF0Q15[0], P.LpcOrder);
  end
  else
    Move(Ctl.PredCoefQ12[1][0], Ctl.PredCoefQ12[0][0], P.LpcOrder * SizeOf(SmallInt));
  Move(PNLSFQ15[0], P.PrevNLSFQ15[0], P.LpcOrder * SizeOf(SmallInt));
  if P.LossCnt <> 0 then
  begin
    SilkBwExpander(@Ctl.PredCoefQ12[0][0], P.LpcOrder, SILK_BWE_AFTER_LOSS_Q16);
    SilkBwExpander(@Ctl.PredCoefQ12[1][0], P.LpcOrder, SILK_BWE_AFTER_LOSS_Q16);
  end;
  if P.Indices.SignalType = SILK_TYPE_VOICED then
  begin
    SilkDecodePitch(P.Indices.LagIndex, P.Indices.ContourIndex, @Ctl.PitchL[0], P.FsKHz, P.NbSubfr);
    case P.Indices.PERIndex of
      0:
        CbkPtrQ7 := @SILK_LTP_GAIN_VQ_0[0];
      1:
        CbkPtrQ7 := @SILK_LTP_GAIN_VQ_1[0];
    else
      CbkPtrQ7 := @SILK_LTP_GAIN_VQ_2[0];
    end;
    for k := 0 to P.NbSubfr - 1 do
    begin
      Ix := P.Indices.LTPIndex[k];
      for i := 0 to SILK_LTP_ORDER - 1 do
        Ctl.LTPCoefQ14[k * SILK_LTP_ORDER + i] := SmallInt(Integer(CbkPtrQ7[Ix * SILK_LTP_ORDER + i]) shl 7);
    end;
    Ix := P.Indices.LtpScaleIndex;
    Ctl.LtpScaleQ14 := SILK_LTPSCALES_TABLE_Q14[Ix];
  end
  else
  begin
    FillChar(Ctl.PitchL, SizeOf(Ctl.PitchL), 0);
    FillChar(Ctl.LTPCoefQ14, SizeOf(Ctl.LTPCoefQ14), 0);
    P.Indices.PERIndex := 0;
    Ctl.LtpScaleQ14 := 0;
  end;
end;

// ---------------------------------------------------------------------------
// decode_core
// ---------------------------------------------------------------------------

procedure SilkDecodeCore(var P: TSilkChannelState; var Ctl: TSilkDecoderControl; Xq: PSmallInt; Pulses: PSmallInt);
var
  i, k, Lag, StartIdx, SLTPBufIdx, NLSFInterpolationFlag, SignalType: Integer;
  AQ12: PSmallInt;
  BQ14: PSmallInt;
  Pxq: PSmallInt;
  AQ12Tmp: array[0..SILK_MAX_LPC_ORDER - 1] of SmallInt;
  SLTP: array[0..SILK_LTP_MEM_LENGTH_MS * SILK_MAX_FS_KHZ - 1] of SmallInt;
  SLTPQ15: array[0..(SILK_LTP_MEM_LENGTH_MS * SILK_MAX_FS_KHZ) + SILK_MAX_FRAME_LENGTH - 1] of Integer;
  ResQ14: array[0..SILK_MAX_SUB_FRAME_LENGTH - 1] of Integer;
  SLPCQ14: array[0..SILK_MAX_SUB_FRAME_LENGTH + SILK_MAX_LPC_ORDER - 1] of Integer;
  LTPPredQ13, LPCPredQ10, GainQ10, InvGainQ31, GainAdjQ16, RandSeed, OffsetQ10: Integer;
  PredLagPtr, PexcQ14, PresQ14: PInteger;
begin
  Lag := 0;
  OffsetQ10 := SILK_QUANTIZATION_OFFSETS_Q10[(P.Indices.SignalType shr 1) * 2 + P.Indices.QuantOffsetType];
  if P.Indices.NLSFInterpCoefQ2 < (1 shl 2) then
    NLSFInterpolationFlag := 1
  else
    NLSFInterpolationFlag := 0;

  RandSeed := P.Indices.Seed;
  for i := 0 to P.FrameLength - 1 do
  begin
    RandSeed := SilkRand(RandSeed);
    P.ExcQ14[i] := Integer(Pulses[i]) shl 14;
    if P.ExcQ14[i] > 0 then
      P.ExcQ14[i] := P.ExcQ14[i] - (SILK_QUANT_LEVEL_ADJUST_Q10 shl 4)
    else if P.ExcQ14[i] < 0 then
      P.ExcQ14[i] := P.ExcQ14[i] + (SILK_QUANT_LEVEL_ADJUST_Q10 shl 4);
    P.ExcQ14[i] := P.ExcQ14[i] + (OffsetQ10 shl 4);
    if RandSeed < 0 then
      P.ExcQ14[i] := -P.ExcQ14[i];
    RandSeed := Integer(Cardinal(RandSeed) + Cardinal(Integer(Pulses[i])));
  end;

  Move(P.SLPCQ14Buf[0], SLPCQ14[0], SILK_MAX_LPC_ORDER * SizeOf(Integer));
  PexcQ14 := @P.ExcQ14[0];
  Pxq := Xq;
  SLTPBufIdx := P.LtpMemLength;
  for k := 0 to P.NbSubfr - 1 do
  begin
    PresQ14 := @ResQ14[0];
    AQ12 := @Ctl.PredCoefQ12[k shr 1][0];
    Move(AQ12^, AQ12Tmp[0], P.LpcOrder * SizeOf(SmallInt));
    BQ14 := @Ctl.LTPCoefQ14[k * SILK_LTP_ORDER];
    SignalType := P.Indices.SignalType;
    GainQ10 := Sar32(Ctl.GainsQ16[k], 6);
    InvGainQ31 := SilkINVERSE32VarQ(Ctl.GainsQ16[k], 47);

    if Ctl.GainsQ16[k] <> P.PrevGainQ16 then
    begin
      GainAdjQ16 := SilkDIV32VarQ(P.PrevGainQ16, Ctl.GainsQ16[k], 16);
      for i := 0 to SILK_MAX_LPC_ORDER - 1 do
        SLPCQ14[i] := SilkSMULWW(GainAdjQ16, SLPCQ14[i]);
    end
    else
      GainAdjQ16 := 1 shl 16;
    P.PrevGainQ16 := Ctl.GainsQ16[k];

    if (P.LossCnt <> 0)
      and (P.PrevSignalType = SILK_TYPE_VOICED)
      and (P.Indices.SignalType <> SILK_TYPE_VOICED)
      and (k < SILK_MAX_NB_SUBFR div 2) then
    begin
      FillChar(BQ14^, SILK_LTP_ORDER * SizeOf(SmallInt), 0);
      BQ14[SILK_LTP_ORDER div 2] := 4096; // 0.25 in Q14
      SignalType := SILK_TYPE_VOICED;
      Ctl.PitchL[k] := P.LagPrev;
    end;

    if SignalType = SILK_TYPE_VOICED then
    begin
      Lag := Ctl.PitchL[k];
      if (k = 0) or ((k = 2) and (NLSFInterpolationFlag <> 0)) then
      begin
        StartIdx := P.LtpMemLength - Lag - P.LpcOrder - SILK_LTP_ORDER div 2;
        if k = 2 then
          Move(Xq^, P.OutBuf[P.LtpMemLength], 2 * P.SubfrLength * SizeOf(SmallInt));
        SilkLPCAnalysisFilter(
          @SLTP[StartIdx],
          @P.OutBuf[StartIdx + k * P.SubfrLength],
          AQ12,
          P.LtpMemLength - StartIdx,
          P.LpcOrder
        );
        if k = 0 then
          InvGainQ31 := SilkSMULWB(InvGainQ31, Ctl.LtpScaleQ14) shl 2;
        for i := 0 to Lag + SILK_LTP_ORDER div 2 - 1 do
          SLTPQ15[SLTPBufIdx - i - 1] := SilkSMULWB(InvGainQ31, SLTP[P.LtpMemLength - i - 1]);
      end
      else
      begin
        if GainAdjQ16 <> (1 shl 16) then
          for i := 0 to Lag + SILK_LTP_ORDER div 2 - 1 do
            SLTPQ15[SLTPBufIdx - i - 1] := SilkSMULWW(GainAdjQ16, SLTPQ15[SLTPBufIdx - i - 1]);
      end;
    end;

    if SignalType = SILK_TYPE_VOICED then
    begin
      PredLagPtr := @SLTPQ15[SLTPBufIdx - Lag + SILK_LTP_ORDER div 2];
      for i := 0 to P.SubfrLength - 1 do
      begin
        LTPPredQ13 := 2;
        LTPPredQ13 := SilkSMLAWB(LTPPredQ13, PredLagPtr[0], BQ14[0]);
        LTPPredQ13 := SilkSMLAWB(LTPPredQ13, PredLagPtr[-1], BQ14[1]);
        LTPPredQ13 := SilkSMLAWB(LTPPredQ13, PredLagPtr[-2], BQ14[2]);
        LTPPredQ13 := SilkSMLAWB(LTPPredQ13, PredLagPtr[-3], BQ14[3]);
        LTPPredQ13 := SilkSMLAWB(LTPPredQ13, PredLagPtr[-4], BQ14[4]);
        Inc(PredLagPtr);
        PresQ14[i] := PexcQ14[i] + (LTPPredQ13 shl 1);
        SLTPQ15[SLTPBufIdx] := PresQ14[i] shl 1;
        Inc(SLTPBufIdx);
      end;
    end
    else
      PresQ14 := PexcQ14;

    for i := 0 to P.SubfrLength - 1 do
    begin
      LPCPredQ10 := Sar32(P.LpcOrder, 1);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14[SILK_MAX_LPC_ORDER + i - 1], AQ12Tmp[0]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14[SILK_MAX_LPC_ORDER + i - 2], AQ12Tmp[1]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14[SILK_MAX_LPC_ORDER + i - 3], AQ12Tmp[2]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14[SILK_MAX_LPC_ORDER + i - 4], AQ12Tmp[3]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14[SILK_MAX_LPC_ORDER + i - 5], AQ12Tmp[4]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14[SILK_MAX_LPC_ORDER + i - 6], AQ12Tmp[5]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14[SILK_MAX_LPC_ORDER + i - 7], AQ12Tmp[6]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14[SILK_MAX_LPC_ORDER + i - 8], AQ12Tmp[7]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14[SILK_MAX_LPC_ORDER + i - 9], AQ12Tmp[8]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14[SILK_MAX_LPC_ORDER + i - 10], AQ12Tmp[9]);
      if P.LpcOrder = 16 then
      begin
        LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14[SILK_MAX_LPC_ORDER + i - 11], AQ12Tmp[10]);
        LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14[SILK_MAX_LPC_ORDER + i - 12], AQ12Tmp[11]);
        LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14[SILK_MAX_LPC_ORDER + i - 13], AQ12Tmp[12]);
        LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14[SILK_MAX_LPC_ORDER + i - 14], AQ12Tmp[13]);
        LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14[SILK_MAX_LPC_ORDER + i - 15], AQ12Tmp[14]);
        LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14[SILK_MAX_LPC_ORDER + i - 16], AQ12Tmp[15]);
      end;
      SLPCQ14[SILK_MAX_LPC_ORDER + i] := SilkAddSat32(PresQ14[i], SilkLShiftSat32(LPCPredQ10, 4));
      Pxq[i] := SmallInt(SilkSat16(SilkRShiftRound(SilkSMULWW(SLPCQ14[SILK_MAX_LPC_ORDER + i], GainQ10), 8)));
    end;
    Move(SLPCQ14[P.SubfrLength], SLPCQ14[0], SILK_MAX_LPC_ORDER * SizeOf(Integer));
    Inc(PexcQ14, P.SubfrLength);
    Inc(Pxq, P.SubfrLength);
  end;
  Move(SLPCQ14[0], P.SLPCQ14Buf[0], SILK_MAX_LPC_ORDER * SizeOf(Integer));
end;

// ---------------------------------------------------------------------------
// PLC
// ---------------------------------------------------------------------------

const
  HARM_ATT_Q15: array[0..1] of SmallInt = (32440, 31130);
  PLC_RAND_ATTENUATE_V_Q15: array[0..1] of SmallInt = (31130, 26214);
  PLC_RAND_ATTENUATE_UV_Q15: array[0..1] of SmallInt = (32440, 29491);
  V_PITCH_GAIN_START_MIN_Q14 = 11469;
  V_PITCH_GAIN_START_MAX_Q14 = 15565;
  MAX_PITCH_LAG_MS = 18;
  RAND_BUF_SIZE = 128;
  RAND_BUF_MASK = RAND_BUF_SIZE - 1;
  LOG2_INV_LPC_GAIN_HIGH_THRES = 3;
  LOG2_INV_LPC_GAIN_LOW_THRES = 8;
  PITCH_DRIFT_FAC_Q16 = 655;
  BWE_COEF_Q16 = 64881; // SILK_FIX_CONST(0.99, 16)

procedure SilkPLCUpdate(var P: TSilkChannelState; var Ctl: TSilkDecoderControl);
var
  LTPGainQ14, TempLTPGainQ14: Integer;
  i, j: Integer;
  ScaleQ10, ScaleQ14, Tmp: Integer;
begin
  P.PrevSignalType := P.Indices.SignalType;
  LTPGainQ14 := 0;
  if P.Indices.SignalType = SILK_TYPE_VOICED then
  begin
    j := 0;
    while j * P.SubfrLength < Ctl.PitchL[P.NbSubfr - 1] do
    begin
      if j = P.NbSubfr then
        Break;
      TempLTPGainQ14 := 0;
      for i := 0 to SILK_LTP_ORDER - 1 do
        TempLTPGainQ14 := TempLTPGainQ14 + Ctl.LTPCoefQ14[(P.NbSubfr - 1 - j) * SILK_LTP_ORDER + i];
      if TempLTPGainQ14 > LTPGainQ14 then
      begin
        LTPGainQ14 := TempLTPGainQ14;
        Move(
          Ctl.LTPCoefQ14[(P.NbSubfr - 1 - j) * SILK_LTP_ORDER],
          P.SPLC.LTPCoefQ14[0],
          SILK_LTP_ORDER * SizeOf(SmallInt)
        );
        P.SPLC.PitchLQ8 := Ctl.PitchL[P.NbSubfr - 1 - j] shl 8;
      end;
      Inc(j);
    end;
    FillChar(P.SPLC.LTPCoefQ14, SizeOf(P.SPLC.LTPCoefQ14), 0);
    P.SPLC.LTPCoefQ14[SILK_LTP_ORDER div 2] := SmallInt(LTPGainQ14);
    if LTPGainQ14 < V_PITCH_GAIN_START_MIN_Q14 then
    begin
      Tmp := V_PITCH_GAIN_START_MIN_Q14 shl 10;
      ScaleQ10 := Tmp div Max(LTPGainQ14, 1);
      for i := 0 to SILK_LTP_ORDER - 1 do
        P.SPLC.LTPCoefQ14[i] := SmallInt(Sar32(SilkSMULBB(P.SPLC.LTPCoefQ14[i], ScaleQ10), 10));
    end
    else if LTPGainQ14 > V_PITCH_GAIN_START_MAX_Q14 then
    begin
      Tmp := V_PITCH_GAIN_START_MAX_Q14 shl 14;
      ScaleQ14 := Tmp div Max(LTPGainQ14, 1);
      for i := 0 to SILK_LTP_ORDER - 1 do
        P.SPLC.LTPCoefQ14[i] := SmallInt(Sar32(SilkSMULBB(P.SPLC.LTPCoefQ14[i], ScaleQ14), 14));
    end;
  end
  else
  begin
    P.SPLC.PitchLQ8 := (P.FsKHz * 18) shl 8;
    FillChar(P.SPLC.LTPCoefQ14, SizeOf(P.SPLC.LTPCoefQ14), 0);
  end;
  Move(Ctl.PredCoefQ12[1][0], P.SPLC.PrevLPCQ12[0], P.LpcOrder * SizeOf(SmallInt));
  P.SPLC.PrevLTPScaleQ14 := SmallInt(Ctl.LtpScaleQ14);
  P.SPLC.PrevGainQ16[0] := Ctl.GainsQ16[P.NbSubfr - 2];
  P.SPLC.PrevGainQ16[1] := Ctl.GainsQ16[P.NbSubfr - 1];
  P.SPLC.SubfrLength := P.SubfrLength;
  P.SPLC.NbSubfr := P.NbSubfr;
end;

procedure SilkPLCEnergy(out Energy1, Shift1, Energy2, Shift2: Integer; ExcQ14: PInteger; PrevGainQ10: PInteger; SubfrLength, NbSubfr: Integer);
var
  i, k: Integer;
  ExcBuf: array[0..2 * SILK_MAX_SUB_FRAME_LENGTH - 1] of SmallInt;
  Ptr: Integer;
begin
  Ptr := 0;
  for k := 0 to 1 do
  begin
    for i := 0 to SubfrLength - 1 do
      ExcBuf[Ptr + i] :=
        SmallInt(SilkSat16(Sar32(SilkSMULWW(ExcQ14[i + (k + NbSubfr - 2) * SubfrLength], PrevGainQ10[k]), 8)));
    Inc(Ptr, SubfrLength);
  end;
  SilkSumSqrShift(Energy1, Shift1, @ExcBuf[0], SubfrLength);
  SilkSumSqrShift(Energy2, Shift2, @ExcBuf[SubfrLength], SubfrLength);
end;

procedure SilkPLCConceal(var P: TSilkChannelState; var Ctl: TSilkDecoderControl; Frame: PSmallInt);
var
  i, j, k: Integer;
  Lag, Idx, SLTPBufIdx, Shift1, Shift2: Integer;
  RandSeed, HarmGainQ15, RandGainQ15, InvGainQ30: Integer;
  Energy1, Energy2: Integer;
  RandPtr, PredLagPtr: PInteger;
  LPCPredQ10, LTPPredQ12: Integer;
  RandScaleQ14: SmallInt;
  BQ14: PSmallInt;
  SLPCQ14Ptr: PInteger;
  AQ12: array[0..SILK_MAX_LPC_ORDER - 1] of SmallInt;
  SLTP: array[0..SILK_LTP_MEM_LENGTH_MS * SILK_MAX_FS_KHZ - 1] of SmallInt;
  SLTPQ14: array[0..(SILK_LTP_MEM_LENGTH_MS * SILK_MAX_FS_KHZ) + SILK_MAX_FRAME_LENGTH - 1] of Integer;
  PrevGainQ10: array[0..1] of Integer;
  InvGainQ30b, DownScaleQ30: Integer;
begin
  PrevGainQ10[0] := Sar32(P.SPLC.PrevGainQ16[0], 6);
  PrevGainQ10[1] := Sar32(P.SPLC.PrevGainQ16[1], 6);
  if P.FirstFrameAfterReset <> 0 then
    FillChar(P.SPLC.PrevLPCQ12, SizeOf(P.SPLC.PrevLPCQ12), 0);
  SilkPLCEnergy(Energy1, Shift1, Energy2, Shift2, @P.ExcQ14[0], @PrevGainQ10[0], P.SubfrLength, P.NbSubfr);
  if Sar32(Energy1, Shift2) < Sar32(Energy2, Shift1) then
    RandPtr := @P.ExcQ14[Max(0, (P.SPLC.NbSubfr - 1) * P.SPLC.SubfrLength - RAND_BUF_SIZE)]
  else
    RandPtr := @P.ExcQ14[Max(0, P.SPLC.NbSubfr * P.SPLC.SubfrLength - RAND_BUF_SIZE)];
  BQ14 := @P.SPLC.LTPCoefQ14[0];
  RandScaleQ14 := P.SPLC.RandScaleQ14;
  HarmGainQ15 := HARM_ATT_Q15[Min(1, P.LossCnt)];
  if P.PrevSignalType = SILK_TYPE_VOICED then
    RandGainQ15 := PLC_RAND_ATTENUATE_V_Q15[Min(1, P.LossCnt)]
  else
    RandGainQ15 := PLC_RAND_ATTENUATE_UV_Q15[Min(1, P.LossCnt)];
  SilkBwExpander(@P.SPLC.PrevLPCQ12[0], P.LpcOrder, BWE_COEF_Q16);
  Move(P.SPLC.PrevLPCQ12[0], AQ12[0], P.LpcOrder * SizeOf(SmallInt));
  if P.LossCnt = 0 then
  begin
    RandScaleQ14 := 1 shl 14;
    if P.PrevSignalType = SILK_TYPE_VOICED then
    begin
      for i := 0 to SILK_LTP_ORDER - 1 do
        RandScaleQ14 := RandScaleQ14 - BQ14[i];
      RandScaleQ14 := SmallInt(Max(3277, RandScaleQ14));
      RandScaleQ14 := SmallInt(Sar32(SilkSMULBB(RandScaleQ14, P.SPLC.PrevLTPScaleQ14), 14));
    end
    else
    begin
      InvGainQ30b := SilkLPCInversePredGain(@P.SPLC.PrevLPCQ12[0], P.LpcOrder);
      DownScaleQ30 := Min(Sar32(1 shl 30, LOG2_INV_LPC_GAIN_HIGH_THRES), InvGainQ30b);
      DownScaleQ30 := Max(Sar32(1 shl 30, LOG2_INV_LPC_GAIN_LOW_THRES), DownScaleQ30);
      DownScaleQ30 := DownScaleQ30 shl LOG2_INV_LPC_GAIN_HIGH_THRES;
      RandGainQ15 := Sar32(SilkSMULWB(DownScaleQ30, RandGainQ15), 14);
    end;
  end;
  RandSeed := P.SPLC.RandSeed;
  Lag := SilkRShiftRound(P.SPLC.PitchLQ8, 8);
  SLTPBufIdx := P.LtpMemLength;
  Idx := P.LtpMemLength - Lag - P.LpcOrder - SILK_LTP_ORDER div 2;
  SilkLPCAnalysisFilter(@SLTP[Idx], @P.OutBuf[Idx], @AQ12[0], P.LtpMemLength - Idx, P.LpcOrder);
  InvGainQ30 := SilkINVERSE32VarQ(P.SPLC.PrevGainQ16[1], 46);
  InvGainQ30 := Min(InvGainQ30, SILK_INT32_MAX shr 1);
  for i := Idx + P.LpcOrder to P.LtpMemLength - 1 do
    SLTPQ14[i] := SilkSMULWB(InvGainQ30, SLTP[i]);
  for k := 0 to P.NbSubfr - 1 do
  begin
    PredLagPtr := @SLTPQ14[SLTPBufIdx - Lag + SILK_LTP_ORDER div 2];
    for i := 0 to P.SubfrLength - 1 do
    begin
      LTPPredQ12 := 2;
      LTPPredQ12 := SilkSMLAWB(LTPPredQ12, PredLagPtr[0], BQ14[0]);
      LTPPredQ12 := SilkSMLAWB(LTPPredQ12, PredLagPtr[-1], BQ14[1]);
      LTPPredQ12 := SilkSMLAWB(LTPPredQ12, PredLagPtr[-2], BQ14[2]);
      LTPPredQ12 := SilkSMLAWB(LTPPredQ12, PredLagPtr[-3], BQ14[3]);
      LTPPredQ12 := SilkSMLAWB(LTPPredQ12, PredLagPtr[-4], BQ14[4]);
      Inc(PredLagPtr);
      RandSeed := SilkRand(RandSeed);
      Idx := Sar32(RandSeed, 25) and RAND_BUF_MASK;
      SLTPQ14[SLTPBufIdx] := SilkSMLAWB(LTPPredQ12, RandPtr[Idx], RandScaleQ14) shl 2;
      Inc(SLTPBufIdx);
    end;
    for j := 0 to SILK_LTP_ORDER - 1 do
      BQ14[j] := SmallInt(Sar32(SilkSMULBB(HarmGainQ15, BQ14[j]), 15));
    RandScaleQ14 := SmallInt(Sar32(SilkSMULBB(RandScaleQ14, RandGainQ15), 15));
    P.SPLC.PitchLQ8 := SilkSMLAWB(P.SPLC.PitchLQ8, P.SPLC.PitchLQ8, PITCH_DRIFT_FAC_Q16);
    P.SPLC.PitchLQ8 := Min(P.SPLC.PitchLQ8, (MAX_PITCH_LAG_MS * P.FsKHz) shl 8);
    Lag := SilkRShiftRound(P.SPLC.PitchLQ8, 8);
  end;
  SLPCQ14Ptr := @SLTPQ14[P.LtpMemLength - SILK_MAX_LPC_ORDER];
  Move(P.SLPCQ14Buf[0], SLPCQ14Ptr^, SILK_MAX_LPC_ORDER * SizeOf(Integer));
  for i := 0 to P.FrameLength - 1 do
  begin
    LPCPredQ10 := Sar32(P.LpcOrder, 1);
    LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14Ptr[SILK_MAX_LPC_ORDER + i - 1], AQ12[0]);
    LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14Ptr[SILK_MAX_LPC_ORDER + i - 2], AQ12[1]);
    LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14Ptr[SILK_MAX_LPC_ORDER + i - 3], AQ12[2]);
    LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14Ptr[SILK_MAX_LPC_ORDER + i - 4], AQ12[3]);
    LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14Ptr[SILK_MAX_LPC_ORDER + i - 5], AQ12[4]);
    LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14Ptr[SILK_MAX_LPC_ORDER + i - 6], AQ12[5]);
    LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14Ptr[SILK_MAX_LPC_ORDER + i - 7], AQ12[6]);
    LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14Ptr[SILK_MAX_LPC_ORDER + i - 8], AQ12[7]);
    LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14Ptr[SILK_MAX_LPC_ORDER + i - 9], AQ12[8]);
    LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14Ptr[SILK_MAX_LPC_ORDER + i - 10], AQ12[9]);
    for j := 10 to P.LpcOrder - 1 do
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, SLPCQ14Ptr[SILK_MAX_LPC_ORDER + i - j - 1], AQ12[j]);
    SLPCQ14Ptr[SILK_MAX_LPC_ORDER + i] :=
      SilkAddSat32(SLPCQ14Ptr[SILK_MAX_LPC_ORDER + i], SilkLShiftSat32(LPCPredQ10, 4));
    Frame[i] := SmallInt(SilkSat16(SilkRShiftRound(SilkSMULWW(SLPCQ14Ptr[SILK_MAX_LPC_ORDER + i], PrevGainQ10[1]), 8)));
  end;
  Move(SLPCQ14Ptr[P.FrameLength], P.SLPCQ14Buf[0], SILK_MAX_LPC_ORDER * SizeOf(Integer));
  P.SPLC.RandSeed := RandSeed;
  P.SPLC.RandScaleQ14 := RandScaleQ14;
  for i := 0 to SILK_MAX_NB_SUBFR - 1 do
    Ctl.PitchL[i] := Lag;
end;

procedure SilkPLC(var P: TSilkChannelState; var Ctl: TSilkDecoderControl; Frame: PSmallInt; Lost: Boolean);
begin
  if P.FsKHz <> P.SPLC.FsKHz then
  begin
    SilkPLCReset(P);
    P.SPLC.FsKHz := P.FsKHz;
  end;
  if Lost then
  begin
    SilkPLCConceal(P, Ctl, Frame);
    Inc(P.LossCnt);
  end
  else
    SilkPLCUpdate(P, Ctl);
end;

procedure SilkPLCGlueFrames(var P: TSilkChannelState; Frame: PSmallInt; Length: Integer);
var
  i, EnergyShift: Integer;
  Energy: Integer;
  FracQ24, Lz, GainQ16, SlopeQ16: Integer;
begin
  if P.LossCnt <> 0 then
  begin
    SilkSumSqrShift(P.SPLC.ConcEnergy, P.SPLC.ConcEnergyShift, Frame, Length);
    P.SPLC.LastFrameLost := 1;
  end
  else
  begin
    if P.SPLC.LastFrameLost <> 0 then
    begin
      SilkSumSqrShift(Energy, EnergyShift, Frame, Length);
      if EnergyShift > P.SPLC.ConcEnergyShift then
        P.SPLC.ConcEnergy := Sar32(P.SPLC.ConcEnergy, EnergyShift - P.SPLC.ConcEnergyShift)
      else if EnergyShift < P.SPLC.ConcEnergyShift then
        Energy := Sar32(Energy, P.SPLC.ConcEnergyShift - EnergyShift);
      if Energy > P.SPLC.ConcEnergy then
      begin
        Lz := SilkCLZ32(P.SPLC.ConcEnergy);
        Lz := Lz - 1;
        P.SPLC.ConcEnergy := P.SPLC.ConcEnergy shl Lz;
        Energy := Sar32(Energy, Max(24 - Lz, 0));
        FracQ24 := P.SPLC.ConcEnergy div Max(Energy, 1);
        GainQ16 := SilkSqrtApprox(FracQ24) shl 4;
        SlopeQ16 := ((1 shl 16) - GainQ16) div Length;
        SlopeQ16 := SlopeQ16 shl 2;
        for i := 0 to Length - 1 do
        begin
          Frame[i] := SmallInt(SilkSMULWB(GainQ16, Frame[i]));
          GainQ16 := GainQ16 + SlopeQ16;
          if GainQ16 > (1 shl 16) then
            Break;
        end;
      end;
    end;
    P.SPLC.LastFrameLost := 0;
  end;
end;

// ---------------------------------------------------------------------------
// CNG
// ---------------------------------------------------------------------------

procedure SilkCNGExc(ExcQ14: PInteger; ExcBufQ14: PInteger; Length: Integer; var RandSeed: Integer);
var
  Seed, i, Idx, ExcMask: Integer;
begin
  ExcMask := SILK_CNG_BUF_MASK_MAX;
  while ExcMask > Length do
    ExcMask := Sar32(ExcMask, 1);
  Seed := RandSeed;
  for i := 0 to Length - 1 do
  begin
    Seed := SilkRand(Seed);
    Idx := Sar32(Seed, 24) and ExcMask;
    ExcQ14[i] := ExcBufQ14[Idx];
  end;
  RandSeed := Seed;
end;

procedure SilkCNG(var P: TSilkChannelState; var Ctl: TSilkDecoderControl; Frame: PSmallInt; Length: Integer);
var
  i, Subfr: Integer;
  LPCPredQ10, MaxGainQ16, GainQ16, GainQ10: Integer;
  AQ12: array[0..SILK_MAX_LPC_ORDER - 1] of SmallInt;
  CNGSigQ14: array[0..SILK_MAX_FRAME_LENGTH + SILK_MAX_LPC_ORDER - 1] of Integer;
begin
  if P.FsKHz <> P.SCNG.FsKHz then
  begin
    SilkCNGReset(P);
    P.SCNG.FsKHz := P.FsKHz;
  end;
  if (P.LossCnt = 0) and (P.PrevSignalType = SILK_TYPE_NO_VOICE_ACTIVITY) then
  begin
    for i := 0 to P.LpcOrder - 1 do
      P.SCNG.CngSmthNlsfQ15[i] :=
        SmallInt(
          P.SCNG.CngSmthNlsfQ15[i]
          + SilkSMULWB(Integer(P.PrevNLSFQ15[i]) - Integer(P.SCNG.CngSmthNlsfQ15[i]), SILK_CNG_NLSF_SMTH_Q16)
        );
    MaxGainQ16 := 0;
    Subfr := 0;
    for i := 0 to P.NbSubfr - 1 do
      if Ctl.GainsQ16[i] > MaxGainQ16 then
      begin
        MaxGainQ16 := Ctl.GainsQ16[i];
        Subfr := i;
      end;
    Move(P.SCNG.CngExcBufQ14[0], P.SCNG.CngExcBufQ14[P.SubfrLength], (P.NbSubfr - 1) * P.SubfrLength * SizeOf(Integer));
    Move(P.ExcQ14[Subfr * P.SubfrLength], P.SCNG.CngExcBufQ14[0], P.SubfrLength * SizeOf(Integer));
    for i := 0 to P.NbSubfr - 1 do
    begin
      P.SCNG.CngSmthGainQ16 :=
        P.SCNG.CngSmthGainQ16 + SilkSMULWB(Ctl.GainsQ16[i] - P.SCNG.CngSmthGainQ16, SILK_CNG_GAIN_SMTH_Q16);
      if SilkSMULWW(P.SCNG.CngSmthGainQ16, SILK_CNG_GAIN_SMTH_THRESHOLD_Q16) > Ctl.GainsQ16[i] then
        P.SCNG.CngSmthGainQ16 := Ctl.GainsQ16[i];
    end;
  end;
  if P.LossCnt <> 0 then
  begin
    GainQ16 := SilkSMULWW(P.SPLC.RandScaleQ14, P.SPLC.PrevGainQ16[1]);
    if (GainQ16 >= (1 shl 21)) or (P.SCNG.CngSmthGainQ16 > (1 shl 23)) then
    begin
      GainQ16 := SilkSMULTT(GainQ16, GainQ16);
      GainQ16 := SilkSMULTT(P.SCNG.CngSmthGainQ16, P.SCNG.CngSmthGainQ16) - (GainQ16 shl 5);
      GainQ16 := SilkSqrtApprox(GainQ16) shl 16;
    end
    else
    begin
      GainQ16 := SilkSMULWW(GainQ16, GainQ16);
      GainQ16 := SilkSMULWW(P.SCNG.CngSmthGainQ16, P.SCNG.CngSmthGainQ16) - (GainQ16 shl 5);
      GainQ16 := SilkSqrtApprox(GainQ16) shl 8;
    end;
    GainQ10 := Sar32(GainQ16, 6);
    SilkCNGExc(@CNGSigQ14[SILK_MAX_LPC_ORDER], @P.SCNG.CngExcBufQ14[0], Length, P.SCNG.RandSeed);
    SilkNLSF2A(@AQ12[0], @P.SCNG.CngSmthNlsfQ15[0], P.LpcOrder);
    Move(P.SCNG.CngSynthState[0], CNGSigQ14[0], SILK_MAX_LPC_ORDER * SizeOf(Integer));
    for i := 0 to Length - 1 do
    begin
      LPCPredQ10 := Sar32(P.LpcOrder, 1);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, CNGSigQ14[SILK_MAX_LPC_ORDER + i - 1], AQ12[0]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, CNGSigQ14[SILK_MAX_LPC_ORDER + i - 2], AQ12[1]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, CNGSigQ14[SILK_MAX_LPC_ORDER + i - 3], AQ12[2]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, CNGSigQ14[SILK_MAX_LPC_ORDER + i - 4], AQ12[3]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, CNGSigQ14[SILK_MAX_LPC_ORDER + i - 5], AQ12[4]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, CNGSigQ14[SILK_MAX_LPC_ORDER + i - 6], AQ12[5]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, CNGSigQ14[SILK_MAX_LPC_ORDER + i - 7], AQ12[6]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, CNGSigQ14[SILK_MAX_LPC_ORDER + i - 8], AQ12[7]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, CNGSigQ14[SILK_MAX_LPC_ORDER + i - 9], AQ12[8]);
      LPCPredQ10 := SilkSMLAWB(LPCPredQ10, CNGSigQ14[SILK_MAX_LPC_ORDER + i - 10], AQ12[9]);
      if P.LpcOrder = 16 then
      begin
        LPCPredQ10 := SilkSMLAWB(LPCPredQ10, CNGSigQ14[SILK_MAX_LPC_ORDER + i - 11], AQ12[10]);
        LPCPredQ10 := SilkSMLAWB(LPCPredQ10, CNGSigQ14[SILK_MAX_LPC_ORDER + i - 12], AQ12[11]);
        LPCPredQ10 := SilkSMLAWB(LPCPredQ10, CNGSigQ14[SILK_MAX_LPC_ORDER + i - 13], AQ12[12]);
        LPCPredQ10 := SilkSMLAWB(LPCPredQ10, CNGSigQ14[SILK_MAX_LPC_ORDER + i - 14], AQ12[13]);
        LPCPredQ10 := SilkSMLAWB(LPCPredQ10, CNGSigQ14[SILK_MAX_LPC_ORDER + i - 15], AQ12[14]);
        LPCPredQ10 := SilkSMLAWB(LPCPredQ10, CNGSigQ14[SILK_MAX_LPC_ORDER + i - 16], AQ12[15]);
      end;
      CNGSigQ14[SILK_MAX_LPC_ORDER + i] :=
        SilkAddSat32(CNGSigQ14[SILK_MAX_LPC_ORDER + i], SilkLShiftSat32(LPCPredQ10, 4));
      Frame[i] :=
        SmallInt(
          SilkSat16(
            Integer(Frame[i])
            + SilkSat16(SilkRShiftRound(SilkSMULWW(CNGSigQ14[SILK_MAX_LPC_ORDER + i], GainQ10), 8))
          )
        );
    end;
    Move(CNGSigQ14[Length], P.SCNG.CngSynthState[0], SILK_MAX_LPC_ORDER * SizeOf(Integer));
  end
  else
    FillChar(P.SCNG.CngSynthState, P.LpcOrder * SizeOf(Integer), 0);
end;

// ---------------------------------------------------------------------------
// decode_frame
// ---------------------------------------------------------------------------

function SilkDecodeFrame(var P: TSilkChannelState; var Rd: TEcDec; POut: PSmallInt; out PN: Integer; LostFlag, CondCoding: Integer): Integer;
var
  Ctl: TSilkDecoderControl;
  L, MvLen: Integer;
  Pulses: array[0..SILK_MAX_FRAME_LENGTH + SILK_SHELL_CODEC_FRAME_LENGTH - 1] of SmallInt;
begin
  Result := 0;
  L := P.FrameLength;
  FillChar(Ctl, SizeOf(Ctl), 0);
  Ctl.LtpScaleQ14 := 0;
  if (LostFlag = SILK_FLAG_DECODE_NORMAL)
    or ((LostFlag = SILK_FLAG_DECODE_LBRR) and (P.LbrrFlags[P.NFramesDecoded] = 1)) then
  begin
    FillChar(Pulses, SizeOf(Pulses), 0);
    SilkDecodeIndices(P, Rd, P.NFramesDecoded, LostFlag <> 0, CondCoding);
    SilkDecodePulses(Rd, @Pulses[0], P.Indices.SignalType, P.Indices.QuantOffsetType, P.FrameLength);
    SilkDecodeParameters(P, Ctl, CondCoding);
    SilkDecodeCore(P, Ctl, POut, @Pulses[0]);
    MvLen := P.LtpMemLength - P.FrameLength;
    Move(P.OutBuf[P.FrameLength], P.OutBuf[0], MvLen * SizeOf(SmallInt));
    Move(POut^, P.OutBuf[MvLen], P.FrameLength * SizeOf(SmallInt));
    SilkPLC(P, Ctl, POut, False);
    P.LossCnt := 0;
    P.PrevSignalType := P.Indices.SignalType;
    P.FirstFrameAfterReset := 0;
  end
  else
  begin
    SilkPLC(P, Ctl, POut, True);
    MvLen := P.LtpMemLength - P.FrameLength;
    Move(P.OutBuf[P.FrameLength], P.OutBuf[0], MvLen * SizeOf(SmallInt));
    Move(POut^, P.OutBuf[MvLen], P.FrameLength * SizeOf(SmallInt));
  end;
  SilkCNG(P, Ctl, POut, L);
  SilkPLCGlueFrames(P, POut, L);
  P.LagPrev := Ctl.PitchL[P.NbSubfr - 1];
  PN := L;
end;

// ---------------------------------------------------------------------------
// Stereo
// ---------------------------------------------------------------------------

procedure SilkStereoDecodePred(var Rd: TEcDec; PredQ13: PInteger);
var
  n: Integer;
  Ix: array[0..1, 0..2] of Integer;
  LowQ13, StepQ13: Integer;
begin
  n := EcDecIcdf(Rd, @SILK_STEREO_PRED_JOINT_ICDF[0], 8);
  Ix[0][2] := n div 5;
  Ix[1][2] := n - 5 * Ix[0][2];
  for n := 0 to 1 do
  begin
    Ix[n][0] := EcDecIcdf(Rd, @SILK_UNIFORM3_ICDF[0], 8);
    Ix[n][1] := EcDecIcdf(Rd, @SILK_UNIFORM5_ICDF[0], 8);
  end;
  for n := 0 to 1 do
  begin
    Ix[n][0] := Ix[n][0] + 3 * Ix[n][2];
    LowQ13 := SILK_STEREO_PRED_QUANT_Q13[Ix[n][0]];
    StepQ13 := SilkSMULWB(SILK_STEREO_PRED_QUANT_Q13[Ix[n][0] + 1] - LowQ13, 6554); // 0.5/5 in Q16
    PredQ13[n] := SilkSMLABB(LowQ13, StepQ13, 2 * Ix[n][1] + 1);
  end;
  PredQ13[0] := PredQ13[0] - PredQ13[1];
end;

procedure SilkStereoMSToLR(var St: TSilkStereoDecState; X1, X2: PSmallInt; PredQ13: PInteger; FsKHz, FrameLength: Integer);
var
  n, DenomQ16, Delta0Q13, Delta1Q13: Integer;
  Sum, Diff, Pred0Q13, Pred1Q13: Integer;
begin
  Move(St.SMid[0], X1^, 2 * SizeOf(SmallInt));
  Move(St.SSide[0], X2^, 2 * SizeOf(SmallInt));
  Move(X1[FrameLength], St.SMid[0], 2 * SizeOf(SmallInt));
  Move(X2[FrameLength], St.SSide[0], 2 * SizeOf(SmallInt));
  Pred0Q13 := St.PredPrevQ13[0];
  Pred1Q13 := St.PredPrevQ13[1];
  DenomQ16 := (1 shl 16) div (SILK_STEREO_INTERP_LEN_MS * FsKHz);
  Delta0Q13 := SilkRShiftRound(SilkSMULBB(PredQ13[0] - St.PredPrevQ13[0], DenomQ16), 16);
  Delta1Q13 := SilkRShiftRound(SilkSMULBB(PredQ13[1] - St.PredPrevQ13[1], DenomQ16), 16);
  for n := 0 to SILK_STEREO_INTERP_LEN_MS * FsKHz - 1 do
  begin
    Pred0Q13 := Pred0Q13 + Delta0Q13;
    Pred1Q13 := Pred1Q13 + Delta1Q13;
    Sum := ((Integer(X1[n]) + Integer(X1[n + 2])) + (Integer(X1[n + 1]) shl 1)) shl 9;
    Sum := SilkSMLAWB(Integer(X2[n + 1]) shl 8, Sum, Pred0Q13);
    Sum := SilkSMLAWB(Sum, Integer(X1[n + 1]) shl 11, Pred1Q13);
    X2[n + 1] := SmallInt(SilkSat16(SilkRShiftRound(Sum, 8)));
  end;
  Pred0Q13 := PredQ13[0];
  Pred1Q13 := PredQ13[1];
  for n := SILK_STEREO_INTERP_LEN_MS * FsKHz to FrameLength - 1 do
  begin
    Sum := ((Integer(X1[n]) + Integer(X1[n + 2])) + (Integer(X1[n + 1]) shl 1)) shl 9;
    Sum := SilkSMLAWB(Integer(X2[n + 1]) shl 8, Sum, Pred0Q13);
    Sum := SilkSMLAWB(Sum, Integer(X1[n + 1]) shl 11, Pred1Q13);
    X2[n + 1] := SmallInt(SilkSat16(SilkRShiftRound(Sum, 8)));
  end;
  St.PredPrevQ13[0] := SmallInt(PredQ13[0]);
  St.PredPrevQ13[1] := SmallInt(PredQ13[1]);
  for n := 0 to FrameLength - 1 do
  begin
    Sum := Integer(X1[n + 1]) + Integer(X2[n + 1]);
    Diff := Integer(X1[n + 1]) - Integer(X2[n + 1]);
    X1[n + 1] := SmallInt(SilkSat16(Sum));
    X2[n + 1] := SmallInt(SilkSat16(Diff));
  end;
end;

// ---------------------------------------------------------------------------
// TSilkDecoder (dec_API.c)
// ---------------------------------------------------------------------------

constructor TSilkDecoder.Create;
begin
  inherited Create;
  Reset;
end;

procedure TSilkDecoder.Reset;
var
  n: Integer;
begin
  for n := 0 to 1 do
    SilkResetDecoder(FChannel[n]);
  FillChar(FStereo, SizeOf(FStereo), 0);
  FPrevDecodeOnlyMiddle := 0;
  FnChannelsAPI := 0;
  FnChannelsInternal := 0;
end;

function TSilkDecoder.Decode(var Ctl: TSilkDecControl; LostFlag: Integer; NewPacketFlag: Boolean; var Rd: TEcDec; SamplesOut: PSmallInt; out NSamplesOut: Integer): Integer;
var
  i, n, DecodeOnlyMiddle: Integer;
  NSamplesOutDec, LBRRSymbol: Integer;
  Tmp1: array[0..1, 0..SILK_MAX_FRAME_LENGTH + 1] of SmallInt;
  Tmp2: array[0..48 * 20 - 1] of SmallInt; // resampled mono channel at 48 kHz (20 ms)
  MSPredQ13: array[0..1] of Integer;
  HasSide: Boolean;
  StereoToMono: Boolean;
  FrameIndex, CondCoding: Integer;
  FsKHzDec: Integer;
  Pulses: array[0..SILK_MAX_FRAME_LENGTH - 1] of SmallInt;
  ResampleOut: PSmallInt;
begin
  Result := 0;
  DecodeOnlyMiddle := 0;
  MSPredQ13[0] := 0;
  MSPredQ13[1] := 0;
  NSamplesOutDec := 0;

  if NewPacketFlag then
    for n := 0 to Ctl.NChannelsInternal - 1 do
      FChannel[n].NFramesDecoded := 0;

  if Ctl.NChannelsInternal > FnChannelsInternal then
    SilkResetDecoder(FChannel[1]);

  StereoToMono :=
    (Ctl.NChannelsInternal = 1) and (FnChannelsInternal = 2) and (Ctl.InternalSampleRate = 1000 * FChannel[0].FsKHz);

  if FChannel[0].NFramesDecoded = 0 then
  begin
    for n := 0 to Ctl.NChannelsInternal - 1 do
    begin
      case Ctl.PayloadSizeMs of
        0, 10:
          begin
            FChannel[n].NFramesPerPacket := 1;
            FChannel[n].NbSubfr := 2;
          end;
        20:
          begin
            FChannel[n].NFramesPerPacket := 1;
            FChannel[n].NbSubfr := 4;
          end;
        40:
          begin
            FChannel[n].NFramesPerPacket := 2;
            FChannel[n].NbSubfr := 4;
          end;
        60:
          begin
            FChannel[n].NFramesPerPacket := 3;
            FChannel[n].NbSubfr := 4;
          end;
      else
        Exit(-1);
      end;
      FsKHzDec := (Ctl.InternalSampleRate shr 10) + 1;
      if (FsKHzDec <> 8) and (FsKHzDec <> 12) and (FsKHzDec <> 16) then
        Exit(-1);
      Result := Result + SilkDecoderSetFs(FChannel[n], FsKHzDec, SILK_API_FS_HZ);
    end;
  end;

  if (Ctl.NChannelsAPI = 2) and (Ctl.NChannelsInternal = 2) and ((FnChannelsAPI = 1) or (FnChannelsInternal = 1)) then
  begin
    FillChar(FStereo.PredPrevQ13, SizeOf(FStereo.PredPrevQ13), 0);
    FillChar(FStereo.SSide, SizeOf(FStereo.SSide), 0);
    FChannel[1].ResamplerState := FChannel[0].ResamplerState;
  end;
  FnChannelsAPI := Ctl.NChannelsAPI;
  FnChannelsInternal := Ctl.NChannelsInternal;

  if (LostFlag <> SILK_FLAG_PACKET_LOST) and (FChannel[0].NFramesDecoded = 0) then
  begin
    for n := 0 to Ctl.NChannelsInternal - 1 do
    begin
      for i := 0 to FChannel[n].NFramesPerPacket - 1 do
        FChannel[n].VadFlags[i] := EcDecBitLogp(Rd, 1);
      FChannel[n].LbrrFlag := EcDecBitLogp(Rd, 1);
    end;
    for n := 0 to Ctl.NChannelsInternal - 1 do
    begin
      FillChar(FChannel[n].LbrrFlags, SizeOf(FChannel[n].LbrrFlags), 0);
      if FChannel[n].LbrrFlag <> 0 then
      begin
        if FChannel[n].NFramesPerPacket = 1 then
          FChannel[n].LbrrFlags[0] := 1
        else
        begin
          if FChannel[n].NFramesPerPacket = 2 then
            LBRRSymbol := EcDecIcdf(Rd, @SILK_LBRR_FLAGS_2_ICDF[0], 8) + 1
          else
            LBRRSymbol := EcDecIcdf(Rd, @SILK_LBRR_FLAGS_3_ICDF[0], 8) + 1;
          for i := 0 to FChannel[n].NFramesPerPacket - 1 do
            FChannel[n].LbrrFlags[i] := (LBRRSymbol shr i) and 1;
        end;
      end;
    end;
    if LostFlag = SILK_FLAG_DECODE_NORMAL then
    begin
      // Regular decoding: skip all LBRR data
      for i := 0 to FChannel[0].NFramesPerPacket - 1 do
        for n := 0 to Ctl.NChannelsInternal - 1 do
          if FChannel[n].LbrrFlags[i] <> 0 then
          begin
            if (Ctl.NChannelsInternal = 2) and (n = 0) then
            begin
              SilkStereoDecodePred(Rd, @MSPredQ13[0]);
              if FChannel[1].LbrrFlags[i] = 0 then
                DecodeOnlyMiddle := EcDecIcdf(Rd, @SILK_STEREO_ONLY_CODE_MID_ICDF[0], 8);
            end;
            if (i > 0) and (FChannel[n].LbrrFlags[i - 1] <> 0) then
              CondCoding := SILK_CODE_CONDITIONALLY
            else
              CondCoding := SILK_CODE_INDEPENDENTLY;
            SilkDecodeIndices(FChannel[n], Rd, i, True, CondCoding);
            SilkDecodePulses(
              Rd,
              @Pulses[0],
              FChannel[n].Indices.SignalType,
              FChannel[n].Indices.QuantOffsetType,
              FChannel[n].FrameLength
            );
          end;
    end;
  end;

  if Ctl.NChannelsInternal = 2 then
  begin
    if (LostFlag = SILK_FLAG_DECODE_NORMAL)
      or ((LostFlag = SILK_FLAG_DECODE_LBRR) and (FChannel[0].LbrrFlags[FChannel[0].NFramesDecoded] = 1)) then
    begin
      SilkStereoDecodePred(Rd, @MSPredQ13[0]);
      if ((LostFlag = SILK_FLAG_DECODE_NORMAL) and (FChannel[1].VadFlags[FChannel[0].NFramesDecoded] = 0))
        or ((LostFlag = SILK_FLAG_DECODE_LBRR) and (FChannel[1].LbrrFlags[FChannel[0].NFramesDecoded] = 0)) then
        DecodeOnlyMiddle := EcDecIcdf(Rd, @SILK_STEREO_ONLY_CODE_MID_ICDF[0], 8)
      else
        DecodeOnlyMiddle := 0;
    end
    else
      for n := 0 to 1 do
        MSPredQ13[n] := FStereo.PredPrevQ13[n];
  end;

  if (Ctl.NChannelsInternal = 2) and (DecodeOnlyMiddle = 0) and (FPrevDecodeOnlyMiddle = 1) then
  begin
    FillChar(FChannel[1].OutBuf, SizeOf(FChannel[1].OutBuf), 0);
    FillChar(FChannel[1].SLPCQ14Buf, SizeOf(FChannel[1].SLPCQ14Buf), 0);
    FChannel[1].LagPrev := 100;
    FChannel[1].LastGainIndex := 10;
    FChannel[1].PrevSignalType := SILK_TYPE_NO_VOICE_ACTIVITY;
    FChannel[1].FirstFrameAfterReset := 1;
  end;

  if LostFlag = SILK_FLAG_DECODE_NORMAL then
    HasSide := DecodeOnlyMiddle = 0
  else
    HasSide :=
      (FPrevDecodeOnlyMiddle = 0)
      or ((Ctl.NChannelsInternal = 2)
      and (LostFlag = SILK_FLAG_DECODE_LBRR)
      and (FChannel[1].LbrrFlags[FChannel[1].NFramesDecoded] = 1));

  for n := 0 to Ctl.NChannelsInternal - 1 do
  begin
    if (n = 0) or HasSide then
    begin
      FrameIndex := FChannel[0].NFramesDecoded - n;
      if FrameIndex <= 0 then
        CondCoding := SILK_CODE_INDEPENDENTLY
      else if LostFlag = SILK_FLAG_DECODE_LBRR then
      begin
        if FChannel[n].LbrrFlags[FrameIndex - 1] <> 0 then
          CondCoding := SILK_CODE_CONDITIONALLY
        else
          CondCoding := SILK_CODE_INDEPENDENTLY;
      end
      else if (n > 0) and (FPrevDecodeOnlyMiddle <> 0) then
        CondCoding := SILK_CODE_INDEPENDENTLY_NO_LTP_SCALING
      else
        CondCoding := SILK_CODE_CONDITIONALLY;
      Result := Result + SilkDecodeFrame(FChannel[n], Rd, @Tmp1[n][2], NSamplesOutDec, LostFlag, CondCoding);
      if (n = 0) and Assigned(SilkDebugWrite) then
        SilkDebugWrite(@Tmp1[0][2], NSamplesOutDec * SizeOf(SmallInt));
    end
    else
      FillChar(Tmp1[n][2], NSamplesOutDec * SizeOf(SmallInt), 0);
    Inc(FChannel[n].NFramesDecoded);
  end;

  if (Ctl.NChannelsAPI = 2) and (Ctl.NChannelsInternal = 2) then
    SilkStereoMSToLR(FStereo, @Tmp1[0][0], @Tmp1[1][0], @MSPredQ13[0], FChannel[0].FsKHz, NSamplesOutDec)
  else
  begin
    Move(FStereo.SMid[0], Tmp1[0][0], 2 * SizeOf(SmallInt));
    Move(Tmp1[0][NSamplesOutDec], FStereo.SMid[0], 2 * SizeOf(SmallInt));
  end;

  NSamplesOut := (NSamplesOutDec * SILK_API_FS_HZ) div (FChannel[0].FsKHz * 1000);

  if Ctl.NChannelsAPI = 2 then
    ResampleOut := @Tmp2[0]
  else
    ResampleOut := SamplesOut;
  for n := 0 to Min(Ctl.NChannelsAPI, Ctl.NChannelsInternal) - 1 do
  begin
    Result := Result + SilkResampler(FChannel[n].ResamplerState, ResampleOut, @Tmp1[n][1], NSamplesOutDec);
    if Ctl.NChannelsAPI = 2 then
      for i := 0 to NSamplesOut - 1 do
        SamplesOut[n + 2 * i] := ResampleOut[i];
  end;

  if (Ctl.NChannelsAPI = 2) and (Ctl.NChannelsInternal = 1) then
  begin
    if StereoToMono then
    begin
      Result := Result + SilkResampler(FChannel[1].ResamplerState, ResampleOut, @Tmp1[0][1], NSamplesOutDec);
      for i := 0 to NSamplesOut - 1 do
        SamplesOut[1 + 2 * i] := ResampleOut[i];
    end
    else
      for i := 0 to NSamplesOut - 1 do
        SamplesOut[1 + 2 * i] := SamplesOut[2 * i];
  end;

  if FChannel[0].PrevSignalType = SILK_TYPE_VOICED then
  begin
    case (FChannel[0].FsKHz - 8) shr 2 of
      0:
        Ctl.PrevPitchLag := FChannel[0].LagPrev * 6;
      1:
        Ctl.PrevPitchLag := FChannel[0].LagPrev * 4;
    else
      Ctl.PrevPitchLag := FChannel[0].LagPrev * 3;
    end;
  end
  else
    Ctl.PrevPitchLag := 0;

  if LostFlag = SILK_FLAG_PACKET_LOST then
  begin
    for i := 0 to FnChannelsInternal - 1 do
      FChannel[i].LastGainIndex := 10;
  end
  else
    FPrevDecodeOnlyMiddle := DecodeOnlyMiddle;
end;

initialization
  NlsfCbNbMb.NVectors := 32;
  NlsfCbNbMb.Order := 10;
  NlsfCbNbMb.QuantStepSizeQ16 := 11796; // SILK_FIX_CONST(0.18, 16)
  NlsfCbNbMb.InvQuantStepSizeQ6 := 356; // SILK_FIX_CONST(1/0.18, 6)
  NlsfCbNbMb.Cb1NlsfQ8 := @SILK_NLSF_CB1_NB_MB_Q8[0];
  NlsfCbNbMb.Cb1WghtQ9 := @SILK_NLSF_CB1_NB_MB_WGHT_Q9[0];
  NlsfCbNbMb.Cb1ICDF := @SILK_NLSF_CB1_ICDF_NB_MB[0];
  NlsfCbNbMb.PredQ8 := @SILK_NLSF_PRED_NB_MB_Q8[0];
  NlsfCbNbMb.EcSel := @SILK_NLSF_CB2_SELECT_NB_MB[0];
  NlsfCbNbMb.EcICDF := @SILK_NLSF_CB2_ICDF_NB_MB[0];
  NlsfCbNbMb.DeltaMinQ15 := @SILK_NLSF_DELTA_MIN_NB_MB_Q15[0];

  NlsfCbWb.NVectors := 32;
  NlsfCbWb.Order := 16;
  NlsfCbWb.QuantStepSizeQ16 := 9830; // SILK_FIX_CONST(0.15, 16)
  NlsfCbWb.InvQuantStepSizeQ6 := 427; // SILK_FIX_CONST(1/0.15, 6)
  NlsfCbWb.Cb1NlsfQ8 := @SILK_NLSF_CB1_WB_Q8[0];
  NlsfCbWb.Cb1WghtQ9 := @SILK_NLSF_CB1_WB_WGHT_Q9[0];
  NlsfCbWb.Cb1ICDF := @SILK_NLSF_CB1_ICDF_WB[0];
  NlsfCbWb.PredQ8 := @SILK_NLSF_PRED_WB_Q8[0];
  NlsfCbWb.EcSel := @SILK_NLSF_CB2_SELECT_WB[0];
  NlsfCbWb.EcICDF := @SILK_NLSF_CB2_ICDF_WB[0];
  NlsfCbWb.DeltaMinQ15 := @SILK_NLSF_DELTA_MIN_WB_Q15[0];

end.

