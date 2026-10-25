program AudioDemo;

uses
  System.SysUtils,
  System.IOUtils,
  System.StartUpCopy,
  {$IFDEF MSWINDOWS}
  FMXAudio.UI.OS.Windows.Identity,
  {$ENDIF}
  FMX.Forms,
  {$IFDEF ANDROID}
  FMX.Skia,
  {$ENDIF}
  AudioDemo.Spectrum in 'AudioDemo.Spectrum.pas',
  AudioDemo.Visualizer in 'AudioDemo.Visualizer.pas',
  AudioDemo.Main in 'AudioDemo.Main.pas' {FormAudioDemo},
  FMXAudio.AAC in '..\Source\FMXAudio.AAC.pas',
  FMXAudio.AAC.SBR in '..\Source\FMXAudio.AAC.SBR.pas',
  FMXAudio.AAC.Tables in '..\Source\FMXAudio.AAC.Tables.pas',
  FMXAudio.ASF in '..\Source\FMXAudio.ASF.pas',
  FMXAudio.Audio.PCM in '..\Source\FMXAudio.Audio.PCM.pas',
  FMXAudio.Bitstream in '..\Source\FMXAudio.Bitstream.pas',
  FMXAudio.Codec.AudioBitReader in '..\Source\FMXAudio.Codec.AudioBitReader.pas',
  FMXAudio.Codec.AudioCRC in '..\Source\FMXAudio.Codec.AudioCRC.pas',
  FMXAudio.Codec.AudioTypes in '..\Source\FMXAudio.Codec.AudioTypes.pas',
  FMXAudio.Codec.FLACBitReader in '..\Source\FMXAudio.Codec.FLACBitReader.pas',
  FMXAudio.Codec.FLACFrameDecoder in '..\Source\FMXAudio.Codec.FLACFrameDecoder.pas',
  FMXAudio.Codec.FLACPredictor in '..\Source\FMXAudio.Codec.FLACPredictor.pas',
  FMXAudio.Codec.FLACRiceCoder in '..\Source\FMXAudio.Codec.FLACRiceCoder.pas',
  FMXAudio.Codec.FLACStreamDecoder in '..\Source\FMXAudio.Codec.FLACStreamDecoder.pas',
  FMXAudio.Codec.FLACTypes in '..\Source\FMXAudio.Codec.FLACTypes.pas',
  FMXAudio.Codec.OggPageReader in '..\Source\FMXAudio.Codec.OggPageReader.pas',
  FMXAudio.Codec.OggTypes in '..\Source\FMXAudio.Codec.OggTypes.pas',
  FMXAudio.Codec.VorbisCodebook in '..\Source\FMXAudio.Codec.VorbisCodebook.pas',
  FMXAudio.Codec.VorbisDecoder in '..\Source\FMXAudio.Codec.VorbisDecoder.pas',
  FMXAudio.Codec.VorbisFloor in '..\Source\FMXAudio.Codec.VorbisFloor.pas',
  FMXAudio.Codec.VorbisResidue in '..\Source\FMXAudio.Codec.VorbisResidue.pas',
  FMXAudio.Codec.VorbisSetup in '..\Source\FMXAudio.Codec.VorbisSetup.pas',
  FMXAudio.Codec.VorbisTypes in '..\Source\FMXAudio.Codec.VorbisTypes.pas',
  FMXAudio.Network in '..\Source\FMXAudio.Network.pas',
  FMXAudio.Playlists in '..\Source\FMXAudio.Playlists.pas',
  FMXAudio.HLS in '..\Source\FMXAudio.HLS.pas',
  FMXAudio.Sources.Network in '..\Source\FMXAudio.Sources.Network.pas',
  FMXAudio.Engine in '..\Source\FMXAudio.Engine.pas',
  FMXAudio.MP3.BitStream in '..\Source\FMXAudio.MP3.BitStream.pas',
  FMXAudio.MP3.Frame in '..\Source\FMXAudio.MP3.Frame.pas',
  FMXAudio.MP3.Huffman in '..\Source\FMXAudio.MP3.Huffman.pas',
  FMXAudio.MP3.Layer3 in '..\Source\FMXAudio.MP3.Layer3.pas',
  FMXAudio.MP3.ScaleFactors in '..\Source\FMXAudio.MP3.ScaleFactors.pas',
  FMXAudio.MP3.Types in '..\Source\FMXAudio.MP3.Types.pas',
  FMXAudio.MP4 in '..\Source\FMXAudio.MP4.pas',
  FMXAudio.Ogg in '..\Source\FMXAudio.Ogg.pas',
  FMXAudio.Opus.Core.Celt in '..\Source\FMXAudio.Opus.Core.Celt.pas',
  FMXAudio.Opus.Core.CeltBands in '..\Source\FMXAudio.Opus.Core.CeltBands.pas',
  FMXAudio.Opus.Core.CeltMath in '..\Source\FMXAudio.Opus.Core.CeltMath.pas',
  FMXAudio.Opus.Core.CeltTables in '..\Source\FMXAudio.Opus.Core.CeltTables.pas',
  FMXAudio.Opus.Core.EntDec in '..\Source\FMXAudio.Opus.Core.EntDec.pas',
  FMXAudio.Opus.Core.Silk in '..\Source\FMXAudio.Opus.Core.Silk.pas',
  FMXAudio.Opus.Core.SilkMath in '..\Source\FMXAudio.Opus.Core.SilkMath.pas',
  FMXAudio.Opus.Core.SilkTables in '..\Source\FMXAudio.Opus.Core.SilkTables.pas',
  FMXAudio.Opus.Core.Stream in '..\Source\FMXAudio.Opus.Core.Stream.pas',
  FMXAudio.Opus.Core.Types in '..\Source\FMXAudio.Opus.Core.Types.pas',
  FMXAudio.Opus.Packet in '..\Source\FMXAudio.Opus.Packet.pas',
  FMXAudio.Opus in '..\Source\FMXAudio.Opus.pas',
  PCM.Audio.Backend in '..\Dependencies\PCMAudio\PCM.Audio.Backend.pas',
  PCM.Audio.Factory in '..\Dependencies\PCMAudio\PCM.Audio.Factory.pas',
  PCM.Audio in '..\Dependencies\PCMAudio\PCM.Audio.pas',
  FMXAudio.Player in '..\Source\FMXAudio.Player.pas',
  FMXAudio.Sources.ADTS in '..\Source\FMXAudio.Sources.ADTS.pas',
  FMXAudio.Sources.Compressed in '..\Source\FMXAudio.Sources.Compressed.pas',
  FMXAudio.Sources.Convert in '..\Source\FMXAudio.Sources.Convert.pas',
  FMXAudio.Sources.MP3 in '..\Source\FMXAudio.Sources.MP3.pas',
  FMXAudio.Sources.MP4 in '..\Source\FMXAudio.Sources.MP4.pas',
  FMXAudio.Sources.Ogg in '..\Source\FMXAudio.Sources.Ogg.pas',
  FMXAudio.Sources.OggOpus in '..\Source\FMXAudio.Sources.OggOpus.pas',
  FMXAudio.Sources.OggPCM in '..\Source\FMXAudio.Sources.OggPCM.pas',
  FMXAudio.Sources.OggSpeex in '..\Source\FMXAudio.Sources.OggSpeex.pas',
  FMXAudio.Sources in '..\Source\FMXAudio.Sources.pas',
  FMXAudio.Sources.PCM in '..\Source\FMXAudio.Sources.PCM.pas',
  FMXAudio.Sources.WAV in '..\Source\FMXAudio.Sources.WAV.pas',
  FMXAudio.Sources.WMA in '..\Source\FMXAudio.Sources.WMA.pas',
  FMXAudio.Speex in '..\Source\FMXAudio.Speex.pas',
  FMXAudio.Speex.Tables in '..\Source\FMXAudio.Speex.Tables.pas',
  FMXAudio.Streams in '..\Source\FMXAudio.Streams.pas',
  FMXAudio.Transform in '..\Source\FMXAudio.Transform.pas',
  FMXAudio.Types in '..\Source\FMXAudio.Types.pas',
  FMXAudio.WMA.Lossless in '..\Source\FMXAudio.WMA.Lossless.pas',
  FMXAudio.WMA.Packet in '..\Source\FMXAudio.WMA.Packet.pas',
  FMXAudio.WMA.Pro in '..\Source\FMXAudio.WMA.Pro.pas',
  FMXAudio.WMA.ProTables in '..\Source\FMXAudio.WMA.ProTables.pas',
  FMXAudio.WMA.Standard in '..\Source\FMXAudio.WMA.Standard.pas',
  FMXAudio.WMA.Tables in '..\Source\FMXAudio.WMA.Tables.pas',
  FMXAudio.WMA.Voice in '..\Source\FMXAudio.WMA.Voice.pas',
  FMXAudio.WMA.VoiceFilter in '..\Source\FMXAudio.WMA.VoiceFilter.pas',
  FMXAudio.WMA.VoiceTables in '..\Source\FMXAudio.WMA.VoiceTables.pas';

{$R *.res}

begin
  {$IFDEF ANDROID}
  GlobalUseSkia := True;
  {$ENDIF}
  try
    {$IFDEF MSWINDOWS}
    if not FindCmdLineSwitch('silent') then
      RegisterAudioOSWindowsApplication('FMXAudio.Night', 'Night Audio Player',
        TPath.Combine(ExtractFilePath(ParamStr(0)), 'Night.png'));
    {$ENDIF}
    Application.Initialize;
    Application.CreateForm(TFormAudioDemo, FormAudioDemo);
    if FindCmdLineSwitch('taskbar-ui')
      or FindCmdLineSwitch('ui-check')
      or FindCmdLineSwitch('smoke')
      or FindCmdLineSwitch('network-ui') or FindCmdLineSwitch('hls-ui')
      or FindCmdLineSwitch('playlist-ui') then
      Application.RealCreateForms;
    {$IFDEF MSWINDOWS}
    if FindCmdLineSwitch('taskbar-ui') then
    begin
      FormAudioDemo.RunTaskbarUICheck(ParamStr(2), ParamStr(3));
      FormAudioDemo.Free;
    end
    else
    {$ENDIF}
    if FindCmdLineSwitch('hls-ui') then
    begin
      FormAudioDemo.RunHLSUICheck(ParamStr(2),ParamStr(3));
      FormAudioDemo.Free;
    end
    else if FindCmdLineSwitch('playlist-ui') then
    begin
      FormAudioDemo.RunPlaylistUICheck(ParamStr(2), ParamStr(3), ParamStr(4));
      FormAudioDemo.Free;
    end
    else if FindCmdLineSwitch('network-ui') then
    begin
      FormAudioDemo.RunNetworkUICheck(ParamStr(2), ParamStr(3));
      FormAudioDemo.Free;
    end
    else if FindCmdLineSwitch('ui-check') then
    begin
      FormAudioDemo.RunUICheck;
      FormAudioDemo.Free;
    end
    else if FindCmdLineSwitch('smoke') then
      FormAudioDemo.Free
    else
      Application.Run;
  except
    on E: Exception do
    begin
      if not (FindCmdLineSwitch('taskbar-ui')
        or FindCmdLineSwitch('ui-check')
        or FindCmdLineSwitch('smoke')
        or FindCmdLineSwitch('network-ui') or FindCmdLineSwitch('hls-ui')
        or FindCmdLineSwitch('playlist-ui')) then
        raise;
      TFile.WriteAllText(
        ExtractFilePath(ParamStr(0)) + 'startup-error.txt',
        E.ClassName + ': ' + E.Message,
        TEncoding.UTF8
      );
      ExitCode := 1;
    end;
  end;
end.

