unit FMXAudio.Codec.VorbisCodebook;

{
  FMXAudio.Codec.VorbisCodebook.pas - Vorbis codebook: Huffman codeword assignment, decode and VQ lookup

  Codeword assignment follows the Vorbis I spec section 3.2.1: entries are
  processed in order and each receives the lowest available leaf of its
  length (this is NOT canonical Huffman ordering by length).

  Decode uses a fast table for codes up to VORBIS_FAST_BITS bits and a
  binary search over MSB-aligned sorted codewords for longer codes, the
  same scheme as stb_vorbis (public domain, nothings/stb).

  License: CC0 1.0 Universal (Public Domain)
  https://creativecommons.org/publicdomain/zero/1.0/
}

{$POINTERMATH ON}

interface

uses
  System.SysUtils, System.Math, FMXAudio.Codec.AudioTypes,
  FMXAudio.Codec.AudioBitReader, FMXAudio.Codec.VorbisTypes;

// Build the decode tables and VQ vectors. Lengths, Entries, Dimensions,
// LookupType and the raw Multiplicands must already be filled.
// Returns False if the length set is over-subscribed (invalid stream).
function VorbisCodebookInit(var CB: TVorbisCodebook): Boolean;

// Decode one codeword (entry index). Returns -1 on end of packet / bad code.
function VorbisCodebookDecode(var CB: TVorbisCodebook; var Br: TAudioBitReader): Integer;

// Decode one VQ vector into Output[0..CB.Dimensions-1]. Returns False on error.
function VorbisCodebookDecodeVQ(var CB: TVorbisCodebook; var Br: TAudioBitReader; Output: PSingle): Boolean;

// Pointer to the expanded VQ vector of an entry (Dimensions floats).
function VorbisCodebookVQRow(const CB: TVorbisCodebook; Entry: Integer): PSingle; inline;

// Reverse all 32 bits.
function BitReverse32(V: Cardinal): Cardinal;

implementation

function BitReverse32(V: Cardinal): Cardinal;
begin
  V := ((V and $AAAAAAAA) shr 1) or ((V and $55555555) shl 1);
  V := ((V and $CCCCCCCC) shr 2) or ((V and $33333333) shl 2);
  V := ((V and $F0F0F0F0) shr 4) or ((V and $0F0F0F0F) shl 4);
  V := ((V and $FF00FF00) shr 8) or ((V and $00FF00FF) shl 8);
  Result := (V shr 16) or (V shl 16);
end;

// ---------------------------------------------------------------------------
// Codeword assignment (spec 3.2.1, same algorithm as stb_vorbis compute_codewords)
// ---------------------------------------------------------------------------

function ComputeCodewords(var CB: TVorbisCodebook): Boolean;
var
  Available: array[0..32] of Cardinal;
  i, k, z, y: Integer;
  Res: Cardinal;
  N: Integer;
begin
  N := CB.Entries;
  SetLength(CB.Codewords, N);
  FillChar(Available, SizeOf(Available), 0);

  // First used entry gets codeword 0
  k := 0;
  while (k < N) and (CB.Lengths[k] = 0) do
    Inc(k);
  if k = N then
    Exit(True); // no used entries (allowed, never decoded)

  CB.Codewords[k] := 0;
  for i := 1 to CB.Lengths[k] do
    Available[i] := Cardinal(1) shl (32 - i);

  for i := k + 1 to N - 1 do
  begin
    z := CB.Lengths[i];
    if z = 0 then
      Continue;
    // Lowest available leaf at depth <= Z
    while (z > 0) and (Available[z] = 0) do
      Dec(z);
    if z = 0 then
      Exit(False); // over-subscribed
    Res := Available[z];
    Available[z] := 0;
    CB.Codewords[i] := BitReverse32(Res); // stream order: first bit = bit 0
    // Propagate the remaining sub-leaves down to length Z+1..Len
    if z <> CB.Lengths[i] then
      for y := CB.Lengths[i] downto z + 1 do
        Available[y] := Res + (Cardinal(1) shl (32 - y));
  end;
  Result := True;
end;

procedure QuickSortCodes(var Codes: TArray<Cardinal>; var Syms: TArray<Integer>; L, R: Integer);
var
  i, j: Integer;
  P: Cardinal;
  TC: Cardinal;
  TS: Integer;
begin
  while L < R do
  begin
    i := L;
    j := R;
    P := Codes[(L + R) shr 1];
    repeat
      while Codes[i] < P do
        Inc(i);
      while Codes[j] > P do
        Dec(j);
      if i <= j then
      begin
        TC := Codes[i];
        Codes[i] := Codes[j];
        Codes[j] := TC;
        TS := Syms[i];
        Syms[i] := Syms[j];
        Syms[j] := TS;
        Inc(i);
        Dec(j);
      end;
    until i > j;
    if j - L < R - i then
    begin
      QuickSortCodes(Codes, Syms, L, j);
      L := i;
    end
    else
    begin
      QuickSortCodes(Codes, Syms, i, R);
      R := j;
    end;
  end;
end;

function VorbisCodebookInit(var CB: TVorbisCodebook): Boolean;
var
  i, d, e: Integer;
  FastSize: Integer;
  z: Cardinal;
  LongCount: Integer;
  Last: Single;
  Off, Divisor: Integer;
begin
  Result := False;
  if CB.Entries <= 0 then
    Exit;
  if Length(CB.Lengths) < CB.Entries then
    Exit;

  CB.HuffMinLen := 0;
  CB.HuffMaxLen := 0;
  for i := 0 to CB.Entries - 1 do
    if CB.Lengths[i] > 0 then
    begin
      if CB.Lengths[i] > 32 then
        Exit;
      if (CB.HuffMinLen = 0) or (CB.Lengths[i] < CB.HuffMinLen) then
        CB.HuffMinLen := CB.Lengths[i];
      if CB.Lengths[i] > CB.HuffMaxLen then
        CB.HuffMaxLen := CB.Lengths[i];
    end;

  if not ComputeCodewords(CB) then
    Exit;

  // ---- Fast table ----
  FastSize := 1 shl VORBIS_FAST_BITS;
  SetLength(CB.FastTable, FastSize);
  for i := 0 to FastSize - 1 do
    CB.FastTable[i] := -1;
  LongCount := 0;
  for i := 0 to CB.Entries - 1 do
  begin
    if CB.Lengths[i] = 0 then
      Continue;
    if CB.Lengths[i] <= VORBIS_FAST_BITS then
    begin
      z := CB.Codewords[i];
      while z < Cardinal(FastSize) do
      begin
        CB.FastTable[z] := i;
        Inc(z, Cardinal(1) shl CB.Lengths[i]);
      end;
    end
    else
      Inc(LongCount);
  end;

  // ---- Sorted long codes (MSB-aligned) ----
  CB.SortedCount := LongCount;
  SetLength(CB.SortedCodes, LongCount);
  SetLength(CB.SortedSyms, LongCount);
  d := 0;
  for i := 0 to CB.Entries - 1 do
    if CB.Lengths[i] > VORBIS_FAST_BITS then
    begin
      CB.SortedCodes[d] := BitReverse32(CB.Codewords[i]);
      CB.SortedSyms[d] := i;
      Inc(d);
    end;
  if LongCount > 1 then
    QuickSortCodes(CB.SortedCodes, CB.SortedSyms, 0, LongCount - 1);

  // ---- VQ vectors ----
  CB.VQValues := nil;
  if CB.LookupType = VORBIS_LOOKUP_NONE then
    Exit(True);
  if CB.Dimensions <= 0 then
    Exit;

  if CB.LookupType = VORBIS_LOOKUP_TYPE1 then
    CB.Lookup1Count := VorbisLookup1Values(CB.Entries, CB.Dimensions)
  else
    CB.Lookup1Count := 0;

  // Multiplicands arrive as raw integers stored in Single; scale them.
  for i := 0 to High(CB.Multiplicands) do
    CB.Multiplicands[i] := CB.MinValue + CB.DeltaValue * CB.Multiplicands[i];

  SetLength(CB.VQValues, CB.Entries * CB.Dimensions);
  for e := 0 to CB.Entries - 1 do
  begin
    Last := 0.0;
    Divisor := 1;
    for d := 0 to CB.Dimensions - 1 do
    begin
      if CB.LookupType = VORBIS_LOOKUP_TYPE1 then
      begin
        if CB.Lookup1Count <= 0 then
          Exit;
        Off := (e div Divisor) mod CB.Lookup1Count;
        Divisor := Divisor * CB.Lookup1Count;
      end
      else
        Off := e * CB.Dimensions + d;
      if Off >= Length(CB.Multiplicands) then
        Exit;
      CB.VQValues[e * CB.Dimensions + d] := CB.Multiplicands[Off] + Last;
      if CB.SequenceP then
        Last := CB.VQValues[e * CB.Dimensions + d];
    end;
  end;
  Result := True;
end;

// ---------------------------------------------------------------------------
// Huffman decode
// ---------------------------------------------------------------------------

// Peek the next 32 bits (LSB-first) without advancing; bits past the end read as 0.
function PeekBits32(const Br: TAudioBitReader): Cardinal;
var
  ByteIdx, ByteCount, b: Integer;
  Acc: UInt64;
begin
  ByteIdx := Br.Pos shr 3;
  ByteCount := (Br.Limit + 7) shr 3;
  Acc := 0;
  for b := 0 to 4 do
    if ByteIdx + b < ByteCount then
      Acc := Acc or (UInt64(Br.Buf[ByteIdx + b]) shl (8 * b));
  Result := Cardinal(Acc shr (Br.Pos and 7));
end;

function VorbisCodebookDecode(var CB: TVorbisCodebook; var Br: TAudioBitReader): Integer;
var
  Acc: Cardinal;
  Sym: Integer;
  Len: Integer;
  Code: Cardinal;
  X, n, M: Integer;
begin
  Result := -1;
  if Br.Pos >= Br.Limit then
    Exit;
  if Length(CB.FastTable) = 0 then
    Exit;

  Acc := PeekBits32(Br);
  Sym := CB.FastTable[Acc and ((1 shl VORBIS_FAST_BITS) - 1)];
  if Sym < 0 then
  begin
    if CB.SortedCount = 0 then
      Exit;
    Code := BitReverse32(Acc);
    // Largest sorted code <= Code
    X := 0;
    n := CB.SortedCount;
    while n > 1 do
    begin
      M := X + (n shr 1);
      if CB.SortedCodes[M] <= Code then
      begin
        X := M;
        n := n - (n shr 1);
      end
      else
        n := n shr 1;
    end;
    Sym := CB.SortedSyms[X];
    Len := CB.Lengths[Sym];
    // Verify prefix match
    if (Code shr (32 - Len)) <> (CB.SortedCodes[X] shr (32 - Len)) then
      Exit;
  end
  else
    Len := CB.Lengths[Sym];

  if Br.Pos + Len > Br.Limit then
    Exit; // truncated packet
  Inc(Br.Pos, Len);
  Result := Sym;
end;

// ---------------------------------------------------------------------------
// VQ
// ---------------------------------------------------------------------------

function VorbisCodebookVQRow(const CB: TVorbisCodebook; Entry: Integer): PSingle;
begin
  Result := @CB.VQValues[Entry * CB.Dimensions];
end;

function VorbisCodebookDecodeVQ(var CB: TVorbisCodebook; var Br: TAudioBitReader; Output: PSingle): Boolean;
var
  Sym, i: Integer;
  Row: PSingle;
begin
  Result := False;
  if CB.LookupType = VORBIS_LOOKUP_NONE then
    Exit;
  if Length(CB.VQValues) = 0 then
    Exit;
  Sym := VorbisCodebookDecode(CB, Br);
  if Sym < 0 then
    Exit;
  Row := VorbisCodebookVQRow(CB, Sym);
  for i := 0 to CB.Dimensions - 1 do
    Output[i] := Row[i];
  Result := True;
end;

end.

