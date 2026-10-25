unit FMXAudio.Opus.Core.Stream;

{
  FMXAudio.Opus.Core.Stream.pas - Opus stream decoder (packet level) and Ogg Opus reader

  TOpusStreamDecoder mirrors libopus src/opus_decoder.c (opus_decode_frame /
  opus_decode_native): SILK-only, hybrid and CELT-only modes, redundancy
  frames, mode transitions and packet loss concealment. Output is planar
  float at 48 kHz.

  TOpusDecoder reads an Ogg Opus stream (RFC 7845): OpusHead/OpusTags,
  pre-skip, output gain and end trimming from the granule position.

  License: CC0 1.0 Universal (Public Domain)
  https://creativecommons.org/publicdomain/zero/1.0/
}

{$POINTERMATH ON}
{$Q-}
{$R-}

interface

uses
  System.SysUtils, System.Classes, System.Math, FMXAudio.Opus.Core.Types,
  FMXAudio.Opus.Core.EntDec, FMXAudio.Opus.Core.CeltTables,
  FMXAudio.Opus.Core.Celt, FMXAudio.Opus.Core.Silk;

const
  OPUS_F20 = 960;
  OPUS_F10 = 480;
  OPUS_F5 = 240;
  OPUS_F2_5 = 120;

type
  TAudioBuffer = TArray<TArray<Single>>;
  // Decodes raw Opus packets to planar float 48 kHz

  TOpusStreamDecoder = class
  private
    FChannels: Integer;
    FStreamChannels: Integer;
    FCelt: TCeltDecoder;
    FSilk: TSilkDecoder;
    FSilkCtl: TSilkDecControl;
    FMode: Integer;
    FPrevMode: Integer; // -1 = none yet
    FBandwidth: Integer;
    FFrameSize: Integer;
    FPrevRedundancy: Boolean;
    FLastPacketDuration: Integer;
    FPcmSilk: TArray<SmallInt>;
    function DecodeFrame(Data: PByte; Len: Integer; const PCM: array of PSingle; FrameSize: Integer): Integer;
    procedure SmoothFade(In1, In2, OutP: array of PSingle; Offset1, Offset2, OffsetOut, Overlap: Integer);
  public
    constructor Create(AChannels: Integer);
    destructor Destroy; override;
    // Decode one packet (TOC + frames) into Output (allocated here).
    // Returns samples per channel, 0 for an empty packet, < 0 on error.
    function DecodePacket(Data: PByte; Len: Integer; out Output: TAudioBuffer): Integer;
    // Conceal LostSamples (multiple of 120) samples
    function DecodeLost(LostSamples: Integer; out Output: TAudioBuffer): Integer;
    property Channels: Integer read FChannels;
    property LastMode: Integer read FMode;
  end;

implementation

function AudioBufferCreate(Channels, Frames: Integer): TAudioBuffer;
var
  i: Integer;
begin
  SetLength(Result, Channels);
  for i := 0 to Channels - 1 do
    SetLength(Result[i], Frames);
end;

// ---------------------------------------------------------------------------
// TOpusStreamDecoder
// ---------------------------------------------------------------------------

constructor TOpusStreamDecoder.Create(AChannels: Integer);
begin
  inherited Create;
  if AChannels > 2 then
    AChannels := 2;
  if AChannels < 1 then
    AChannels := 1;
  FChannels := AChannels;
  FStreamChannels := AChannels;
  FCelt := TCeltDecoder.Create(AChannels);
  FSilk := TSilkDecoder.Create;
  FPrevMode := -1;
  FMode := -1;
  FFrameSize := 960;
  FPrevRedundancy := False;
  SetLength(FPcmSilk, 2 * 3 * OPUS_F20); // up to 60 ms stereo
  FillChar(FSilkCtl, SizeOf(FSilkCtl), 0);
  FSilkCtl.NChannelsAPI := AChannels;
end;

destructor TOpusStreamDecoder.Destroy;
begin
  FSilk.Free;
  FCelt.Free;
  inherited;
end;

// out = w*in2 + (1-w)*in1 over Overlap samples, w = window^2
procedure TOpusStreamDecoder.SmoothFade(In1, In2, OutP: array of PSingle; Offset1, Offset2, OffsetOut, Overlap: Integer);
var
  c, i: Integer;
  W: Single;
begin
  for c := 0 to FChannels - 1 do
    for i := 0 to Overlap - 1 do
    begin
      W := CELT_WINDOW120[i] * CELT_WINDOW120[i];
      OutP[c][OffsetOut + i] := W * In2[c][Offset2 + i] + (1 - W) * In1[c][Offset1 + i];
    end;
end;

function TOpusStreamDecoder.DecodeFrame(Data: PByte; Len: Integer; const PCM: array of PSingle; FrameSize: Integer): Integer;
var
  Rd: TEcDec;
  c, i: Integer;
  AudioSize: Integer;
  Mode, Bandwidth: Integer;
  Transition: Boolean;
  StartBand: Integer;
  Redundancy: Boolean;
  RedundancyBytes: Integer;
  CeltToSilk: Integer;
  EndBand: Integer;
  CeltRet: Integer;
  SilkFrameSize, DecodedSamples, LostFlag: Integer;
  PcmTransition: array[0..1] of TArray<Single>;
  Redundant: array[0..1] of TArray<Single>;
  TransPtrs, RedPtrs, PcmPtrs: array[0..1] of PSingle;
  Silence: array[0..1] of Byte;
  Ret: Integer;
  CeltFrame: Integer;
begin
  if Len <= 1 then
    Data := nil;
  if FrameSize < OPUS_F2_5 then
    Exit(-2);
  FrameSize := Min(FrameSize, 48000 div 25 * 3);
  if Data = nil then
    FrameSize := Min(FrameSize, FFrameSize);

  if Data <> nil then
  begin
    AudioSize := FFrameSize;
    Mode := FMode;
    Bandwidth := FBandwidth;
    EcDecInit(Rd, Data, Len);
  end
  else
  begin
    AudioSize := FrameSize;
    if FPrevRedundancy then
      Mode := OPUS_MODE_CELT
    else
      Mode := FPrevMode;
    Bandwidth := -1;
    if Mode < 0 then
    begin
      for c := 0 to FChannels - 1 do
        for i := 0 to AudioSize - 1 do
          PCM[c][i] := 0;
      Exit(AudioSize);
    end;
    if AudioSize > OPUS_F20 then
    begin
      i := 0;
      while i < AudioSize do
      begin
        PcmPtrs[0] := PCM[0] + i;
        PcmPtrs[1] := PCM[Min(1, FChannels - 1)] + i;
        Ret := DecodeFrame(nil, 0, PcmPtrs, Min(AudioSize - i, OPUS_F20));
        if Ret < 0 then
          Exit(Ret);
        Inc(i, Ret);
      end;
      Exit(FrameSize);
    end
    else if AudioSize < OPUS_F20 then
    begin
      if AudioSize > OPUS_F10 then
        AudioSize := OPUS_F10
      else if (Mode <> OPUS_MODE_SILK) and (AudioSize > OPUS_F5) and (AudioSize < OPUS_F10) then
        AudioSize := OPUS_F5;
    end;
  end;

  for c := 0 to 1 do
  begin
    PcmPtrs[c] := PCM[Min(c, FChannels - 1)];
  end;

  Transition :=
    (Data <> nil)
    and (FPrevMode >= 0)
    and (((Mode = OPUS_MODE_CELT) and (FPrevMode <> OPUS_MODE_CELT) and (not FPrevRedundancy))
    or ((Mode <> OPUS_MODE_CELT) and (FPrevMode = OPUS_MODE_CELT)));
  if Transition then
  begin
    for c := 0 to FChannels - 1 do
    begin
      SetLength(PcmTransition[c], OPUS_F5);
      TransPtrs[c] := @PcmTransition[c][0];
    end;
    if FChannels = 1 then
      TransPtrs[1] := TransPtrs[0];
  end;
  if Transition and (Mode = OPUS_MODE_CELT) then
    DecodeFrame(nil, 0, TransPtrs, Min(OPUS_F5, AudioSize));

  if AudioSize > FrameSize then
    Exit(-1)
  else
    FrameSize := AudioSize;

  // ---- SILK ----
  if Mode <> OPUS_MODE_CELT then
  begin
    if FPrevMode = OPUS_MODE_CELT then
      FSilk.Reset;
    FSilkCtl.NChannelsAPI := FChannels;
    FSilkCtl.PayloadSizeMs := Max(10, 1000 * AudioSize div 48000);
    if Data <> nil then
    begin
      FSilkCtl.NChannelsInternal := FStreamChannels;
      if Mode = OPUS_MODE_SILK then
      begin
        case Bandwidth of
          OPUS_BW_NARROWBAND:
            FSilkCtl.InternalSampleRate := 8000;
          OPUS_BW_MEDIUMBAND:
            FSilkCtl.InternalSampleRate := 12000;
        else
          FSilkCtl.InternalSampleRate := 16000;
        end;
      end
      else
        FSilkCtl.InternalSampleRate := 16000;
    end;
    if Data = nil then
      LostFlag := SILK_FLAG_PACKET_LOST
    else
      LostFlag := SILK_FLAG_DECODE_NORMAL;
    DecodedSamples := 0;
    repeat
      Ret :=
        FSilk
        .Decode(FSilkCtl, LostFlag, DecodedSamples = 0, Rd, @FPcmSilk[DecodedSamples * FChannels], SilkFrameSize);
      if Ret <> 0 then
      begin
        if LostFlag <> 0 then
        begin
          SilkFrameSize := FrameSize;
          for i := 0 to FrameSize * FChannels - 1 do
            FPcmSilk[i] := 0;
        end
        else
          Exit(-3);
      end;
      Inc(DecodedSamples, SilkFrameSize);
    until DecodedSamples >= FrameSize;
  end;

  StartBand := 0;
  Redundancy := False;
  RedundancyBytes := 0;
  CeltToSilk := 0;
  if (Mode <> OPUS_MODE_CELT)
    and (Data <> nil)
    and (EcTell(Rd) + 17 + 20 * Ord(Mode = OPUS_MODE_HYBRID) <= 8 * Len) then
  begin
    if Mode = OPUS_MODE_HYBRID then
      Redundancy := EcDecBitLogp(Rd, 12) <> 0
    else
      Redundancy := True;
    if Redundancy then
    begin
      CeltToSilk := EcDecBitLogp(Rd, 1);
      if Mode = OPUS_MODE_HYBRID then
        RedundancyBytes := Integer(EcDecUInt(Rd, 256)) + 2
      else
        RedundancyBytes := Len - ((EcTell(Rd) + 7) shr 3);
      Len := Len - RedundancyBytes;
      if Len * 8 < EcTell(Rd) then
      begin
        Len := 0;
        RedundancyBytes := 0;
        Redundancy := False;
      end;
      Rd.Storage := Rd.Storage - Cardinal(RedundancyBytes);
    end;
  end;
  if Mode <> OPUS_MODE_CELT then
    StartBand := 17;

  if Redundancy then
    Transition := False;

  if Transition and (Mode <> OPUS_MODE_CELT) then
    DecodeFrame(nil, 0, TransPtrs, Min(OPUS_F5, AudioSize));

  if Bandwidth >= 0 then
  begin
    case Bandwidth of
      OPUS_BW_NARROWBAND:
        EndBand := 13;
      OPUS_BW_MEDIUMBAND, OPUS_BW_WIDEBAND:
        EndBand := 17;
      OPUS_BW_SUPERWIDEBAND:
        EndBand := 19;
    else
      EndBand := 21;
    end;
    FCelt.EndBand := EndBand;
  end;
  FCelt.StreamChannels := FStreamChannels;

  if Redundancy then
  begin
    for c := 0 to FChannels - 1 do
    begin
      SetLength(Redundant[c], OPUS_F5);
      RedPtrs[c] := @Redundant[c][0];
    end;
    if FChannels = 1 then
      RedPtrs[1] := RedPtrs[0];
  end;

  // 5 ms redundant frame for CELT -> SILK
  if Redundancy and (CeltToSilk <> 0) then
  begin
    FCelt.StartBand := 0;
    FCelt.Decode(Data + Len, RedundancyBytes, RedPtrs, OPUS_F5, nil);
  end;

  FCelt.StartBand := StartBand;

  CeltRet := 0;
  if Mode <> OPUS_MODE_SILK then
  begin
    CeltFrame := Min(OPUS_F20, FrameSize);
    if (Mode <> FPrevMode) and (FPrevMode >= 0) and (not FPrevRedundancy) then
      FCelt.Reset;
    CeltRet := FCelt.Decode(Data, Len, PcmPtrs, CeltFrame, @Rd);
  end
  else
  begin
    for c := 0 to FChannels - 1 do
      for i := 0 to FrameSize - 1 do
        PCM[c][i] := 0;
    if (FPrevMode = OPUS_MODE_HYBRID) and not (Redundancy and (CeltToSilk <> 0) and FPrevRedundancy) then
    begin
      Silence[0] := $FF;
      Silence[1] := $FF;
      FCelt.StartBand := 0;
      FCelt.Decode(@Silence[0], 2, PcmPtrs, OPUS_F2_5, nil);
    end;
  end;

  if Mode <> OPUS_MODE_CELT then
    for c := 0 to FChannels - 1 do
      for i := 0 to FrameSize - 1 do
        PCM[c][i] := PCM[c][i] + FPcmSilk[i * FChannels + c] * (1.0 / 32768.0);

  // 5 ms redundant frame for SILK -> CELT
  if Redundancy and (CeltToSilk = 0) then
  begin
    FCelt.Reset;
    FCelt.StartBand := 0;
    FCelt.Decode(Data + Len, RedundancyBytes, RedPtrs, OPUS_F5, nil);
    SmoothFade(PCM, RedPtrs, PCM, FrameSize - OPUS_F2_5, OPUS_F2_5, FrameSize - OPUS_F2_5, OPUS_F2_5);
  end;
  if Redundancy and (CeltToSilk <> 0) and ((FPrevMode <> OPUS_MODE_SILK) or FPrevRedundancy) then
  begin
    for c := 0 to FChannels - 1 do
      for i := 0 to OPUS_F2_5 - 1 do
        PCM[c][i] := RedPtrs[c][i];
    SmoothFade(RedPtrs, PCM, PCM, OPUS_F2_5, OPUS_F2_5, OPUS_F2_5, OPUS_F2_5);
  end;
  if Transition then
  begin
    if AudioSize >= OPUS_F5 then
    begin
      for c := 0 to FChannels - 1 do
        for i := 0 to OPUS_F2_5 - 1 do
          PCM[c][i] := TransPtrs[c][i];
      SmoothFade(TransPtrs, PCM, PCM, OPUS_F2_5, OPUS_F2_5, OPUS_F2_5, OPUS_F2_5);
    end
    else
      SmoothFade(TransPtrs, PCM, PCM, 0, 0, 0, OPUS_F2_5);
  end;

  FPrevMode := Mode;
  FPrevRedundancy := Redundancy and (CeltToSilk = 0);
  if CeltRet < 0 then
    Exit(CeltRet);
  Result := AudioSize;
end;

function TOpusStreamDecoder.DecodePacket(Data: PByte; Len: Integer; out Output: TAudioBuffer): Integer;
var
  Info: TOpusPacketInfo;
  i, Total, Off, Ret: Integer;
  Ptrs: array[0..1] of PSingle;
begin
  Output := nil;
  if (Data = nil) or (Len <= 0) then
    Exit(0);
  if not OpusParsePacket(Data, Len, Info) then
    Exit(-4);
  Total := Info.NumFrames * Info.TOC.FrameSamples;
  if Total > 5760 then
    Exit(-4);
  FMode := Info.TOC.Mode;
  FBandwidth := Info.TOC.Bandwidth;
  FFrameSize := Info.TOC.FrameSamples;
  if Info.TOC.Stereo then
    FStreamChannels := 2
  else
    FStreamChannels := 1;
  Output := AudioBufferCreate(FChannels, Total);
  Off := 0;
  for i := 0 to Info.NumFrames - 1 do
  begin
    Ptrs[0] := @Output[0][Off];
    if FChannels = 2 then
      Ptrs[1] := @Output[1][Off]
    else
      Ptrs[1] := Ptrs[0];
    Ret := DecodeFrame(Data + Info.FrameOffsets[i], Info.FrameSizes[i], Ptrs, Info.TOC.FrameSamples);
    if Ret < 0 then
      Exit(Ret);
    Inc(Off, Info.TOC.FrameSamples);
  end;
  FLastPacketDuration := Total;
  Result := Total;
end;

function TOpusStreamDecoder.DecodeLost(LostSamples: Integer; out Output: TAudioBuffer): Integer;
var
  Ptrs: array[0..1] of PSingle;
  Count, Ret: Integer;
begin
  Output := AudioBufferCreate(FChannels, LostSamples);
  Count := 0;
  while Count < LostSamples do
  begin
    Ptrs[0] := @Output[0][Count];
    if FChannels = 2 then
      Ptrs[1] := @Output[1][Count]
    else
      Ptrs[1] := Ptrs[0];
    Ret := DecodeFrame(nil, 0, Ptrs, LostSamples - Count);
    if Ret <= 0 then
      Exit(Ret);
    Inc(Count, Ret);
  end;
  Result := Count;
end;

// ---------------------------------------------------------------------------
end.

