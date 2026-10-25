unit FMXAudio.Codec.VorbisResidue;

{
  FMXAudio.Codec.VorbisResidue.pas - Vorbis residue decode, formats 0, 1 and 2 (spec section 8.6)

  All three formats share one decode loop (8.6.2):
    for each pass 0..7
      for each group of classwords_per_codeword partitions
        pass 0: read one classification codeword per decoded channel
        decode each partition of the group with residue_books[class][pass]

  Format 2 interleaves all channels of the submap into a single vector of
  length ch * n/2, decodes it like format 1, then de-interleaves (8.6.4).

  Reference: Vorbis I spec; stb_vorbis decode_residue (public domain).

  License: CC0 1.0 Universal (Public Domain)
  https://creativecommons.org/publicdomain/zero/1.0/
}

{$POINTERMATH ON}

interface

uses
  System.SysUtils, System.Math, FMXAudio.Codec.AudioTypes,
  FMXAudio.Codec.AudioBitReader, FMXAudio.Codec.VorbisTypes,
  FMXAudio.Codec.VorbisCodebook;

// Decode the residue of one submap.
//   Ch          : number of channels in this submap
//   DoNotDecode : per-channel flag (floor unused and not re-enabled by coupling)
//   Outputs     : per-channel spectrum buffers, N2 floats each; decoded channels
//                 are zeroed first, skipped channels are left untouched
//   N2          : blocksize / 2
procedure VorbisDecodeResidue(const Res: TVorbisResidue; var CBs: TArray<TVorbisCodebook>; var Br: TAudioBitReader; Ch: Integer; const DoNotDecode: TArray<Boolean>; const Outputs: TArray<PSingle>; N2: Integer);

implementation

// Decode one partition into Target[Offset..Offset+PartSize) (spec 8.6.3 / 8.6.4).
// Limit bounds writes (actual vector size).

function DecodePartition(var Book: TVorbisCodebook; var Br: TAudioBitReader; Target: PSingle; Offset, PartSize, Limit, RType: Integer): Boolean;
var
  Dim, Step, k, d, Sym: Integer;
  Row: PSingle;
begin
  Result := False;
  Dim := Book.Dimensions;
  if (Dim <= 0) or (Length(Book.VQValues) = 0) then
    Exit;

  if RType = VORBIS_RESIDUE_TYPE_0 then
  begin
    Step := PartSize div Dim;
    for k := 0 to Step - 1 do
    begin
      Sym := VorbisCodebookDecode(Book, Br);
      if Sym < 0 then
        Exit;
      Row := VorbisCodebookVQRow(Book, Sym);
      for d := 0 to Dim - 1 do
        if Offset + k + d * Step < Limit then
          Target[Offset + k + d * Step] := Target[Offset + k + d * Step] + Row[d];
    end;
  end
  else
  begin
    k := 0;
    while k < PartSize do
    begin
      Sym := VorbisCodebookDecode(Book, Br);
      if Sym < 0 then
        Exit;
      Row := VorbisCodebookVQRow(Book, Sym);
      for d := 0 to Dim - 1 do
        if Offset + k + d < Limit then
          Target[Offset + k + d] := Target[Offset + k + d] + Row[d];
      Inc(k, Dim);
    end;
  end;
  Result := True;
end;

// Generic loop over Ch vectors of ActualSize floats (formats 0/1, or the
// single interleaved vector of format 2).
procedure DecodeVectors(const Res: TVorbisResidue; var CBs: TArray<TVorbisCodebook>; var Br: TAudioBitReader; Ch: Integer; const DoNotDecode: TArray<Boolean>; const Vectors: TArray<PSingle>; ActualSize: Integer; RType: Integer);
var
  LimitBegin, LimitEnd, NRead, PartRead: Integer;
  ClassWords: Integer;
  Classif: TArray<TArray<Integer>>;
  Pass, PCount: Integer;
  i, j, Temp: Integer;
  C, B, Offset: Integer;
begin
  if Res.PartitionSize <= 0 then
    Exit;
  LimitBegin := Min(Integer(Res.StartSample), ActualSize);
  LimitEnd := Min(Integer(Res.EndSample), ActualSize);
  NRead := LimitEnd - LimitBegin;
  if NRead <= 0 then
    Exit;
  PartRead := NRead div Res.PartitionSize;
  if PartRead <= 0 then
    Exit;

  ClassWords := CBs[Res.ClassBook].Dimensions;
  if ClassWords <= 0 then
    Exit;

  SetLength(Classif, Ch);
  for j := 0 to Ch - 1 do
    SetLength(Classif[j], PartRead + ClassWords);

  for Pass := 0 to 7 do
  begin
    PCount := 0;
    while PCount < PartRead do
    begin
      if Pass = 0 then
        for j := 0 to Ch - 1 do
          if not DoNotDecode[j] then
          begin
            Temp := VorbisCodebookDecode(CBs[Res.ClassBook], Br);
            if Temp < 0 then
              Exit; // end of packet: stop, keep what we have
            for i := ClassWords - 1 downto 0 do
            begin
              Classif[j][i + PCount] := Temp mod Res.Classifications;
              Temp := Temp div Res.Classifications;
            end;
          end;
      i := 0;
      while (i < ClassWords) and (PCount < PartRead) do
      begin
        for j := 0 to Ch - 1 do
          if not DoNotDecode[j] then
          begin
            C := Classif[j][PCount];
            B := Res.Books[C][Pass];
            if B >= 0 then
            begin
              Offset := Integer(Res.StartSample) + PCount * Res.PartitionSize;
              if not DecodePartition(CBs[B], Br, Vectors[j], Offset, Res.PartitionSize, ActualSize, RType) then
                Exit;
            end;
          end;
        Inc(i);
        Inc(PCount);
      end;
    end;
  end;
end;

procedure VorbisDecodeResidue(const Res: TVorbisResidue; var CBs: TArray<TVorbisCodebook>; var Br: TAudioBitReader; Ch: Integer; const DoNotDecode: TArray<Boolean>; const Outputs: TArray<PSingle>; N2: Integer);
var
  j, i: Integer;
  AnyDecode: Boolean;
  Merged: TArray<Single>;
  MergedPtr: TArray<PSingle>;
  MergedFlag: TArray<Boolean>;
begin
  for j := 0 to Ch - 1 do
    if not DoNotDecode[j] then
      FillChar(Outputs[j]^, N2 * SizeOf(Single), 0);

  if Res.ResType <> VORBIS_RESIDUE_TYPE_2 then
  begin
    DecodeVectors(Res, CBs, Br, Ch, DoNotDecode, Outputs, N2, Res.ResType);
    Exit;
  end;

  // Format 2: all channels interleaved into one vector of Ch * N2 values.
  AnyDecode := False;
  for j := 0 to Ch - 1 do
    if not DoNotDecode[j] then
      AnyDecode := True;
  if not AnyDecode then
    Exit;

  SetLength(Merged, Ch * N2);
  FillChar(Merged[0], Ch * N2 * SizeOf(Single), 0);
  SetLength(MergedPtr, 1);
  MergedPtr[0] := @Merged[0];
  SetLength(MergedFlag, 1);
  MergedFlag[0] := False;
  DecodeVectors(Res, CBs, Br, 1, MergedFlag, MergedPtr, Ch * N2, VORBIS_RESIDUE_TYPE_1);

  for i := 0 to N2 - 1 do
    for j := 0 to Ch - 1 do
      if not DoNotDecode[j] then
        Outputs[j][i] := Merged[i * Ch + j];
end;

end.

