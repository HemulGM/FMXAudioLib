unit FMXAudio.WMA.Packet;
// Shared bounded packet reservoir for WMA Pro and Lossless; LGPL-2.1-or-later.

interface

uses
  System.SysUtils, System.Generics.Collections, FMXAudio.Types,
  FMXAudio.Bitstream;

type
  TWMAPacketDecoder = class abstract(TInterfacedObject, IAudioDecoder)
  protected
    FRate, FChannels, FAlign, FFlags, FDepth, FFrameSize, FPacketLengthBits, FSequence: Integer;
    FLenPrefix, FDRC, FHavePacket, FMoreFrames, FProHeader: Boolean;
    FBits: TBitReader;
    FTail: TBytes;
    FTailBits: Integer;
    FPosition: Int64;
    FOutput: TQueue<TAudioFrame>;
    function DecodeFrame: Boolean; virtual; abstract;
    procedure DecodeStored;
    procedure Append(var Bits: TBitReader; Count: Integer);
  public
    constructor Create;
    destructor Destroy; override;
    procedure Configure(const Track: TTrackInfo); virtual; abstract;
    procedure Send(const Packet: TMediaPacket);
    function Receive(out Frame: TAudioFrame): Boolean;
    procedure Flush; virtual;
    procedure Reset; virtual;
  end;

implementation

constructor TWMAPacketDecoder.Create;
begin
  inherited;
  FOutput := TQueue<TAudioFrame>.Create
end;

destructor TWMAPacketDecoder.Destroy;
begin
  FOutput.Free;
  inherited
end;

procedure TWMAPacketDecoder.Reset;
begin
  FOutput.Clear;
  FTail := nil;
  FTailBits := 0;
  FHavePacket := False;
  FPosition := 0
end;

procedure TWMAPacketDecoder.Append(var Bits: TBitReader; Count: Integer);
var
  i, Dest: Integer;
begin
  if (Count < 0) or (Count > Bits.Remaining) or (FTailBits > 262144 * FChannels - Count) then
    raise EPlayerFormat.Create('Invalid WMA v3 reservoir size');
  SetLength(FTail, (FTailBits + Count + 7) div 8);
  for i := 0 to Count - 1 do
  begin
    Dest := FTailBits + i;
    if Bits.ReadBit then
      FTail[Dest shr 3] := FTail[Dest shr 3] or (1 shl (7 - (Dest and 7)));
  end;
  Inc(FTailBits, Count);
end;

procedure TWMAPacketDecoder.DecodeStored;
begin
  FBits.Init(FTail);
  repeat
    FMoreFrames := DecodeFrame;
    if not FMoreFrames then
      Break;
  until FBits.Position >= FTailBits;
  FTail := nil;
  FTailBits := 0;
end;

procedure TWMAPacketDecoder.Send(const Packet: TMediaPacket);
var
  Bits, Peek: TBitReader;
  Sequence, Prev, Size: Integer;
begin
  if Length(Packet.Data) <> FAlign then
    raise EPlayerFormat.Create('Invalid WMA v3 packet size');
  Bits.Init(Packet.Data);
  Sequence := Bits.ReadBits(4);
  Bits.Skip(1);
  if Bits.ReadBit and not FProHeader then
    raise EPlayerUnsupported.Create('WMA v3 bitstream splicing is not supported');
  Prev := Bits.ReadBits(FPacketLengthBits);
  if FHavePacket and (Sequence <> ((FSequence + 1) and 15)) then
    raise EPlayerFormat.Create('WMA v3 packet sequence discontinuity');
  if Prev > Bits.Remaining then
    Prev := Bits.Remaining;
  if Prev > 0 then
  begin
    if FHavePacket then
    begin
      Append(Bits, Prev);
      if Bits.Remaining > 0 then
        DecodeStored
    end
    else
      Bits.Skip(Prev);
  end
  else if FTailBits > 0 then
  begin
    if not FLenPrefix then
      DecodeStored
    else
    begin
      FTail := nil;
      FTailBits := 0
    end;
  end;
  FHavePacket := True;
  FSequence := Sequence;
  if FLenPrefix then
  begin
    while Bits.Remaining > FPacketLengthBits do
    begin
      Peek := Bits;
      Size := Peek.ReadBits(FPacketLengthBits);
      if (Size = 0) or (Size > Bits.Remaining) then
        Break;
      FTail := nil;
      FTailBits := 0;
      Append(Bits, Size);
      DecodeStored;
      if not FMoreFrames then
        Break;
    end;
  end;
  if Bits.Remaining > 0 then
    Append(Bits, Bits.Remaining);
end;

function TWMAPacketDecoder.Receive(out Frame: TAudioFrame): Boolean;
begin
  Result := FOutput.Count > 0;
  if Result then
    Frame := FOutput.Dequeue
  else
    Frame := Default(TAudioFrame);
end;

procedure TWMAPacketDecoder.Flush;
begin
  if FTailBits > FPacketLengthBits then
    DecodeStored
end;

end.

