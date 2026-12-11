unit FMXAudio.Audio.PCM;

interface

uses
  System.SysUtils, FMXAudio.Types, PCM.Audio, PCM.Audio.Backend;

type
  TPCMAudioBackendFactory = reference to function(const Format: TPCMAudioFormat): IPCMAudioBackend;

  TPCMAudioOutput = class(TInterfacedObject, IAudioOutput, IAudioOutputPlaybackControl, IAudioOutputDrain)
  private
    FAudio: TPCMAudio;
    FBackendKind: TPCMAudioBackendKind;
    FSilent, FPaused: Boolean;
    FSilentSubmitted, FSilentPlayed, FSilentStartedAt, FSilentTotal: Int64;
    FSubmittedAtClear: UInt64;
    FRate, FChannels: Integer;
    FPlayed: Int64;
    FLastPlayed: Cardinal;
    FAttackFrames, FAttackPosition: Integer;
    FPending: TArray<SmallInt>;
    FPendingFrames: Integer;
    FBackendFactory: TPCMAudioBackendFactory;
    procedure RefreshSilentOutput;
    procedure QueueSilentFrames;
    function SilentPlayedFrames: Int64;
    function GetBackendKind: TPCMAudioBackendKind;
    function GetSelectionError: string;
  public
    constructor Create(const BackendFactory: TPCMAudioBackendFactory = nil); overload;
    constructor Create(BackendKind: TPCMAudioBackendKind); overload;
    destructor Destroy; override;
    procedure Open(SampleRate, Channels: Integer);
    procedure Write(const Frame: TAudioFrame);
    procedure Flush;
    procedure Clear;
    function BufferedFrames: Integer;
    function PlayedFrames(out Frames: Int64): Boolean;
    function SetPaused(Value: Boolean): Boolean;
    property BackendKind: TPCMAudioBackendKind read GetBackendKind;
    property SelectionError: string read GetSelectionError;
  end;

implementation

uses
  System.Math, System.Diagnostics;

constructor TPCMAudioOutput.Create(const BackendFactory: TPCMAudioBackendFactory);
begin
  inherited Create;
  FBackendFactory := BackendFactory;
end;

constructor TPCMAudioOutput.Create(BackendKind: TPCMAudioBackendKind);
begin
  inherited Create;
  FBackendKind := BackendKind;
end;

function TPCMAudioOutput.GetBackendKind: TPCMAudioBackendKind;
begin
  Result := FAudio.BackendKind;
end;

function TPCMAudioOutput.GetSelectionError: string;
begin
  Result := FAudio.SelectionError;
end;

destructor TPCMAudioOutput.Destroy;
begin
  FAudio.Free;
  inherited
end;

procedure TPCMAudioOutput.Open(SampleRate, Channels: Integer);
var
  Format: TPCMAudioFormat;
begin
  FreeAndNil(FAudio);
  Format.SampleRate := SampleRate;
  Format.Channels := Channels;
  Format.BlockFrames := 1024;
  Format.BlockCount := Max(32, (SampleRate + 1023) div 1024 + 8);
  if Assigned(FBackendFactory) then
    FAudio := TPCMAudio.Create(Format, FBackendFactory(Format))
  else
    FAudio := TPCMAudio.Create(Format, FBackendKind, TPCMAudioUsage.Media);
  if FAudio.Error <> '' then
    raise EPlayerError.Create('PCM audio: ' + FAudio.Error);
  FRate := SampleRate;
  FChannels := Channels;
  FSilent := FAudio.BackendKind = TPCMAudioBackendKind.Null;
  FPaused := False;
  FAttackFrames := Max(2, SampleRate div 200); // 5 ms removes the initial sample step.
  FAttackPosition := 0;
  SetLength(FPending, 1024 * Channels);
  FPlayed := 0;
  FLastPlayed := 0;
  FPendingFrames := 0;
  FSilentSubmitted := 0;
  FSilentPlayed := 0;
  FSilentTotal := 0;
  FSubmittedAtClear := 0;
  FSilentStartedAt := TStopwatch.GetTimeStamp;
end;

procedure TPCMAudioOutput.Write(const Frame: TAudioFrame);
var
  Offset, Count, i, Ch, Index: Integer;
begin
  if (FAudio = nil)
    or (Frame.SampleRate <> FRate)
    or (Frame.Channels <> FChannels)
    or (Frame.Frames < 0)
    or (Length(Frame.Samples) <> Int64(Frame.Frames) * FChannels) then
    raise EPlayerError.Create('Invalid PCM output format');
  Offset := 0;
  while Offset < Frame.Frames do
  begin
    Count := Min(1024 - FPendingFrames, Frame.Frames - Offset);
    Move(Frame.Samples[Offset * FChannels], FPending[FPendingFrames * FChannels], Count * FChannels * SizeOf(SmallInt));
    for i := 0 to Min(Count, FAttackFrames - FAttackPosition) - 1 do
    begin
      for Ch := 0 to FChannels - 1 do
      begin
        Index := (FPendingFrames + i) * FChannels + Ch;
        FPending[Index] := Round(FPending[Index] * (FAttackPosition / (FAttackFrames - 1)));
      end;
      Inc(FAttackPosition);
    end;
    Inc(FPendingFrames, Count);
    if FPendingFrames = 1024 then
      Flush;
    Inc(Offset, Count);
  end;
end;

procedure TPCMAudioOutput.Flush;
var
  Before, After: TPCMAudioQueueState;
begin
  if FPendingFrames = 0 then
    Exit;
  RefreshSilentOutput;
  if FSilent then
  begin
    QueueSilentFrames;
    Exit;
  end;
  Before := FAudio.QueueState;
  FAudio.Submit(FPending, FPendingFrames);
  After := FAudio.QueueState;
  if FAudio.Error <> '' then
    raise EPlayerError.Create('PCM audio: ' + FAudio.Error);
  if After.DroppedSamples <> Before.DroppedSamples then
  begin
    RefreshSilentOutput;
    if not FSilent then
      raise EPlayerError.Create('PCM output queue overflow');
    QueueSilentFrames;
  end;
  FPendingFrames := 0;
end;

procedure TPCMAudioOutput.Clear;
begin
  if FAudio <> nil then
  begin
    FAudio.Clear;
    FSubmittedAtClear := FAudio.QueueState.SubmittedSamples;
  end;
  FPlayed := 0;
  FLastPlayed := 0;
  FAttackPosition := 0;
  FPendingFrames := 0;
  FSilentSubmitted := 0;
  FSilentPlayed := 0;
  FSilentTotal := 0;
  FSilentStartedAt := TStopwatch.GetTimeStamp;
end;

procedure TPCMAudioOutput.RefreshSilentOutput;
begin
  var Silent := FAudio.BackendKind = TPCMAudioBackendKind.Null;
  if Silent = FSilent then
    Exit;
  if Silent then
  begin
    // Endpoint replacement discards the old queue. Keep the stream position
    // aligned with the next frame, just as when switching between devices.
    var Submitted := FAudio.QueueState.SubmittedSamples - FSubmittedAtClear;
    FPlayed := Max(FPlayed, Int64(Submitted));
    FLastPlayed := UInt64(FPlayed) and High(Cardinal);
  end
  else
  begin
    Inc(FSilentTotal, FSilentSubmitted);
    if FPaused then
      FAudio.SetPaused(True);
  end;
  FSilent := Silent;
  FSilentSubmitted := 0;
  FSilentPlayed := 0;
  FSilentStartedAt := TStopwatch.GetTimeStamp;
end;

procedure TPCMAudioOutput.QueueSilentFrames;
begin
  if SilentPlayedFrames = FSilentSubmitted then
  begin
    FSilentPlayed := FSilentSubmitted;
    FSilentStartedAt := TStopwatch.GetTimeStamp;
  end;
  Inc(FSilentSubmitted, FPendingFrames);
  FPendingFrames := 0;
end;

function TPCMAudioOutput.SilentPlayedFrames: Int64;
begin
  Result := FSilentPlayed;
  if not FPaused and (Result < FSilentSubmitted) then
  begin
    var Elapsed := TStopwatch.GetTimeStamp - FSilentStartedAt;
    var Frequency := TStopwatch.Frequency;
    Result := Min(FSilentSubmitted, Result + (Elapsed div Frequency) * FRate +
      (Elapsed mod Frequency) * FRate div Frequency);
  end;
end;

function TPCMAudioOutput.SetPaused(Value: Boolean): Boolean;
begin
  if FAudio = nil then
    Exit(False);
  RefreshSilentOutput;
  if not FSilent then
  begin
    Result := FAudio.SetPaused(Value);
    if Result or not Value then
      FPaused := Value;
    Exit;
  end;
  if Value <> FPaused then
  begin
    FSilentPlayed := SilentPlayedFrames;
    FSilentStartedAt := TStopwatch.GetTimeStamp;
    FPaused := Value;
  end;
  Result := True;
end;

function TPCMAudioOutput.BufferedFrames: Integer;
begin
  if FAudio = nil then
    Exit(0);
  RefreshSilentOutput;
  if FSilent then
    Exit(FSilentSubmitted - SilentPlayedFrames + FPendingFrames);
  Result := FAudio.QueueState.QueuedBlocks * 1024 + FPendingFrames;
  if FAudio.Error <> '' then
    raise EPlayerError.Create('PCM audio: ' + FAudio.Error);
end;

function TPCMAudioOutput.PlayedFrames(out Frames: Int64): Boolean;
var
  State: TPCMAudioQueueState;
begin
  Frames := 0;
  Result := False;
  if FAudio = nil then
    Exit;
  RefreshSilentOutput;
  if FSilent then
  begin
    Frames := FPlayed + FSilentTotal + SilentPlayedFrames;
    Exit(True);
  end;
  State := FAudio.QueueState;
  if FAudio.Error <> '' then
    raise EPlayerError.Create('PCM audio: ' + FAudio.Error);
  if not State.PositionKnown then
    Exit;
  Inc(FPlayed, Int64((UInt64(State.PlayedSamples) + UInt64($100000000) - UInt64(FLastPlayed)) and UInt64($FFFFFFFF)));
  FLastPlayed := State.PlayedSamples;
  Frames := FPlayed + FSilentTotal;
  Result := True;
end;

end.
