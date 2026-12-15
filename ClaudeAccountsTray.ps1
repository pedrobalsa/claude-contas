<#
  Claude Contas: ícone na bandeja do Windows para quem alterna entre contas do Claude.

  - Painel no estilo do app Claude com o consumo (semana e 5 horas) de cada conta.
  - Consumo ao vivo para contas conectadas (um login por conta, feito no navegador),
    lido do mesmo endereço que o Claude Code usa; sem conexão, usa o que o app anota.
  - Copia sozinho, em segundo plano, as conversas do Code da conta em uso para as outras
    contas, para elas aparecerem e continuarem depois da troca de login.
  - Não faz login no app nem mexe nas credenciais dele. A troca continua sendo
    "Sair" no app e entrar com a outra conta no navegador.

  Formato interno do app Claude, sem documentação: uma atualização do app pode quebrar a cópia.

  Uso:
    ClaudeAccountsTray.ps1            abre o ícone (use o atalho Iniciar-ClaudeContas.vbs)
    ClaudeAccountsTray.ps1 -Check     roda uma vez no terminal, sem gravar nada, e mostra o que faria
#>
param([switch]$Check, [string]$Snapshot, [switch]$More)
$ErrorActionPreference = 'Stop'

$Home2     = $PSScriptRoot   # tudo (estado, registros, backups) fica na pasta do próprio script
$StateFile = Join-Path $Home2 'accounts.json'
$LogFile   = Join-Path $Home2 'tray.log'
$CopyLog   = Join-Path $Home2 'copias.log'
$BackupDir = Join-Path $Home2 'backups'
$Assets    = Join-Path $Home2 'assets'
$Profiles  = Join-Path $Home2 'perfis'   # um login do Claude Code por conta, só para ler o consumo
New-Item -ItemType Directory -Force $Home2 | Out-Null
$Utf8 = New-Object System.Text.UTF8Encoding($false)

$OAuthClientId = '9d1c250a-e61b-44d9-88ed-5944d1962f5e'
$TokenUrl      = 'https://platform.claude.com/v1/oauth/token'
$ApiBase       = 'https://api.anthropic.com'

function Write-Log($msg) {
  try { Add-Content -LiteralPath $LogFile -Value ("{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date), $msg) -Encoding UTF8 } catch { }
}

# ================================================================ dados do app
function Get-DataRoot {
  # App da Microsoft Store (MSIX) ou instalador .exe: a pasta de dados muda de lugar.
  $cands = @()
  $cands += Get-ChildItem "$env:LOCALAPPDATA\Claude-Data" -Directory -Filter 'claude_*' -ErrorAction SilentlyContinue | ForEach-Object FullName
  $cands += Get-ChildItem "$env:LOCALAPPDATA\Packages" -Directory -Filter 'Claude_*' -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName 'LocalCache\Roaming\Claude' }
  $cands += Join-Path $env:APPDATA 'Claude'
  $cands | Where-Object { $_ -and (Test-Path (Join-Path $_ 'claude-code-sessions')) -and (Test-Path (Join-Path $_ 'config.json')) } |
    Sort-Object { (Get-Item (Join-Path $_ 'config.json')).LastWriteTimeUtc } -Descending | Select-Object -First 1
}

function Initialize-Assets {
  # Os ícones vêm do app Claude instalado nesta máquina (não são distribuídos com este projeto).
  New-Item -ItemType Directory -Force $Assets | Out-Null
  $want = @{ 'TrayIconLinux.png' = 'resources'; 'Square44x44Logo.scale-400.png' = 'assets' }
  $roots = @()
  try { $pkg = Get-AppxPackage -Name 'Claude' -ErrorAction SilentlyContinue | Select-Object -First 1; if ($pkg) { $roots += $pkg.InstallLocation } } catch { }
  $roots += Get-ChildItem "$env:LOCALAPPDATA\AnthropicClaude" -Directory -Filter 'app-*' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | ForEach-Object FullName
  foreach ($name in $want.Keys) {
    $dest = Join-Path $Assets $name
    if (Test-Path $dest) { continue }
    foreach ($r in $roots) {
      $hit = Get-ChildItem $r -Recurse -Filter $name -File -ErrorAction SilentlyContinue | Select-Object -First 1
      if ($hit) { Copy-Item -LiteralPath $hit.FullName -Destination $dest -Force; break }
    }
  }
  # Instalação .exe não tem o logo quadrado: usa a faísca do ícone de bandeja.
  $logo = Join-Path $Assets 'Square44x44Logo.scale-400.png'
  if (-not (Test-Path $logo) -and (Test-Path (Join-Path $Assets 'TrayIconLinux.png'))) { Copy-Item (Join-Path $Assets 'TrayIconLinux.png') $logo }
}
function Read-Json($path) { [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json }

function Get-ActivePair($data) {
  # Lê só os dois IDs da conta em uso; o resto do config.json não é tocado.
  $cfg = Read-Json (Join-Path $data 'config.json')
  [pscustomobject]@{ Account = [string]$cfg.lastKnownAccountUuid; Org = [string]$cfg.lastActiveOrgUuid }
}

function Get-SessionDirs($data) {
  $root = Join-Path $data 'claude-code-sessions'
  Get-ChildItem $root -Directory | ForEach-Object {
    $acc = $_.Name
    Get-ChildItem $_.FullName -Directory | Where-Object {
      Get-ChildItem $_.FullName -Filter 'local_*.json' -File | Select-Object -First 1
    } | ForEach-Object { [pscustomobject]@{ Account = $acc; Org = $_.Name; Path = $_.FullName } }
  }
}

# ================================================================ estado (nomes, perfis)
function Get-State {
  if (Test-Path $StateFile) { try { return Read-Json $StateFile } catch { } }
  [pscustomobject]@{ accounts = [pscustomobject]@{} }
}
function Save-State($s) { [IO.File]::WriteAllText($StateFile, ($s | ConvertTo-Json -Depth 6), $Utf8) }
function Get-AccountInfo($s, $acc) {
  $p = $s.accounts.PSObject.Properties[$acc]
  if ($p) { return $p.Value }
  $v = [pscustomobject]@{ name = $null; profileDir = $null; org = $null }
  $s.accounts | Add-Member -NotePropertyName $acc -NotePropertyValue $v
  $v
}

# ================================================================ cópia das conversas
$script:ActivityCache = @{}
function Get-Activity([IO.FileInfo]$f) {
  $key = $f.FullName + '|' + $f.LastWriteTimeUtc.Ticks
  if ($script:ActivityCache.ContainsKey($key)) { return $script:ActivityCache[$key] }
  $a = 0
  try {
    $j = Read-Json $f.FullName
    foreach ($v in @($j.lastActivityAt, $j.lastTurnEdgeAt, $j.createdAt)) { if ($v -and [double]$v -gt $a) { $a = [double]$v } }
  } catch { }
  if ($a -eq 0) { $a = [double]([DateTimeOffset]$f.LastWriteTimeUtc).ToUnixTimeMilliseconds() }
  $script:ActivityCache[$key] = $a
  $a
}
function Read-ArchivedIdx($path) {
  if (-not (Test-Path $path)) { return @() }
  try { return @((Read-Json $path).archived | Where-Object { $_ }) } catch { return @() }
}

function Invoke-Mirror([switch]$DryRun) {
  $data = Get-DataRoot
  if (-not $data) { throw 'Pasta de dados do app Claude não encontrada.' }
  $active = Get-ActivePair $data
  $dirs = @(Get-SessionDirs $data)
  $live = $dirs | Where-Object { $_.Account -eq $active.Account -and $_.Org -eq $active.Org } | Select-Object -First 1
  if (-not $live) { return [pscustomobject]@{ Copied = 0; Targets = 0; Note = 'conta em uso ainda sem conversas do Code' } }
  $targets = @($dirs | Where-Object { $_.Path -ne $live.Path })
  $copied = 0
  $now = [DateTime]::UtcNow
  $stamp = Get-Date -Format 'yyyyMMdd'
  $liveFiles = Get-ChildItem $live.Path -Filter 'local_*.json' -File
  foreach ($t in $targets) {
    foreach ($f in $liveFiles) {
      if (($now - $f.LastWriteTimeUtc).TotalSeconds -lt 15) { continue }   # o app pode estar gravando
      $dest = Join-Path $t.Path $f.Name
      $srcA = Get-Activity $f
      $kind = 'nova'
      if (Test-Path -LiteralPath $dest) {
        $df = Get-Item -LiteralPath $dest
        $dA = Get-Activity $df
        if ($dA -gt $srcA) { continue }
        if ($dA -eq $srcA -and $df.Length -eq $f.Length) { continue }
        $kind = 'atualizada'
        if (-not $DryRun) {
          $b = Join-Path $BackupDir "$stamp\$($t.Account)\$($t.Org)"
          New-Item -ItemType Directory -Force $b | Out-Null
          Copy-Item -LiteralPath $dest -Destination (Join-Path $b ("{0:HHmmss}-{1}" -f (Get-Date), $f.Name)) -Force
        }
      }
      if (-not $DryRun) {
        $tmp = "$dest.tmp-claude-contas"
        Copy-Item -LiteralPath $f.FullName -Destination $tmp -Force
        Move-Item -LiteralPath $tmp -Destination $dest -Force
        Add-Content -LiteralPath $CopyLog -Encoding UTF8 -Value ("{0:yyyy-MM-dd HH:mm:ss}`t{1}`t{2}`t{3}" -f (Get-Date), $kind, $t.Account, $dest)
      }
      $copied++
    }
    # Sessões arquivadas: para conversas que existem na conta em uso, vale o que ela decidiu.
    $liveArch = Read-ArchivedIdx (Join-Path $live.Path 'archived-sessions.idx')
    $tIdx = Join-Path $t.Path 'archived-sessions.idx'
    $tArch = Read-ArchivedIdx $tIdx
    $liveIds = @($liveFiles | ForEach-Object { $_.BaseName })
    $merged = @(@($tArch | Where-Object { $liveIds -notcontains $_ }) + $liveArch | Sort-Object -Unique)
    if ((@($tArch | Sort-Object -Unique) -join ',') -ne ($merged -join ',') -and -not $DryRun) {
      if (Test-Path $tIdx) {
        $b = Join-Path $BackupDir "$stamp\$($t.Account)\$($t.Org)"
        New-Item -ItemType Directory -Force $b | Out-Null
        Copy-Item -LiteralPath $tIdx -Destination (Join-Path $b ("{0:HHmmss}-archived-sessions.idx" -f (Get-Date))) -Force
      }
      $tmp = "$tIdx.tmp-claude-contas"
      [IO.File]::WriteAllText($tmp, ('{"v":1,"archived":' + (ConvertTo-Json @($merged) -Compress) + '}'), $Utf8)
      Move-Item -LiteralPath $tmp -Destination $tIdx -Force
    }
  }
  [pscustomobject]@{ Copied = $copied; Targets = $targets.Count; Note = $null }
}

# ================================================================ consumo
function Get-PassiveUsage($data) {
  # O app anota o consumo da conta em uso de tempos em tempos: sd = semana, fh = 5 horas.
  $res = @{}
  try {
    $h = Read-Json (Join-Path $data 'plan-usage-history.json')
    foreach ($g in ($h.samples | Group-Object org)) {
      $last = $g.Group | Sort-Object { [double]$_.t } | Select-Object -Last 1
      $res[$g.Name] = [pscustomobject]@{
        Week = $last.u.sd; FiveH = $last.u.fh; WeekReset = $null; FiveHReset = $null
        At = [DateTimeOffset]::FromUnixTimeMilliseconds([int64]$last.t).LocalDateTime; Live = $false
      }
    }
  } catch { Write-Log "histórico de consumo: $($_.Exception.Message)" }
  $res
}

function Get-ClaudeExe {
  # Claude Code instalado; se não houver, o que vem embutido no app Claude.
  $c = Get-Command claude.exe -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
  if ($c -and (Test-Path $c)) { return $c }
  $c = Join-Path $env:USERPROFILE '.local\bin\claude.exe'
  if (Test-Path $c) { return $c }
  $data = Get-DataRoot
  if ($data) {
    $b = Get-ChildItem (Join-Path $data 'claude-code') -Recurse -Filter 'claude.exe' -File -ErrorAction SilentlyContinue |
      Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
    if ($b) { return $b.FullName }
  }
  $null
}

function Get-Accounts {
  # Contas conhecidas: as que têm conversas, a ativa e as já conectadas.
  $data = Get-DataRoot
  $state = Get-State
  $active = Get-ActivePair $data
  $pairs = @(Get-SessionDirs $data)
  $accs = [ordered]@{}
  foreach ($p in $pairs) { $accs[$p.Account] = $p.Org }
  if ($active.Account) { $accs[$active.Account] = $active.Org }
  foreach ($prop in $state.accounts.PSObject.Properties) { if (-not $accs.Contains($prop.Name)) { $accs[$prop.Name] = $prop.Value.org } }
  $i = 0
  foreach ($acc in $accs.Keys) {
    $i++
    $info = Get-AccountInfo $state $acc
    $n = @($pairs | Where-Object { $_.Account -eq $acc } | ForEach-Object { @(Get-ChildItem $_.Path -Filter 'local_*.json' -File).Count } | Measure-Object -Sum).Sum
    [pscustomobject]@{
      Account = $acc; Org = $(if ($accs[$acc]) { $accs[$acc] } else { $info.org })
      Name = $(if ($info.name) { $info.name } else { "Conta $i" })
      Active = ($acc -eq $active.Account)
      ProfileDir = $info.profileDir
      Connected = [bool]($info.profileDir -and (Test-Path (Join-Path $info.profileDir '.credentials.json')))
      Sessions = [int]$n
    }
  }
}

# ================================================================ modo verificação (terminal)
if ($Check) {
  $m = Invoke-Mirror -DryRun
  Write-Host ("Cópia: {0} arquivos iriam para {1} outra(s) conta(s). {2}" -f $m.Copied, $m.Targets, $m.Note)
  $pas = Get-PassiveUsage (Get-DataRoot)
  foreach ($a in Get-Accounts) {
    $u = $pas[$a.Org]
    $w = if ($u -and $u.Week -ne $null) { "semana $($u.Week)% (visto $('{0:dd/MM HH:mm}' -f $u.At))" } else { 'sem leitura' }
    Write-Host ("{0} {1}{2}: {3} · {4} conversas · ao vivo: {5}" -f $(if ($a.Active) { '●' } else { '○' }), $a.Name, $(if ($a.Active) { ' (em uso)' } else { '' }), $w, $a.Sessions, $(if ($a.Connected) { 'sim' } else { 'não' }))
  }
  return
}

# ================================================================ app de bandeja
$mutex = New-Object Threading.Mutex($false, 'Local\ClaudeContasTray')
if (-not $Snapshot -and -not $mutex.WaitOne(0)) { return }

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml
Add-Type -AssemblyName System.Windows.Forms, System.Drawing, System.Net.Http
Add-Type -Namespace ClaudeContas -Name Native -MemberDefinition '[DllImport("user32.dll")] public static extern bool DestroyIcon(IntPtr h);'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$Http = New-Object Net.Http.HttpClient
$Http.Timeout = [TimeSpan]::FromSeconds(20)

# ---------------------------------------------------------------- tema (segue o Windows)
function Get-IsLight {
  try { return [bool]((Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize').AppsUseLightTheme) } catch { return $false }
}
function Get-Theme {
  if (Get-IsLight) {
    @{ Bg='#FAF9F5'; Card='#FFFFFF'; Border='#E6E3D9'; Text='#1F1E1D'; Muted='#73716A'; Track='#ECE9DF'; Accent='#C96442'; AccentText='#FFFFFF'; Hover='#F0EEE6'; Pill='#F6E3DA' }
  } else {
    @{ Bg='#262624'; Card='#30302E'; Border='#3E3E3A'; Text='#F5F4EF'; Muted='#A6A39A'; Track='#45443F'; Accent='#D97757'; AccentText='#1F1E1D'; Hover='#3A3A37'; Pill='#4A3A33' }
  }
}
$T = Get-Theme
$Danger = '#E5534B'
function Brush($hex) { $b = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($hex)); $b.Freeze(); $b }

# ---------------------------------------------------------------- estado em memória
$script:Accounts = @()
$script:Live = @{}         # conta -> consumo ao vivo
$script:Status = @{}       # conta -> texto de estado (erro, aguardando login)
$script:Pending = @{}      # conta -> tarefa HTTP em andamento
$script:LoginProc = @{}    # conta -> processo de login
$script:LastUsagePoll = [DateTime]::MinValue
$script:LastMirror = $null
$script:Editing = $null
$script:ShowMore = $false

# ---------------------------------------------------------------- ícone da bandeja
$notify = New-Object Windows.Forms.NotifyIcon
$notify.Visible = $true
$notify.Text = 'Claude Contas'
$script:lastHandle = [IntPtr]::Zero
try { Initialize-Assets } catch { Write-Log "ícones: $($_.Exception.Message)" }
$SparkPath = Join-Path $Assets 'TrayIconLinux.png'
$script:Spark = $null
if (Test-Path $SparkPath) { $script:Spark = [Drawing.Image]::FromFile($SparkPath) }

function Set-TrayIcon($pct) {
  $S = 64
  $bmp = New-Object Drawing.Bitmap $S, $S
  $g = [Drawing.Graphics]::FromImage($bmp)
  $g.SmoothingMode = 'AntiAlias'; $g.InterpolationMode = 'HighQualityBicubic'
  $orange = [Drawing.Color]::FromArgb(0xD9, 0x77, 0x57)
  # Anel de consumo da semana
  $ringW = 7
  $rect = New-Object Drawing.RectangleF(($ringW / 2 + 1), ($ringW / 2 + 1), ($S - $ringW - 2), ($S - $ringW - 2))
  $track = New-Object Drawing.Pen ([Drawing.Color]::FromArgb(130, 160, 160, 160)), $ringW
  $g.DrawEllipse($track, $rect)
  if ($pct -ne $null) {
    $c = if ($pct -ge 90) { [Drawing.Color]::FromArgb(0xE5, 0x53, 0x4B) } else { $orange }
    $pen = New-Object Drawing.Pen $c, $ringW
    $pen.StartCap = 'Round'; $pen.EndCap = 'Round'
    $sweep = [math]::Max(4, [math]::Min(360, 3.6 * [double]$pct))
    $g.DrawArc($pen, $rect, -90, $sweep)
  }
  # Faísca do Claude, em laranja
  if ($script:Spark) {
    $cm = New-Object Drawing.Imaging.ColorMatrix
    $cm.Matrix00 = 0; $cm.Matrix11 = 0; $cm.Matrix22 = 0
    $cm.Matrix40 = $orange.R / 255; $cm.Matrix41 = $orange.G / 255; $cm.Matrix42 = $orange.B / 255
    $ia = New-Object Drawing.Imaging.ImageAttributes; $ia.SetColorMatrix($cm)
    $in = 10
    $g.DrawImage($script:Spark, (New-Object Drawing.Rectangle($in, $in, ($S - 2 * $in), ($S - 2 * $in))), 0, 0, $script:Spark.Width, $script:Spark.Height, 'Pixel', $ia)
  } else {
    $g.FillEllipse((New-Object Drawing.SolidBrush $orange), 16, 16, 32, 32)
  }
  $g.Dispose()
  $h = $bmp.GetHicon()
  $notify.Icon = [Drawing.Icon]::FromHandle($h)
  if ($script:lastHandle -ne [IntPtr]::Zero) { [void][ClaudeContas.Native]::DestroyIcon($script:lastHandle) }
  $script:lastHandle = $h
  $bmp.Dispose()
}

# ---------------------------------------------------------------- consumo ao vivo (assíncrono)
function Read-ProfileCreds($dir) {
  $f = Join-Path $dir '.credentials.json'
  if (-not (Test-Path $f)) { return $null }
  try { Read-Json $f } catch { $null }
}

function Start-UsageFetch($a) {
  if ($script:Pending.ContainsKey($a.Account)) { return }
  $cred = Read-ProfileCreds $a.ProfileDir
  $o = $cred.claudeAiOauth
  if (-not $o -or -not $o.accessToken) { return }
  $exp = [double]$o.expiresAt
  if ($exp -gt 0 -and $exp -lt ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + 120000)) {
    if (-not $o.refreshToken) { $script:Status[$a.Account] = 'Login expirou. Conecte de novo.'; return }
    $body = @{ grant_type = 'refresh_token'; refresh_token = $o.refreshToken; client_id = $OAuthClientId } | ConvertTo-Json -Compress
    $content = New-Object Net.Http.StringContent($body, [Text.Encoding]::UTF8, 'application/json')
    $script:Pending[$a.Account] = @{ Kind = 'refresh'; Task = $Http.PostAsync($TokenUrl, $content); Acc = $a }
    return
  }
  $req = New-Object Net.Http.HttpRequestMessage([Net.Http.HttpMethod]::Get, "$ApiBase/api/oauth/usage")
  $req.Headers.Authorization = New-Object Net.Http.Headers.AuthenticationHeaderValue('Bearer', $o.accessToken)
  [void]$req.Headers.TryAddWithoutValidation('anthropic-beta', 'oauth-2025-04-20')
  $script:Pending[$a.Account] = @{ Kind = 'usage'; Task = $Http.SendAsync($req); Acc = $a; Token = $o.accessToken }
}

function Start-ProfileCheck($a) {
  $o = (Read-ProfileCreds $a.ProfileDir).claudeAiOauth
  if (-not $o) { return }
  $req = New-Object Net.Http.HttpRequestMessage([Net.Http.HttpMethod]::Get, "$ApiBase/api/oauth/profile")
  $req.Headers.Authorization = New-Object Net.Http.Headers.AuthenticationHeaderValue('Bearer', $o.accessToken)
  [void]$req.Headers.TryAddWithoutValidation('anthropic-beta', 'oauth-2025-04-20')
  $script:Pending[$a.Account] = @{ Kind = 'profile'; Task = $Http.SendAsync($req); Acc = $a }
}

function Complete-Pending {
  $changed = $false
  foreach ($k in @($script:Pending.Keys)) {
    $p = $script:Pending[$k]
    if (-not $p.Task.IsCompleted) { continue }
    $script:Pending.Remove($k)
    $changed = $true
    $a = $p.Acc
    try {
      if ($p.Task.IsFaulted) { throw $p.Task.Exception.InnerException }
      $resp = $p.Task.Result
      $text = $resp.Content.ReadAsStringAsync().Result
      $code = [int]$resp.StatusCode
      switch ($p.Kind) {
        'refresh' {
          if ($code -ne 200) { $script:Status[$k] = 'Login expirou. Conecte de novo.'; Write-Log "renovação $($k.Substring(0,8)): HTTP $code"; break }
          $r = $text | ConvertFrom-Json
          $f = Join-Path $a.ProfileDir '.credentials.json'
          $cred = Read-Json $f
          $cred.claudeAiOauth.accessToken = $r.access_token
          if ($r.refresh_token) { $cred.claudeAiOauth.refreshToken = $r.refresh_token }
          $cred.claudeAiOauth.expiresAt = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + 1000 * [int64]$r.expires_in
          [IO.File]::WriteAllText("$f.tmp", ($cred | ConvertTo-Json -Depth 6), $Utf8)
          Move-Item -LiteralPath "$f.tmp" -Destination $f -Force
          Start-UsageFetch $a
        }
        'usage' {
          if ($code -eq 401) {
            # força uma renovação na próxima rodada
            $f = Join-Path $a.ProfileDir '.credentials.json'; $cred = Read-Json $f
            $cred.claudeAiOauth.expiresAt = 1
            [IO.File]::WriteAllText($f, ($cred | ConvertTo-Json -Depth 6), $Utf8)
            $script:Status[$k] = 'Renovando login…'; break
          }
          if ($code -ne 200) { $script:Status[$k] = "Consumo indisponível agora (HTTP $code)"; Write-Log "consumo $($k.Substring(0,8)): HTTP $code"; break }
          $u = $text | ConvertFrom-Json
          # Linhas como o app mostra: semana (todos os modelos), semana por modelo, 5 horas.
          $rows = @()
          foreach ($l in @($u.limits)) {
            if (-not $l) { continue }
            $label = switch -Wildcard ([string]$l.kind) {
              'weekly_all'    { 'Semana' }
              'weekly_scoped' { if ($l.scope.model.display_name) { [string]$l.scope.model.display_name } else { 'Semana*' } }
              '*five*'        { '5 h' }
              '*session*'     { '5 h' }
              default         { [string]$l.kind }
            }
            $pc = if ($l.percent_precise -ne $null) { $l.percent_precise } else { $l.percent }
            $rows += [pscustomobject]@{ Label = $label; Pct = $pc; Reset = $l.resets_at; Kind = [string]$l.kind }
          }
          if (-not $rows) {
            if ($u.seven_day) { $rows += [pscustomobject]@{ Label = 'Semana'; Pct = $u.seven_day.utilization; Reset = $u.seven_day.resets_at; Kind = 'weekly_all' } }
            if ($u.five_hour) { $rows += [pscustomobject]@{ Label = '5 h'; Pct = $u.five_hour.utilization; Reset = $u.five_hour.resets_at; Kind = 'five_hour' } }
          }
          $wkRow = $rows | Where-Object Kind -eq 'weekly_all' | Select-Object -First 1
          $script:Live[$k] = [pscustomobject]@{
            Week = $(if ($wkRow) { $wkRow.Pct } else { $u.seven_day.utilization }); WeekReset = $(if ($wkRow) { $wkRow.Reset } else { $u.seven_day.resets_at })
            FiveH = $u.five_hour.utilization; FiveHReset = $u.five_hour.resets_at
            Rows = $rows; At = Get-Date; Live = $true
          }
          $script:Status.Remove($k)
        }
        'profile' {
          if ($code -ne 200) { break }
          $pr = $text | ConvertFrom-Json
          $real = [string]$pr.account.uuid
          $s = Get-State; $info = Get-AccountInfo $s $k
          if ($real -and $real -ne $k) {
            Remove-Item -LiteralPath (Join-Path $a.ProfileDir '.credentials.json') -Force
            $script:Status[$k] = 'O login feito era de outra conta. Conecte de novo com a conta certa.'
            break
          }
          if (-not $info.name -and $pr.account.display_name) { $info.name = [string]$pr.account.display_name }
          if ($pr.organization.uuid) { $info.org = [string]$pr.organization.uuid }
          Save-State $s
          $script:Status.Remove($k)
          Update-Accounts
          $na = $script:Accounts | Where-Object Account -eq $k | Select-Object -First 1
          if ($na) { Start-UsageFetch $na }
        }
      }
    } catch {
      $script:Status[$k] = 'Sem conexão para ler o consumo.'
      Write-Log "$($p.Kind) $($k.Substring(0,8)): $($_.Exception.Message)"
    }
  }
  # Logins em andamento
  foreach ($k in @($script:LoginProc.Keys)) {
    $a = $script:Accounts | Where-Object Account -eq $k | Select-Object -First 1
    $proc = $script:LoginProc[$k]
    if ($a -and (Test-Path (Join-Path $a.ProfileDir '.credentials.json')) -and ((Read-ProfileCreds $a.ProfileDir).claudeAiOauth.accessToken)) {
      $script:LoginProc.Remove($k); $changed = $true
      try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
      Update-Accounts
      $a = $script:Accounts | Where-Object Account -eq $k | Select-Object -First 1
      Start-ProfileCheck $a
    } elseif ($proc.HasExited) {
      $script:LoginProc.Remove($k); $changed = $true
      $script:Status[$k] = 'O login não terminou. Tente conectar de novo.'
    }
  }
  if ($changed) { Update-View }
}

# ---------------------------------------------------------------- dados combinados
function Update-Accounts { try { $script:Accounts = @(Get-Accounts) } catch { Write-Log "contas: $($_.Exception.Message)" } }

function Get-UsageFor($a) {
  if ($script:Live.ContainsKey($a.Account)) { return $script:Live[$a.Account] }
  $pas = Get-PassiveUsage (Get-DataRoot)
  if ($a.Org -and $pas.ContainsKey($a.Org)) { return $pas[$a.Org] }
  $null
}

function Format-Reset($iso) {
  if (-not $iso) { return '' }
  try {
    $d = ([DateTimeOffset]::Parse($iso)).LocalDateTime
    $dias = @('dom','seg','ter','qua','qui','sex','sáb')
    $span = $d - (Get-Date)
    if ($span.TotalMinutes -lt 60) { return "zera em $([math]::Max(1,[math]::Ceiling($span.TotalMinutes))) min" }
    if ($d.Date -eq (Get-Date).Date) { return "zera às {0:HH:mm}" -f $d }
    return "zera {0} {1:HH:mm}" -f $dias[[int]$d.DayOfWeek], $d
  } catch { '' }
}
function Format-Ago($t) {
  $m = ((Get-Date) - $t).TotalMinutes
  if ($m -lt 1) { return 'agora' }
  if ($m -lt 60) { return "há $([math]::Floor($m)) min" }
  if ($m -lt 24 * 60) { return "há $([math]::Floor($m / 60)) h" }
  return '{0:dd/MM HH:mm}' -f $t
}

# ---------------------------------------------------------------- painel (WPF)
[xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ShowInTaskbar="False" Topmost="True" ResizeMode="NoResize"
        SizeToContent="Height" Width="324" FontFamily="Segoe UI Variable Text, Segoe UI"
        UseLayoutRounding="True" TextOptions.TextFormattingMode="Display">
  <Border x:Name="Root" Margin="12" CornerRadius="12" BorderThickness="1" Padding="12,10,12,8">
    <Border.Effect><DropShadowEffect BlurRadius="18" ShadowDepth="3" Opacity="0.35" Color="Black"/></Border.Effect>
    <StackPanel>
      <DockPanel LastChildFill="True" Margin="0,0,0,8">
        <Image x:Name="Logo" Width="18" Height="18" DockPanel.Dock="Left" Margin="0,0,8,0" VerticalAlignment="Center"/>
        <Button x:Name="BtnClose" DockPanel.Dock="Right" Content="&#xE711;" FontFamily="Segoe MDL2 Assets" FontSize="9" Width="24" Height="24" ToolTip="Fechar painel"/>
        <Button x:Name="BtnMore" DockPanel.Dock="Right" Content="&#xE712;" FontFamily="Segoe MDL2 Assets" FontSize="12" Width="24" Height="24" ToolTip="Mais opções"/>
        <Button x:Name="BtnRefresh" DockPanel.Dock="Right" Content="&#xE72C;" FontFamily="Segoe MDL2 Assets" FontSize="11" Width="24" Height="24" ToolTip="Atualizar agora"/>
        <TextBlock x:Name="Title" Text="Contas do Claude" FontFamily="Georgia" FontSize="14.5" VerticalAlignment="Center"/>
      </DockPanel>
      <StackPanel x:Name="More" Visibility="Collapsed" Margin="0,0,0,6"/>
      <StackPanel x:Name="Cards"/>
      <Button x:Name="BtnPrepare" Margin="0,2,0,0" Height="30" FontSize="12.5" FontWeight="SemiBold" Content="Preparar troca de conta"/>
      <TextBlock x:Name="Hint" FontSize="11" TextWrapping="Wrap" Margin="2,6,2,0"/>
    </StackPanel>
  </Border>
</Window>
"@
$win = [Windows.Markup.XamlReader]::Load((New-Object Xml.XmlNodeReader $xaml))
$ui = @{}
foreach ($n in 'Root','Logo','Title','BtnClose','BtnRefresh','Cards','BtnPrepare','Hint','BtnMore','More') { $ui[$n] = $win.FindName($n) }

function New-ButtonTemplate([string]$bg, [string]$hover, [string]$fg, [double]$radius) {
  $x = @"
<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" TargetType="Button">
  <Border x:Name="B" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Background="$bg" CornerRadius="$radius" Padding="{TemplateBinding Padding}">
    <ContentPresenter HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}" VerticalAlignment="Center" TextElement.Foreground="$fg"/>
  </Border>
  <ControlTemplate.Triggers>
    <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="$hover"/></Trigger>
    <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.5"/></Trigger>
  </ControlTemplate.Triggers>
</ControlTemplate>
"@
  [Windows.Markup.XamlReader]::Parse($x)
}
$TplGhost   = New-ButtonTemplate 'Transparent' $T.Hover $T.Muted 8
$TplPrimary = New-ButtonTemplate $T.Accent $T.Accent $T.AccentText 10
$TplLink    = New-ButtonTemplate 'Transparent' $T.Hover $T.Accent 6
$TplRow     = New-ButtonTemplate 'Transparent' $T.Hover $T.Text 6
function Set-Style($btn, $tpl) { $btn.Template = $tpl; $btn.Cursor = [Windows.Input.Cursors]::Hand; $btn.Foreground = Brush $T.Text }

$ui.Root.Background = Brush $T.Bg
$ui.Root.BorderBrush = Brush $T.Border
$ui.Title.Foreground = Brush $T.Text
$ui.Hint.Foreground = Brush $T.Muted
Set-Style $ui.BtnClose $TplGhost; Set-Style $ui.BtnRefresh $TplGhost; Set-Style $ui.BtnPrepare $TplPrimary; Set-Style $ui.BtnMore $TplGhost
$logoPng = Join-Path $Assets 'Square44x44Logo.scale-400.png'
if (Test-Path $logoPng) { $ui.Logo.Source = New-Object Windows.Media.Imaging.BitmapImage([Uri]$logoPng) }

function New-Text($text, $size, $color, [switch]$Bold) {
  $tb = New-Object Windows.Controls.TextBlock
  $tb.Text = $text; $tb.FontSize = $size; $tb.Foreground = Brush $color
  if ($Bold) { $tb.FontWeight = 'SemiBold' }
  $tb.TextTrimming = 'CharacterEllipsis'
  $tb
}

function New-UsageRow($label, $pct, $reset) {
  $g = New-Object Windows.Controls.Grid
  $g.Margin = '0,5,0,0'
  foreach ($w in '46', '*', '38', '84') { $cd = New-Object Windows.Controls.ColumnDefinition; $cd.Width = [Windows.GridLengthConverter]::new().ConvertFromString($w); $g.ColumnDefinitions.Add($cd) }
  $l = New-Text $label 11.5 $T.Muted; $l.VerticalAlignment = 'Center'
  [Windows.Controls.Grid]::SetColumn($l, 0); [void]$g.Children.Add($l)
  $track = New-Object Windows.Controls.Border
  $track.Height = 5; $track.CornerRadius = 2.5; $track.Background = Brush $T.Track; $track.VerticalAlignment = 'Center'
  $p = if ($pct -eq $null) { 0 } else { [math]::Max(0, [math]::Min(100, [double]$pct)) }
  $inner = New-Object Windows.Controls.Grid
  $c1 = New-Object Windows.Controls.ColumnDefinition; $c1.Width = New-Object Windows.GridLength($p, 'Star')
  $c2 = New-Object Windows.Controls.ColumnDefinition; $c2.Width = New-Object Windows.GridLength((100 - $p), 'Star')
  $inner.ColumnDefinitions.Add($c1); $inner.ColumnDefinitions.Add($c2)
  if ($p -gt 0) {
    $fill = New-Object Windows.Controls.Border
    $fill.Height = 5; $fill.CornerRadius = 2.5
    $fill.Background = Brush $(if ($p -ge 90) { $Danger } else { $T.Accent })
    [void]$inner.Children.Add($fill)
  }
  $track.Child = $inner
  [Windows.Controls.Grid]::SetColumn($track, 1); [void]$g.Children.Add($track)
  $v = New-Text $(if ($pct -eq $null) { '—' } else { "$([math]::Round([double]$pct))%" }) 12 $T.Text -Bold
  $v.HorizontalAlignment = 'Right'; $v.VerticalAlignment = 'Center'
  [Windows.Controls.Grid]::SetColumn($v, 2); [void]$g.Children.Add($v)
  $r = New-Text $reset 10.5 $T.Muted
  $r.HorizontalAlignment = 'Right'; $r.VerticalAlignment = 'Center'
  [Windows.Controls.Grid]::SetColumn($r, 3); [void]$g.Children.Add($r)
  $g
}

# Ações dos botões dos cartões: o ID da conta vai no Tag do botão (sem closures,
# que no PowerShell perdem acesso às funções do script).
function Invoke-RenameStart($s) { $script:Editing = [string]$s.Tag; Update-View }
function Invoke-RenameKey($s, $e) {
  if ($e.Key -eq 'Return') {
    $st = Get-State; (Get-AccountInfo $st ([string]$s.Tag)).name = $s.Text.Trim(); Save-State $st
    $script:Editing = $null; Update-Accounts; Update-View
  } elseif ($e.Key -eq 'Escape') { $script:Editing = $null; Update-View }
}
function Invoke-LoginSubmit($box) {
  $acc = [string]$box.Tag; $c = $box.Text.Trim()
  if (-not $c -or -not $script:LoginProc.ContainsKey($acc)) { return }
  try { $script:LoginProc[$acc].StandardInput.WriteLine($c); $script:LoginProc[$acc].StandardInput.Flush(); $box.Text = ''; $box.IsEnabled = $false }
  catch { Write-Log "código de login: $($_.Exception.Message)" }
}
function Invoke-LoginCancel($s) {
  $acc = [string]$s.Tag
  try { $script:LoginProc[$acc].Kill() } catch { }
  $script:LoginProc.Remove($acc); Update-View
}

function New-SmallLink($text, $tag) {
  $b = New-Object Windows.Controls.Button
  Set-Style $b $TplLink; $b.Padding = '5,1'; $b.FontSize = 11; $b.Content = $text; $b.Tag = $tag; $b.VerticalAlignment = 'Center'
  $b
}

function New-AccountCard($a) {
  $acc = $a.Account
  $card = New-Object Windows.Controls.Border
  $card.Background = Brush $T.Card
  $card.BorderBrush = Brush $(if ($a.Active) { $T.Accent } else { $T.Border })
  $card.BorderThickness = '1'; $card.CornerRadius = 9; $card.Padding = '10,7,10,8'; $card.Margin = '0,0,0,6'
  $sp = New-Object Windows.Controls.StackPanel
  $u = Get-UsageFor $a
  # cabeçalho: nome · estado à direita
  $hd = New-Object Windows.Controls.DockPanel
  $hd.LastChildFill = $true
  $right = New-Object Windows.Controls.StackPanel
  $right.Orientation = 'Horizontal'; $right.VerticalAlignment = 'Center'
  if (-not $a.Connected -and -not $script:LoginProc.ContainsKey($acc)) {
    $cb = New-SmallLink 'Conectar' $acc
    $cb.ToolTip = 'Conectar esta conta para ver o consumo ao vivo'
    $cb.add_Click({ param($s, $e) Connect-Account ([string]$s.Tag) })
    [void]$right.Children.Add($cb)
  } elseif ($u -and $u.Live) {
    $dot = New-Object Windows.Shapes.Ellipse
    $dot.Width = 6; $dot.Height = 6; $dot.Fill = Brush '#4CAF7A'; $dot.Margin = '0,0,5,0'; $dot.VerticalAlignment = 'Center'
    [void]$right.Children.Add($dot)
    $lt = New-Text "ao vivo · $(Format-Ago $u.At)" 10.5 $T.Muted; $lt.VerticalAlignment = 'Center'
    [void]$right.Children.Add($lt)
  }
  if ($a.Active) {
    $pill = New-Object Windows.Controls.Border
    $pill.Background = Brush $T.Pill; $pill.CornerRadius = 7; $pill.Padding = '6,0,6,1'; $pill.VerticalAlignment = 'Center'; $pill.Margin = '6,0,0,0'
    $pill.Child = New-Text 'em uso' 10.5 $T.Accent -Bold
    [void]$right.Children.Add($pill)
  }
  [Windows.Controls.DockPanel]::SetDock($right, 'Right'); [void]$hd.Children.Add($right)
  if ($script:Editing -eq $acc) {
    $tb = New-Object Windows.Controls.TextBox
    $tb.Text = $a.Name; $tb.Tag = $acc; $tb.FontSize = 12.5; $tb.Padding = '3,1'; $tb.Background = Brush $T.Bg; $tb.Foreground = Brush $T.Text
    $tb.BorderBrush = Brush $T.Accent; $tb.CaretBrush = Brush $T.Text; $tb.Margin = '0,0,8,0'
    $tb.add_KeyDown({ param($s, $e) Invoke-RenameKey $s $e })
    $tb.add_Loaded({ param($s, $e) [void]$s.Focus(); $s.SelectAll() })
    [void]$hd.Children.Add($tb)
  } else {
    $nb = New-Object Windows.Controls.Button
    Set-Style $nb $TplRow
    $nb.HorizontalAlignment = 'Left'; $nb.Padding = '2,0,4,0'; $nb.Margin = '-2,0,0,0'; $nb.Tag = $acc
    $nb.ToolTip = "Clique para renomear · $($a.Sessions) conversas do Code"
    $nb.Content = New-Text $a.Name 13 $T.Text -Bold
    $nb.add_Click({ param($s, $e) Invoke-RenameStart $s })
    [void]$hd.Children.Add($nb)
  }
  [void]$sp.Children.Add($hd)
  # consumo
  $wk = if ($u) { $u.Week } else { $null }
  $fh = if ($u) { $u.FiveH } else { $null }
  $wr = Format-Reset $(if ($u) { $u.WeekReset })
  if (-not $wr -and $u -and -not $u.Live) { $wr = Format-Ago $u.At }
  if ($u -and $u.Rows) {
    foreach ($r in $u.Rows) { [void]$sp.Children.Add((New-UsageRow $r.Label $r.Pct (Format-Reset $r.Reset))) }
  } else {
    [void]$sp.Children.Add((New-UsageRow 'Semana' $wk $wr))
    if ($fh -ne $null) { [void]$sp.Children.Add((New-UsageRow '5 h' $fh (Format-Reset $(if ($u) { $u.FiveHReset })))) }
  }
  # login em andamento ou aviso
  if ($script:LoginProc.ContainsKey($acc)) {
    $lp = New-Object Windows.Controls.StackPanel
    $lp.Margin = '0,7,0,0'
    $l1 = New-Text "Entre com $($a.Name) no navegador. Se aparecer um código, cole:" 11 $T.Accent
    $l1.TextWrapping = 'Wrap'; [void]$lp.Children.Add($l1)
    $row = New-Object Windows.Controls.DockPanel
    $row.Margin = '0,4,0,0'
    $cancel = New-SmallLink 'Cancelar' $acc
    $cancel.add_Click({ param($s, $e) Invoke-LoginCancel $s })
    [Windows.Controls.DockPanel]::SetDock($cancel, 'Right'); [void]$row.Children.Add($cancel)
    $box = New-Object Windows.Controls.TextBox
    $box.Tag = $acc
    $send = New-Object Windows.Controls.Button
    Set-Style $send $TplPrimary; $send.Padding = '10,2'; $send.FontSize = 11.5; $send.Content = 'Enviar'; $send.Margin = '5,0,2,0'; $send.Tag = $box
    $send.add_Click({ param($s, $e) Invoke-LoginSubmit $s.Tag })
    [Windows.Controls.DockPanel]::SetDock($send, 'Right'); [void]$row.Children.Add($send)
    $box.FontSize = 11.5; $box.Padding = '4,2'; $box.Background = Brush $T.Bg; $box.Foreground = Brush $T.Text
    $box.BorderBrush = Brush $T.Border; $box.CaretBrush = Brush $T.Text
    $box.add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { Invoke-LoginSubmit $s } })
    [void]$row.Children.Add($box)
    [void]$lp.Children.Add($row)
    [void]$sp.Children.Add($lp)
  } elseif ($script:Status.ContainsKey($acc)) {
    $st = New-Text $script:Status[$acc] 11 $T.Accent
    $st.TextWrapping = 'Wrap'; $st.Margin = '0,6,0,0'
    [void]$sp.Children.Add($st)
  }
  $card.Child = $sp
  $card
}

$StartupLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'Claude Contas.lnk'
$Launcher = Join-Path $Home2 'Iniciar-ClaudeContas.vbs'

function New-MoreRow($text, $kind, $tag) {
  $b = New-Object Windows.Controls.Button
  Set-Style $b $TplRow
  $b.HorizontalContentAlignment = 'Left'; $b.Padding = '6,4'; $b.HorizontalAlignment = 'Stretch'
  $b.Content = New-Text $text 12 $T.Text
  $b.Tag = @{ Kind = $kind; Acc = $tag }
  $b.add_Click({ param($s, $e) Invoke-MoreAction $s.Tag })
  $b
}
function Invoke-MoreAction($t) {
  switch ($t.Kind) {
    'startup'    { Toggle-Startup }
    'folder'     { Start-Process explorer.exe $Home2 }
    'disconnect' { Disconnect-Account $t.Acc }
    'quit'       { Stop-App }
  }
}

function Update-View {
  $ui.Cards.Children.Clear()
  foreach ($a in $script:Accounts) { [void]$ui.Cards.Children.Add((New-AccountCard $a)) }
  if (-not $script:Accounts) {
    $e = New-Text 'Nenhuma conta encontrada ainda. Abra o app Claude, use a aba Code uma vez e clique em atualizar.' 11.5 $T.Muted
    $e.TextWrapping = 'Wrap'; $e.Margin = '2,0,2,8'
    [void]$ui.Cards.Children.Add($e)
  }
  $ui.Title.ToolTip = if ($script:LastMirror) { "Conversas sincronizadas $(Format-Ago $script:LastMirror)" } else { 'Sincronizando conversas…' }
  $others = ($script:Accounts | Where-Object { -not $_.Active } | ForEach-Object Name) -join ', '
  $ui.BtnPrepare.ToolTip = "Copia as conversas agora. Depois: Sair no app e entrar com $(if ($others) { $others } else { 'a outra conta' }) no navegador."
  if (-not $ui.Hint.Tag) { $ui.Hint.Visibility = 'Collapsed' }
  $ui.More.Children.Clear()
  $ui.More.Visibility = if ($script:ShowMore) { 'Visible' } else { 'Collapsed' }
  if ($script:ShowMore) {
    $auto = if (Test-Path $StartupLnk) { 'Não iniciar com o Windows' } else { 'Iniciar com o Windows' }
    [void]$ui.More.Children.Add((New-MoreRow $auto 'startup' $null))
    [void]$ui.More.Children.Add((New-MoreRow 'Abrir pasta de cópias e backups' 'folder' $null))
    foreach ($a in @($script:Accounts | Where-Object Connected)) {
      [void]$ui.More.Children.Add((New-MoreRow "Desconectar consumo de $($a.Name)" 'disconnect' $a.Account))
    }
    [void]$ui.More.Children.Add((New-MoreRow 'Fechar Claude Contas' 'quit' $null))
  }
  # ícone e dica da bandeja
  $act = $script:Accounts | Where-Object Active | Select-Object -First 1
  $au = if ($act) { Get-UsageFor $act } else { $null }
  Set-TrayIcon $(if ($au) { $au.Week } else { $null })
  $tip = 'Claude · ' + (($script:Accounts | ForEach-Object {
    $uu = Get-UsageFor $_
    "$($_.Name) $(if ($uu -and $uu.Week -ne $null) { "$([math]::Round([double]$uu.Week))%" } else { '?' })" }) -join ' · ')
  if ($tip.Length -gt 63) { $tip = $tip.Substring(0, 62) + '…' }
  $notify.Text = $tip
}

function Show-Panel {
  Update-View
  $wa = [Windows.SystemParameters]::WorkArea
  $win.Left = $wa.Right - $win.Width
  $win.Show()
  $win.UpdateLayout()
  $win.Top = $wa.Bottom - $win.ActualHeight
  $win.Activate() | Out-Null
}
function Hide-Panel { $script:Editing = $null; $script:HiddenAt = Get-Date; $win.Hide() }
$script:HiddenAt = [DateTime]::MinValue
$win.add_Deactivated({ Hide-Panel })
$win.add_KeyDown({ param($s, $e) if ($e.Key -eq 'Escape' -and -not $script:Editing) { Hide-Panel } })
$win.add_SizeChanged({ if ($win.IsVisible) { $wa = [Windows.SystemParameters]::WorkArea; $win.Top = $wa.Bottom - $win.ActualHeight } })

$ui.BtnClose.add_Click({ Hide-Panel })
$ui.BtnRefresh.add_Click({ Invoke-Refresh -Force })
$ui.BtnMore.add_Click({ $script:ShowMore = -not $script:ShowMore; Update-View })
$ui.BtnPrepare.add_Click({
  try {
    $m = Invoke-Mirror; $script:LastMirror = Get-Date
    $ui.Hint.Tag = 1; $ui.Hint.Visibility = 'Visible'
    $others = ($script:Accounts | Where-Object { -not $_.Active } | ForEach-Object Name) -join ', '
    $ui.Hint.Text = "Pronto ($($m.Copied) copiadas agora). Agora: Sair no app e entrar com $(if ($others) { $others } else { 'a outra conta' })."
    $ui.Hint.Foreground = Brush $T.Accent
  } catch { $ui.Hint.Tag = 1; $ui.Hint.Visibility = 'Visible'; $ui.Hint.Text = "Não consegui copiar: $($_.Exception.Message)"; $ui.Hint.Foreground = Brush $Danger }
  Update-View
})

$notify.add_MouseUp({ param($s, $e)
  if ($win.IsVisible) { Hide-Panel; return }
  if (((Get-Date) - $script:HiddenAt).TotalMilliseconds -lt 350) { return }   # o clique que fechou o painel
  $ui.Hint.Tag = $null; $ui.Hint.Foreground = Brush $T.Muted
  Show-Panel })

# ---------------------------------------------------------------- ações
function Connect-Account($acc) {
  $exe = Get-ClaudeExe
  if (-not $exe) { $script:Status[$acc] = 'Claude Code (claude.exe) não encontrado.'; Update-View; return }
  $s = Get-State; $info = Get-AccountInfo $s $acc
  if (-not $info.profileDir) { $info.profileDir = Join-Path $Profiles $acc; Save-State $s }
  New-Item -ItemType Directory -Force $info.profileDir | Out-Null
  $psi = New-Object Diagnostics.ProcessStartInfo $exe, 'auth login --claudeai'
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.RedirectStandardInput = $true
  $psi.EnvironmentVariables['CLAUDE_CONFIG_DIR'] = $info.profileDir
  $p = [Diagnostics.Process]::Start($psi)
  $p.BeginOutputReadLine(); $p.BeginErrorReadLine()
  $script:LoginProc[$acc] = $p
  $script:Status.Remove($acc)
  Update-Accounts; Update-View
}
function Disconnect-Account($acc) {
  $a = $script:Accounts | Where-Object Account -eq $acc | Select-Object -First 1
  if ($a -and $a.ProfileDir) { Remove-Item -LiteralPath (Join-Path $a.ProfileDir '.credentials.json') -Force -ErrorAction SilentlyContinue }
  $script:Live.Remove($acc); Update-Accounts; Update-View
}
function Toggle-Startup {
  if (Test-Path $StartupLnk) { Remove-Item -LiteralPath $StartupLnk -Force }
  else {
    $sh = New-Object -ComObject WScript.Shell
    $l = $sh.CreateShortcut($StartupLnk); $l.TargetPath = 'wscript.exe'; $l.Arguments = '"' + $Launcher + '"'
    $l.WorkingDirectory = $Home2; $l.Description = 'Claude Contas'; $l.Save()
  }
  Update-View
}
function Stop-App {
  $tick.Stop(); $poll.Stop()
  foreach ($p in $script:LoginProc.Values) { try { if (-not $p.HasExited) { $p.Kill() } } catch { } }
  $notify.Visible = $false; $notify.Dispose()
  $win.Close()
  [Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown()
}

function Invoke-Refresh([switch]$Force) {
  try {
    $m = Invoke-Mirror; $script:LastMirror = Get-Date
    if ($m.Copied -gt 0) { Write-Log "copiadas $($m.Copied) conversas para $($m.Targets) conta(s)" }
  } catch { Write-Log "cópia: $($_.Exception.Message)" }
  Update-Accounts
  if ($Force -or ((Get-Date) - $script:LastUsagePoll).TotalMinutes -ge 3) {
    $script:LastUsagePoll = Get-Date
    foreach ($a in $script:Accounts | Where-Object Connected) { Start-UsageFetch $a }
  }
  # Não redesenha o painel enquanto a pessoa digita um nome ou um código de login.
  if ($win.IsVisible -and ($script:Editing -or $script:LoginProc.Count)) { return }
  Update-View
}

$tick = New-Object Windows.Threading.DispatcherTimer
$tick.Interval = [TimeSpan]::FromSeconds(60)
$tick.add_Tick({ Invoke-Refresh })
$poll = New-Object Windows.Threading.DispatcherTimer
$poll.Interval = [TimeSpan]::FromMilliseconds(500)
$poll.add_Tick({ Complete-Pending })

if ($Snapshot) {
  # Gera uma imagem do painel (para conferir o visual) sem copiar nada nem ficar na bandeja.
  Update-Accounts; $script:LastMirror = Get-Date; $script:ShowMore = [bool]$More
  foreach ($a in $script:Accounts | Where-Object Connected) { Start-UsageFetch $a }
  $deadline = (Get-Date).AddSeconds(20)
  while ($script:Pending.Count -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200; Complete-Pending }
  if ($env:CLAUDE_CONTAS_DEMO) {
    # Imagem de demonstração com contas fictícias (para documentação).
    $fake = @(
      @{ N = 'Trabalho'; A = $false; W = 82; F = 41; R = (Get-Date).AddDays(1).AddHours(3) },
      @{ N = 'Pessoal';  A = $true;  W = 12; F = 5;  R = (Get-Date).AddDays(5).AddHours(7) })
    $script:Accounts = @(); $script:Live = @{}; $i = 0
    foreach ($f in $fake) {
      $i++; $id = "demo-$i"
      $script:Accounts += [pscustomobject]@{ Account = $id; Org = $null; Name = $f.N; Active = $f.A; ProfileDir = $null; Connected = $true; Sessions = 0 }
      $iso = ([DateTimeOffset]$f.R).ToString('o')
      $script:Live[$id] = [pscustomobject]@{ Week = $f.W; WeekReset = $iso; FiveH = $null; FiveHReset = $null; At = Get-Date; Live = $true
        Rows = @([pscustomobject]@{ Label = 'Semana'; Pct = $f.W; Reset = $iso; Kind = 'weekly_all' }, [pscustomobject]@{ Label = 'Opus'; Pct = $f.F; Reset = $iso; Kind = 'weekly_scoped' }) }
    }
  }
  if ($env:CLAUDE_CONTAS_SNAP_LOGIN) { $script:LoginProc[$script:Accounts[0].Account] = [pscustomobject]@{ HasExited = $false } }
  if ($env:CLAUDE_CONTAS_SNAP_CLICK) {
    # Testa que os botões dos cartões executam de verdade: clica em "renomear" da primeira conta.
    Update-View
    $card = $ui.Cards.Children[0]
    $nameBtn = $card.Child.Children[0].Children | Where-Object { $_ -is [Windows.Controls.Button] } | Select-Object -First 1
    $nameBtn.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
    Write-Host "editando: $($script:Editing)"
  }
  Update-View
  $win.Left = -3000; $win.Top = 0; $win.Show(); $win.UpdateLayout()
  $dpi = 2
  $rtb = [Windows.Media.Imaging.RenderTargetBitmap]::new([int]($win.ActualWidth * $dpi), [int]($win.ActualHeight * $dpi), [double](96 * $dpi), [double](96 * $dpi), [Windows.Media.PixelFormats]::Pbgra32)
  $rtb.Render($ui.Root.Parent)
  $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
  $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($rtb))
  $fs = [IO.File]::Create($Snapshot); $enc.Save($fs); $fs.Close()
  $ico = $notify.Icon.ToBitmap(); $ico.Save(($Snapshot -replace '\.png$', '-icone.png')); $ico.Dispose()
  $notify.Visible = $false; $notify.Dispose(); $win.Close()
  return
}
Invoke-Refresh -Force
$tick.Start(); $poll.Start()
Write-Log 'iniciado (painel novo)'
[Windows.Threading.Dispatcher]::Run()
if ($script:lastHandle -ne [IntPtr]::Zero) { [void][ClaudeContas.Native]::DestroyIcon($script:lastHandle) }
$mutex.ReleaseMutex()
