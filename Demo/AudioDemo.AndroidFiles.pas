unit AudioDemo.AndroidFiles;

interface

uses
  System.SysUtils, System.Messaging;

type
  TAndroidAudioFiles = class
  private
    FMessageID: Integer;
    FOnFiles: TProc<TArray<string>, string>;
    procedure ActivityResult(const Sender: TObject; const M: TMessage);
  public
    constructor Create(const OnFiles: TProc<TArray<string>, string>);
    destructor Destroy; override;
    procedure Execute;
  end;

implementation

uses
  System.Classes, System.IOUtils, System.Threading,
  Androidapi.Helpers, Androidapi.JNIBridge, Androidapi.JNI.App,
  Androidapi.JNI.JavaTypes, Androidapi.JNI.Net,
  Androidapi.JNI.GraphicsContentViewText, FMX.Helpers.Android;

const
  AudioFilesRequestCode = 17641;

function ImportDocument(const URI: Jnet_Uri; const Folder: string): string;
var
  Name: string;
  Buffer: TJavaArray<Byte>;
  Count: Integer;
  Output: TFileStream;
begin
  var Resolver := TAndroidHelper.Context.getContentResolver;
  Name := '';
  var Cursor := Resolver.query(URI, nil, nil, nil, nil);
  if Cursor <> nil then
  try
    var Column := Cursor.getColumnIndex(StringToJString('_display_name'));
    if (Column >= 0) and Cursor.moveToFirst then
      Name := JStringToString(Cursor.getString(Column));
  finally
    Cursor.close;
  end;
  Name := ExtractFileName(Name.Replace('\', '/'));
  if (Name = '') or (Name = '.') or (Name = '..') then
    raise Exception.Create('Не удалось получить имя выбранного файла');
  Result := TPath.Combine(Folder, Name);
  var Input := Resolver.openInputStream(URI);
  if Input = nil then
    raise Exception.Create('Не удалось открыть выбранный файл');
  try
    Output := TFileStream.Create(Result, fmCreate);
    try
      Buffer := TJavaArray<Byte>.Create(65536);
      try
        repeat
          Count := Input.read(Buffer);
          if Count > 0 then
            Output.WriteBuffer(Buffer.Data^, Count);
        until Count < 0;
      finally
        Buffer.Free;
      end;
    finally
      Output.Free;
    end;
  finally
    Input.close;
  end;
end;

constructor TAndroidAudioFiles.Create(const OnFiles: TProc<TArray<string>, string>);
begin
  inherited Create;
  FOnFiles := OnFiles;
  FMessageID := TMessageManager.DefaultManager.SubscribeToMessage(
    TMessageResultNotification, ActivityResult);
end;

destructor TAndroidAudioFiles.Destroy;
begin
  TMessageManager.DefaultManager.Unsubscribe(TMessageResultNotification, FMessageID);
  inherited;
end;

procedure TAndroidAudioFiles.Execute;
begin
  CallInUIThreadAndWaitFinishing(
    procedure
    begin
      var Intent := TJIntent.JavaClass.init(TJIntent.JavaClass.ACTION_OPEN_DOCUMENT);
      Intent.addCategory(TJIntent.JavaClass.CATEGORY_OPENABLE);
      // Include playlist documents as well as audio MIME types.
      Intent.setType(StringToJString('*/*'));
      Intent.putExtra(TJIntent.JavaClass.EXTRA_ALLOW_MULTIPLE, True);
      Intent.addFlags(TJIntent.JavaClass.FLAG_GRANT_READ_URI_PERMISSION);
      TAndroidHelper.Activity.startActivityForResult(Intent, AudioFilesRequestCode);
    end);
end;

procedure TAndroidAudioFiles.ActivityResult(const Sender: TObject; const M: TMessage);
var
  URIs: TArray<Jnet_Uri>;
begin
  var Notification := TMessageResultNotification(M);
  if (Notification.RequestCode <> AudioFilesRequestCode) or
     (Notification.ResultCode <> TJActivity.JavaClass.RESULT_OK) or
     (Notification.Value = nil) then
    Exit;
  var Clip := Notification.Value.getClipData;
  if Clip <> nil then
  begin
    SetLength(URIs, Clip.getItemCount);
    for var I := 0 to High(URIs) do
      URIs[I] := Clip.getItemAt(I).getUri;
  end
  else if Notification.Value.getData <> nil then
    URIs := [Notification.Value.getData]
  else
    Exit;
  var Callback := FOnFiles;
  // Copy provider streams off the UI thread. Keep the original extension for decoders.
  TTask.Run(
    procedure
    var
      Files: TArray<string>;
      ErrorText, Folder: string;
    begin
      ErrorText := '';
      try
        Folder := TPath.Combine(TPath.GetDocumentsPath,
          'ImportedAudio/' + TGUID.NewGuid.ToString);
        TDirectory.CreateDirectory(Folder);
        for var URI in URIs do
        begin
          var FileName := ImportDocument(URI, Folder);
          Files := Files + [FileName];
        end;
      except
        on E: Exception do
          ErrorText := E.Message;
      end;
      TThread.ForceQueue(nil,
        procedure
        begin
          Callback(Files, ErrorText);
        end);
    end);
end;

end.
