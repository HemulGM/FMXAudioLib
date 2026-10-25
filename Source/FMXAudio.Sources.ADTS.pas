unit FMXAudio.Sources.ADTS;

interface

uses
  System.SysUtils, System.Classes, FMXAudio.Types, FMXAudio.Sources,
  FMXAudio.AAC;

type
  TADTSAudioSource = class(TInterfacedObject, IAudioSource, IAudioSourceCancellation)
  private
    type
      TEntry = record
        Offset: Int64;
        Size, Blocks: Integer;
        HasCRC: Boolean;
        HeaderCRC, Crc: Word
      end;
  private
    FStream: TStream;
    FIndex: TArray<TEntry>;
    FDecoder: TAACDecoder;
    FRate, FChannels, FChannelConfig, FProfile, FCursor, FBlock: Integer;
    FSampleCount, FSampleCursor, FTarget: Int64;
    FPayload: TBytes;
    FPayloadPosition: Integer;
    FCancel: TAudioCancelCheck;
    procedure BuildIndex;
  public
    constructor Create(Stream: TStream);
    destructor Destroy; override;
    function ReadFrame(out Frame: TAudioFrame): Boolean;
    procedure Seek(Time: Int64);
    function GetDuration: Int64;
    procedure SetCancellation(const Check: TAudioCancelCheck);
  end;

implementation

uses
  System.Math, System.Generics.Collections, FMXAudio.Bitstream;

const
  RATES: array[0..12] of Integer =
    (96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350);

constructor TADTSAudioSource.Create(Stream: TStream);
begin
  inherited Create;
  if Stream = nil then
    raise EArgumentNilException.Create('ADTS stream is nil');
  FStream := Stream;
  FDecoder := TAACDecoder.Create;
  BuildIndex;
  Seek(0);
end;

destructor TADTSAudioSource.Destroy;
begin
  FDecoder.Free;
  inherited
end;

procedure TADTSAudioSource.BuildIndex;
var
  Entries: TList<TEntry>;
  E: TEntry;
  H: array[0..9] of Byte;
  Start, TagSize: Int64;
  i, Length, HeaderSize, Profile, Index, Channels: Integer;
  Bytes: TBytes;
  Bits: TBitReader;
  Positions: array[0..3] of Integer;
  Previous, Next, Tag, Blocks: Integer;
  HeaderCRC, StoredCRC: Word;
begin
  FStream.Position := 0;
  while FStream.Size - FStream.Position >= 10 do
  begin
    Start := FStream.Position;
    FStream.ReadBuffer(H, 10);
    if (H[0] <> Ord('I')) or (H[1] <> Ord('D')) or (H[2] <> Ord('3')) then
    begin
      FStream.Position := Start;
      Break
    end;
    if not (H[3] in [2..4]) then
      raise EPlayerUnsupported.Create('Unsupported ID3 version');
    TagSize := 0;
    for i := 6 to 9 do
    begin
      if H[i] >= 128 then
        raise EPlayerFormat.Create('Invalid ID3 size');
      TagSize := (TagSize shl 7) or H[i];
    end;
    if (H[3] = 4) and ((H[5] and $10) <> 0) then
      Inc(TagSize, 10);
    if TagSize > FStream.Size - FStream.Position then
      raise EPlayerFormat.Create('Truncated ID3 tag');
    FStream.Position := FStream.Position + TagSize;
  end;
  Entries := TList<TEntry>.Create;
  try
    while FStream.Position < FStream.Size do
    begin
      Start := FStream.Position;
      if FStream.Size - Start < 7 then
        raise EPlayerFormat.Create('Truncated ADTS header');
      FStream.ReadBuffer(H, 7);
      if (H[0] <> $FF) or ((H[1] and $F6) <> $F0) then
        raise EPlayerFormat.Create('Invalid ADTS sync/layer');
      Profile := (H[2] shr 6) + 1;
      Index := (H[2] shr 2) and 15;
      Channels := ((H[2] and 1) shl 2) or (H[3] shr 6);
      if Index > High(RATES) then
        raise EPlayerUnsupported.Create('ADTS rate/PCE configuration is not supported');
      Length := ((H[3] and 3) shl 11) or (H[4] shl 3) or (H[5] shr 5);
      Blocks := (H[6] and 3) + 1;
      HeaderSize := 7;
      if (H[1] and 1) = 0 then
        HeaderSize := 7 + 2 * Blocks;
      if (Length <= HeaderSize) or (Length > FStream.Size - Start) then
        raise EPlayerFormat.Create('Truncated/invalid ADTS frame');
      SetLength(Bytes, Length);
      Move(H[0], Bytes[0], 7);
      FStream.ReadBuffer(Bytes[7], Length - 7);
      HeaderCRC := $FFFF;
      StoredCRC := 0;
      if (H[1] and 1) = 0 then
      begin
        HeaderCRC := AACCRC16(Bytes, 0, (HeaderSize - 2) * 8, $FFFF);
        StoredCRC := (Word(Bytes[HeaderSize - 2]) shl 8) or Bytes[HeaderSize - 1];
        if (Blocks > 1) and (HeaderCRC <> StoredCRC) then
          raise EPlayerFormat.Create('ADTS header CRC mismatch');
      end;
      if Entries.Count = 0 then
      begin
        FChannelConfig := Channels;
        FProfile := Profile;
        if Channels = 0 then
        begin
          Bits.Init(Copy(Bytes, HeaderSize, Length - HeaderSize));
          if Bits.ReadBits(3) <> 5 then
            raise EPlayerFormat.Create('ADTS channel configuration zero requires a PCE');
          Channels := ReadAACProgramConfig(Bits, Index, Tag);
        end;
        FDecoder.ConfigureADTS(Profile, Index, FChannelConfig, Copy(Bytes, HeaderSize, Length - HeaderSize));
        FRate := RATES[Index];
        FChannels := Channels;
      end
      else if (RATES[Index] <> FRate) or (Channels <> FChannelConfig) or (Profile <> FProfile) then
        raise EPlayerUnsupported.Create('ADTS format changes are not supported');
      E := Default(TEntry);
      E.HasCRC := (H[1] and 1) = 0;
      if E.HasCRC and (Blocks > 1) then
      begin
        for i := 0 to Blocks - 2 do
          Positions[i] := (Integer(Bytes[7 + 2 * i]) shl 8) or Bytes[8 + 2 * i];
        Positions[Blocks - 1] := Length - HeaderSize;
        Previous := 0;
        for i := 0 to Blocks - 1 do
        begin
          Next := Positions[i];
          if (Next <= Previous + 2) or (Next > Length - HeaderSize) then
            raise EPlayerFormat.Create('Invalid ADTS raw block position');
          E.Offset := Start + HeaderSize + Previous;
          E.Size := Next - Previous - 2;
          E.Blocks := 1;
          E.HeaderCRC := $FFFF;
          E.Crc := (Word(Bytes[HeaderSize + Next - 2]) shl 8) or Bytes[HeaderSize + Next - 1];
          Entries.Add(E);
          Previous := Next;
        end;
      end
      else
      begin
        E.Offset := Start + HeaderSize;
        E.Size := Length - HeaderSize;
        E.Blocks := Blocks;
        E.HeaderCRC := HeaderCRC;
        E.Crc := StoredCRC;
        Entries.Add(E);
      end;
      Inc(FSampleCount, Blocks * 1024);
      if Entries.Count > 10000000 then
        raise EPlayerUnsupported.Create('Too many ADTS frames');
      FStream.Position := Start + Length;
    end;
    if Entries.Count = 0 then
      raise EPlayerFormat.Create('ADTS has no frames');
    FIndex := Entries.ToArray;
  finally
    Entries.Free
  end;
end;

function TADTSAudioSource.GetDuration: Int64;
begin
  Result := RescaleTime(FSampleCount, FRate, PLAYER_TIME_BASE)
end;

procedure TADTSAudioSource.Seek(Time: Int64);
begin
  FTarget := EnsureRange(Time, Int64(0), GetDuration);
  FCursor := 0;
  FBlock := 0;
  FSampleCursor := 0;
  FPayload := nil;
  FPayloadPosition := 0;
  FDecoder.Reset;
end;

procedure TADTSAudioSource.SetCancellation(const Check: TAudioCancelCheck);
begin
  FCancel := Check
end;

function TADTSAudioSource.ReadFrame(out Frame: TAudioFrame): Boolean;
var
  Packet: TMediaPacket;
  First, Used: Integer;
  Target: Int64;
begin
  Frame := Default(TAudioFrame);
  if FTarget >= GetDuration then
    Exit(False);
  while True do
  begin
    if Assigned(FCancel) and FCancel() then
      raise EAudioReadCancelled.Create('ADTS read cancelled');
    if FDecoder.Receive(Frame) then
    begin
      Target := RescaleTime(FTarget, PLAYER_TIME_BASE, Frame.SampleRate);
      First := EnsureRange(Target - Frame.SamplePosition, Int64(0), Int64(Frame.Frames));
      if First = Frame.Frames then
        Continue;
      if First > 0 then
      begin
        Frame.Samples := Copy(Frame.Samples, First * Frame.Channels, (Frame.Frames - First) * Frame.Channels);
        Inc(Frame.SamplePosition, First);
        Dec(Frame.Frames, First);
        Frame.PTS := RescaleTime(Frame.SamplePosition, Frame.SampleRate, PLAYER_TIME_BASE);
      end;
      Exit(True);
    end;
    if FCursor >= System.Length(FIndex) then
      Exit(False);
    if FBlock = 0 then
    begin
      SetLength(FPayload, FIndex[FCursor].Size);
      FStream.Position := FIndex[FCursor].Offset;
      FStream.ReadBuffer(FPayload[0], System.Length(FPayload));
      FPayloadPosition := 0;
    end;
    Packet := Default(TMediaPacket);
    Packet.Data := Copy(FPayload, FPayloadPosition, System.Length(FPayload) - FPayloadPosition);
    Packet.SourcePTS := FSampleCursor;
    Packet.SourceTimeScale := FRate;
    Packet.PTS := RescaleTime(FSampleCursor, FRate, PLAYER_TIME_BASE);
    FDecoder.Send(Packet);
    if FIndex[FCursor].HasCRC and (FDecoder.ProtectedCRC(FIndex[FCursor].HeaderCRC) <> FIndex[FCursor].Crc) then
      raise EPlayerFormat.Create('ADTS raw block CRC mismatch');
    Used := FDecoder.PacketBytesConsumed;
    if (Used <= 0) or (Used > System.Length(FPayload) - FPayloadPosition) then
      raise EPlayerFormat.Create('Invalid ADTS raw block');
    Inc(FPayloadPosition, Used);
    Inc(FSampleCursor, 1024);
    Inc(FBlock);
    if FBlock = FIndex[FCursor].Blocks then
    begin
      if FPayloadPosition <> System.Length(FPayload) then
        raise EPlayerFormat.Create('Trailing ADTS raw data');
      FBlock := 0;
      Inc(FCursor);
    end;
  end;
end;

initialization
  TAudioSourceRegistry.RegisterFormat(
    'AAC/ADTS',
    function(const Header: TBytes): Boolean
    begin
      Result := (System.Length(Header) >= 2) and (Header[0] = $FF) and ((Header[1] and $F6) = $F0)
    end,
    function(Stream: TStream): IAudioSource
    begin
      Result := TADTSAudioSource.Create(Stream)
    end);

end.

