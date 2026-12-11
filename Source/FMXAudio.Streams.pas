unit FMXAudio.Streams;

interface

uses
  System.SysUtils, System.Classes;

type
  TAudioStreamRange = record
    Offset, Size: Int64;
    class function Create(Offset, Size: Int64): TAudioStreamRange; static;
  end;

  // A seekable, read-only view over indexed fragments of a borrowed stream.
  // All views and the original stream must be used by one audio worker.
  TAudioRangeStream = class(TStream)
  private
    FInput: TStream;
    FRanges: TArray<TAudioStreamRange>;
    FStarts: TArray<Int64>;
    FSize, FPosition: Int64;
  protected
    function GetSize: Int64; override;
  public
    constructor Create(Input: TStream; const Ranges: TArray<TAudioStreamRange>);
    function Read(var Buffer; Count: Longint): Longint; override;
    function Write(const Buffer; Count: Longint): Longint; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
  end;

implementation

uses
  System.Math;

class function TAudioStreamRange.Create(Offset, Size: Int64): TAudioStreamRange;
begin
  Result.Offset := Offset;
  Result.Size := Size
end;

constructor TAudioRangeStream.Create(Input: TStream; const Ranges: TArray<TAudioStreamRange>);
var
  i: Integer;
begin
  inherited Create;
  FInput := Input;
  if Input = nil then
    raise EArgumentNilException.Create('Audio input is nil');
  FRanges := Copy(Ranges);
  SetLength(FStarts, Length(Ranges));
  for i := 0 to High(Ranges) do
  begin
    if (Ranges[i].Offset < 0)
      or (Ranges[i].Size < 0)
      or (Ranges[i].Offset > Input.Size)
      or (Ranges[i].Size > Input.Size - Ranges[i].Offset)
      or (Ranges[i].Size > High(Int64) - FSize) then
      raise EStreamError.Create('Invalid audio stream range');
    FStarts[i] := FSize;
    Inc(FSize, Ranges[i].Size);
  end;
end;

function TAudioRangeStream.GetSize: Int64;
begin
  Result := FSize
end;

function TAudioRangeStream.Read(var Buffer; Count: Longint): Longint;
var
  Left, Right, Mid, Index, Part, Got: Integer;
  Inside: Int64;
  Dest: PByte;
begin
  Result := 0;
  Dest := @Buffer;
  if Count < 0 then
    raise EArgumentOutOfRangeException.Create('Negative audio read');
  while (Count > 0) and (FPosition < FSize) do
  begin
    Left := 0;
    Right := Length(FStarts);
    while Left < Right do
    begin
      Mid := Left + (Right - Left) div 2;
      if FStarts[Mid] <= FPosition then
        Left := Mid + 1
      else
        Right := Mid;
    end;
    Index := Left - 1;
    Inside := FPosition - FStarts[Index];
    Part := Min(Int64(Count), FRanges[Index].Size - Inside);
    FInput.Position := FRanges[Index].Offset + Inside;
    Got := FInput.Read(Dest^, Part);
    if Got <= 0 then
      raise EReadError.Create('Truncated indexed audio');
    Inc(FPosition, Got);
    Inc(Result, Got);
    Inc(Dest, Got);
    Dec(Count, Got);
  end;
end;

function TAudioRangeStream.Write(const Buffer; Count: Longint): Longint;
begin
  raise EWriteError.Create('Audio stream view is read-only')
end;

function TAudioRangeStream.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
var
  Base: Int64;
begin
  case Origin of
    SoBeginning:
      Base := 0;
    SoCurrent:
      Base := FPosition;
    SoEnd:
      Base := FSize;
  else
    raise EStreamError.Create('Invalid seek origin')
  end;
  if ((Offset > 0) and (Base > High(Int64) - Offset)) or ((Offset < 0) and (Offset < -Base)) then
    raise EStreamError.Create('Invalid audio seek');
  FPosition := Base + Offset;
  Result := FPosition;
end;

end.

