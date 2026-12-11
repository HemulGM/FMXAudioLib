unit FMXAudio.Sources.OggPCM;

interface

uses
  System.SysUtils, System.Classes, FMXAudio.Types, FMXAudio.Sources,
  FMXAudio.Codec.OggPageReader;

type
  TOggPCMAudioSource = class(TInterfacedObject, IAudioSource, IAudioSourceCancellation)
  private
    FStream: TStream;
    FStreaming: Boolean;
    FReader: TOggPageReader;
    FRate, FChannels, FFormat, FWidth, FSignificant, FMaxFrames, FExtra: Integer;
    FTotal, FTarget, FCursor: Int64;
    FPacket: TBytes;
    FOffset, FPacketFrames, FStorageBits: Integer;
    FLegacy, FChunked, FUnsigned, FIEC: Boolean;
    FCancel: TAudioCancelCheck;
    FOutputChannels: Integer;
    FMatrix, FOverride: TArray<TArray<Double>>;
    procedure Headers;
    function Sample(Offset: Integer): SmallInt;
    function ChannelMap(const Data: TBytes; out Matrix: TArray<TArray<Double>>; out Exact: Boolean): Boolean;
    procedure DefaultMap;
    procedure SetMatrix(const Matrix: TArray<TArray<Double>>);
  public
    constructor Create(Stream: TStream; LastGranule: Int64; const Matrix: TArray<TArray<Double>> = nil);
    destructor Destroy; override;
    function ReadFrame(out Frame: TAudioFrame): Boolean;
    procedure Seek(Time: Int64);
    function GetDuration: Int64;
    procedure SetCancellation(const Check: TAudioCancelCheck);
  end;

implementation

uses
  System.Math, System.Generics.Collections, FMXAudio.Codec.OggTypes;

function BE(const Data: TBytes; Offset, Bytes: Integer): Cardinal;
var
  i: Integer;
begin
  if (Offset < 0) or (Offset > Length(Data) - Bytes) then
    raise EPlayerFormat.Create('Truncated Ogg PCM header');
  Result := 0;
  for i := 0 to Bytes - 1 do
    Result := (Result shl 8) or Data[Offset + i];
end;

constructor TOggPCMAudioSource.Create(Stream: TStream; LastGranule: Int64; const Matrix: TArray<TArray<Double>>);
begin
  inherited Create;
  FStream := Stream;
  FStreaming := LastGranule < 0;
  FTotal := LastGranule;
  if FStreaming then
    FTotal := Int64(1) shl 50;
  SetLength(FOverride, Length(Matrix));
  for var c := 0 to High(Matrix) do
    FOverride[c] := Copy(Matrix[c]);
  if FTotal < 0 then
    raise EPlayerFormat.Create('Ogg PCM duration is missing');
  FReader := TOggPageReader.Create(FStream);
  Headers;
end;

destructor TOggPCMAudioSource.Destroy;
begin
  FReader.Free;
  inherited
end;

procedure TOggPCMAudioSource.SetMatrix(const Matrix: TArray<TArray<Double>>);
begin
  if not (Length(Matrix) in [1, 2]) then
    raise EArgumentException.Create('PCM channel matrix needs one or two output rows');
  for var Row in Matrix do
  begin
    if Length(Row) <> FChannels then
      raise EArgumentException.Create('PCM matrix width must equal the stored channel count');
    for var v in Row do
      if IsNan(v) or IsInfinite(v) or (Abs(v) > 1E9) then
        raise EArgumentException.Create('Invalid PCM mixing coefficient');
  end;
  FMatrix := Matrix;
  FOutputChannels := Length(Matrix);
end;

function TOggPCMAudioSource.ChannelMap(const Data: TBytes; out Matrix: TArray<TArray<Double>>; out Exact: Boolean): Boolean;
var
  ID, Kind, Physical: Cardinal;
  Stride, At: Integer;
  Key: UInt64;
  Gain, L, R: Double;
  Used: TDictionary<UInt64, Boolean>;
  Channels: TArray<Boolean>;
  Logical: TDictionary<Cardinal, Boolean>;

  function Route(Value: Cardinal; out Left, Right: Double): Boolean;
  const
    ROOT_HALF = 0.7071067811865475244;
  begin
    Result := True;
    Left := 0;
    Right := 0;
    case Value of
      0, 12, 16, 18:
        Left := 1;
      1, 13, 17, 19:
        Right := 1;
      $100, $102:
        begin
          Left := ROOT_HALF;
          Right := ROOT_HALF
        end;
      $b00:
        ;
      $901:
        begin
          Left := ROOT_HALF;
          Right := ROOT_HALF
        end;
      $902:
        begin
          Left := ROOT_HALF;
          Right := -ROOT_HALF
        end;
      $900, $903..$90f, $a01, $a02:
        begin
          Exact := False
        end;
      2..11, 14, 15, 20, 21, $400, $401:
        begin
          Exact := False;
          if Odd(Value) then
            Right := 1
          else
            Left := 1
        end;
      $101:
        begin
          Left := 1;
          Right := 1
        end; // mid/side sum/difference
      $200:
        begin
          Exact := False;
          Left := 10 * ROOT_HALF;
          Right := Left
        end;
      $201..$206:
        begin
          Exact := False;
          if Odd(Value) then
            Left := 10 * ROOT_HALF
          else
            Right := 10 * ROOT_HALF
        end;
      $300..$30d, $600..$603:
        begin
          Exact := False;
          if Odd(Value) then
            Right := ROOT_HALF
          else
            Left := ROOT_HALF
        end;
      $500..$502:
        begin
          Exact := False;
          Left := 0.5;
          Right := 0.5
        end;
      $700, $702, $705:
        begin
          Exact := False;
          Left := 0.5;
          Right := 0.5
        end;
      $701, $704:
        begin
          Exact := False;
          Left := ROOT_HALF
        end;
      $703, $706:
        begin
          Exact := False;
          Right := ROOT_HALF
        end;
    else
      Result := False
    end;
  end;

begin
  Result := False;
  Matrix := nil;
  Exact := True;
  if (Length(Data) < 8) or (BE(Data, 4, 2) <> 0) then
    Exit;
  ID := BE(Data, 0, 4);
  if ID > 1 then
    Exit;
  Stride := 8;
  if ID = 1 then
    Stride := 12;
  if ((Length(Data) - 8) mod Stride <> 0) then
    Exit;
  SetLength(Matrix, 2, FChannels);
  SetLength(Channels, FChannels);
  Used := TDictionary<UInt64, Boolean>.Create;
  Logical := TDictionary<Cardinal, Boolean>.Create;
  try
    At := 8;
    while At < Length(Data) do
    begin
      Physical := BE(Data, At, 4);
      Kind := BE(Data, At + 4, 4);
      if Physical >= Cardinal(FChannels) then
        Exit;
      Key := (UInt64(Physical) shl 32) or Kind;
      Gain := 1;
      if ID = 1 then
        Gain := Integer(BE(Data, At + 8, 4)) / 65536.0;
      Inc(At, Stride);
      if ID = 0 then
      begin
        if Channels[Physical] or ((Kind <> $b00) and Logical.ContainsKey(Kind)) then
          Continue;
        Channels[Physical] := True;
        Logical.AddOrSetValue(Kind, True);
      end
      else if Used.ContainsKey(Key) then
        Continue;
      Used.AddOrSetValue(Key, True);
      if not Route(Kind, L, R) then
        Exit;
      Matrix[0][Physical] := Matrix[0][Physical] + Gain * L;
      Matrix[1][Physical] := Matrix[1][Physical] + Gain * R;
    end;
    Result := True;
  finally
    Used.Free;
    Logical.Free
  end;
end;

procedure TOggPCMAudioSource.DefaultMap;
const
  ROOT_HALF = $b504 / 65536.0;
begin
  FMatrix := nil;
  FOutputChannels := FChannels;
  if FLegacy or (FChannels <= 2) then
    Exit;
  SetLength(FMatrix, 2, FChannels);
  FOutputChannels := 2;
  if FChannels in [3, 4] then
  begin
    FMatrix[0][1] := ROOT_HALF;
    FMatrix[1][1] := ROOT_HALF;
    FMatrix[0][2] := ROOT_HALF;
    FMatrix[1][2] := -ROOT_HALF;
  end
  else if FChannels in [6, 7, 8] then
  begin
    FMatrix[0][0] := 1;
    FMatrix[1][1] := 1;
    FMatrix[0][2] := ROOT_HALF;
    FMatrix[1][2] := ROOT_HALF;
    FMatrix[0][3] := $71231 / 65536.0;
    FMatrix[1][3] := $71231 / 65536.0;
    FMatrix[0][4] := ROOT_HALF;
    FMatrix[1][5] := ROOT_HALF;
    if FChannels = 7 then
    begin
      FMatrix[0][6] := 0.5;
      FMatrix[1][6] := 0.5
    end;
    if FChannels = 8 then
    begin
      FMatrix[0][6] := $d744 / 65536.0;
      FMatrix[1][7] := $d744 / 65536.0
    end;
  end;
  // Other Draft 2 channel counts default to UNUSED, as specified by the draft.
end;

procedure TOggPCMAudioSource.Headers;
var
  P: TOggPacket;
  i, Coding: Integer;
  HasMap, Selected, Exact, Supported: Boolean;
  Candidate, Fallback: TArray<TArray<Double>>;
const
  MAGIC: AnsiString = 'PCM     ';
begin
  if (FReader.ReadPacket(P) <> OrrPacket) or (P.Length < 16) then
    raise EPlayerFormat.Create('Missing Ogg PCM header');
  FIEC := False;
  FLegacy := (P.Data[0] = 0) and (P.Data[1] = Ord('P')) and (P.Data[2] = Ord('C')) and (P.Data[3] = Ord('M'));
  if FLegacy then
  begin
    if P.Data[4] <> 1 then
      raise EPlayerUnsupported.Create('Unsupported legacy Ogg PCM version');
    FExtra := P.Data[6];
    FChannels := P.Data[7];
    if FChannels = 0 then
      FChannels := 256;
    FChunked := (BE(P.Data, 8, 2) and $8000) <> 0;
    FFormat := BE(P.Data, 10, 2);
    FRate := BE(P.Data, 12, 4);
    FStorageBits := 0;
    FUnsigned := False;
    Coding := FFormat shr 6;
    case Coding of
      0, 1:
        begin
          FUnsigned := (FFormat shr 6) = 1
        end;
      2:
        ;
      3:
        begin
          if (FFormat and $3c) <> 16 then
            raise EPlayerUnsupported.Create('Legacy 24-bit IEC958 packing is not specified');
          FIEC := True;
        end;
      4:
        FFormat := $10;
      5:
        FFormat := $11;
      8, 9:
        begin
          FUnsigned := (FFormat shr 6) = 9;
          FStorageBits := 24
        end;
      10, 11:
        begin
          FUnsigned := (FFormat shr 6) = 11;
          FStorageBits := 20
        end;
      12, 13:
        begin
          FUnsigned := (FFormat shr 6) = 13;
          FStorageBits := 18
        end;
    else
      raise EPlayerUnsupported.Create('Legacy Ogg PCM coding is not specified for raw PCM')
    end;
    if not (Coding in [4, 5]) then
    begin
      i := FFormat and 3;
      if i = 3 then
        i := 1; // Delphi targets are little endian.
      case FFormat and $3c of
        4:
          FWidth := 1;
        8:
          FWidth := 2;
        12:
          FWidth := 3;
        16:
          FWidth := 4;
        32:
          FWidth := 8;
      else
        raise EPlayerFormat.Create('Invalid legacy PCM sample size')
      end;
      if FStorageBits = 0 then
        FStorageBits := FWidth * 8;
      if (FFormat shr 6) = 2 then
      begin
        if FWidth = 4 then
          FFormat := $20
        else if FWidth = 8 then
          FFormat := $22
        else
          raise EPlayerFormat.Create('Invalid legacy float size');
      end
      else
        case FWidth of
          1:
            if FUnsigned then
              FFormat := 1
            else
              FFormat := 0;
          2:
            FFormat := 2;
          3:
            FFormat := 4;
          4:
            FFormat := 6;
        else
          raise EPlayerFormat.Create('Invalid legacy integer size')
        end;
      if (FWidth > 1) and (i = 2) then
        Inc(FFormat);
    end;
    FSignificant := 0;
    FMaxFrames := MaxInt;
  end
  else
  begin
    if P.Length < 28 then
      raise EPlayerFormat.Create('Truncated Ogg PCM header');
    for i := 1 to 8 do
      if P.Data[i - 1] <> Ord(MAGIC[i]) then
        raise EPlayerFormat.Create('Invalid Ogg PCM magic');
    if BE(P.Data, 8, 2) <> 0 then
      raise EPlayerUnsupported.Create('Unsupported Ogg PCM major version');
    FFormat := BE(P.Data, 12, 4);
    FRate := BE(P.Data, 16, 4);
    FSignificant := P.Data[20];
    FChannels := P.Data[21];
    FMaxFrames := BE(P.Data, 22, 2);
    if FMaxFrames = 0 then
      FMaxFrames := 65536;
    FExtra := BE(P.Data, 24, 4);
  end;
  if (FRate <= 0) or (FRate > 655350) or (FChannels = 0) or (FExtra < 0) or (FExtra > 1000000) then
    raise EPlayerFormat.Create('Invalid Ogg PCM configuration');
  case FFormat of
    0, 1, $10, $11:
      FWidth := 1;
    2, 3:
      FWidth := 2;
    4, 5:
      FWidth := 3;
    6, 7, $20, $21:
      FWidth := 4;
    $22, $23:
      FWidth := 8;
  else
    raise EPlayerUnsupported.CreateFmt('Unknown Ogg PCM format $%x', [FFormat])
  end;
  if FSignificant > FWidth * 8 then
    raise EPlayerFormat.Create('Invalid Ogg PCM significant bits');
  if not FLegacy then
    if FReader.ReadPacket(P) <> OrrPacket then
      raise EPlayerFormat.Create('Missing Ogg PCM comments');
  HasMap := False;
  Selected := False;
  FMatrix := nil;
  Fallback := nil;
  FOutputChannels := FChannels;
  for i := 1 to FExtra do
  begin
    if FReader.ReadPacket(P) <> OrrPacket then
      raise EPlayerFormat.Create('Missing Ogg PCM extra header');
    if not FLegacy and (P.Length >= 4) and (BE(P.Data, 0, 4) <= 1) then
    begin
      HasMap := True;
      Supported := ChannelMap(P.Data, Candidate, Exact);
      if Supported and not Selected then
        if Exact then
        begin
          SetMatrix(Candidate);
          Selected := True
        end
        else if Length(Fallback) = 0 then
          Fallback := Candidate;
    end;
  end;
  if not Selected then
    if Length(Fallback) > 0 then
      SetMatrix(Fallback)
    else if HasMap and (Length(FOverride) = 0) then
      raise EPlayerUnsupported.Create('Ogg PCM contains no usable channel mapping')
    else
      DefaultMap;
  if Length(FOverride) > 0 then
    SetMatrix(FOverride);
end;

function TOggPCMAudioSource.Sample(Offset: Integer): SmallInt;
var
  Raw: UInt64;
  FloatBits: Cardinal;
  V: Int64;
  B, i, Seg: Integer;
  X: Double;
  F: Single;
  BigEndian: Boolean;
begin
  B := FPacket[Offset];
  case FFormat of
    0:
      begin
        if B >= 128 then
          Dec(B, 256);
        Exit(B * 256)
      end;
    1:
      Exit((B - 128) * 256);
    $10:
      begin
        B := (not B) and 255;
        V := ((B and 15) * 8 + $84) shl ((B shr 4) and 7);
        if (B and $80) <> 0 then
          Exit($84 - V)
        else
          Exit(V - $84);
      end;
    $11:
      begin
        B := B xor $55;
        V := (B and 15) * 16;
        Seg := (B shr 4) and 7;
        if Seg = 0 then
          Inc(V, 8)
        else
        begin
          Inc(V, $108);
          if Seg > 1 then
            V := V shl (Seg - 1)
        end;
        if (B and $80) <> 0 then
          Exit(V)
        else
          Exit(-V);
      end;
  end;
  BigEndian := Odd(FFormat);
  Raw := 0;
  for i := 0 to FWidth - 1 do
    if BigEndian then
      Raw := (Raw shl 8) or FPacket[Offset + i]
    else
      Raw := Raw or (UInt64(FPacket[Offset + i]) shl (i * 8));
  if FIEC then
  begin
    if (Raw and $10000000) <> 0 then
      raise EPlayerFormat.Create('IEC958 subframe marks invalid PCM');
    Exit(SmallInt(Word(Raw shr 12))); // 24-bit LPCM occupies IEC60958 time slots 4..27.
  end;
  if FFormat >= $20 then
  begin
    if FWidth = 4 then
    begin
      FloatBits := Cardinal(Raw);
      Move(FloatBits, F, 4);
      X := F
    end
    else
      Move(Raw, X, 8);
    if IsNan(X) or IsInfinite(X) then
      raise EPlayerFormat.Create('Invalid Ogg PCM floating sample');
    Exit(Round(EnsureRange(X * 32768, -32768.0, 32767.0)));
  end;
  if (FSignificant > 0) and (FSignificant < FWidth * 8) then
    if (Raw and ((UInt64(1) shl (FWidth * 8 - FSignificant)) - 1)) <> 0 then
      raise EPlayerFormat.Create('Nonzero Ogg PCM padding bits');
  V := Raw;
  if FLegacy then
  begin
    Raw := Raw and ((UInt64(1) shl FStorageBits) - 1);
    V := Raw;
    if FUnsigned then
      Dec(V, Int64(1) shl (FStorageBits - 1))
    else if (Raw and (UInt64(1) shl (FStorageBits - 1))) <> 0 then
      Dec(V, Int64(1) shl FStorageBits);
    if V < 0 then
      V := not ((not V) shr (FStorageBits - 16))
    else
      V := V shr (FStorageBits - 16);
    Exit(V);
  end;
  if (Raw and (UInt64(1) shl (FWidth * 8 - 1))) <> 0 then
    Dec(V, Int64(1) shl (FWidth * 8));
  if V < 0 then
    V := not ((not V) shr (FWidth * 8 - 16))
  else
    V := V shr (FWidth * 8 - 16);
  Result := V;
end;

function TOggPCMAudioSource.GetDuration: Int64;
begin
  Result := RescaleTime(FTotal, FRate, PLAYER_TIME_BASE)
end;

procedure TOggPCMAudioSource.SetCancellation(const Check: TAudioCancelCheck);
begin
  FCancel := Check
end;

procedure TOggPCMAudioSource.Seek(Time: Int64);
begin
  FTarget := RescaleTime(EnsureRange(Time, Int64(0), GetDuration), PLAYER_TIME_BASE, FRate);
  if Time >= GetDuration then
    FTarget := FTotal;
  FreeAndNil(FReader);
  FStream.Position := 0;
  FReader := TOggPageReader.Create(FStream);
  Headers;
  FCursor := 0;
  FOffset := 0;
  FPacket := nil;
end;

function TOggPCMAudioSource.ReadFrame(out Frame: TAudioFrame): Boolean;
var
  P: TOggPacket;
  Status: TOggReadResult;
  Available, Skip, Count, i, Ch, SampleOffset: Integer;
  Sum: Double;
begin
  Frame := Default(TAudioFrame);
  if FTarget >= FTotal then
    Exit(False);
  repeat
    if Assigned(FCancel) and FCancel() then
      raise EAudioReadCancelled.Create('PCM read cancelled');
    if FOffset >= Length(FPacket) then
    begin
      Status := FReader.ReadPacket(P);
      if Status = OrrEndOfStream then
      begin
        if FCursor <> FTotal then
          raise EPlayerFormat.Create('Ogg PCM granule mismatch');
        Exit(False)
      end;
      if Status <> OrrPacket then
        raise EPlayerFormat.Create('Invalid Ogg PCM packet');
      if (P.Length mod (FWidth * FChannels) <> 0) or (P.Length div (FWidth * FChannels) > FMaxFrames) then
        raise EPlayerFormat.Create('Invalid Ogg PCM frame alignment');
      if FStreaming and P.IsEOS then
        FTotal := P.GranulePos;
      FPacket := P.Data;
      FOffset := 0;
      FPacketFrames := Length(FPacket) div (FWidth * FChannels);
      if Length(FPacket) = 0 then
        Continue;
    end;
    Available := (Length(FPacket) - FOffset) div (FWidth * FChannels);
    Skip := Min(Int64(Available), Max(Int64(0), FTarget - FCursor));
    Inc(FOffset, Skip * FWidth * FChannels);
    Inc(FCursor, Skip);
    Dec(Available, Skip);
    if Available = 0 then
      Continue;
    Count := Min(1024, Available);
    if Count > FTotal - FCursor then
      raise EPlayerFormat.Create('Ogg PCM exceeds final granule');
    Frame.SampleRate := FRate;
    Frame.Channels := FOutputChannels;
    Frame.SamplePosition := FCursor;
    Frame.PTS := RescaleTime(FCursor, FRate, PLAYER_TIME_BASE);
    Frame.Frames := Count;
    SetLength(Frame.Samples, Count * FOutputChannels);
    for i := 0 to Length(Frame.Samples) - 1 do
    begin
      if Length(FMatrix) = 0 then
      begin
        if FChunked then
          SampleOffset :=
            ((i mod FChannels) * FPacketFrames + FOffset div (FWidth * FChannels) + i div FChannels) * FWidth
        else
          SampleOffset := FOffset + i * FWidth;
        Frame.Samples[i] := Sample(SampleOffset);
      end
      else
      begin
        Sum := 0;
        for Ch := 0 to FChannels - 1 do
        begin
          if FChunked then
            SampleOffset := (Ch * FPacketFrames + FOffset div (FWidth * FChannels) + i div FOutputChannels) * FWidth
          else
            SampleOffset := FOffset + (i div FOutputChannels * FChannels + Ch) * FWidth;
          Sum := Sum + Sample(SampleOffset) * FMatrix[i mod FOutputChannels][Ch];
        end;
        Frame.Samples[i] := Round(EnsureRange(Sum, -32768.0, 32767.0));
      end;
    end;
    Inc(FCursor, Count);
    Inc(FOffset, Count * FChannels * FWidth);
    Exit(True);
  until False;
end;

end.

