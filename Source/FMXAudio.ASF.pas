unit FMXAudio.ASF;

interface

uses
  System.SysUtils, System.Classes, FMXAudio.Types, FMXAudio.Streams;

type
  TASFReader = class
  private
    type
      TAudioObject = record
        Ranges: TArray<TAudioStreamRange>;
        Size: Integer;
        Time: Int64;
      end;
  private
    FStream: TStream;
    FWaveFormat: TBytes;
    FObjects: TArray<TAudioObject>;
    FStreamID, FPacketSize, FSpan, FSpreadPacket, FSpreadChunk: Integer;
    FPreroll: Int64;
    procedure Parse;
  public
    constructor Create(Stream: TStream);
    function ReadPacket(Index: Integer): TMediaPacket;
    function PacketCount: Integer;
    property WaveFormat: TBytes read FWaveFormat;
  end;

implementation

uses
  System.Math, System.Generics.Collections;

const
  ASF_HEADER: TGUID = '{75B22630-668E-11CF-A6D9-00AA0062CE6C}';
  ASF_DATA: TGUID = '{75B22636-668E-11CF-A6D9-00AA0062CE6C}';
  ASF_FILE: TGUID = '{8CABDCA1-A947-11CF-8EE4-00C00C205365}';
  ASF_STREAM: TGUID = '{B7DC0791-A9B7-11CF-8EE6-00C00C205365}';
  ASF_AUDIO: TGUID = '{F8699E40-5B4D-11CF-A8FD-00805F5C442B}';
  ASF_SPREAD: TGUID = '{BFC3CD50-618F-11CF-8BB2-00AA00B4E220}';
  WAVE_SUBTYPE_BASE: TGUID = '{00000000-0000-0010-8000-00AA00389B71}';
  ASF_ENCRYPTION: TGUID = '{2211B3FB-BD23-11D2-B4B7-00A0C955FC6E}';

function LE(const Data: TBytes; Offset, Bytes: Integer): UInt64;
var
  i: Integer;
begin
  if (Offset < 0) or (Bytes < 0) or (Offset > Length(Data) - Bytes) then
    raise EPlayerFormat.Create('Truncated ASF field');
  Result := 0;
  for i := 0 to Bytes - 1 do
    Result := Result or (UInt64(Data[Offset + i]) shl (8 * i));
end;

function GUIDAt(const Data: TBytes; Offset: Integer): TGUID;
begin
  if (Offset < 0) or (Offset > Length(Data) - 16) then
    raise EPlayerFormat.Create('Truncated ASF GUID');
  Move(Data[Offset], Result, 16);
end;

constructor TASFReader.Create(Stream: TStream);
begin
  inherited Create;
  FStream := Stream;
  FStreamID := -1;
  FSpan := 1;
  Parse
end;

function TASFReader.PacketCount: Integer;
begin
  Result := Length(FObjects)
end;

procedure TASFReader.Parse;
var
  Header, Data, Packet: TBytes;
  ID, TypeID, ECID, SubType: TGUID;
  HeaderEnd, ObjectStart, ObjectEnd, ObjectSize, DataEnd, PacketStart, PacketEnd: Int64;
  Number, i, Flags, TypeSize, ECSize, StreamFlags, Position, Padding, Declared, Payloads, PayloadLengthType, Properties, PayloadFlags, StreamNumber, ObjNumber, ObjOffset, Replicated, PayloadSize, PayloadEnd, Expected, Received, PendingObject, PTS, Delta, At, SubSize, Correction, TypeCode: Integer;
  Pending: TAudioObject;
  Objects: TList<TAudioObject>;

  function ReadBytes(Count: Integer): TBytes;
  begin
    SetLength(Result, Count);
    if Count > 0 then
      FStream.ReadBuffer(Result[0], Count)
  end;

  function UIntField(Count: Integer): UInt64;
  begin
    Result := LE(Packet, Position, Count);
    Inc(Position, Count)
  end;

  function VarField(Kind: Integer): Integer;
  begin
    case Kind and 3 of
      0:
        Result := 0;
      1:
        Result := UIntField(1);
      2:
        Result := UIntField(2);
    else
      if LE(Packet, Position, 4) > MaxInt then
        raise EPlayerFormat.Create('ASF field exceeds limit');
      Result := UIntField(4);
    end;
  end;

  procedure AddRange(Offset, Count: Integer; Time: Int64; ObjectNumber, Total, Fragment: Integer);
  begin
    if Fragment = 0 then
    begin
      if Received <> Expected then
        raise EPlayerFormat.Create('Incomplete ASF audio object');
      Pending := Default(TAudioObject);
      Expected := Total;
      Received := 0;
      PendingObject := ObjectNumber;
      Pending.Time := Time;
      if (Total <= 0) or (Total > 16777216) then
        raise EPlayerUnsupported.Create('ASF audio object exceeds limit');
    end;
    if (ObjectNumber <> PendingObject) or (Fragment <> Received) or (Count > Expected - Received) then
      raise EPlayerFormat.Create('Discontinuous ASF audio fragments');
    Pending.Ranges := Pending.Ranges + [TAudioStreamRange.Create(PacketStart + Offset, Count)];
    Inc(Received, Count);
    if Received = Expected then
    begin
      Pending.Size := Received;
      Objects.Add(Pending);
      if Objects.Count > 10000000 then
        raise EPlayerUnsupported.Create('Too many ASF audio objects');
      Pending := Default(TAudioObject);
    end;
  end;

begin
  FStream.Position := 0;
  Header := ReadBytes(30);
  if not IsEqualGUID(GUIDAt(Header, 0), ASF_HEADER) then
    raise EPlayerFormat.Create('Invalid ASF header');
  HeaderEnd := LE(Header, 16, 8);
  Number := LE(Header, 24, 4);
  if (HeaderEnd < 30) or (HeaderEnd > FStream.Size) or (Number < 1) or (Number > 1000000) then
    raise EPlayerFormat.Create('Invalid ASF header size');
  for i := 0 to Number - 1 do
  begin
    ObjectStart := FStream.Position;
    Header := ReadBytes(24);
    ID := GUIDAt(Header, 0);
    ObjectSize := LE(Header, 16, 8);
    if (ObjectSize < 24) or (ObjectSize > HeaderEnd - ObjectStart) then
      raise EPlayerFormat.Create('Invalid ASF header object');
    ObjectEnd := ObjectStart + ObjectSize;
    if IsEqualGUID(ID, ASF_FILE) then
    begin
      if ObjectSize < 104 then
        raise EPlayerFormat.Create('Invalid ASF file properties');
      Data := ReadBytes(80);
      FPreroll := LE(Data, 56, 8);
      FPacketSize := LE(Data, 72, 4);
      if (FPacketSize < 16) or (FPacketSize > 16777216) then
        raise EPlayerUnsupported.Create('Invalid ASF packet size');
    end
    else if IsEqualGUID(ID, ASF_STREAM) then
    begin
      if ObjectSize < 78 then
        raise EPlayerFormat.Create('Invalid ASF stream properties');
      Data := ReadBytes(54);
      TypeID := GUIDAt(Data, 0);
      ECID := GUIDAt(Data, 16);
      TypeSize := LE(Data, 40, 4);
      ECSize := LE(Data, 44, 4);
      StreamFlags := LE(Data, 48, 2);
      if (TypeSize < 0) or (ECSize < 0) or (Int64(TypeSize) + ECSize > ObjectEnd - FStream.Position) then
        raise EPlayerFormat.Create('Invalid ASF type data');
      if IsEqualGUID(TypeID, ASF_AUDIO) and (FStreamID < 0) then
      begin
        if (StreamFlags and $8000) <> 0 then
          raise EPlayerUnsupported.Create('Encrypted ASF audio is not supported');
        FStreamID := StreamFlags and $7F;
        FWaveFormat := ReadBytes(TypeSize);
        if LE(FWaveFormat, 0, 2) = $fffe then
        begin
          if (Length(FWaveFormat) < 40) or (LE(FWaveFormat, 16, 2) < 22) then
            raise EPlayerFormat.Create('Truncated ASF extensible audio format');
          SubType := GUIDAt(FWaveFormat, 24);
          TypeCode := SubType.D1;
          SubType.D1 := 0;
          if (TypeCode < 0) or (TypeCode > $ffff) or not IsEqualGUID(SubType, WAVE_SUBTYPE_BASE) then
            raise EPlayerUnsupported.Create('Unknown ASF extensible codec GUID');
          Data := Copy(FWaveFormat, 40, Length(FWaveFormat) - 40);
          FWaveFormat := Copy(FWaveFormat, 0, 18) + Data;
          FWaveFormat[0] := TypeCode and 255;
          FWaveFormat[1] := TypeCode shr 8;
          FWaveFormat[16] := Length(Data) and 255;
          FWaveFormat[17] := Length(Data) shr 8;
        end;
        if IsEqualGUID(ECID, ASF_SPREAD) and (ECSize >= 7) then
        begin
          Data := ReadBytes(ECSize);
          FSpan := Data[0];
          FSpreadPacket := LE(Data, 1, 2);
          FSpreadChunk := LE(Data, 3, 2);
          if (FSpan > 1) and ((FSpreadChunk = 0) or (FSpreadPacket mod FSpreadChunk <> 0)) then
            raise EPlayerFormat.Create('Invalid ASF spread parameters');
        end;
      end;
    end
    else if IsEqualGUID(ID, ASF_ENCRYPTION) then
      raise EPlayerUnsupported.Create('ASF DRM is not supported');
    FStream.Position := ObjectEnd;
  end;
  if (FStreamID < 0) or (Length(FWaveFormat) < 18) or (FPacketSize = 0) then
    raise EPlayerFormat.Create('ASF has no configured audio stream');
  FStream.Position := HeaderEnd;
  DataEnd := 0;
  while FStream.Position < FStream.Size do
  begin
    ObjectStart := FStream.Position;
    Header := ReadBytes(24);
    ObjectSize := LE(Header, 16, 8);
    if (ObjectSize < 24) or (ObjectSize > FStream.Size - ObjectStart) then
      raise EPlayerFormat.Create('Invalid ASF data object');
    if IsEqualGUID(GUIDAt(Header, 0), ASF_DATA) then
    begin
      if ObjectSize < 50 then
        raise EPlayerFormat.Create('Truncated ASF data header');
      Data := ReadBytes(26);
      DataEnd := ObjectStart + ObjectSize;
      Break;
    end;
    FStream.Position := ObjectStart + ObjectSize;
  end;
  if DataEnd = 0 then
    raise EPlayerFormat.Create('ASF data object is missing');
  Expected := 0;
  Received := 0;
  PendingObject := -1;
  Pending := Default(TAudioObject);
  Objects := TList<TAudioObject>.Create;
  try
    while FStream.Position < DataEnd do
    begin
      PacketStart := FStream.Position;
      if DataEnd - PacketStart < FPacketSize then
        raise EPlayerFormat.Create('Truncated ASF packet');
      Packet := ReadBytes(FPacketSize);
      Position := 0;
      Correction := UIntField(1);
      if (Correction and $80) <> 0 then
      begin
        if (Correction and $70) <> 0 then
          raise EPlayerUnsupported.Create('Unsupported ASF error correction');
        Inc(Position, Correction and 15);
        Flags := UIntField(1);
      end
      else
        Flags := Correction;
      Properties := UIntField(1);
      Declared := VarField(Flags shr 5);
      VarField(Flags shr 1); // Consume the packet sequence field.
      Padding := VarField(Flags shr 3);
      if Declared = 0 then
        Declared := FPacketSize;
      if (Declared > FPacketSize) or (Padding > Declared) then
        raise EPlayerFormat.Create('Invalid ASF packet length');
      UIntField(4);
      UIntField(2); // send time and packet duration
      Payloads := 1;
      PayloadLengthType := 0;
      if (Flags and 1) <> 0 then
      begin
        PayloadFlags := UIntField(1);
        Payloads := PayloadFlags and 63;
        PayloadLengthType := PayloadFlags shr 6
      end;
      PacketEnd := Declared - Padding;
      for At := 0 to Payloads - 1 do
      begin
        StreamNumber := VarField(Properties shr 6) and $7F;
        ObjNumber := VarField(Properties shr 4);
        ObjOffset := VarField(Properties shr 2);
        Replicated := VarField(Properties);
        if Replicated > PacketEnd - Position then
          raise EPlayerFormat.Create('Invalid ASF replicated data');
        TypeSize := 0;
        PTS := 0;
        Delta := 0;
        if Replicated >= 8 then
        begin
          TypeSize := LE(Packet, Position, 4);
          PTS := LE(Packet, Position + 4, 4)
        end
        else if Replicated = 1 then
        begin
          Delta := Packet[Position];
          PTS := ObjOffset
        end
        else if Replicated <> 0 then
          raise EPlayerFormat.Create('Invalid ASF replication length');
        Inc(Position, Replicated);
        if (Flags and 1) <> 0 then
          PayloadSize := VarField(PayloadLengthType)
        else
          PayloadSize := PacketEnd - Position;
        if (PayloadSize < 0) or (PayloadSize > PacketEnd - Position) then
          raise EPlayerFormat.Create('ASF payload exceeds packet');
        PayloadEnd := Position + PayloadSize;
        if StreamNumber = FStreamID then
        begin
          if Replicated = 1 then
          begin
            while Position < PayloadEnd do
            begin
              SubSize := UIntField(1);
              if (SubSize = 0) or (SubSize > PayloadEnd - Position) then
                raise EPlayerFormat.Create('Truncated ASF compressed payload');
              AddRange(Position, SubSize, (Int64(PTS) - FPreroll) * 1000, ObjNumber, SubSize, 0);
              Inc(Position, SubSize);
              Inc(ObjNumber);
              Inc(PTS, Delta);
            end;
          end
          else
          begin
            if ObjOffset = 0 then
              if TypeSize = 0 then
                TypeSize := PayloadSize;
            AddRange(Position, PayloadSize, (Int64(PTS) - FPreroll) * 1000, ObjNumber, TypeSize, ObjOffset);
          end;
        end;
        Position := PayloadEnd;
      end;
    end;
    if Received <> Expected then
      raise EPlayerFormat.Create('Truncated final ASF media object');
    FObjects := Objects.ToArray;
    if Length(FObjects) = 0 then
      raise EPlayerFormat.Create('ASF has no audio packets');
  finally
    Objects.Free
  end;
end;

function TASFReader.ReadPacket(Index: Integer): TMediaPacket;
var
  r: TAudioStreamRange;
  Offset, i, Source: Integer;
  Temp: TBytes;
begin
  if (Index < 0) or (Index >= Length(FObjects)) then
    raise EArgumentOutOfRangeException.Create('ASF packet index');
  Result := Default(TMediaPacket);
  Result.PTS := FObjects[Index].Time;
  SetLength(Result.Data, FObjects[Index].Size);
  Offset := 0;
  for r in FObjects[Index].Ranges do
  begin
    FStream.Position := r.Offset;
    FStream.ReadBuffer(Result.Data[Offset], Integer(r.Size));
    Inc(Offset, r.Size)
  end;
  if FSpan > 1 then
  begin
    Temp := Copy(Result.Data);
    for i := 0 to Length(Temp) - 1 do
    begin
      Source :=
        ((i div FSpreadChunk) mod FSpan) * FSpreadPacket
        + ((i div FSpreadChunk) div FSpan) * FSpreadChunk
        + i mod FSpreadChunk;
      if Source >= Length(Temp) then
        raise EPlayerFormat.Create('Invalid ASF spread data');
      Result.Data[i] := Temp[Source];
    end;
  end;
end;

end.

