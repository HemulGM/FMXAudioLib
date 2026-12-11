unit FMXAudio.Opus.Packet;

// Packet framing from RFC 6716 section 3; no external codec dependencies.

interface

uses
  System.SysUtils, FMXAudio.Types;

type
  TOpusConfig = record
    Channels, PreSkip, GainQ8, MappingFamily, Streams, CoupledStreams: Integer;
    InputRate: Cardinal;
    AmbisonicChannels: Integer;
    Mapping: TBytes;
    Demixing: TArray<SmallInt>; // RFC 8486: column-major Q15 matrix.
  end;

  TOpusMode = (Silk, Hybrid, Celt);

  TOpusPacket = record
    Mode: TOpusMode;
    Stereo: Boolean;
    Config, FrameCount, FrameSamples, TotalSamples, Padding: Integer;
    Offsets, Sizes: array[0..47] of Integer;
  end;

function ParseOpusConfig(const Data: TBytes): TOpusConfig;

function ParseOpusPacket(const Data: TBytes): TOpusPacket;
// Convert one self-delimited multistream subpacket to ordinary RFC 6716 framing.

function ExtractOpusSubpacket(const Data: TBytes; Offset: Integer; SelfDelimited: Boolean; out Next: Integer): TBytes;

implementation

function ParseOpusConfig(const Data: TBytes): TOpusConfig;
var
  i, V, K, Order: Integer;
  ValidChannels: Boolean;
begin
  if (Length(Data) < 11) or (Data[0] <> 0) then
    raise EPlayerFormat.Create('Invalid dOps version/size');
  Result := Default(TOpusConfig);
  Result.Channels := Data[1];
  if Result.Channels = 0 then
    raise EPlayerFormat.Create('Opus has no channels');
  Result.PreSkip := Data[2] * 256 + Data[3];
  Result.InputRate := (Cardinal(Data[4]) shl 24) or (Cardinal(Data[5]) shl 16) or (Cardinal(Data[6]) shl 8) or Data[7];
  V := Data[8] * 256 + Data[9];
  if V >= 32768 then
    Dec(V, 65536);
  Result.GainQ8 := V;
  Result.MappingFamily := Data[10];
  if Result.MappingFamily = 0 then
  begin
    if (Result.Channels > 2) or (Length(Data) <> 11) then
      raise EPlayerFormat.Create('Invalid Opus family zero mapping');
    Result.Streams := 1;
    Result.CoupledStreams := Result.Channels - 1;
    SetLength(Result.Mapping, Result.Channels);
    for i := 0 to Result.Channels - 1 do
      Result.Mapping[i] := i;
  end
  else
  begin
    if Length(Data) < 13 then
      raise EPlayerFormat.Create('Truncated Opus stream counts');
    Result.Streams := Data[11];
    Result.CoupledStreams := Data[12];
    if (Result.Streams = 0)
      or (Result.CoupledStreams > Result.Streams)
      or (Result.Streams + Result.CoupledStreams > 255) then
      raise EPlayerFormat.Create('Invalid Opus stream counts');
    if not (Result.MappingFamily in [1, 2, 3, 255]) then
      raise EPlayerUnsupported.CreateFmt('Unknown Opus mapping family %d', [Result.MappingFamily]);
    if (Result.MappingFamily = 1) and (Result.Channels > 8) then
      raise EPlayerFormat.Create('Invalid Opus Vorbis channel count');
    if Result.MappingFamily in [2, 3] then
    begin
      ValidChannels := False;
      for Order := 1 to 15 do
        if (Result.Channels = Order * Order) or (Result.Channels = Order * Order + 2) then
        begin
          ValidChannels := True;
          Result.AmbisonicChannels := Order * Order
        end;
      if not ValidChannels then
        raise EPlayerFormat.Create('Invalid Opus Ambisonics channel count');
    end;
    if Result.MappingFamily = 3 then
    begin
      K := Result.Streams + Result.CoupledStreams;
      if (Length(Data) <> 13 + 2 * K * Result.Channels) or (Length(Data) > 65017) then
        raise EPlayerFormat.Create('Invalid Opus demixing matrix size');
      SetLength(Result.Demixing, K * Result.Channels);
      for i := 0 to High(Result.Demixing) do
        Result.Demixing[i] := SmallInt(Word(Data[13 + i * 2]) or (Word(Data[14 + i * 2]) shl 8));
    end
    else
    begin
      if Length(Data) <> 13 + Result.Channels then
        raise EPlayerFormat.Create('Invalid Opus channel mapping size');
      Result.Mapping := Copy(Data, 13, Result.Channels);
      for i := 0 to Result.Channels - 1 do
        if (Result.Mapping[i] <> 255) and (Result.Mapping[i] >= Result.Streams + Result.CoupledStreams) then
          raise EPlayerFormat.Create('Invalid Opus channel index');
    end;
  end;
end;

function ParseOpusPacket(const Data: TBytes): TOpusPacket;
const
  SILK_SAMPLES: array[0..3] of Integer = (480, 960, 1920, 2880);
var
  Position, Limit, Code, Control, i, N, Total, B: Integer;
  VBR: Boolean;

  function ReadByte: Integer;
  begin
    if Position >= Limit then
      raise EPlayerFormat.Create('Truncated Opus packet');
    Result := Data[Position];
    Inc(Position);
  end;

  function ReadSize: Integer;
  begin
    Result := ReadByte;
    if Result >= 252 then
      Result := Result + 4 * ReadByte
  end;

begin
  Result := Default(TOpusPacket);
  Position := 0;
  Limit := Length(Data);
  B := ReadByte;
  Result.Config := B shr 3;
  Result.Stereo := B and 4 <> 0;
  Code := B and 3;
  if Result.Config < 12 then
  begin
    Result.Mode := TOpusMode.Silk;
    Result.FrameSamples := SILK_SAMPLES[Result.Config and 3]
  end
  else if Result.Config < 16 then
  begin
    Result.Mode := TOpusMode.Hybrid;
    Result.FrameSamples := 480 shl (Result.Config and 1)
  end
  else
  begin
    Result.Mode := TOpusMode.Celt;
    Result.FrameSamples := 120 shl (Result.Config and 3)
  end;
  Result.FrameCount := 1;
  VBR := False;
  case Code of
    1:
      Result.FrameCount := 2;
    2:
      begin
        Result.FrameCount := 2;
        VBR := True
      end;
    3:
      begin
        Control := ReadByte;
        Result.FrameCount := Control and 63;
        VBR := Control and 128 <> 0;
        if Control and 64 <> 0 then
        begin
          repeat
            B := ReadByte;
            if B = 255 then
              N := 254
            else
              N := B;
            if N > Limit - Position then
              raise EPlayerFormat.Create('Opus padding exceeds packet');
            Dec(Limit, N);
            Inc(Result.Padding, N);
          until B <> 255;
        end;
      end;
  end;
  if (Result.FrameCount < 1) or (Result.FrameCount > 48) or (Result.FrameCount * Result.FrameSamples > 5760) then
    raise EPlayerFormat.Create('Invalid Opus packet duration');
  Total := 0;
  if VBR then
  begin
    for i := 0 to Result.FrameCount - 2 do
    begin
      N := ReadSize;
      Result.Sizes[i] := N;
      Inc(Total, N)
    end;
    Result.Sizes[Result.FrameCount - 1] := Limit - Position - Total;
  end
  else
  begin
    N := Limit - Position;
    if N mod Result.FrameCount <> 0 then
      raise EPlayerFormat.Create('Invalid Opus CBR frame lengths');
    for i := 0 to Result.FrameCount - 1 do
      Result.Sizes[i] := N div Result.FrameCount;
  end;
  for i := 0 to Result.FrameCount - 1 do
  begin
    N := Result.Sizes[i];
    if (N < 0) or (N > 1275) or (N > Limit - Position) then
      raise EPlayerFormat.Create('Invalid Opus frame size');
    Result.Offsets[i] := Position;
    Inc(Position, N);
  end;
  if Position <> Limit then
    raise EPlayerFormat.Create('Opus payload size mismatch');
  Result.TotalSamples := Result.FrameCount * Result.FrameSamples;
end;

function ExtractOpusSubpacket(const Data: TBytes; Offset: Integer; SelfDelimited: Boolean; out Next: Integer): TBytes;
var
  At, Count, Code, Control, Padding, i, N, Total, OutAt, HeaderLength: Integer;
  VBR: Boolean;
  Sizes: array[0..47] of Integer;
  TOC: Byte;

  function ReadByte: Integer;
  begin
    if At >= Length(Data) then
      raise EPlayerFormat.Create('Truncated Opus multistream packet');
    Result := Data[At];
    Inc(At);
  end;

  function ReadSize: Integer;
  begin
    Result := ReadByte;
    if Result >= 252 then
      Result := Result + 4 * ReadByte
  end;

  procedure WriteSize(Value: Integer);
  begin
    if Value < 252 then
    begin
      Result[OutAt] := Value;
      Inc(OutAt)
    end
    else
    begin
      N := 252 + (Value and 3);
      Result[OutAt] := N;
      Result[OutAt + 1] := (Value - N) div 4;
      Inc(OutAt, 2)
    end;
  end;

begin
  if not SelfDelimited then
  begin
    Result := Copy(Data, Offset, Length(Data) - Offset);
    ParseOpusPacket(Result);
    Next := Length(Data);
    Exit
  end;
  At := Offset;
  TOC := ReadByte;
  Code := TOC and 3;
  Count := 1;
  VBR := False;
  Padding := 0;
  case Code of
    1:
      Count := 2;
    2:
      begin
        Count := 2;
        VBR := True
      end;
    3:
      begin
        Control := ReadByte;
        Count := Control and 63;
        VBR := (Control and 128) <> 0;
        if (Control and 64) <> 0 then
          repeat
            N := ReadByte;
            if N = 255 then
              Inc(Padding, 254)
            else
              Inc(Padding, N)
          until N <> 255;
      end;
  end;
  if (Count < 1) or (Count > 48) then
    raise EPlayerFormat.Create('Invalid Opus multistream frame count');
  if VBR then
    for i := 0 to Count - 2 do
      Sizes[i] := ReadSize;
  N := ReadSize;
  if VBR then
    Sizes[Count - 1] := N
  else
    for i := 0 to Count - 1 do
      Sizes[i] := N;
  Total := 0;
  HeaderLength := 2;
  for i := 0 to Count - 1 do
  begin
    if Sizes[i] > 1275 then
      raise EPlayerFormat.Create('Invalid Opus multistream frame size');
    Inc(Total, Sizes[i]);
    if i < Count - 1 then
      if Sizes[i] < 252 then
        Inc(HeaderLength)
      else
        Inc(HeaderLength, 2);
  end;
  if (Total > Length(Data) - At) or (Padding > Length(Data) - At - Total) then
    raise EPlayerFormat.Create('Truncated Opus subpacket payload');
  Next := At + Total + Padding;
  SetLength(Result, HeaderLength + Total);
  Result[0] := (TOC and $fc) or 3;
  Result[1] := 128 or Count;
  OutAt := 2;
  for i := 0 to Count - 2 do
    WriteSize(Sizes[i]);
  if Total > 0 then
    Move(Data[At], Result[OutAt], Total);
  ParseOpusPacket(Result);
end;

end.

