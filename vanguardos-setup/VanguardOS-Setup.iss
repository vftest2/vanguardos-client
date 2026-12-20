; Assistente de instalacao do agente VanguardOS (Inno Setup 6).
;
; O cliente digita o codigo de ativacao da empresa (ou cola um link de ativacao). O instalador baixa o
; script do agente do servidor e roda a mesma instalacao do comando do PowerShell: registra a maquina,
; instala o VanguardOS (acesso remoto) e cria a tarefa do agente. Se o agente ja existe, so repara/atualiza.
;
; Se o agente ja esta na maquina, o assistente pergunta: reparar (mantem o cadastro) ou ativar de novo com
; um codigo (por exemplo, para passar a maquina para outra empresa).
;
; Sem janela (instalacao remota):  VanguardOS-Setup.exe /VERYSILENT /CODE=XXXX-XXXX-XXXX
;   em maquina que ja tem o agente, isso so repara; para ativar de novo junte /REATIVAR=1
; Compilar:                        iscc /DMyVersion=1.0.0 VanguardOS-Setup.iss

#ifndef MyVersion
  #define MyVersion "1.0.0"
#endif
#ifndef MyHost
  #define MyHost "srv2230365.hstgr.cloud"
#endif

[Setup]
AppId={{6F2B8C41-7A3D-4E59-9B1F-3C8D2A6E7B90}
AppName=VanguardOS
AppVersion={#MyVersion}
AppVerName=VanguardOS (agente) {#MyVersion}
AppPublisher=atech Consultoria
AppPublisherURL=https://{#MyHost}
VersionInfoVersion={#MyVersion}
VersionInfoDescription=Instalador do VanguardOS
DefaultDirName={commonpf}\VanguardOS Setup
DisableDirPage=yes
DisableProgramGroupPage=yes
DisableReadyPage=yes
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
OutputBaseFilename=VanguardOS-Setup
SetupIconFile=icon.ico
UninstallDisplayIcon={app}\icon.ico
UninstallDisplayName=VanguardOS (agente)
WizardStyle=modern
WizardImageFile=wizard-164.bmp,wizard-328.bmp
WizardSmallImageFile=wizard-small-55.bmp,wizard-small-110.bmp
Compression=lzma2
SolidCompression=yes
CloseApplications=no
RestartIfNeededByRun=no

[Languages]
Name: "pt"; MessagesFile: "compiler:Languages\BrazilianPortuguese.isl"

[Messages]
pt.WelcomeLabel2=Este assistente instala o VanguardOS neste computador: o acesso remoto e o agente de suporte da atech Consultoria.%n%nTenha em mãos o código de ativação que a atech passou para a sua empresa.
pt.FinishedHeadingLabel=VanguardOS instalado
pt.FinishedLabelNoIcons=O VanguardOS foi instalado e este computador já aparece para o suporte da atech.

[Files]
Source: "icon.ico"; DestDir: "{app}"; Flags: ignoreversion

[UninstallRun]
Filename: "{sys}\WindowsPowerShell\v1.0\powershell.exe"; \
  Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{commonpf}\VanguardOS Agent\agent.ps1"" -Uninstall"; \
  Flags: runhidden waituntilterminated; RunOnceId: "RemoverAgente"

[Code]
const
  CodeAlphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  TokenChars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';

var
  ModePage: TInputOptionWizardPage;
  CodePage: TInputQueryWizardPage;
  HadAgent: Boolean;    { o agente ja estava nesta maquina quando o assistente abriu }
  Activation: String;   { token do link ou codigo normalizado (12 caracteres) }
  RemoteId: String;

function StateFile(): String;
begin
  Result := ExpandConstant('{commonappdata}\VanguardOS\agent.json');
end;

{ Ativar de novo: a maquina ja tem o agente, mas vai se cadastrar outra vez com um codigo. }
function Reactivate(): Boolean;
begin
  Result := HadAgent and
    ((ModePage.SelectedValueIndex = 1) or (ExpandConstant('{param:REATIVAR|0}') = '1'));
end;

function IsRepair(): Boolean;
begin
  Result := HadAgent and not Reactivate();
end;

function OnlyChars(const S, Allowed: String): Boolean;
var
  I: Integer;
begin
  Result := Length(S) > 0;
  for I := 1 to Length(S) do
    if Pos(S[I], Allowed) = 0 then
    begin
      Result := False;
      Exit;
    end;
end;

{ Aceita o codigo da empresa (com ou sem tracos/espacos, maiusculas ou nao), um link .../i/TOKEN ou o token. }
function ParseActivation(Value: String): String;
var
  P: Integer;
  Compact: String;
begin
  Result := '';
  Value := Trim(Value);
  P := Pos('/i/', Value);
  if P > 0 then
  begin
    Value := Copy(Value, P + 3, Length(Value));
    P := Pos('/', Value); if P > 0 then Value := Copy(Value, 1, P - 1);
    P := Pos('?', Value); if P > 0 then Value := Copy(Value, 1, P - 1);
  end;
  Compact := Uppercase(Value);
  StringChangeEx(Compact, '-', '', True);
  StringChangeEx(Compact, ' ', '', True);
  if (Length(Compact) = 12) and OnlyChars(Compact, CodeAlphabet) then
    Result := Compact
  else if (Length(Value) >= 20) and (Length(Value) <= 100) and OnlyChars(Value, TokenChars) then
    Result := Value;
end;

{ Codigo que veio pronto: /CODE=... na linha de comando, ou no nome do arquivo (VanguardOS-Setup-CODIGO.exe). }
function PresetActivation(): String;
var
  Name: String;
  P: Integer;
begin
  Result := ExpandConstant('{param:CODE|}');
  if Result <> '' then Exit;
  Name := ExtractFileName(ExpandConstant('{srcexe}'));
  Name := ChangeFileExt(Name, '');
  P := Pos('Setup-', Name);
  if P > 0 then
  begin
    Name := Copy(Name, P + 6, Length(Name));
    P := Pos(' ', Name); if P > 0 then Name := Copy(Name, 1, P - 1);
    P := Pos('(', Name); if P > 0 then Name := Copy(Name, 1, P - 1);
    if ParseActivation(Name) <> '' then Result := Name;
  end;
end;

procedure InitializeWizard();
begin
  HadAgent := FileExists(StateFile());
  ModePage := CreateInputOptionPage(wpWelcome,
    'VanguardOS já instalado',
    'Este computador já tem o VanguardOS. O que você quer fazer?',
    'Reparar mantém o cadastro atual deste computador. Ativar de novo cadastra o computador outra vez com um código de ativação (use para passar o computador para outra empresa).',
    True, False);
  ModePage.Add('Reparar ou atualizar (mantém o cadastro)');
  ModePage.Add('Ativar de novo com um código de ativação');
  ModePage.SelectedValueIndex := 0;
  CodePage := CreateInputQueryPage(ModePage.ID,
    'Código de ativação',
    'Digite o código de ativação da sua empresa.',
    'O código foi enviado pela atech Consultoria (formato XXXX-XXXX-XXXX). Também pode colar aqui um link de ativação.');
  CodePage.Add('Código de ativação:', False);
  CodePage.Values[0] := PresetActivation();
end;

function ShouldSkipPage(PageID: Integer): Boolean;
begin
  Result := ((PageID = ModePage.ID) and not HadAgent) or ((PageID = CodePage.ID) and IsRepair());
end;

function NextButtonClick(CurPageID: Integer): Boolean;
begin
  Result := True;
  if CurPageID = CodePage.ID then
  begin
    Activation := ParseActivation(CodePage.Values[0]);
    if Activation = '' then
    begin
      MsgBox('Código de ativação inválido. Confira o código (formato XXXX-XXXX-XXXX) e tente de novo.', mbError, MB_OK);
      Result := False;
    end;
  end;
end;

function LogFile(): String;
begin
  Result := ExpandConstant('{commonappdata}\VanguardOS-Setup.log');
end;

{ Erro da instalacao em palavras simples. O agente grava "ERRO: ..." no log antes de sair. }
function LastError(): String;
var
  Lines: TArrayOfString;
  I: Integer;
  L: String;
begin
  Result := '';
  if not LoadStringsFromFile(LogFile(), Lines) then Exit;
  for I := GetArrayLength(Lines) - 1 downto 0 do
  begin
    L := Trim(Lines[I]);
    if Pos('ERRO:', L) > 0 then
    begin
      Result := L;
      Break;
    end;
    if (Result = '') and (L <> '') and (Copy(L, 1, 1) <> '+') and (Pos('No linha', L) = 0) and (Pos('At line', L) = 0) then
      Result := L;
  end;
  if Pos('/api/agent/enroll', Result) > 0 then
  begin
    if Pos(' 403', Result) > 0 then
      Result := 'Código de ativação inválido ou desativado. Volte, confira o código e tente de novo.'
    else if Pos(' 429', Result) > 0 then
      Result := 'Muitas tentativas com código errado. Espere 15 minutos e tente de novo.';
  end
  else if (Pos('Invoke-RestMethod', Result) > 0) or (Pos('remoto', Result) > 0) or (Pos('resolver', Result) > 0) then
    Result := 'Não foi possível falar com o servidor do VanguardOS. Confira a internet deste computador. (' + Result + ')';
end;

function FindRemoteId(): String;
var
  Lines: TArrayOfString;
  I, P: Integer;
begin
  Result := '';
  if not LoadStringsFromFile(LogFile(), Lines) then Exit;
  for I := 0 to GetArrayLength(Lines) - 1 do
  begin
    P := Pos('ID de acesso remoto:', Lines[I]);
    if P > 0 then Result := Trim(Copy(Lines[I], P + 20, Length(Lines[I])));
  end;
end;

{ Roda a instalacao do agente antes de copiar os arquivos: se falhar, o assistente mostra o erro e
  o cliente pode voltar e corrigir o codigo. }
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Ps, Args, Script, Backup: String;
  Code: Integer;
  Moved: Boolean;
begin
  Result := '';
  Moved := False;
  Backup := StateFile() + '.anterior';
  if not IsRepair() then
  begin
    if Activation = '' then Activation := ParseActivation(PresetActivation());
    if Activation = '' then
    begin
      Result := 'Informe o código de ativação da empresa (no modo sem janela: /CODE=XXXX-XXXX-XXXX).';
      Exit;
    end;
    Args := '-Token ''' + Activation + '''';
    if Reactivate() then
    begin
      { Guarda o cadastro atual: se o codigo estiver errado, ele volta e a maquina continua como estava. }
      DeleteFile(Backup);
      Moved := RenameFile(StateFile(), Backup);
      if not Moved then
      begin
        Result := 'Não foi possível preparar a nova ativação (arquivo do agente em uso). Tente de novo em um minuto.';
        Exit;
      end;
    end;
  end else
    Args := '-Repair';

  WizardForm.PreparingLabel.Caption := 'Instalando o VanguardOS e registrando este computador. Isso pode levar alguns minutos...';
  WizardForm.PreparingLabel.Visible := True;

  Ps := ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe');
  Script := '[Net.ServicePointManager]::SecurityProtocol = 3072; ' +
            '& ([scriptblock]::Create((Invoke-RestMethod https://{#MyHost}/agent/install.ps1))) ' + Args +
            '; if (-not $?) { exit 1 }';
  { cmd so para gravar a saida no log; o /S mantem as aspas internas como estao. }
  if not Exec(ExpandConstant('{cmd}'),
      '/S /C ""' + Ps + '" -NoProfile -ExecutionPolicy Bypass -Command "' + Script + '" > "' + LogFile() + '" 2>&1"',
      '', SW_HIDE, ewWaitUntilTerminated, Code) then
  begin
    if Moved then RenameFile(Backup, StateFile());
    Result := 'Não foi possível iniciar o PowerShell: ' + SysErrorMessage(Code);
    Exit;
  end;

  { Sem cadastro novo, o antigo volta. Com cadastro novo (mesmo que outro passo tenha falhado), vale o novo. }
  if Moved then
  begin
    if FileExists(StateFile()) then
      DeleteFile(Backup)
    else
    begin
      RenameFile(Backup, StateFile());
      Moved := False;
      Result := 'A nova ativação não foi feita; o cadastro anterior deste computador foi mantido.' + #13#10#13#10 +
                LastError() + #13#10#13#10 + 'Detalhes em ' + LogFile() + '.';
      Exit;
    end;
  end;

  if (Code <> 0) or not FileExists(StateFile()) then
  begin
    Result := 'A instalação não terminou.' + #13#10#13#10 + LastError() + #13#10#13#10 +
              'Detalhes em ' + LogFile() + '. Se o código estiver certo, envie este arquivo para a atech.';
    Exit;
  end;
  RemoteId := FindRemoteId();
end;

procedure CurPageChanged(CurPageID: Integer);
begin
  if (CurPageID = wpFinished) and (RemoteId <> '') then
    WizardForm.FinishedLabel.Caption := WizardForm.FinishedLabel.Caption + #13#10#13#10 +
      'ID de acesso remoto deste computador: ' + RemoteId;
end;
