# ============================================================
# Ollama tray indicator v2 (2026-12-10)
# - Left click / menu "Показать статус": status window
#   (models, VRAM, RAM, API latency, last check time)
# - Right click menu: refresh / unload models / status / exit
# - Balloon notifications ONLY on status change
# - Menu: start server (if down) + pick model to load (keep_alive = -1)
# - Progress: load bar in status window + floating popup (bottom-right)
# - Colors: green = model loaded, gray = idle, red = API down
# ============================================================
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$api = 'http://127.0.0.1:11434'
$script:st = $null
$script:lastSig = ''
$script:form = $null
$script:lblHead = $null
$script:lblModels = $null
$script:lblInfo = $null
$script:loadName = $null
$script:loadStart = $null
$script:loadTotalMB = $null
$script:loadVramStart = $null
$script:picker = $null
$script:progForm = $null
$script:progBar = $null
$script:progPct = $null

# --- nvidia-smi path ---
$script:nvsmi = $null
$c = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
if ($c) { $script:nvsmi = $c.Source }
elseif (Test-Path 'C:\Windows\System32\nvidia-smi.exe') { $script:nvsmi = 'C:\Windows\System32\nvidia-smi.exe' }
elseif (Test-Path "$env:ProgramFiles\NVIDIA Corporation\NVSMI\nvidia-smi.exe") { $script:nvsmi = "$env:ProgramFiles\NVIDIA Corporation\NVSMI\nvidia-smi.exe" }

# --- tray icons (pie: level = GPU load bucket 25/50/75/100, color = state) ---
$script:iconCache = @{}
function New-PieIcon([string]$hex, [int]$level) {
  $bmp = New-Object System.Drawing.Bitmap -ArgumentList 32, 32
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
  $color = [System.Drawing.ColorTranslator]::FromHtml($hex)
  $white = New-Object System.Drawing.SolidBrush -ArgumentList ([System.Drawing.Color]::White)
  $brush = New-Object System.Drawing.SolidBrush -ArgumentList $color
  $g.FillEllipse($white, 1, 1, 30, 30)
  if ($level -ge 100) {
    $g.FillEllipse($brush, 1, 1, 30, 30)
  } elseif ($level -gt 0) {
    $g.FillPie($brush, 1, 1, 30, 30, -90, ($level * 3.6))
  }
  $pen = New-Object System.Drawing.Pen -ArgumentList $color, 2
  $g.DrawEllipse($pen, 1, 1, 30, 30)
  $pen.Dispose()
  $brush.Dispose()
  $white.Dispose()
  $g.Dispose()
  $icon = [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
  $bmp.Dispose()
  return $icon
}
function Get-StateIcon([string]$hex, [int]$level) {
  $key = $hex + '|' + $level
  if (-not $script:iconCache.ContainsKey($key)) {
    $script:iconCache[$key] = New-PieIcon $hex $level
  }
  return $script:iconCache[$key]
}

# --- collect status: API /api/ps + nvidia-smi + free RAM ---
function Get-OllamaStatus {
  $s = [pscustomobject]@{
    ok = $false
    latency = $null
    models = @()
    vramUsed = $null
    vramTotal = $null
    gpuUtil = $null
    ramFreeMB = $null
    checked = Get-Date
  }
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  try {
    $resp = Invoke-RestMethod -Uri ($api + '/api/ps') -TimeoutSec 10
    $sw.Stop()
    $s.ok = $true
    $s.latency = [int]$sw.ElapsedMilliseconds
    foreach ($m in @($resp.models)) {
      if ($null -eq $m) { continue }
      $size = 0L
      $vram = 0L
      try { $size = [long]$m.size } catch {}
      try { $vram = [long]$m.size_vram } catch {}
      if ($size -le 0) { $proc = '?' }
      elseif ($vram -le 0) { $proc = 'CPU' }
      elseif ($vram -ge $size) { $proc = 'GPU' }
      else { $proc = 'GPU+CPU' }
      $s.models += [pscustomobject]@{
        name = [string]$m.name
        vramGB = [math]::Round($vram / 1GB, 1)
        proc = $proc
      }
    }
  } catch {
    $s.ok = $false
  }
  if ($script:nvsmi) {
    try {
      $nvOut = & $script:nvsmi --query-gpu=memory.used,memory.total,utilization.gpu --format=csv,noheader,nounits 2>$null
      $first = @($nvOut)[0]
      if ($first) {
        $parts = "$first" -split ','
        if ($parts.Count -ge 3) {
          $s.vramUsed = [int]($parts[0].Trim())
          $s.vramTotal = [int]($parts[1].Trim())
          $s.gpuUtil = [int]($parts[2].Trim())
        }
      }
    } catch {}
  }
  try {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
    $s.ramFreeMB = [int][math]::Round([double]$os.FreePhysicalMemory / 1024)
  } catch {}
  return $s
}

function Get-ModelBusy($s) {
  return ($null -ne $s.gpuUtil -and $s.gpuUtil -ge 10)
}

function Get-BottomRight([int]$w, [int]$h) {
  $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
  $x = $wa.Right - $w - 16
  $y = $wa.Bottom - $h - 16
  if ($x -lt 0) { $x = 0 }
  if ($y -lt 0) { $y = 0 }
  return (New-Object System.Drawing.Point -ArgumentList $x, $y)
}

# --- status window ---
function Show-StatusWindow {
  if ($script:form -and -not $script:form.IsDisposed) {
    $script:form.BringToFront()
    return
  }
  $f = New-Object System.Windows.Forms.Form
  $f.Text = 'Ollama - статус'
  $f.ClientSize = New-Object System.Drawing.Size -ArgumentList 360, 286
  $f.StartPosition = 'Manual'
  $f.FormBorderStyle = 'FixedSingle'
  $f.MaximizeBox = $false
  $f.MinimizeBox = $false
  $f.ShowInTaskbar = $false

  $script:lblHead = New-Object System.Windows.Forms.Label
  $script:lblHead.Location = New-Object System.Drawing.Point -ArgumentList 12, 10
  $script:lblHead.Size = New-Object System.Drawing.Size -ArgumentList 336, 22
  $script:lblHead.Font = (New-Object System.Drawing.Font -ArgumentList 'Consolas', 11, ([System.Drawing.FontStyle]::Bold))
  $f.Controls.Add($script:lblHead)

  $script:lblModels = New-Object System.Windows.Forms.Label
  $script:lblModels.Location = New-Object System.Drawing.Point -ArgumentList 12, 38
  $script:lblModels.Size = New-Object System.Drawing.Size -ArgumentList 336, 74
  $script:lblModels.Font = (New-Object System.Drawing.Font -ArgumentList 'Consolas', 9)
  $f.Controls.Add($script:lblModels)

  $script:barLoad = New-Object System.Windows.Forms.ProgressBar
  $script:barLoad.Location = New-Object System.Drawing.Point -ArgumentList 12, 118
  $script:barLoad.Size = New-Object System.Drawing.Size -ArgumentList 196, 18
  $script:barLoad.Style = 'Continuous'
  $script:barLoad.Visible = $false
  $f.Controls.Add($script:barLoad)

  $script:lblLoad = New-Object System.Windows.Forms.Label
  $script:lblLoad.Location = New-Object System.Drawing.Point -ArgumentList 212, 118
  $script:lblLoad.Size = New-Object System.Drawing.Size -ArgumentList 136, 18
  $script:lblLoad.Font = (New-Object System.Drawing.Font -ArgumentList 'Consolas', 9)
  $script:lblLoad.Visible = $false
  $f.Controls.Add($script:lblLoad)

  $script:lblInfo = New-Object System.Windows.Forms.Label
  $script:lblInfo.Location = New-Object System.Drawing.Point -ArgumentList 12, 142
  $script:lblInfo.Size = New-Object System.Drawing.Size -ArgumentList 336, 90
  $script:lblInfo.Font = (New-Object System.Drawing.Font -ArgumentList 'Consolas', 9)
  $f.Controls.Add($script:lblInfo)

  $btnRefresh = New-Object System.Windows.Forms.Button
  $btnRefresh.Location = New-Object System.Drawing.Point -ArgumentList 12, 244
  $btnRefresh.Size = New-Object System.Drawing.Size -ArgumentList 104, 30
  $btnRefresh.Text = 'Обновить'
  $btnRefresh.Add_Click({ Refresh-Status })
  $f.Controls.Add($btnRefresh)

  $btnUnload = New-Object System.Windows.Forms.Button
  $btnUnload.Location = New-Object System.Drawing.Point -ArgumentList 124, 244
  $btnUnload.Size = New-Object System.Drawing.Size -ArgumentList 140, 30
  $btnUnload.Text = 'Выгрузить модели'
  $btnUnload.Add_Click({ Invoke-UnloadAll })
  $f.Controls.Add($btnUnload)

  $btnClose = New-Object System.Windows.Forms.Button
  $btnClose.Location = New-Object System.Drawing.Point -ArgumentList 270, 244
  $btnClose.Size = New-Object System.Drawing.Size -ArgumentList 78, 30
  $btnClose.Text = 'Закрыть'
  $btnClose.Add_Click({ $script:form.Close() })
  $f.Controls.Add($btnClose)

  $f.Add_Shown({ $this.Location = Get-BottomRight $this.Width $this.Height })
  $script:form = $f
  [void]$f.Show()
  if ($script:st) { Update-Window $script:st }
}

function Update-Window($s) {
  $f = $script:form
  if (-not $f -or $f.IsDisposed) { return }
  if (-not $s.ok) {
    $script:lblHead.Text = 'Статус: API недоступен'
    $script:lblHead.ForeColor = [System.Drawing.Color]::Firebrick
  } elseif ($s.models.Count -gt 0) {
    if (Get-ModelBusy $s) {
      $script:lblHead.Text = 'Статус: модель РАБОТАЕТ'
      $script:lblHead.ForeColor = [System.Drawing.Color]::ForestGreen
    } else {
      $script:lblHead.Text = 'Статус: в памяти, простой'
      $script:lblHead.ForeColor = [System.Drawing.Color]::DimGray
    }
  } else {
    $script:lblHead.Text = 'Статус: простой'
    $script:lblHead.ForeColor = [System.Drawing.Color]::DimGray
  }
  if ($s.models.Count -gt 0) {
    $lines = $s.models | ForEach-Object { '{0}  {1}  {2} GB' -f $_.name, $_.proc, $_.vramGB }
    $script:lblModels.Text = ($lines -join [Environment]::NewLine)
  } else {
    $script:lblModels.Text = '(моделей в памяти нет)'
  }
  $info = @()
  if ($null -ne $s.gpuUtil) {
    $gtxt = ('GPU: {0}%' -f $s.gpuUtil)
    if ($s.models.Count -gt 0) {
      if (Get-ModelBusy $s) { $gtxt = $gtxt + ' - РАБОТАЕТ' } else { $gtxt = $gtxt + ' - простой' }
    }
    $info += $gtxt
  } else { $info += 'GPU: n/a' }
  if ($null -ne $s.vramTotal) { $info += ('VRAM: {0} / {1} MB' -f $s.vramUsed, $s.vramTotal) } else { $info += 'VRAM: n/a' }
  if ($null -ne $s.ramFreeMB) { $info += ('RAM свободно: {0} MB' -f $s.ramFreeMB) } else { $info += 'RAM: n/a' }
  if ($null -ne $s.latency) { $info += ('Задержка API: {0} ms' -f $s.latency) } else { $info += 'Задержка API: -' }
  $info += ('Проверка: {0:HH:mm:ss}' -f $s.checked)
  $script:lblInfo.Text = ($info -join [Environment]::NewLine)
  $p = Get-LoadPercent $s
  if ($null -eq $p) {
    $script:barLoad.Visible = $false
    $script:lblLoad.Visible = $false
  } else {
    $vp = $p
    if ($vp -gt 100) { $vp = 100 }
    $script:barLoad.Visible = $true
    $script:lblLoad.Visible = $true
    $script:barLoad.Value = $vp
    $script:lblLoad.Text = Get-LoadText $s $p
  }
}

# --- tray update + balloon on change ---
function Update-Ui($s) {
  $hex = '#9CA3AF'
  $lvl = 100
  if (-not $s.ok) {
    $hex = '#EF4444'
  } elseif ($s.models.Count -gt 0) {
    $lvl = 25
    if ($null -ne $s.gpuUtil) {
      if ($s.gpuUtil -gt 75) { $lvl = 100 }
      elseif ($s.gpuUtil -gt 50) { $lvl = 75 }
      elseif ($s.gpuUtil -gt 25) { $lvl = 50 }
    }
    if (Get-ModelBusy $s) { $hex = '#F59E0B' } else { $hex = '#22C55E' }
  }
  $tray.Icon = Get-StateIcon $hex $lvl
  $names = @($s.models | ForEach-Object { $_.name }) -join ', '
  $t = ''
  if (-not $s.ok) {
    $t = 'Ollama: НЕДОСТУПЕН (' + ('{0:HH:mm}' -f $s.checked) + ')'
  } else {
    if ($s.models.Count -gt 0) { $t = $names } else { $t = 'Ollama: простой' }
    if ($s.models.Count -gt 0 -and $null -ne $s.gpuUtil) {
      $busyTxt = 'IDLE'
      if (Get-ModelBusy $s) { $busyTxt = 'BUSY' }
      $t = $t + ' | GPU ' + $s.gpuUtil + '% ' + $busyTxt
    }
    if ($null -ne $s.vramTotal) { $t = $t + ' | VRAM ' + $s.vramUsed + '/' + $s.vramTotal + ' MB' }
    if ($null -ne $s.ramFreeMB) { $t = $t + ' | RAM ' + $s.ramFreeMB }
  }
  if ($t.Length -gt 63) { $t = $t.Substring(0, 63) }
  $tray.Text = $t
  $sig = "$($s.ok)|$names"
  if ($script:lastSig -ne '' -and $sig -ne $script:lastSig) {
    $prevOk = $script:lastSig.StartsWith('True')
    if (-not $s.ok) {
      $tray.ShowBalloonTip(4000, 'Ollama', 'API недоступен', [System.Windows.Forms.ToolTipIcon]::Warning)
    } elseif (-not $prevOk) {
      $msg = 'API доступен'
      if ($s.models.Count -gt 0) { $msg = $msg + ': ' + $names }
      $tray.ShowBalloonTip(4000, 'Ollama', $msg, [System.Windows.Forms.ToolTipIcon]::Info)
    } elseif ($s.models.Count -gt 0) {
      $tray.ShowBalloonTip(4000, 'Ollama', 'Загружена: ' + $names, [System.Windows.Forms.ToolTipIcon]::Info)
    } else {
      $tray.ShowBalloonTip(4000, 'Ollama', 'Модели выгружены', [System.Windows.Forms.ToolTipIcon]::Info)
    }
  }
  $script:lastSig = $sig
  Update-Window $s
}

function Refresh-Status {
  $s = Get-OllamaStatus
  $script:st = $s
  if ($script:loadName) {
    $have = @($s.models | Where-Object { $_.name -eq $script:loadName }).Count -gt 0
    if ($have) {
      $script:loadName = $null
      Close-LoadProgress
    } elseif (((Get-Date) - $script:loadStart) -gt [TimeSpan]::FromMinutes(10)) {
      $script:loadName = $null
      Close-LoadProgress
      $tray.ShowBalloonTip(4000, 'Ollama', 'Загрузка не завершилась за 10 минут', [System.Windows.Forms.ToolTipIcon]::Warning)
    }
  }
  Update-Ui $s
  Update-LoadProgress $s
  $want = 10000
  if ($script:loadName) { $want = 2000 }
  elseif ($s.models.Count -gt 0) { $want = 5000 }
  if ($timer.Interval -ne $want) { $timer.Interval = $want }
}

function Invoke-UnloadAll {
  $script:loadName = $null
  Close-LoadProgress
  try {
    $resp = Invoke-RestMethod -Uri ($api + '/api/ps') -TimeoutSec 10
    foreach ($m in @($resp.models)) {
      if ($null -eq $m) { continue }
      $body = @{ model = [string]$m.name; keep_alive = 0 } | ConvertTo-Json
      try {
        Invoke-RestMethod -Method Post -Uri ($api + '/api/generate') -ContentType 'application/json' -Body $body -TimeoutSec 20 | Out-Null
      } catch {}
    }
  } catch {}
  Start-Sleep -Seconds 1
  Refresh-Status
}

function Start-OllamaServer {
  if (-not $env:OLLAMA_MODELS) { $env:OLLAMA_MODELS = 'E:\ollama-models' }
  Start-Process -FilePath 'E:\Ollama\ollama.exe' -ArgumentList 'serve' -WindowStyle Hidden
  $deadline = (Get-Date).AddSeconds(30)
  while ((Get-Date) -lt $deadline) {
    try { Invoke-RestMethod -Uri ($api + '/api/version') -TimeoutSec 3 | Out-Null; return $true } catch {}
    Start-Sleep -Milliseconds 500
  }
  return $false
}

function Load-Model([string]$name) {
  if ($script:loadName) {
    $tray.ShowBalloonTip(3000, 'Ollama', ('Уже загружаю: ' + $script:loadName), [System.Windows.Forms.ToolTipIcon]::Info)
    return
  }
  $already = $false
  if ($script:st) { $already = @($script:st.models | Where-Object { $_.name -eq $name }).Count -gt 0 }
  $bodyFile = Join-Path $env:TEMP 'ollama-indicator-load.json'
  @{ model = $name; keep_alive = -1 } | ConvertTo-Json | Set-Content -Path $bodyFile -Encoding ASCII
  $curlArgs = @('-sS', '--max-time', '600', '-X', 'POST', ($api + '/api/generate'), '-H', '"Content-Type: application/json"', '-d', ('@' + $bodyFile))
  Start-Process -FilePath 'curl.exe' -ArgumentList $curlArgs -WindowStyle Hidden
  $script:loadName = $name
  $script:loadStart = Get-Date
  $script:loadTotalMB = $null
  try {
    $tags2 = Invoke-RestMethod -Uri ($api + '/api/tags') -TimeoutSec 10
    $t2 = @($tags2.models | Where-Object { $_.name -eq $name }) | Select-Object -First 1
    if ($t2) { $script:loadTotalMB = [int]([double]$t2.size / 1MB) }
  } catch {}
  $script:loadVramStart = $null
  if ($script:st -and $null -ne $script:st.vramUsed) { $script:loadVramStart = $script:st.vramUsed }
  Show-LoadProgress $name
  if ($already) {
    $tray.ShowBalloonTip(3000, 'Ollama', ($name + ' уже в памяти - обновляю keep_alive'), [System.Windows.Forms.ToolTipIcon]::Info)
  } else {
    $tray.ShowBalloonTip(3000, 'Ollama', ('Загружаю ' + $name + '...'), [System.Windows.Forms.ToolTipIcon]::Info)
  }
  Refresh-Status
}

function Show-ModelPicker {
  $up = $false
  try { Invoke-RestMethod -Uri ($api + '/api/version') -TimeoutSec 10 | Out-Null; $up = $true } catch {}
  if (-not $up) {
    $tray.ShowBalloonTip(3000, 'Ollama', 'Сервер оффлайн - запускаю...', [System.Windows.Forms.ToolTipIcon]::Info)
    $ok = Start-OllamaServer
    if (-not $ok) {
      $tray.ShowBalloonTip(4000, 'Ollama', 'Сервер не запустился за 30 секунд', [System.Windows.Forms.ToolTipIcon]::Warning)
      Refresh-Status
      return
    }
    $tray.ShowBalloonTip(3000, 'Ollama', 'Сервер запущен', [System.Windows.Forms.ToolTipIcon]::Info)
    Refresh-Status
  }
  $tags = $null
  try { $tags = Invoke-RestMethod -Uri ($api + '/api/tags') -TimeoutSec 10 } catch {}
  $m = New-Object System.Windows.Forms.ContextMenuStrip
  $models = @()
  if ($tags) { $models = @($tags.models) }
  if ($models.Count -gt 0) {
    foreach ($t in $models) {
      $mName = [string]$t.name
      $mSize = ''
      try { $mSize = (' ({0} GB)' -f [math]::Round([long]$t.size / 1GB, 1)) } catch {}
      $it = $m.Items.Add($mName + $mSize)
      $it.Tag = $mName
      $it.Add_Click({ param($sender2, $e2) Load-Model ([string]$sender2.Tag) })
    }
  } else {
    $it2 = $m.Items.Add('Модели не найдены')
    $it2.Enabled = $false
  }
  $script:picker = $m
  $m.Add_Closed({ $script:picker = $null })
  $m.Show([System.Windows.Forms.Cursor]::Position)
}

function Get-LoadPercent($s) {
  if (-not $script:loadName) { return $null }
  $have = @($s.models | Where-Object { $_.name -eq $script:loadName }).Count -gt 0
  if ($have) { return 100 }
  if (-not $script:loadTotalMB -or $script:loadTotalMB -le 0) { return $null }
  if ($null -eq $s.vramUsed) { return $null }
  $base = 0
  if ($null -ne $script:loadVramStart) { $base = $script:loadVramStart }
  $delta = $s.vramUsed - $base
  if ($delta -lt 0) { $delta = 0 }
  $p = [int][math]::Round(100.0 * $delta / [double]$script:loadTotalMB)
  if ($p -gt 99) { $p = 99 }
  if ($p -lt 0) { $p = 0 }
  return $p
}

function Get-LoadText($s, $p) {
  $txt = ('{0}%' -f $p)
  if ($script:loadTotalMB -and $null -ne $script:loadVramStart -and $null -ne $s.vramUsed) {
    $done = ($s.vramUsed - $script:loadVramStart) / 1024.0
    if ($done -lt 0) { $done = 0 }
    $txt = $txt + (' ({0:0.0}/{1:0.0} ГБ)' -f $done, ($script:loadTotalMB / 1024.0))
  }
  return $txt
}

function Show-LoadProgress([string]$name) {
  if ($script:progForm -and -not $script:progForm.IsDisposed) { return }
  $f = New-Object System.Windows.Forms.Form
  $f.FormBorderStyle = 'FixedToolWindow'
  $f.ShowInTaskbar = $false
  $f.TopMost = $true
  $f.StartPosition = 'Manual'
  $f.Text = 'Ollama'
  $f.ClientSize = New-Object System.Drawing.Size -ArgumentList 320, 88
  $lblName = New-Object System.Windows.Forms.Label
  $lblName.Location = New-Object System.Drawing.Point -ArgumentList 12, 10
  $lblName.Size = New-Object System.Drawing.Size -ArgumentList 296, 18
  $lblName.Font = (New-Object System.Drawing.Font -ArgumentList 'Consolas', 9, ([System.Drawing.FontStyle]::Bold))
  $lblName.Text = ('Загрузка ' + $name + '...')
  $f.Controls.Add($lblName)
  $bar = New-Object System.Windows.Forms.ProgressBar
  $bar.Location = New-Object System.Drawing.Point -ArgumentList 12, 34
  $bar.Size = New-Object System.Drawing.Size -ArgumentList 296, 20
  $bar.Style = 'Continuous'
  $f.Controls.Add($bar)
  $pct = New-Object System.Windows.Forms.Label
  $pct.Location = New-Object System.Drawing.Point -ArgumentList 12, 60
  $pct.Size = New-Object System.Drawing.Size -ArgumentList 296, 18
  $pct.Font = (New-Object System.Drawing.Font -ArgumentList 'Consolas', 9)
  $pct.Text = '...'
  $f.Controls.Add($pct)
  $script:progForm = $f
  $script:progBar = $bar
  $script:progPct = $pct
  $f.Add_Shown({ $this.Location = Get-BottomRight $this.Width $this.Height })
  [void]$f.Show()
}

function Close-LoadProgress {
  if ($script:progForm) {
    if (-not $script:progForm.IsDisposed) {
      $script:progForm.Close()
      $script:progForm.Dispose()
    }
    $script:progForm = $null
    $script:progBar = $null
    $script:progPct = $null
  }
}

function Update-LoadProgress($s) {
  $pf = $script:progForm
  if (-not $pf -or $pf.IsDisposed) { return }
  if (-not $script:loadName) { Close-LoadProgress; return }
  $p = Get-LoadPercent $s
  if ($null -eq $p) {
    $script:progPct.Text = '...'
    return
  }
  $vp = $p
  if ($vp -gt 100) { $vp = 100 }
  if ($vp -lt 0) { $vp = 0 }
  $script:progBar.Value = $vp
  $script:progPct.Text = Get-LoadText $s $p
}

function Exit-App {
  try { $timer.Stop() } catch {}
  $tray.Visible = $false
  $tray.Dispose()
  if ($script:form -and -not $script:form.IsDisposed) { $script:form.Close() }
  [System.Windows.Forms.Application]::Exit()
}

# --- tray icon + menu ---
$tray = New-Object System.Windows.Forms.NotifyIcon
$tray.Icon = Get-StateIcon '#9CA3AF' 100
$tray.Text = 'Ollama: загрузка...'
$tray.Visible = $true

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$mPick = $menu.Items.Add('Запустить сервер и выбрать модель…')
$mRefresh = $menu.Items.Add('Обновить сейчас')
$mUnload = $menu.Items.Add('Выгрузить модели')
$mStatus = $menu.Items.Add('Показать статус')
[void]$menu.Items.Add('-')
$mExit = $menu.Items.Add('Выход')
$tray.ContextMenuStrip = $menu

$tray.Add_Click({
  param($sender, $e)
  if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
    Show-StatusWindow
  }
})
$mPick.Add_Click({ Show-ModelPicker })
$mRefresh.Add_Click({ Refresh-Status })
$mUnload.Add_Click({ Invoke-UnloadAll })
$mStatus.Add_Click({ Show-StatusWindow })
$mExit.Add_Click({ Exit-App })

# --- refresh every 10 s ---
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 10000
$timer.Add_Tick({ Refresh-Status })
$timer.Start()

Refresh-Status

[System.Windows.Forms.Application]::Run()
