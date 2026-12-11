unit AudioDemo.Visualizer;

interface

uses
  System.Types, System.UITypes, System.Math, FMX.Types, FMX.Graphics,
  FMXAudio.Engine, AudioDemo.Spectrum;

type
  // The three basic RetroTune modes: bars, filled curve and FFT history.
  TNightVisualizer = class
  private
    FBands: TTuneSpectrum;
    FHistory: TBitmap;
    FLastPosition: Int64;
    FMaxHz: Single;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Reset;
    procedure Update(const Snapshot: TAudioSnapshot);
    procedure Paint(Canvas: TCanvas; const Bounds: TRectF; Mode: Integer);
  end;

implementation

uses
  System.SysUtils, FMXAudio.Types;

constructor TNightVisualizer.Create;
begin
  inherited;
  FHistory := TBitmap.Create(320, TUNE_SPECTRUM_BANDS);
  Reset;
end;

destructor TNightVisualizer.Destroy;
begin
  FHistory.Free;
  inherited;
end;

procedure TNightVisualizer.Reset;
begin
  FBands := Default(TTuneSpectrum);
  FLastPosition := -1;
  FMaxHz := 20000;
  FHistory.Clear($FFF8F9FD);
end;

procedure TNightVisualizer.Update(const Snapshot: TAudioSnapshot);
var
  Samples: TTunePCMWindow;
  Target: TTuneSpectrum;
  Pixels: TBitmapData;
  i, x, y: Integer;
  Value: Single;
  Color: TAlphaColor;
begin
  if (Snapshot.State <> TPlayerState.Playing)
    or (Snapshot.VisualizationRate <= 0)
    or (Snapshot.Position = FLastPosition) then
    Exit;
  if (FLastPosition >= 0)
    and ((Snapshot.Position < FLastPosition) or (Snapshot.Position - FLastPosition > PLAYER_TIME_BASE)) then
    Reset;
  FLastPosition := Snapshot.Position;
  FMaxHz := Min(20000, Snapshot.VisualizationRate / 2);
  Move(Snapshot.Visualization, Samples, SizeOf(Samples));
  AnalyzeSpectrum(Samples, Snapshot.VisualizationRate, Target);
  // RetroTune attack / release smoothing.
  for i := 0 to High(FBands) do
    FBands[i] := FBands[i] + (Target[i] - FBands[i]) * IfThen(Target[i] > FBands[i], 0.65, 0.18);
  if FHistory.Map(TMapAccess.ReadWrite, Pixels) then
  try
      // Same history algorithm as RetroTune, rotated: time runs left to right,
      // logarithmic frequency runs bottom to top. The palette matches Night.
    for y := 0 to FHistory.Height - 1 do
      for x := 0 to FHistory.Width - 2 do
        Pixels.SetPixel(x, y, Pixels.GetPixel(x + 1, y));
    for i := 0 to High(Target) do
    begin
      Value := Target[i];
      Color :=
        $FF000000 or (Round(248 - Value * 200) shl 16) or (Round(249 - Value * 170) shl 8) or Round(253 - Value * 11);
      Pixels.SetPixel(FHistory.Width - 1, FHistory.Height - 1 - i, Color);
    end;
  finally
    FHistory.Unmap(Pixels);
  end;
end;

procedure TNightVisualizer.Paint(Canvas: TCanvas; const Bounds: TRectF; Mode: Integer);
var
  R: TRectF;
  i: Integer;
  X, Y, Step: Single;
  Area, Curve: TPathData;
  Saved: TCanvasSaveState;
begin
  if (Bounds.Width <= 48) or (Bounds.Height <= 20) then
    Exit;
  Saved := Canvas.SaveState;
  try
    Canvas.Fill.Kind := TBrushKind.Solid;
    Canvas.Fill.Color := $FFF8F9FD;
    Canvas.FillRect(Bounds, 4, 4, AllCorners, 1);
    R := RectF(Bounds.Left + 42, Bounds.Top + 4, Bounds.Right - 4, Bounds.Bottom - 18);
    Canvas.Font.Size := 10;
    Canvas.Fill.Color := $FF65708E;
    if Mode = 2 then
    begin
      Canvas.DrawBitmap(FHistory, RectF(0, 0, FHistory.Width, FHistory.Height), R, 1, True);
      Canvas.FillText(
        RectF(Bounds.Left + 3, R.Top, R.Left - 4, R.Top + 14),
        FormatFloat('0.#', FMaxHz / 1000) + ' kHz',
        False,
        1,
        [],
        TTextAlign.Leading,
        TTextAlign.Center
      );
      Canvas.FillText(
        RectF(Bounds.Left + 3, R.CenterPoint.Y - 7, R.Left - 4, R.CenterPoint.Y + 7),
        FormatFloat('0', Sqrt(30 * FMaxHz)) + ' Hz',
        False,
        1,
        [],
        TTextAlign.Leading,
        TTextAlign.Center
      );
      Canvas.FillText(
        RectF(Bounds.Left + 3, R.Bottom - 14, R.Left - 4, R.Bottom),
        '30 Hz',
        False,
        1,
        [],
        TTextAlign.Leading,
        TTextAlign.Center
      );
      Canvas.FillText(
        RectF(R.Left, R.Bottom, R.Right, Bounds.Bottom),
        'History →',
        False,
        1,
        [],
        TTextAlign.Trailing,
        TTextAlign.Center
      );
      Exit;
    end;
    R.Left := Bounds.Left + 8;
    Canvas.Stroke.Kind := TBrushKind.Solid;
    Canvas.Stroke.Color := $FFD8DEEF;
    for i := 1 to 3 do
      Canvas.DrawLine(PointF(R.Left, R.Top + R.Height * i / 4), PointF(R.Right, R.Top + R.Height * i / 4), 1);
    Step := R.Width / TUNE_SPECTRUM_BANDS;
    Canvas.Fill.Color := $FF304FF2;
    if Mode = 0 then
    begin
      for i := 0 to High(FBands) do
      begin
        X := R.Left + i * Step;
        Y := R.Bottom - FBands[i] * R.Height;
        Canvas.FillRect(RectF(X + Step * 0.12, Y, X + Step * 0.88, R.Bottom), 1, 1, AllCorners, 1);
      end;
    end
    else
    begin
      Area := TPathData.Create;
      Curve := TPathData.Create;
      try
        Area.MoveTo(PointF(R.Left, R.Bottom));
        for i := 0 to High(FBands) do
        begin
          X := R.Left + i * R.Width / High(FBands);
          Y := R.Bottom - FBands[i] * R.Height;
          Area.LineTo(PointF(X, Y));
          if i = 0 then
            Curve.MoveTo(PointF(X, Y))
          else
            Curve.LineTo(PointF(X, Y));
        end;
        Area.LineTo(PointF(R.Right, R.Bottom));
        Area.ClosePath;
        Canvas.Fill.Color := $30304FF2;
        Canvas.FillPath(Area, 1);
        Canvas.Stroke.Color := $FF304FF2;
        Canvas.Stroke.Thickness := 2;
        Canvas.DrawPath(Curve, 1);
      finally
        Curve.Free;
        Area.Free;
      end;
    end;
    Canvas.Fill.Color := $FF65708E;
    Canvas.FillText(
      RectF(R.Left, R.Bottom, R.Right, Bounds.Bottom),
      '30 Hz',
      False,
      1,
      [],
      TTextAlign.Leading,
      TTextAlign.Center
    );
    Canvas.FillText(
      RectF(R.Left, R.Bottom, R.Right, Bounds.Bottom),
      FormatFloat('0.#', FMaxHz / 1000) + ' kHz',
      False,
      1,
      [],
      TTextAlign.Trailing,
      TTextAlign.Center
    );
  finally
    Canvas.RestoreState(Saved);
  end;
end;

end.

