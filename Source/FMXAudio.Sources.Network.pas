unit FMXAudio.Sources.Network;

interface

uses
  System.SysUtils,
  System.Classes,
  System.SyncObjs,
  System.Generics.Collections,
  FMXAudio.Types,
  FMXAudio.Sources,
  FMXAudio.Network,
  FMXAudio.HLS.Model;

type
  TNetworkReadResult = (Frame, Pending, Ended);

  IAudioNetworkSource = interface
    ['{E820FA03-5D9A-492E-84D4-C84C84C64B89}']
    function TryReadFrame(out Frame: TAudioFrame): TNetworkReadResult;
    function NetworkSnapshot: TAudioNetworkSnapshot;
    procedure Start;
    procedure Stop;
  end;

  TNetworkAudioSource = class(TInterfacedObject, IAudioSource, IAudioSourceCancellation, IAudioNetworkSource)
  private
    type
      TDecoderWorker = class(TThread)
      private
        FOwner: TNetworkAudioSource;
      protected
        procedure Execute; override;
      public
        constructor Create(Owner: TNetworkAudioSource);
      end;
  private
    FURL: string;
    FOptions: TAudioNetworkOptions;
    FLock: TCriticalSection;
    FStop, FChanged: TEvent;
    FInput: TAudioNetworkStream;
    FWorker: TDecoderWorker;
    FFrames: TList<TAudioFrame>;
    FReadIndex, FReadOffset: Integer;
    FPosition, FProduced: Int64;
    FDone, FBuffering: Boolean;
    FError: string;
    FCancel: TAudioCancelCheck;
    procedure Decode;
    procedure Push(const Frame: TAudioFrame);
  public
    constructor Create(const URL: string; const Options: TAudioNetworkOptions);
    destructor Destroy; override;
    procedure Start;
    procedure Stop;
    function NetworkSnapshot: TAudioNetworkSnapshot;
    function TryReadFrame(out Frame: TAudioFrame): TNetworkReadResult;
    function ReadFrame(out Frame: TAudioFrame): Boolean;
    procedure Seek(Time: Int64);
    function GetDuration: Int64;
    procedure SetCancellation(const Check: TAudioCancelCheck);
  end;

implementation

uses
  System.Math,
  System.StrUtils,
  FMXAudio.MP3.Types,
  FMXAudio.MP3.Frame,
  FMXAudio.MP3.BitStream,
  FMXAudio.MP3.Layer3,
  FMXAudio.AAC,
  FMXAudio.Bitstream,
  FMXAudio.Codec.OggPageReader,
  FMXAudio.Codec.OggTypes,
  FMXAudio.Sources.OggOpus,
  FMXAudio.Sources.OggSpeex,
  FMXAudio.Sources.OggPCM,
  FMXAudio.Sources.Compressed,
  FMXAudio.Sources.Convert;

const
  STREAM_SAMPLES = Int64(1) shl 50;
  OUTPUT_RATE = 48000;
  OUTPUT_CHANNELS = 2;
  AAC_RATES: array[0..12] of Integer =
      (96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350);

type
  TDownloadStream = class(TMemoryStream)
  private
    FStop: TEvent;
  public
    constructor Create(StopEvent: TEvent);
    function Read(var Buffer; Count: Longint): Longint; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
  end;

  // Only codec headers may be replayed. There is no ever-growing encoded cache.
  THeaderStream = class(TStream)
  private
    FInput: TStream;
    FCache: TBytes;
    FPosition, FForward: Int64;
    FEOF: Boolean;
    FFullReads: Boolean;
  protected
    function GetSize: Int64; override;
  public
    constructor Create(Input: TStream; const Prefix: TBytes = nil);
    function Read(var Buffer; Count: Longint): Longint; override;
    function Write(const Buffer; Count: Longint): Longint; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
    property FullReads: Boolean read FFullReads write FFullReads;
  end;

  TOggFLACStream = class(TStream)
  private
    FReader: TOggPageReader;
    FPacket: TBytes;
    FOffset: Integer;
    FFirst, FEnded: Boolean;
  public
    constructor Create(Input: TStream);
    destructor Destroy; override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Write(const Buffer; Count: Longint): Longint; override;
  end;

  TElementarySource = class(TInterfacedObject, IAudioSource)
  private
    FInput: TStream;
    FMP3: TMP3Layer3Decoder;
    FAAC: TAACDecoder;
    FADTS: Boolean;
    FReservoir, FPayload: TBytes;
    FPayloadOffset, FBlock, FBlocks, FRate, FProfile, FRateIndex, FChannels: Integer;
    FPosition: Int64;
    FCRC, FHeaderCRC: Word;
    FHasCRC, FConfigured: Boolean;
    FInfoChecked, FMP3Ended: Boolean;
    FTrimStart, FTrimEnd, FQueuedSamples: Integer;
    FMP3Frames: TQueue<TAudioFrame>;
    procedure ReadInfo(const Data: TBytes; Offset: Integer);
    function ReadMP3(out Frame: TAudioFrame): Boolean;
    function ReadAAC(out Frame: TAudioFrame): Boolean;
  public
    constructor Create(Input: TStream; ADTS: Boolean);
    destructor Destroy; override;
    function ReadFrame(out Frame: TAudioFrame): Boolean;
    procedure Seek(Time: Int64);
    function GetDuration: Int64;
  end;

  TSequentialSource = class(TInterfacedObject, IAudioSource)
  private
    FSource: IAudioSource;
    FFirst: TAudioFrame;
    FPosition: Int64;
  public
    constructor Create(const Source: IAudioSource; const First: TAudioFrame);
    function ReadFrame(out Frame: TAudioFrame): Boolean;
    procedure Seek(Time: Int64);
    function GetDuration: Int64;
  end;

constructor TDownloadStream.Create(StopEvent: TEvent);
begin
  inherited Create;
  FStop := StopEvent
end;

function TDownloadStream.Read(var Buffer; Count: Longint): Longint;
begin
  if FStop.WaitFor(0) = WrSignaled then
    raise EAbort.Create('Network download cancelled');
  Result := inherited Read(Buffer, Count);
end;

function TDownloadStream.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
begin
  if FStop.WaitFor(0) = WrSignaled then
    raise EAbort.Create('Network download cancelled');
  Result := inherited Seek(Offset, Origin);
end;

constructor THeaderStream.Create(Input: TStream; const Prefix: TBytes);
begin
  inherited Create;
  FInput := Input;
  FCache := Copy(Prefix);
  FForward := Length(Prefix);
  FFullReads := True;
end;

function THeaderStream.GetSize: Int64;
begin
  if (FInput is TAudioNetworkStream)
      and (TAudioNetworkStream(FInput).Snapshot.State = TAudioNetworkState.Completed)
      and (TAudioNetworkStream(FInput).Snapshot.EncodedBytes = 0) then
    FEOF := True;
  if (FInput is TOggFLACStream)
      and TOggFLACStream(FInput).FEnded
      and (TOggFLACStream(FInput).FOffset = Length(TOggFLACStream(FInput).FPacket)) then
    FEOF := True;
  if FEOF then
    Result := FForward
  else
    Result := STREAM_SAMPLES;
end;

function THeaderStream.Read(var Buffer; Count: Longint): Longint;
var
  ReadCount: Integer;
  function ReadSome(var Target; Desired: Integer): Integer;
  var
    CacheCount, OldLength: Integer;
  begin
    if FPosition < FForward then
    begin
      Result := Min(Int64(Desired), Length(FCache) - FPosition);
      if Result <= 0 then
        raise EStreamError.Create('Network header replay limit exceeded');
      Move(FCache[FPosition], Target, Result);
      Inc(FPosition, Result);
      Exit;
    end;
    Result := FInput.Read(Target, Desired);
    if Result = 0 then
      FEOF := True;
    OldLength := Length(FCache);
    CacheCount := Min(Result, 262144 - OldLength);
    if CacheCount > 0 then
    begin
      SetLength(FCache, OldLength + CacheCount);
      Move(Target, FCache[OldLength], CacheCount);
    end;
    Inc(FForward, Result);
    Inc(FPosition, Result);
  end;
begin
  if not FFullReads then
  begin
    if Count <= 0 then
      Exit(0);
    Exit(ReadSome(Buffer, Count));
  end;
  Result := 0;
  while Result < Count do
  begin
    ReadCount := ReadSome(PByte(@Buffer)[Result], Count - Result);
    if ReadCount = 0 then
      Break;
    Inc(Result, ReadCount);
  end;
end;

function THeaderStream.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
var
  Buffer: array[0..4095] of Byte;
  Count: Integer;
begin
  case Origin of
    SoBeginning: Result := Offset;
    SoCurrent: Result := FPosition + Offset;
    SoEnd: raise EStreamError.Create('Cannot seek from the end of a network stream');
  else
    raise EStreamError.Create('Invalid seek origin')
  end;
  if Result < 0 then
    raise EStreamError.Create('Negative stream seek');
  if (Result < FForward) and (Result > Length(FCache)) then
    raise EStreamError.Create('Network seek is outside the header replay cache');
  if Result <= FForward then
    FPosition := Result
  else
    while FPosition < Result do
    begin
      Count := Read(Buffer, Min(Int64(SizeOf(Buffer)), Result - FPosition));
      if Count = 0 then
        raise EReadError.Create('Truncated network metadata');
    end;
end;

function THeaderStream.Write(const Buffer; Count: Longint): Longint;
begin
  raise EWriteError.Create('Read-only stream')
end;

constructor TOggFLACStream.Create(Input: TStream);
begin
  inherited Create;
  FReader := TOggPageReader.Create(Input);
  FFirst := True
end;
destructor TOggFLACStream.Destroy;
begin
  FReader.Free;
  inherited
end;

function TOggFLACStream.Read(var Buffer; Count: Longint): Longint;
var
  Packet: TOggPacket;
  Status: TOggReadResult;
begin
  if Count <= 0 then
    Exit(0);
  while FOffset = Length(FPacket) do
  begin
    if FEnded then
      Exit(0);
    Status := FReader.ReadPacket(Packet);
    if Status <> OrrPacket then
      raise EPlayerFormat.Create('Truncated Ogg FLAC packet');
    FPacket := Packet.Data;
    FOffset := 0;
    if FFirst then
    begin
      if (Length(FPacket) < 13) or (FPacket[0] <> $7F) then
        raise EPlayerFormat.Create('Invalid Ogg FLAC mapping');
      FPacket := Copy(FPacket, 9, Length(FPacket) - 9);
      FFirst := False;
    end;
    FEnded := Packet.IsEOS;
  end;
  Result := Min(Count, Length(FPacket) - FOffset);
  Move(FPacket[FOffset], Buffer, Result);
  Inc(FOffset, Result);
end;

function TOggFLACStream.Write(const Buffer; Count: Longint): Longint;
begin
  raise EWriteError.Create('Read-only stream')
end;

constructor TElementarySource.Create(Input: TStream; ADTS: Boolean);
begin
  inherited Create;
  FInput := Input;
  FADTS := ADTS;
  if ADTS then
    FAAC := TAACDecoder.Create
  else
  begin
    FMP3 := TMP3Layer3Decoder.Create;
    FMP3Frames := TQueue<TAudioFrame>.Create;
  end;
end;

destructor TElementarySource.Destroy;
begin
  FMP3.Free;
  FMP3Frames.Free;
  FAAC.Free;
  inherited
end;

function TElementarySource.ReadFrame(out Frame: TAudioFrame): Boolean;
var
  Next: TAudioFrame;
  Keep: Integer;
begin
  Frame := Default(TAudioFrame);
  if FADTS then
    Result := ReadAAC(Frame)
  else
    while True do
    begin
      if (FMP3Frames.Count > 0) and (FMP3Ended or (FQueuedSamples - FMP3Frames.Peek.Frames >= FTrimEnd)) then
      begin
        Frame := FMP3Frames.Dequeue;
        Keep := Frame.Frames;
        if FMP3Ended then
          Keep := Min(Keep, Max(0, FQueuedSamples - FTrimEnd));
        Dec(FQueuedSamples, Frame.Frames);
        Frame.Frames := Keep;
        Frame.Samples := Copy(Frame.Samples, 0, Keep * Frame.Channels);
        if Keep > 0 then
          Exit(True);
      end
      else if FMP3Ended then
        Exit(False)
      else if ReadMP3(Next) then
      begin
        FMP3Frames.Enqueue(Next);
        Inc(FQueuedSamples, Next.Frames);
      end
      else
        FMP3Ended := True;
    end;
end;

procedure TElementarySource.ReadInfo(const Data: TBytes; Offset: Integer);
var
  Flags, Delay, Padding: Integer;
begin
  if Offset + 8 > Length(Data) then
    raise EPlayerFormat.Create('Truncated network Xing header');
  Flags := Data[Offset + 7] and 15;
  Inc(Offset, 8);
  if Flags and 1 <> 0 then
    Inc(Offset, 4);
  if Flags and 2 <> 0 then
    Inc(Offset, 4);
  if Flags and 4 <> 0 then
    Inc(Offset, 100);
  if Flags and 8 <> 0 then
    Inc(Offset, 4);
  if Offset > Length(Data) then
    raise EPlayerFormat.Create('Truncated network Xing fields');
  if Offset + 24 <= Length(Data) then
    if (TEncoding.ASCII.GetString(Data, Offset, 4) = 'LAME')
        or (TEncoding.ASCII.GetString(Data, Offset, 4) = 'Lavc')
        or (TEncoding.ASCII.GetString(Data, Offset, 4) = 'Lavf') then
    begin
      Delay := (Integer(Data[Offset + 21]) shl 4) or (Data[Offset + 22] shr 4);
      Padding := ((Integer(Data[Offset + 22]) and 15) shl 8) or Data[Offset + 23];
      if Delay + Padding > 0 then
      begin
        FTrimStart := Delay + 529;
        FTrimEnd := Max(0, Padding - 529)
      end;
    end;
end;

procedure TElementarySource.Seek(Time: Int64);
begin
  raise EPlayerUnsupported.Create('Live input cannot seek')
end;
function TElementarySource.GetDuration: Int64;
begin
  Result := 0
end;

function ReadExact(Stream: TStream; var Buffer; Count: Integer): Boolean;
var
  ReadCount, Total: Integer;
begin
  Total := 0;
  while Total < Count do
  begin
    ReadCount := Stream.Read(PByte(@Buffer)[Total], Count - Total);
    if ReadCount = 0 then
    begin
      if Total <> 0 then
        raise EReadError.Create('Truncated network packet');
      Exit(False);
    end;
    Inc(Total, ReadCount);
  end;
  Result := True;
end;

function TElementarySource.ReadMP3(out Frame: TAudioFrame): Boolean;
var
  Header: TMP3FrameHeader;
  Bytes, SideBytes, Main, Input: TBytes;
  Stream: TBytesStream;
  Bits: TMP3BitStream;
  Side: TMP3SideInfo;
  Left, Right: TArray<Single>;
  Offset, SideSize, Scanned, Sum, First: Integer;
  Valid: Boolean;
begin
  SetLength(Bytes, 4);
  Scanned := 0;
  while True do
  begin
    if not ReadExact(FInput, Bytes[0], 4) then
      Exit(False);
    if (Bytes[0] = Ord('T')) and (Bytes[1] = Ord('A')) and (Bytes[2] = Ord('G')) then
    begin
      SetLength(Bytes, 128);
      if not ReadExact(FInput, Bytes[4], 124) then
        raise EReadError.Create('Truncated ID3v1 tag');
      SetLength(Bytes, 4);
      Continue;
    end;
    repeat
      Stream := TBytesStream.Create(Bytes);
      try
        Valid := TMP3FrameParser.ParseHeader(Stream, Header)
      finally
        Stream.Free
      end;
      if Valid then
        Break;
      Inc(Scanned);
      if Scanned > 1024 * 1024 then
        raise EPlayerFormat.Create('No MPEG Layer III sync in network stream');
      Move(Bytes[1], Bytes[0], 3);
      if not ReadExact(FInput, Bytes[3], 1) then
        Exit(False);
    until False;
    if Header.Emphasis <> 0 then
      raise EPlayerUnsupported.Create('Radio MP3 emphasis is not supported');
    if (Header.FrameSize < 4) or (Header.FrameSize > 16384) then
      raise EPlayerFormat.Create('Invalid MP3 network frame size');
    SetLength(Bytes, Header.FrameSize);
    if not ReadExact(FInput, Bytes[4], Length(Bytes) - 4) then
      raise EReadError.Create('Truncated MP3 frame');
    TMP3FrameParser.ValidateCRC(Bytes, Header);
    Offset := 4;
    if HdrIsCrc(Header.Hdr) then
      Inc(Offset, 2);
    SideSize := TMP3FrameParser.SideInfoSize(Header);
    if Offset + SideSize > Length(Bytes) then
      raise EPlayerFormat.Create('Truncated network MP3 side information');
    if not FInfoChecked then
    begin
      FInfoChecked := True;
      if Length(Bytes) >= Offset + SideSize + 4 then
        if (TEncoding.ASCII.GetString(Bytes, Offset + SideSize, 4) = 'Xing')
            or (TEncoding.ASCII.GetString(Bytes, Offset + SideSize, 4) = 'Info') then
        begin
          ReadInfo(Bytes, Offset + SideSize);
          SetLength(Bytes, 4);
          Continue;
        end;
    end;
    SideBytes := Copy(Bytes, Offset, SideSize);
    Bits := TMP3BitStream.Create(SideBytes);
    try
      if not TMP3FrameParser.ParseSideInfo(Bits, Header, Side) then
        raise EPlayerFormat.Create('Invalid MP3 side information');
    finally
      Bits.Free
    end;
    Main := Copy(Bytes, Offset + SideSize, Length(Bytes) - Offset - SideSize);
    Input := nil;
    if Side.MainDataBegin <= Length(FReservoir) then
      Input := Copy(FReservoir, Length(FReservoir) - Side.MainDataBegin, Side.MainDataBegin) + Main;
    FReservoir := FReservoir + Main;
    if Length(FReservoir) > 511 then
      FReservoir := Copy(FReservoir, Length(FReservoir) - 511, 511);
    if Input = nil then
    begin
      // Joining a station midstream requires priming the MP3 bit reservoir.
      SetLength(Bytes, 4);
      Continue;
    end;
    Sum := 0;
    for var g := 0 to Ord(HdrTestMpeg1(Header.Hdr)) do
      for var c := 0 to Header.Channels - 1 do
        Inc(Sum, Side.Granules[g, c].Part23Length);
    if Sum > Length(Input) * 8 then
      raise EPlayerFormat.Create('Truncated MP3 network main data');
    SetLength(Input, Length(Input) + 16);
    FMP3.DecodeFrame(Header, Side, Input, 0, Left, Right);
    Frame.SampleRate := Header.SampleRate;
    Frame.Channels := Header.Channels;
    First := Min(FTrimStart, Length(Left));
    Dec(FTrimStart, First);
    Frame.Frames := Length(Left) - First;
    Frame.SamplePosition := FPosition + First;
    Frame.PTS := RescaleTime(Frame.SamplePosition, Frame.SampleRate, PLAYER_TIME_BASE);
    Inc(FPosition, Length(Left));
    if Frame.Frames = 0 then
    begin
      SetLength(Bytes, 4);
      Continue
    end;
    SetLength(Frame.Samples, Frame.Frames * Frame.Channels);
    for var i := 0 to Frame.Frames - 1 do
    begin
      Frame.Samples[i * Frame.Channels] := Round(EnsureRange(Left[First + i] * 32768.0, -32768.0, 32767.0));
      if Frame.Channels = 2 then
        Frame.Samples[i * 2 + 1] := Round(EnsureRange(Right[First + i] * 32768.0, -32768.0, 32767.0));
    end;
    Exit(True);
  end;
end;

function TElementarySource.ReadAAC(out Frame: TAudioFrame): Boolean;
var
  Header: array[0..6] of Byte;
  Bytes: TBytes;
  Size, HeaderSize, Profile, RateIndex, Channels, Used, Scanned: Integer;
  Packet: TMediaPacket;
begin
  while True do
  begin
    if FAAC.Receive(Frame) then
      Exit(True);
    if FBlock = FBlocks then
    begin
      if not ReadExact(FInput, Header, 7) then
        Exit(False);
      Scanned := 0;
      while (Header[0] <> $FF) or ((Header[1] and $F6) <> $F0) do
      begin
        Inc(Scanned);
        if Scanned > 1024 * 1024 then
          raise EPlayerFormat.Create('No ADTS sync in network stream');
        Move(Header[1], Header[0], 6);
        if not ReadExact(FInput, Header[6], 1) then
          Exit(False);
      end;
      Profile := (Header[2] shr 6) + 1;
      RateIndex := (Header[2] shr 2) and 15;
      Channels := ((Header[2] and 1) shl 2) or (Header[3] shr 6);
      Size := ((Header[3] and 3) shl 11) or (Header[4] shl 3) or (Header[5] shr 5);
      FBlocks := (Header[6] and 3) + 1;
      FHasCRC := (Header[1] and 1) = 0;
      HeaderSize := 7;
      if FHasCRC then
        Inc(HeaderSize, 2);
      if (RateIndex > 12) or (Size <= HeaderSize) then
        raise EPlayerFormat.Create('Invalid ADTS radio header');
      if FHasCRC and (FBlocks > 1) then
        raise EPlayerUnsupported.Create('Radio ADTS with multiple protected raw blocks is not supported');
      SetLength(Bytes, Size);
      Move(Header, Bytes[0], 7);
      if not ReadExact(FInput, Bytes[7], Size - 7) then
        raise EReadError.Create('Truncated ADTS radio frame');
      FHeaderCRC := AACCRC16(Bytes, 0, 56, $FFFF);
      if FHasCRC then
        FCRC := (Word(Bytes[7]) shl 8) or Bytes[8];
      FPayload := Copy(Bytes, HeaderSize, Size - HeaderSize);
      if not FConfigured then
      begin
        FAAC.ConfigureADTS(Profile, RateIndex, Channels, FPayload);
        FProfile := Profile;
        FRateIndex := RateIndex;
        FRate := AAC_RATES[RateIndex];
        FChannels := Channels;
        FConfigured := True;
      end
      else if (FProfile <> Profile) or (FRateIndex <> RateIndex) or (FChannels <> Channels) then
        raise EPlayerUnsupported.Create('ADTS format changed without reconnect');
      FBlock := 0;
      FPayloadOffset := 0;
    end;
    Packet := Default(TMediaPacket);
    Packet.Data := Copy(FPayload, FPayloadOffset, Length(FPayload) - FPayloadOffset);
    Packet.SourcePTS := FPosition;
    Packet.SourceTimeScale := FRate;
    Packet.PTS := RescaleTime(FPosition, FRate, PLAYER_TIME_BASE);
    FAAC.Send(Packet);
    Inc(FPosition, 1024);
    if FHasCRC and (FAAC.ProtectedCRC(FHeaderCRC) <> FCRC) then
      raise EPlayerFormat.Create('ADTS radio CRC mismatch');
    Used := FAAC.PacketBytesConsumed;
    if (Used <= 0) or (Used > Length(Packet.Data)) then
      raise EPlayerFormat.Create('Invalid ADTS raw block');
    Inc(FPayloadOffset, Used);
    Inc(FBlock);
    if (FBlock = FBlocks) and (FPayloadOffset <> Length(FPayload)) then
      raise EPlayerFormat.Create('Trailing ADTS data');
  end;
end;

constructor TSequentialSource.Create(const Source: IAudioSource; const First: TAudioFrame);
begin
  inherited Create;
  FSource := Source;
  FFirst := First
end;
function TSequentialSource.ReadFrame(out Frame: TAudioFrame): Boolean;
begin
  if FFirst.Frames > 0 then
  begin
    Frame := FFirst;
    FFirst := Default(TAudioFrame);
    Result := True
  end
  else
    Result := FSource.ReadFrame(Frame);
  if Result then
  begin
    Frame.SamplePosition := FPosition;
    Frame.PTS := RescaleTime(FPosition, Frame.SampleRate, PLAYER_TIME_BASE);
    Inc(FPosition, Frame.Frames);
  end;
end;
procedure TSequentialSource.Seek(Time: Int64);
begin
  raise EPlayerUnsupported.Create('Forward-only audio source')
end;
function TSequentialSource.GetDuration: Int64;
begin
  Result := 0
end;

constructor TNetworkAudioSource.TDecoderWorker.Create(Owner: TNetworkAudioSource);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FOwner := Owner
end;
procedure TNetworkAudioSource.TDecoderWorker.Execute;
begin
  FOwner.Decode
end;

constructor TNetworkAudioSource.Create(const URL: string; const Options: TAudioNetworkOptions);
begin
  inherited Create;
  Options.Validate;
  TAudioNetworkStream.ValidateURL(URL);
  FURL := URL;
  FOptions := Options;
  FLock := TCriticalSection.Create;
  FStop := TEvent.Create(nil, True, True, '');
  FChanged := TEvent.Create(nil, False, False, '');
  FFrames := TList<TAudioFrame>.Create;
  Start;
end;

destructor TNetworkAudioSource.Destroy;
begin
  Stop;
  FInput.Free;
  FFrames.Free;
  FChanged.Free;
  FStop.Free;
  FLock.Free;
  inherited;
end;

procedure TNetworkAudioSource.Start;
begin
  if FStop.WaitFor(0) <> WrSignaled then
    Exit;

  FreeAndNil(FInput);

  FFrames.Clear;
  FReadIndex := 0;
  FReadOffset := 0;
  FPosition := 0;
  FProduced := 0;
  FDone := False;
  FError := '';
  FBuffering := True;
  FStop.ResetEvent;

  FInput := TAudioNetworkStream.Create(FURL, FOptions);
  FWorker := TDecoderWorker.Create(Self);
  FWorker.Start;
end;

procedure TNetworkAudioSource.Stop;
begin
  if FStop = nil then
    Exit;

  FStop.SetEvent;
  FChanged.SetEvent;
  if FInput <> nil then
    FInput.Cancel;
  if FWorker <> nil then
  begin

    FWorker.WaitFor;

    FreeAndNil(FWorker)
  end;
end;

procedure TNetworkAudioSource.Push(const Frame: TAudioFrame);
var
  Item: TAudioFrame;
begin
  Item := Frame;
  while FStop.WaitFor(0) <> WrSignaled do
  begin
    FLock.Acquire;
    try
      if FProduced - FPosition < Int64(FOptions.MaxBufferMilliseconds) * OUTPUT_RATE div 1000 then
      begin
        Item.SamplePosition := FProduced;
        Item.PTS := RescaleTime(FProduced, OUTPUT_RATE, PLAYER_TIME_BASE);
        FFrames.Add(Item);
        Inc(FProduced, Frame.Frames);
        FChanged.SetEvent;
        Exit;
      end;
    finally
      FLock.Release
    end;
    FStop.WaitFor(5);
  end;
  raise EAbort.Create('Audio network stopped');
end;

function TNetworkAudioSource.NetworkSnapshot: TAudioNetworkSnapshot;
begin
  Result := FInput.Snapshot;
  FLock.Acquire;
  try
    Result.BufferedMilliseconds := (FProduced - FPosition) * 1000 div OUTPUT_RATE;
    Result.Buffering := FBuffering and not FDone;
    if FError <> '' then
    begin
      Result.LastError := FError;
      Result.State := TAudioNetworkState.Failed
    end;
  finally
    FLock.Release
  end;
end;

function TNetworkAudioSource.TryReadFrame(out Frame: TAudioFrame): TNetworkReadResult;
var
  RequiredBuffer: Integer;
  HLS: THLSStatus;
begin
  RequiredBuffer := FOptions.BufferMilliseconds;
  HLS := FInput.Snapshot.HLS;
  if HLS.LowLatency and (HLS.PartTargetMilliseconds > 0) then
    RequiredBuffer := Min(RequiredBuffer, Max(100, HLS.PartTargetMilliseconds * 2));
  Frame := Default(TAudioFrame);
  FLock.Acquire;
  try
    if FError <> '' then
      raise EPlayerError.Create(FError);
    if FStop.WaitFor(0) = WrSignaled then
      Exit(TNetworkReadResult.Ended);
    if FBuffering and not FDone and (FProduced - FPosition < Int64(RequiredBuffer) * OUTPUT_RATE div 1000) then
      Exit(TNetworkReadResult.Pending);
    if FReadIndex >= FFrames.Count then
    begin
      if FDone then
        Exit(TNetworkReadResult.Ended);
      FBuffering := True;
      Exit(TNetworkReadResult.Pending);
    end;
    FBuffering := False;
    Frame := FFrames[FReadIndex];
    if FReadOffset > 0 then
    begin
      Frame.Samples := Copy(Frame.Samples, FReadOffset * Frame.Channels, (Frame.Frames - FReadOffset) * Frame.Channels);
      Dec(Frame.Frames, FReadOffset);
      Inc(Frame.SamplePosition, FReadOffset);
      Frame.PTS := RescaleTime(Frame.SamplePosition, OUTPUT_RATE, PLAYER_TIME_BASE);
    end;
    Inc(FReadIndex);
    FReadOffset := 0;
    FPosition := Frame.SamplePosition + Frame.Frames;
    // Retain one second for exact software pause on devices without native pause.
    while (FReadIndex > 0) and (FFrames[0].SamplePosition + FFrames[0].Frames < FPosition - OUTPUT_RATE) do
    begin
      FFrames.Delete(0);
      Dec(FReadIndex)
    end;
    FChanged.SetEvent;
    Result := TNetworkReadResult.Frame;
  finally
    FLock.Release
  end;
end;

function TNetworkAudioSource.ReadFrame(out Frame: TAudioFrame): Boolean;
var
  Status: TNetworkReadResult;
begin
  repeat
    if Assigned(FCancel) and FCancel() then
      raise EAudioReadCancelled.Create('Network audio read cancelled');
    Status := TryReadFrame(Frame);
    if Status <> TNetworkReadResult.Pending then
      Exit(Status = TNetworkReadResult.Frame);
    FChanged.WaitFor(10);
  until False;
end;

procedure TNetworkAudioSource.Seek(Time: Int64);
var
  Position: Int64;
begin
  Position := RescaleTime(Time, PLAYER_TIME_BASE, OUTPUT_RATE);
  FLock.Acquire;
  try
    if (Position < 0) or (Position > FPosition) or ((FFrames.Count > 0) and (Position < FFrames[0].SamplePosition)) then
      raise EPlayerUnsupported.Create('Network audio only retains a short pause history');
    FReadIndex := 0;
    while (FReadIndex < FFrames.Count)
        and (FFrames[FReadIndex].SamplePosition + FFrames[FReadIndex].Frames <= Position) do
      Inc(FReadIndex);
    FReadOffset := 0;
    if FReadIndex < FFrames.Count then
      FReadOffset := Position - FFrames[FReadIndex].SamplePosition;
    FPosition := Position;
  finally
    FLock.Release
  end;
end;

function TNetworkAudioSource.GetDuration: Int64;
begin
  FLock.Acquire;
  try
    if FDone then
      Result := RescaleTime(FProduced, OUTPUT_RATE, PLAYER_TIME_BASE)
    else
      Result := 0;
  finally
    FLock.Release
  end;
end;

procedure TNetworkAudioSource.SetCancellation(const Check: TAudioCancelCheck);
begin
  FCancel := Check
end;

procedure TNetworkAudioSource.Decode;
var
  Input, FLACInput: THeaderStream;
  OggFLAC: TOggFLACStream;
  Source, Sequential, Converted: IAudioSource;
  Reader: TOggPageReader;
  Packet: TOggPacket;
  Header: TBytes;
  Memory: TMemoryStream;
  Frame: TAudioFrame;
  Count, TagSize: Integer;
  Order: TAudioChannelOrder;
  ContentType: string;
  Ended: Boolean;
begin
  try
    Ended := False;
    while not Ended and (FStop.WaitFor(0) <> WrSignaled) do
    begin
      Input := THeaderStream.Create(FInput);
      FLACInput := nil;
      OggFLAC := nil;
      Memory := nil;
      try
        try
          SetLength(Header, 10);
          if not ReadExact(Input, Header[0], 10) then
            Break;
          while (Header[0] = Ord('I')) and (Header[1] = Ord('D')) and (Header[2] = Ord('3')) do
          begin
            TagSize := 0;
            for var i := 6 to 9 do
            begin
              if Header[i] > 127 then
                raise EPlayerFormat.Create('Invalid network ID3 length');
              TagSize := (TagSize shl 7) or Header[i];
            end;
            if (Header[3] = 4) and ((Header[5] and $10) <> 0) then
              Inc(TagSize, 10);
            if TagSize > FOptions.MaxDownloadBytes then
              raise EPlayerFormat.Create('ID3 tag exceeds network limit');
            Input.Seek(TagSize, SoCurrent);
            if not ReadExact(Input, Header[0], 10) then
              raise EReadError.Create('Missing audio after ID3');
            Input.Free;
            Input := nil;
            Input := THeaderStream.Create(FInput, Header);
            Input.Position := 10;
          end;
          // A fresh replay window starts at the actual codec signature, after ID3.
          Input.Seek(-10, SoCurrent);
          Order := TAudioChannelOrder.Wave;
          ContentType := FInput.Snapshot.ContentType;
          if ((Header[0] = $FF) and ((Header[1] and $F6) = $F0)) or ContainsText(ContentType, 'audio/aac') then
            Source := TElementarySource.Create(Input, True)
          else if ((Header[0] = $FF) and ((Header[1] and $E0) = $E0))
              or ContainsText(ContentType, 'audio/mpeg')
              or ContainsText(ContentType, 'audio/mp3') then
            Source := TElementarySource.Create(Input, False)
          else if TEncoding.ASCII.GetString(Header, 0, 4) = 'OggS' then
          begin
            Reader := TOggPageReader.Create(Input);
            try
              if Reader.ReadPacket(Packet) <> OrrPacket then
                raise EPlayerFormat.Create('Missing Ogg radio header');
            finally
              Reader.Free
            end;
            Input.Position := 0;
            if TEncoding.ASCII.GetString(Packet.Data, 0, Min(8, Packet.Length)) = 'OpusHead' then
              Source := TOggOpusAudioSource.Create(Input, -1)
            else if (Packet.Length > 6) and (Packet.Data[0] = 1) then
            begin
              Source := TVorbisAudioSource.Create(Input, True, -1, True);
              Order := TAudioChannelOrder.Vorbis;
            end
            else if TEncoding.ASCII.GetString(Packet.Data, 0, Min(8, Packet.Length)) = 'Speex   ' then
              Source := TOggSpeexAudioSource.Create(Input, -1)
            else if (Packet.Length > 4) and ((Packet.Data[0] = 0) or (Packet.Data[0] = Ord('P'))) then
              Source := TOggPCMAudioSource.Create(Input, -1)
            else if (Packet.Length > 12) and (Packet.Data[0] = $7F) then
            begin
              OggFLAC := TOggFLACStream.Create(Input);
              FLACInput := THeaderStream.Create(OggFLAC);
              Source := TFLACAudioSource.Create(FLACInput, True, STREAM_SAMPLES, True);
              FLACInput.FullReads := False;
            end
            else
              raise EPlayerUnsupported.Create('Unsupported Ogg radio mapping');
          end
          else if TEncoding.ASCII.GetString(Header, 0, 4) = 'fLaC' then
          begin
            Source := TFLACAudioSource.Create(Input, True, STREAM_SAMPLES, True);
            Input.FullReads := False;
          end
          else
          begin
            // Seek-dependent containers (MP4/ASF/WAV) are bounded HTTP downloads.
            Memory := TDownloadStream.Create(FStop);
            SetLength(Header, 16384);
            repeat
              Count := Input.Read(Header[0], Length(Header));
              if Memory.Size + Count > FOptions.MaxDownloadBytes then
                raise EPlayerUnsupported.Create('Network file exceeds download limit');
              if Count > 0 then
                Memory.WriteBuffer(Header[0], Count);
            until Count = 0;
            Memory.Position := 0;
            Source := TAudioSourceRegistry.Open(Memory, False);
          end;
          if not Source.ReadFrame(Frame) then
            Continue;
          Sequential := TSequentialSource.Create(Source, Frame);
          Converted :=
              TConvertedAudioSource.Create(
                  Sequential,
                  Frame.SampleRate,
                  Frame.Channels,
                  STREAM_SAMPLES,
                  OUTPUT_RATE,
                  OUTPUT_CHANNELS,
                  STREAM_SAMPLES,
                  Order,
                  -1,
                  True
              );
          while Converted.ReadFrame(Frame) do
            Push(Frame);
          // A following chained Ogg link starts with its own codec headers.
          Ended := Memory <> nil;
        except
          on E: EAudioNetworkDiscontinuity do
          begin
          end;
        end;
      finally
        Converted := nil;
        Sequential := nil;
        Source := nil;
        Memory.Free;
        FLACInput.Free;
        OggFLAC.Free;
        Input.Free;
      end;
    end;
    if (FStop.WaitFor(0) <> WrSignaled) and (FProduced = 0) then
      raise EPlayerFormat.Create('Network source contains no decodable audio');
    FLock.Acquire;
    try
      FDone := True
    finally
      FLock.Release
    end;
  except
    on E: Exception do
      if FStop.WaitFor(0) <> WrSignaled then
      begin
        FLock.Acquire;
        try
          FError := E.ClassName + ': ' + E.Message;
          FDone := True
        finally
          FLock.Release
        end;
        FInput.Cancel;
      end;
  end;
  FChanged.SetEvent;
end;

end.
