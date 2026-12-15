<#
  Instala o Claude Contas para o usuario atual (sem administrador).

  Da pasta baixada:   clique com o botao direito em instalar.ps1 > Executar com o PowerShell
  Direto da internet: irm https://raw.githubusercontent.com/pedrobalsa/claude-contas/main/instalar.ps1 | iex

  Para desinstalar:   powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\ClaudeContas\instalar.ps1" -Remover

  (Arquivo mantido em ASCII puro para funcionar tambem via "irm | iex".)
#>
param([switch]$Remover, [switch]$SemIniciarComWindows, [switch]$SemAtalhos, [switch]$NaoAbrir, [string]$Destino)
$ErrorActionPreference = 'Stop'

$Dest      = if ($Destino) { $Destino } else { Join-Path $env:LOCALAPPDATA 'ClaudeContas' }
$Raw       = 'https://raw.githubusercontent.com/pedrobalsa/claude-contas/main'
$Files     = 'ClaudeAccountsTray.ps1', 'Iniciar-ClaudeContas.vbs', 'instalar.ps1'
$StartMenu = Join-Path ([Environment]::GetFolderPath('Programs')) 'Claude Contas.lnk'
$Startup   = Join-Path ([Environment]::GetFolderPath('Startup')) 'Claude Contas.lnk'

function Stop-Tray {
  Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -like "*$Dest\ClaudeAccountsTray.ps1*" } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

if ($Remover) {
  Stop-Tray
  Remove-Item -LiteralPath $StartMenu, $Startup -Force -ErrorAction SilentlyContinue
  Write-Host 'Atalhos removidos e Claude Contas fechado.'
  Write-Host "Os dados (logins de consumo, registros e backups) continuam em $Dest. Apague a pasta se nao quiser mais."
  return
}

if ($env:OS -ne 'Windows_NT') { throw 'O Claude Contas so funciona no Windows.' }

New-Item -ItemType Directory -Force $Dest | Out-Null
Stop-Tray
$here = if ($PSScriptRoot) { $PSScriptRoot } else { $null }
foreach ($f in $Files) {
  $target = Join-Path $Dest $f
  $local = if ($here) { Join-Path $here $f } else { $null }
  if ($local -and (Test-Path $local)) {
    if ((Resolve-Path $local).Path -ne (Join-Path (Resolve-Path $Dest).Path $f)) { Copy-Item -LiteralPath $local -Destination $target -Force }
  } else {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -UseBasicParsing -Uri "$Raw/$f" -OutFile $target
  }
  Unblock-File -LiteralPath $target -ErrorAction SilentlyContinue
}

$sh = New-Object -ComObject WScript.Shell
$links = if ($SemAtalhos) { @() } else { @($StartMenu) + $(if ($SemIniciarComWindows) { @() } else { @($Startup) }) }
foreach ($lnkPath in $links) {
  $l = $sh.CreateShortcut($lnkPath)
  $l.TargetPath = 'wscript.exe'
  $l.Arguments = '"' + (Join-Path $Dest 'Iniciar-ClaudeContas.vbs') + '"'
  $l.WorkingDirectory = $Dest
  $l.Description = 'Claude Contas'
  $l.Save()
}

if ($NaoAbrir) { Write-Host "Arquivos instalados em $Dest (nao aberto)."; return }
Start-Process wscript.exe -ArgumentList ('"' + (Join-Path $Dest 'Iniciar-ClaudeContas.vbs') + '"')
Write-Host ''
Write-Host 'Claude Contas instalado e aberto.' -ForegroundColor Green
Write-Host "  Pasta: $Dest"
Write-Host '  O icone fica na bandeja, perto do relogio (pode estar dentro do ^). Clique nele para abrir o painel.'
Write-Host '  No menu Iniciar: "Claude Contas".'
