unit FMXAudio.Codec.VorbisSetup;

{
  FMXAudio.Codec.VorbisSetup.pas - Vorbis header packet parsing

  Parses all three Vorbis header packets:
    1. Identification header: sample rate, channels, block sizes
    2. Comment header: vendor string and user comment tags (skipped)
    3. Setup header: codebooks, time domains, floors, residues, mappings, modes

  After calling VorbisParseHeaders in order on the three Ogg packets,
  TVorbisSetup is fully initialized and ready for audio decode.

  Spec references:
    Section 5 (headers), Section 3 (codebooks), Section 6 (setup)

  License: CC0 1.0 Universal (Public Domain)
  https://creativecommons.org/publicdomain/zero/1.0/
}

{$POINTERMATH ON}

interface

uses
  System.SysUtils, System.Math, FMXAudio.Codec.AudioTypes,
  FMXAudio.Codec.AudioBitReader, FMXAudio.Codec.VorbisTypes,
  FMXAudio.Codec.VorbisCodebook;

// Parse the identification header packet (packet type 1).
// Data/DataLen: the raw packet bytes (including the 7-byte header prefix).
// Returns False on parse error.
function VorbisParseIdent(Data: PByte; DataLen: Integer; var Setup: TVorbisSetup): Boolean;

// Parse the comment header packet (packet type 3).
// We skip the content but still validate the packet type and framing.
function VorbisParseComment(Data: PByte; DataLen: Integer): Boolean;

// Sort the floor1 X-list and build the XSorted (argsort) index array.
// Called during setup parse; exposed here for testing.
procedure SortFloor1X(var F: TVorbisFloor1);

// Parse the setup header packet (packet type 5).
// This populates all codebooks, floors, residues, mappings and modes.
// Also precomputes the MDCT window functions.
// Returns False on parse error.
function VorbisParseSetup(Data: PByte; DataLen: Integer; var Setup: TVorbisSetup): Boolean;

implementation

// ---------------------------------------------------------------------------
// Bit reader wrapper (LSB-first)
// ---------------------------------------------------------------------------

procedure BrInitLSB(var Br: TAudioBitReader; Data: PByte; ByteCount: Integer);
begin
  BrInit(Br, Data, ByteCount, BoLSBFirst);
end;

// ---------------------------------------------------------------------------
// Identification header
// ---------------------------------------------------------------------------

function VorbisParseIdent(Data: PByte; DataLen: Integer; var Setup: TVorbisSetup): Boolean;
var
  Br: TAudioBitReader;
  PacketType: Byte;
  i: Integer;
  BS0, BS1: Integer;
begin
  Result := False;
  if DataLen < 30 then
    Exit;

  // Packet type
  PacketType := Data^;
  if PacketType <> VORBIS_PACKET_IDENTIFICATION then
    Exit;
  // Magic 'vorbis'
  for i := 0 to 5 do
    if Data[1 + i] <> VORBIS_HEADER_MAGIC[i] then
      Exit;

  BrInitLSB(Br, Data + 7, DataLen - 7);

  Setup.Ident.Version := BrRead(Br, 32);
  if Setup.Ident.Version <> 0 then
    Exit;

  Setup.Ident.Channels := Byte(BrRead(Br, 8));
  Setup.Ident.SampleRate := BrRead(Br, 32);
  Setup.Ident.BitrateMax := Integer(BrRead(Br, 32));
  Setup.Ident.BitrateNominal := Integer(BrRead(Br, 32));
  Setup.Ident.BitrateMin := Integer(BrRead(Br, 32));

  BS0 := BrRead(Br, 4);
  BS1 := BrRead(Br, 4);
  Setup.Ident.BlockSize0Exp := BS0;
  Setup.Ident.BlockSize1Exp := BS1;
  Setup.Ident.BlockSize0 := 1 shl BS0;
  Setup.Ident.BlockSize1 := 1 shl BS1;

  Setup.Ident.FramingBit := BrRead(Br, 1) <> 0;
  if not Setup.Ident.FramingBit then
    Exit;

  if Setup.Ident.Channels = 0 then
    Exit;
  if Setup.Ident.SampleRate = 0 then
    Exit;
  if (BS0 < 6) or (BS1 > 13) then
    Exit;
  if BS1 < BS0 then
    Exit;

  Result := True;
end;

// ---------------------------------------------------------------------------
// Comment header (skip)
// ---------------------------------------------------------------------------

function VorbisParseComment(Data: PByte; DataLen: Integer): Boolean;
var
  i: Integer;
begin
  Result := False;
  if DataLen < 7 then
    Exit;
  if Data^ <> VORBIS_PACKET_COMMENT then
    Exit;
  for i := 0 to 5 do
    if Data[1 + i] <> VORBIS_HEADER_MAGIC[i] then
      Exit;
  // Content is metadata text — not needed for decode
  Result := True;
end;

// ---------------------------------------------------------------------------
// Setup header — codebook parse
// ---------------------------------------------------------------------------

function ParseCodebooks(var Br: TAudioBitReader; var CBs: TArray<TVorbisCodebook>; Count: Integer): Boolean;
var
  i, j: Integer;
  CB: TVorbisCodebook;
  SyncPat: Cardinal;
  Ordered: Boolean;
  Sparse: Boolean;
  EntryCount: Integer;
  LookupType: Integer;
  ValueBits: Integer;
  MultCount: Integer;
  RawVal: Cardinal;
  TotalEntries, TotalValues: Int64;
begin
  Result := False;
  SetLength(CBs, Count);
  TotalEntries := 0;
  TotalValues := 0;

  for i := 0 to Count - 1 do
  begin
    CB := Default(TVorbisCodebook);

    // Sync pattern: 0x564342 ("VCB" = 0x42 0x43 0x56 in MSB notation, but LSB-first)
    SyncPat := BrRead(Br, 24);
    if SyncPat <> $564342 then
      Exit;

    CB.Dimensions := BrRead(Br, 16);
    EntryCount := BrRead(Br, 24);
    CB.Entries := EntryCount;
    Inc(TotalEntries, EntryCount);
    if (CB.Dimensions = 0) or (EntryCount = 0) or (TotalEntries > 2097152) then
      Exit;
    SetLength(CB.Lengths, EntryCount);

    Ordered := BrRead(Br, 1) <> 0;

    if not Ordered then
    begin
      Sparse := BrRead(Br, 1) <> 0;
      if Sparse then
      begin
        // Each entry: 1 flag bit, if set then 5-bit length
        for j := 0 to EntryCount - 1 do
        begin
          if BrRead(Br, 1) <> 0 then
            CB.Lengths[j] := Byte(BrRead(Br, 5) + 1)
          else
            CB.Lengths[j] := 0; // unused
        end;
      end
      else
      begin
        // All entries: 5-bit length each
        for j := 0 to EntryCount - 1 do
          CB.Lengths[j] := Byte(BrRead(Br, 5) + 1);
      end;
    end
    else
    begin
      // Ordered: lengths are run-length encoded
      var CurLen: Integer := BrRead(Br, 5) + 1;
      j := 0;
      while j < EntryCount do
      begin
        if (CurLen > 32) or (Br.Pos >= Br.Limit) then
          Exit;
        var RunLen: Integer := BrRead(Br, VorbisILog(EntryCount - j));
        while (RunLen > 0) and (j < EntryCount) do
        begin
          CB.Lengths[j] := Byte(CurLen);
          Inc(j);
          Dec(RunLen);
        end;
        Inc(CurLen);
      end;
    end;

    // Lookup type
    LookupType := BrRead(Br, 4);
    CB.LookupType := LookupType;
    if LookupType <> 0 then
    begin
      Inc(TotalValues, Int64(EntryCount) * CB.Dimensions);
      if TotalValues > 8388608 then
        Exit;
    end;

    if LookupType = VORBIS_LOOKUP_NONE then
    begin
      // No VQ
    end
    else if (LookupType = VORBIS_LOOKUP_TYPE1) or (LookupType = VORBIS_LOOKUP_TYPE2) then
    begin
      CB.MinValue := VorbisFloat32Unpack(BrRead(Br, 32));
      CB.DeltaValue := VorbisFloat32Unpack(BrRead(Br, 32));
      ValueBits := BrRead(Br, 4) + 1;
      CB.ValueBits := ValueBits;
      CB.SequenceP := BrRead(Br, 1) <> 0;

      if LookupType = VORBIS_LOOKUP_TYPE1 then
        MultCount := VorbisLookup1Values(EntryCount, CB.Dimensions)
      else
        MultCount := EntryCount * CB.Dimensions;

      SetLength(CB.Multiplicands, MultCount);
      for j := 0 to MultCount - 1 do
      begin
        RawVal := BrRead(Br, ValueBits);
        CB.Multiplicands[j] := RawVal; // stored as raw int; VorbisCodebookInit converts
      end;
    end
    else
      Exit; // unknown lookup type

    // Build Huffman decode table
    if not VorbisCodebookInit(CB) then
      Exit;
    CBs[i] := CB;
  end;

  Result := True;
end;

// ---------------------------------------------------------------------------
// Setup header — floor parse
// ---------------------------------------------------------------------------

// Sort the floor1 X list and compute XSorted (argsort)
procedure SortFloor1X(var F: TVorbisFloor1);
var
  i, j, Tmp: Integer;
begin
  // XSorted[I] = original index of the I-th smallest X
  SetLength(F.XSorted, F.XListCount);
  for i := 0 to F.XListCount - 1 do
    F.XSorted[i] := i;
  // Insertion sort (list is small, <= 65 elements)
  for i := 1 to F.XListCount - 1 do
  begin
    j := i;
    while (j > 0) and (F.XList[F.XSorted[j]] < F.XList[F.XSorted[j - 1]]) do
    begin
      Tmp := F.XSorted[j];
      F.XSorted[j] := F.XSorted[j - 1];
      F.XSorted[j - 1] := Tmp;
      Dec(j);
    end;
  end;
end;

function ParseFloors(var Br: TAudioBitReader; var Floors: TArray<TVorbisFloor>; Count: Integer; BlockSize0, BlockSize1: Integer): Boolean;
var
  i, j, k: Integer;
  FType: Integer;
  F: TVorbisFloor;
  Partitions: Integer;
  ClassCount: Integer;
  MaxClass: Integer;
  XListCount: Integer;
begin
  Result := False;
  SetLength(Floors, Count);

  for i := 0 to Count - 1 do
  begin
    F := Default(TVorbisFloor);
    FType := BrRead(Br, 16);
    F.FloorType := FType;

    if FType = VORBIS_FLOOR_TYPE_0 then
    begin
      // Floor 0 is parsed for completeness but not supported for decode.
      F.Floor0.Order := BrRead(Br, 8);
      F.Floor0.Rate := BrRead(Br, 16);
      F.Floor0.BarkMapSize := BrRead(Br, 16);
      F.Floor0.AmplitudeBits := BrRead(Br, 6);
      F.Floor0.AmplitudeOffset := BrRead(Br, 8);
      F.Floor0.NumberOfBooks := BrRead(Br, 4) + 1;
      for j := 0 to F.Floor0.NumberOfBooks - 1 do
        F.Floor0.BookList[j] := BrRead(Br, 8);
    end
    else if FType = VORBIS_FLOOR_TYPE_1 then
    begin
      Partitions := BrRead(Br, 5);
      F.Floor1.Partitions := Partitions;
      SetLength(F.Floor1.PartitionClassList, Partitions);

      MaxClass := -1;
      for j := 0 to Partitions - 1 do
      begin
        F.Floor1.PartitionClassList[j] := BrRead(Br, 4);
        if F.Floor1.PartitionClassList[j] > MaxClass then
          MaxClass := F.Floor1.PartitionClassList[j];
      end;

      ClassCount := MaxClass + 1;
      F.Floor1.ClassCount := ClassCount;
      SetLength(F.Floor1.Classes, ClassCount);

      for j := 0 to ClassCount - 1 do
      begin
        F.Floor1.Classes[j].Dimensions := BrRead(Br, 3) + 1;
        F.Floor1.Classes[j].SubClasses := BrRead(Br, 2);
        if F.Floor1.Classes[j].SubClasses <> 0 then
          F.Floor1.Classes[j].MasterBook := BrRead(Br, 8)
        else
          F.Floor1.Classes[j].MasterBook := -1;
        for k := 0 to (1 shl F.Floor1.Classes[j].SubClasses) - 1 do
          F.Floor1.Classes[j].SubClassBooks[k] := Integer(BrRead(Br, 8)) - 1;
      end;

      F.Floor1.Multiplier := BrRead(Br, 2) + 1;
      F.Floor1.RangeBits := BrRead(Br, 4);

      // X list: always starts with 0 and (BlockSize/2); then partition points
      XListCount := 2;
      for j := 0 to Partitions - 1 do
        Inc(XListCount, F.Floor1.Classes[F.Floor1.PartitionClassList[j]].Dimensions);

      SetLength(F.Floor1.XList, XListCount);
      F.Floor1.XList[0] := 0;
      F.Floor1.XList[1] := 1 shl F.Floor1.RangeBits; // spec 7.2.2

      var XIdx: Integer := 2;
      for j := 0 to Partitions - 1 do
      begin
        var Cls := F.Floor1.Classes[F.Floor1.PartitionClassList[j]];
        for k := 0 to Cls.Dimensions - 1 do
        begin
          F.Floor1.XList[XIdx] := BrRead(Br, F.Floor1.RangeBits);
          Inc(XIdx);
        end;
      end;
      F.Floor1.XListCount := XListCount;

      // Precompute sorted index and low/high neighbours (spec 9.2.3, 9.2.4)
      SortFloor1X(F.Floor1);
      SetLength(F.Floor1.LowNeighbor, XListCount);
      SetLength(F.Floor1.HighNeighbor, XListCount);
      for j := 2 to XListCount - 1 do
      begin
        var Lo := -1;
        var Hi := -1;
        for k := 0 to j - 1 do
        begin
          if (F.Floor1.XList[k] < F.Floor1.XList[j]) and ((Lo < 0) or (F.Floor1.XList[k] > F.Floor1.XList[Lo])) then
            Lo := k;
          if (F.Floor1.XList[k] > F.Floor1.XList[j]) and ((Hi < 0) or (F.Floor1.XList[k] < F.Floor1.XList[Hi])) then
            Hi := k;
        end;
        if (Lo < 0) or (Hi < 0) then
          Exit; // X values must be bracketed by 0 and 1 shl RangeBits
        F.Floor1.LowNeighbor[j] := Lo;
        F.Floor1.HighNeighbor[j] := Hi;
      end;
    end
    else
      Exit; // unknown floor type

    Floors[i] := F;
  end;

  Result := True;
end;

// ---------------------------------------------------------------------------
// Setup header — residue parse
// ---------------------------------------------------------------------------

function ParseResidues(var Br: TAudioBitReader; var Residues: TArray<TVorbisResidue>; Count: Integer): Boolean;
var
  i, j, k: Integer;
  Res: TVorbisResidue;
  MaxPass: Integer;
begin
  Result := False;
  SetLength(Residues, Count);

  for i := 0 to Count - 1 do
  begin
    Res := Default(TVorbisResidue);
    Res.ResType := BrRead(Br, 16);
    if Res.ResType > 2 then
      Exit;

    Res.StartSample := BrRead(Br, 24);
    Res.EndSample := BrRead(Br, 24);
    Res.PartitionSize := BrRead(Br, 24) + 1;
    Res.Classifications := BrRead(Br, 6) + 1;
    Res.ClassBook := BrRead(Br, 8);

    // Cascade bitmasks for all classifications first, then the books (spec 8.6.1)
    var Cascade: array[0..63] of Integer;
    for j := 0 to Res.Classifications - 1 do
    begin
      var HighBits: Integer := 0;
      var LowBits: Integer := BrRead(Br, 3);
      if BrRead(Br, 1) <> 0 then
        HighBits := BrRead(Br, 5);
      Cascade[j] := (HighBits shl 3) or LowBits;
    end;
    MaxPass := 0;
    for j := 0 to Res.Classifications - 1 do
      for k := 0 to 7 do
      begin
        if (Cascade[j] and (1 shl k)) <> 0 then
        begin
          Res.Books[j][k] := BrRead(Br, 8);
          if k + 1 > MaxPass then
            MaxPass := k + 1;
        end
        else
          Res.Books[j][k] := -1;
      end;
    Res.StageCount := MaxPass;
    Residues[i] := Res;
  end;

  Result := True;
end;

// ---------------------------------------------------------------------------
// Setup header — mapping parse
// ---------------------------------------------------------------------------

function ParseMappings(var Br: TAudioBitReader; var Mappings: TArray<TVorbisMapping>; Count, Channels: Integer): Boolean;
var
  i, j: Integer;
  M: TVorbisMapping;
  MType: Integer;
  Submaps: Integer;
begin
  Result := False;
  SetLength(Mappings, Count);

  for i := 0 to Count - 1 do
  begin
    M := Default(TVorbisMapping);
    MType := BrRead(Br, 16);
    if MType <> 0 then
      Exit; // only mapping type 0 defined in Vorbis I

    if BrRead(Br, 1) <> 0 then
      Submaps := BrRead(Br, 4) + 1
    else
      Submaps := 1;
    M.Submaps := Submaps;

    if BrRead(Br, 1) <> 0 then
    begin
      // Square polar channel coupling
      M.Couplings := BrRead(Br, 8) + 1;
      SetLength(M.CouplingList, M.Couplings);
      for j := 0 to M.Couplings - 1 do
      begin
        M.CouplingList[j].Magnitude := BrRead(Br, VorbisILog(Channels - 1));
        M.CouplingList[j].Angle := BrRead(Br, VorbisILog(Channels - 1));
        if M.CouplingList[j].Magnitude = M.CouplingList[j].Angle then
          Exit;
      end;
    end
    else
      M.Couplings := 0;

    if BrRead(Br, 2) <> 0 then
      Exit; // reserved field must be 0

    SetLength(M.Mux, Channels);
    if Submaps > 1 then
    begin
      for j := 0 to Channels - 1 do
        M.Mux[j] := BrRead(Br, 4);
    end
    else
      for j := 0 to Channels - 1 do
        M.Mux[j] := 0;

    for j := 0 to Submaps - 1 do
    begin
      BrRead(Br, 8); // time configuration placeholder (unused in Vorbis I)
      M.SubMapFloor[j] := BrRead(Br, 8);
      M.SubMapResidue[j] := BrRead(Br, 8);
    end;

    Mappings[i] := M;
  end;

  Result := True;
end;

// ---------------------------------------------------------------------------
// Setup header — mode parse
// ---------------------------------------------------------------------------

function ParseModes(var Br: TAudioBitReader; var Modes: TArray<TVorbisMode>; Count: Integer): Boolean;
var
  i: Integer;
begin
  Result := False;
  SetLength(Modes, Count);
  for i := 0 to Count - 1 do
  begin
    Modes[i].BlockFlag := BrRead(Br, 1) <> 0;
    Modes[i].WindowType := BrRead(Br, 16);
    Modes[i].TransformType := BrRead(Br, 16);
    Modes[i].Mapping := BrRead(Br, 8);
    if Modes[i].WindowType <> 0 then
      Exit; // only type 0 in Vorbis I
    if Modes[i].TransformType <> 0 then
      Exit; // only MDCT in Vorbis I
  end;
  Result := True;
end;

// ---------------------------------------------------------------------------
// Precompute sine windows
// ---------------------------------------------------------------------------

procedure BuildWindows(var Setup: TVorbisSetup);
var
  N0, N1: Integer;
  i: Integer;
begin
  N0 := Setup.Ident.BlockSize0;
  N1 := Setup.Ident.BlockSize1;

  SetLength(Setup.Window0, N0);
  SetLength(Setup.Window1, N1);

  // Vorbis I window: w[i] = sin(pi/2 * sin^2(pi*(i+0.5)/N))
  for i := 0 to N0 - 1 do
  begin
    var S: Single := Sin(Pi * (i + 0.5) / N0);
    Setup.Window0[i] := Sin(Pi / 2.0 * S * S);
  end;
  for i := 0 to N1 - 1 do
  begin
    var S: Single := Sin(Pi * (i + 0.5) / N1);
    Setup.Window1[i] := Sin(Pi / 2.0 * S * S);
  end;
end;

// ---------------------------------------------------------------------------
// VorbisParseSetup
// ---------------------------------------------------------------------------

function ValidateSetup(const S: TVorbisSetup): Boolean;
var
  i, j, k, B: Integer;
begin
  Result := False;
  for i := 0 to S.FloorCount - 1 do
    if S.Floors[i].FloorType = 0 then
    begin
      if (S.Floors[i].Floor0.Order = 0) or (S.Floors[i].Floor0.Rate = 0) or (S.Floors[i].Floor0.BarkMapSize = 0) then
        Exit;
      for j := 0 to S.Floors[i].Floor0.NumberOfBooks - 1 do
      begin
        B := S.Floors[i].Floor0.BookList[j];
        if (B < 0) or (B >= S.CodebookCount) then
          Exit;
        if S.Codebooks[B].LookupType = 0 then
          Exit;
      end;
    end
    else
    begin
      for j := 0 to S.Floors[i].Floor1.ClassCount - 1 do
      begin
        if S.Floors[i].Floor1.Classes[j].SubClasses > 0 then
          if (S.Floors[i].Floor1.Classes[j].MasterBook < 0)
            or (S.Floors[i].Floor1.Classes[j].MasterBook >= S.CodebookCount) then
            Exit;
        for k := 0 to (1 shl S.Floors[i].Floor1.Classes[j].SubClasses) - 1 do
          if S.Floors[i].Floor1.Classes[j].SubClassBooks[k] >= S.CodebookCount then
            Exit;
      end;
      for j := 1 to S.Floors[i].Floor1.XListCount - 1 do
        if S.Floors[i].Floor1.XList[S.Floors[i].Floor1.XSorted[j - 1]]
          = S.Floors[i].Floor1.XList[S.Floors[i].Floor1.XSorted[j]] then
          Exit;
    end;
  for i := 0 to S.ResidueCount - 1 do
  begin
    if (S.Residues[i].ClassBook < 0) or (S.Residues[i].ClassBook >= S.CodebookCount) then
      Exit;
    if S.Residues[i].StartSample > S.Residues[i].EndSample then
      Exit;
    for j := 0 to S.Residues[i].Classifications - 1 do
      for k := 0 to 7 do
      begin
        B := S.Residues[i].Books[j][k];
        if B >= S.CodebookCount then
          Exit;
        if B >= 0 then
          if S.Codebooks[B].LookupType = 0 then
            Exit;
      end;
  end;
  for i := 0 to S.MappingCount - 1 do
  begin
    for j := 0 to S.Ident.Channels - 1 do
      if S.Mappings[i].Mux[j] >= S.Mappings[i].Submaps then
        Exit;
    for j := 0 to S.Mappings[i].Couplings - 1 do
      if (S.Mappings[i].CouplingList[j].Magnitude >= S.Ident.Channels)
        or (S.Mappings[i].CouplingList[j].Angle >= S.Ident.Channels) then
        Exit;
    for j := 0 to S.Mappings[i].Submaps - 1 do
      if (S.Mappings[i].SubMapFloor[j] >= S.FloorCount) or (S.Mappings[i].SubMapResidue[j] >= S.ResidueCount) then
        Exit;
  end;
  for i := 0 to S.ModeCount - 1 do
    if S.Modes[i].Mapping >= S.MappingCount then
      Exit;
  Result := True;
end;

function VorbisParseSetup(Data: PByte; DataLen: Integer; var Setup: TVorbisSetup): Boolean;
var
  Br: TAudioBitReader;
  i: Integer;
  PacketType: Byte;
  CBCount: Integer;
  FloorCount: Integer;
  ResCount: Integer;
  MapCount: Integer;
  ModeCount: Integer;
  TimeCount: Integer;
begin
  Result := False;
  if DataLen < 7 then
    Exit;

  PacketType := Data^;
  if PacketType <> VORBIS_PACKET_SETUP then
    Exit;
  for i := 0 to 5 do
    if Data[1 + i] <> VORBIS_HEADER_MAGIC[i] then
      Exit;

  BrInitLSB(Br, Data + 7, DataLen - 7);

  // Codebooks
  CBCount := BrRead(Br, 8) + 1;
  Setup.CodebookCount := CBCount;
  if not ParseCodebooks(Br, Setup.Codebooks, CBCount) then
    Exit;

  // Time domains (Vorbis I: count+1, all must be type 0, ignored)
  TimeCount := BrRead(Br, 6) + 1;
  for i := 0 to TimeCount - 1 do
    if BrRead(Br, 16) <> 0 then
      Exit;

  // Floors
  FloorCount := BrRead(Br, 6) + 1;
  Setup.FloorCount := FloorCount;
  if not ParseFloors(Br, Setup.Floors, FloorCount, Setup.Ident.BlockSize0, Setup.Ident.BlockSize1) then
    Exit;

  // Residues
  ResCount := BrRead(Br, 6) + 1;
  Setup.ResidueCount := ResCount;
  if not ParseResidues(Br, Setup.Residues, ResCount) then
    Exit;

  // Mappings
  MapCount := BrRead(Br, 6) + 1;
  Setup.MappingCount := MapCount;
  if not ParseMappings(Br, Setup.Mappings, MapCount, Setup.Ident.Channels) then
    Exit;

  // Modes
  ModeCount := BrRead(Br, 6) + 1;
  Setup.ModeCount := ModeCount;
  if not ParseModes(Br, Setup.Modes, ModeCount) then
    Exit;

  // Framing bit
  if BrRead(Br, 1) = 0 then
    Exit;

  if (Br.Pos > Br.Limit) or not ValidateSetup(Setup) then
    Exit;

  // Precompute windows
  BuildWindows(Setup);

  Setup.Initialized := True;
  Result := True;
end;

end.

