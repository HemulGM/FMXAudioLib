unit FMXAudio.Codec.FLACPredictor;

{
  FMXAudio.Codec.FLACPredictor.pas - FLAC fixed and LPC predictor restoration

  Converts residuals + warm-up samples back into the original PCM signal.

  Two predictor types:
    Fixed (order 0-4): closed-form finite-difference predictors
    LPC   (order 1-32): quantized linear predictive coding coefficients

  All arithmetic is on Int32/Int64 (samples are up to 24-bit, coefficients
  up to 16-bit signed; LPC accumulator must be 64-bit to avoid overflow).

  License: CC0 1.0 Universal (Public Domain)
  https://creativecommons.org/publicdomain/zero/1.0/
}

{$POINTERMATH ON}

interface

// ---------------------------------------------------------------------------
// Fixed predictor restoration
// ---------------------------------------------------------------------------
//
// Fills Samples[Order..BlockSize-1] using the fixed predictor of given order.
// Samples[0..Order-1] must already contain the warm-up samples.
// Residuals[0..BlockSize-Order-1] are added to the predicted values.
//
// Fixed predictor equations (FLAC spec §11.3.1):
//   order 0: predicted = 0
//   order 1: predicted = s[i-1]
//   order 2: predicted = 2*s[i-1] - s[i-2]
//   order 3: predicted = 3*s[i-1] - 3*s[i-2] + s[i-3]
//   order 4: predicted = 4*s[i-1] - 6*s[i-2] + 4*s[i-3] - s[i-4]
//

procedure FLACFixedRestore(Order: Integer; // 0..4
  BlockSize: Integer; Samples: PInt64; // in-out: warm-up in [0..Order-1], filled for [Order..]
  Residuals: PInt64 // input: BlockSize - Order values
);

// ---------------------------------------------------------------------------
// LPC predictor restoration
// ---------------------------------------------------------------------------
//
// Fills Samples[Order..BlockSize-1].
// Samples[0..Order-1] must already contain the warm-up samples.
//
// Prediction:
//   predicted = sum(i=0..Order-1: Coeffs[i] * Samples[n-1-i]) >> QLPShift
//   Samples[n] = Residuals[n-Order] + predicted
//
// QLPShift can be negative (left shift), per FLAC spec §11.3.2.
//
procedure FLACLPCRestore(Order: Integer; // 1..32
  BlockSize: Integer; QLPShift: Integer; // quantization level (signed; right-shift amount)
  Coeffs: PSmallInt; // LPC coefficients [0..Order-1], signed 16-bit
  Samples: PInt64; Residuals: PInt64);

function FLACArithmeticShift(Value: Int64; Count: Integer): Int64;

implementation

function FLACArithmeticShift(Value: Int64; Count: Integer): Int64;
begin
  if Value < 0 then
    Result := not ((not Value) shr Count)
  else
    Result := Value shr Count;
end;

// ---------------------------------------------------------------------------
// Fixed predictor
// ---------------------------------------------------------------------------

procedure FLACFixedRestore(Order: Integer; BlockSize: Integer; Samples: PInt64; Residuals: PInt64);
var
  i: Integer;
  Pred: Int64;
  S: PInt64;
  R: PInt64;
begin
  S := Samples + Order;
  R := Residuals;

  case Order of
    0:
      for i := 0 to BlockSize - 1 do
      begin
        S^ := R^;
        Inc(S);
        Inc(R);
      end;
    1:
      for i := Order to BlockSize - 1 do
      begin
        Pred := (S - 1)^;
        S^ := R^ + Pred;
        Inc(S);
        Inc(R);
      end;
    2:
      for i := Order to BlockSize - 1 do
      begin
        Pred := 2 * (S - 1)^ - (S - 2)^;
        S^ := R^ + Pred;
        Inc(S);
        Inc(R);
      end;
    3:
      for i := Order to BlockSize - 1 do
      begin
        Pred := 3 * (S - 1)^ - 3 * (S - 2)^ + (S - 3)^;
        S^ := R^ + Pred;
        Inc(S);
        Inc(R);
      end;
    4:
      for i := Order to BlockSize - 1 do
      begin
        Pred := 4 * (S - 1)^ - 6 * (S - 2)^ + 4 * (S - 3)^ - (S - 4)^;
        S^ := R^ + Pred;
        Inc(S);
        Inc(R);
      end;
  end;
end;

// ---------------------------------------------------------------------------
// LPC predictor
// ---------------------------------------------------------------------------

procedure FLACLPCRestore(Order: Integer; BlockSize: Integer; QLPShift: Integer; Coeffs: PSmallInt; Samples: PInt64; Residuals: PInt64);
var
  i, j: Integer;
  Acc: Int64;
  S: PInt64;
  R: PInt64;
  CPtr: PSmallInt;
begin
  S := Samples + Order;
  R := Residuals;

  for i := Order to BlockSize - 1 do
  begin
    Acc := 0;
    CPtr := Coeffs;
    for j := 0 to Order - 1 do
    begin
      Acc := Acc + Int64(CPtr^) * Int64((S - 1 - j)^);
      Inc(CPtr);
    end;

    if QLPShift >= 0 then
      S^ := R^ + FLACArithmeticShift(Acc, QLPShift)
    else
      S^ := R^ + (Acc shl (-QLPShift));

    Inc(S);
    Inc(R);
  end;
end;

end.

