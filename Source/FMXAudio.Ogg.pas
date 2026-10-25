unit FMXAudio.Ogg;

interface

uses
  System.SysUtils, System.Classes, System.Generics.Collections, FMXAudio.Types,
  FMXAudio.Streams;

type
  TOggAudioCodec = (Unknown, Vorbis, Opus, FLAC, Speex, PCM);

  TOggPacketRanges = record
    Ranges: TArray<TAudioStreamRange>;
    Size: Integer;
  end;

  TOggLogicalStream = class
  public
    Serial: Cardinal;
    Chain: Integer;
    Codec: TOggAudioCodec;
    LastGranule: Int64;
    Head: TBytes;
    Pages: TList<TAudioStreamRange>;
    Packets: TList<TOggPacketRanges>;
    Pending: TList<TAudioStreamRange>;
    PendingSize: Integer;
    Sequence: Cardinal;
    Ended, Continued: Boolean;
    constructor Create;
    destructor Destroy; override;
  end;

  TOggAudioIndex = class
  private
    FStream: TStream;
    FStreams: TObjectList<TOggLogicalStream>;
    FChainCount: Integer;
    procedure Scan;
  public
    constructor Create(Stream: TStream);
    destructor Destroy; override;
    function SelectAudio(Chain: Integer): TOggLogicalStream;
    function PageView(Logical: TOggLogicalStream): TStream;
    function FLACView(Logical: TOggLogicalStream): TStream;
    property ChainCount: Integer read FChainCount;
    property Streams: TObjectList<TOggLogicalStream> read FStreams;
  end;

implementation

uses
  FMXAudio.Codec.OggPageReader, FMXAudio.Codec.OggTypes;

function Starts(const Data: TBytes; const Value: AnsiString; Offset: Integer = 0): Boolean;
var
  i: Integer;
begin
  Result := (Offset >= 0) and (Length(Data) - Offset >= Length(Value));
  if Result then
    for i := 1 to Length(Value) do
      if Data[Offset + i - 1] <> Ord(Value[i]) then
        Exit(False);
end;

constructor TOggLogicalStream.Create;
begin
  inherited;
  Pages := TList<TAudioStreamRange>.Create;
  Packets := TList<TOggPacketRanges>.Create;
  Pending := TList<TAudioStreamRange>.Create;
  LastGranule := -1;
end;

destructor TOggLogicalStream.Destroy;
begin
  Pages.Free;
  Packets.Free;
  Pending.Free;
  inherited
end;

constructor TOggAudioIndex.Create(Stream: TStream);
begin
  inherited Create;
  FStream := Stream;
  FStreams := TObjectList<TOggLogicalStream>.Create(True);
  Scan
end;

destructor TOggAudioIndex.Destroy;
begin
  FStreams.Free;
  inherited
end;

procedure TOggAudioIndex.Scan;
var
  Reader: TOggPageReader;
  Page: TOggPage;
  Active: TDictionary<Cardinal, TOggLogicalStream>;
  Logical: TOggLogicalStream;
  Start, Finish, Payload: Int64;
  i, Length, Offset, OpenStreams: Integer;
  DataStarted: Boolean;
  Packet: TOggPacketRanges;
  View: TStream;
begin
  FStream.Position := 0;
  Reader := TOggPageReader.Create(FStream);
  Active := TDictionary<Cardinal, TOggLogicalStream>.Create;
  try
    OpenStreams := 0;
    DataStarted := False;
    while FStream.Position < FStream.Size do
    begin
      Start := FStream.Position;
      if Reader.ReadPage(Page) <> OrrPage then
        raise EPlayerFormat.Create('Invalid Ogg page/CRC');
      Finish := FStream.Position;
      Payload := Start + 27 + Page.Header.SegmentCount;
      if Page.IsBOS then
      begin
        if Page.IsContinued then
          raise EPlayerFormat.Create('Ogg BOS cannot continue a packet');
        if OpenStreams = 0 then
        begin
          Inc(FChainCount);
          DataStarted := False
        end
        else if DataStarted then
          raise EPlayerFormat.Create('Ogg BOS page follows data within a link');
        if Active.TryGetValue(Page.Header.SerialNumber, Logical) and not Logical.Ended then
          raise EPlayerFormat.Create('Duplicate Ogg logical stream');
        Logical := TOggLogicalStream.Create;
        FStreams.Add(Logical);
        Logical.Serial := Page.Header.SerialNumber;
        Logical.Chain := FChainCount - 1;
        Logical.Sequence := Page.Header.SequenceNumber;
        Active.AddOrSetValue(Logical.Serial, Logical);
        Inc(OpenStreams);
      end
      else
      begin
        DataStarted := True;
        if not Active.TryGetValue(Page.Header.SerialNumber, Logical) then
          raise EPlayerFormat.Create('Ogg page has no BOS');
      end;
      if Logical.Ended
        or (Logical.Sequence <> Page.Header.SequenceNumber)
        or (Logical.Continued <> Page.IsContinued) then
        raise EPlayerFormat.Create('Discontinuous Ogg logical stream');
      Logical.Sequence := Cardinal((UInt64(Logical.Sequence) + 1) and $FFFFFFFF);
      Logical.Pages.Add(TAudioStreamRange.Create(Start, Finish - Start));
      Offset := 0;
      for i := 0 to Page.Header.SegmentCount - 1 do
      begin
        Length := Page.Header.SegmentTable[i];
        if Length > 0 then
        begin
          Logical.Pending.Add(TAudioStreamRange.Create(Payload + Offset, Length));
          Inc(Logical.PendingSize, Length);
          if Logical.PendingSize > 16777216 then
            raise EPlayerUnsupported.Create('Ogg packet exceeds 16 MiB');
        end;
        Inc(Offset, Length);
        Logical.Continued := Length = 255;
        if Length < 255 then
        begin
          Packet.Ranges := Logical.Pending.ToArray;
          Packet.Size := Logical.PendingSize;
          Logical.Packets.Add(Packet);
          Logical.Pending.Clear;
          Logical.PendingSize := 0;
          if Logical.Packets.Count = 1 then
          begin
            if Packet.Size > 1048576 then
              raise EPlayerFormat.Create('Oversized Ogg identification packet');
            View := TAudioRangeStream.Create(FStream, Packet.Ranges);
            try
              SetLength(Logical.Head, Packet.Size);
              if Packet.Size > 0 then
                View.ReadBuffer(Logical.Head[0], Packet.Size);
            finally
              View.Free;
              FStream.Position := Finish
            end;
            if Starts(Logical.Head, 'vorbis', 1) and (Logical.Head[0] = 1) then
              Logical.Codec := TOggAudioCodec.Vorbis
            else if Starts(Logical.Head, 'OpusHead') then
            begin
              // RFC 8486: unknown mapping families cannot be interpreted as family 255.
              if (System.Length(Logical.Head) >= 19) and (Logical.Head[18] in [0, 1, 2, 3, 255]) then
                Logical.Codec := TOggAudioCodec.Opus;
            end
            else if (Starts(Logical.Head, 'FLAC', 1) and (Logical.Head[0] = $7F)) or Starts(Logical.Head, 'fLaC') then
              Logical.Codec := TOggAudioCodec.FLAC
            else if Starts(Logical.Head, 'Speex   ') then
              Logical.Codec := TOggAudioCodec.Speex
            else if Starts(Logical.Head, 'PCM     ') or Starts(Logical.Head, #0'PCM') then
              Logical.Codec := TOggAudioCodec.PCM;
          end;
        end;
      end;
      if Page.Header.GranulePosition >= 0 then
      begin
        if Page.Header.GranulePosition < Logical.LastGranule then
          raise EPlayerFormat.Create('Ogg granule moved backwards');
        Logical.LastGranule := Page.Header.GranulePosition;
      end;
      if Page.IsEOS then
      begin
        if Logical.Continued then
          raise EPlayerFormat.Create('Ogg ends inside a packet');
        Logical.Ended := True;
        Dec(OpenStreams);
      end;
    end;
    if (FChainCount = 0) or (OpenStreams <> 0) then
      raise EPlayerFormat.Create('Truncated Ogg links');
  finally
    Active.Free;
    Reader.Free
  end;
end;

function TOggAudioIndex.SelectAudio(Chain: Integer): TOggLogicalStream;
var
  Logical: TOggLogicalStream;
begin
  Result := nil;
  for Logical in FStreams do
    if (Logical.Chain = Chain) and (Logical.Codec <> TOggAudioCodec.Unknown) then
      Exit(Logical);
end;

function TOggAudioIndex.PageView(Logical: TOggLogicalStream): TStream;
begin
  Result := TAudioRangeStream.Create(FStream, Logical.Pages.ToArray)
end;

function TOggAudioIndex.FLACView(Logical: TOggLogicalStream): TStream;
var
  Ranges: TList<TAudioStreamRange>;
  p: TOggPacketRanges;
  r, Adjusted: TAudioStreamRange;
  Skip, Take: Integer;
begin
  Skip := 0;
  if Starts(Logical.Head, 'FLAC', 1) then
  begin
    if (Length(Logical.Head) < 51) or (Logical.Head[5] <> 1) then
      raise EPlayerUnsupported.Create('Unsupported Ogg FLAC mapping');
    Skip := 9;
  end;
  Ranges := TList<TAudioStreamRange>.Create;
  try
    for p in Logical.Packets do
      for r in p.Ranges do
      begin
        Take := r.Size;
        if Skip >= Take then
        begin
          Dec(Skip, Take);
          Continue
        end;
        Adjusted := r;
        Inc(Adjusted.Offset, Skip);
        Dec(Adjusted.Size, Skip);
        Skip := 0;
        Ranges.Add(Adjusted);
      end;
    Result := TAudioRangeStream.Create(FStream, Ranges.ToArray);
  finally
    Ranges.Free
  end;
end;

end.

