param(
    [switch]$Uninstall,
    [switch]$NoRule,
    [int]$Port = 0,
    [string]$Token = ""
)
$ErrorActionPreference = "Stop"
$repoRaw = "https://raw.githubusercontent.com/narkonimi/phonebox-yandex-music/main"
$installDir = "$env:LOCALAPPDATA\PhoneBoxYandexMusic"
$ymWatchDst = "$env:USERPROFILE\ym_watch.py"
$ymCmdDst   = "$env:USERPROFILE\ym_cmd.py"
$widgetDst  = "$env:USERPROFILE\widget.html"
$cfgPath    = "$env:APPDATA\PhoneBox\config.json"
$taskName   = "PhoneBox Yandex Music"

# Обёртка для нативных программ: временно отключает ErrorActionPreference,
# потому что Python/pip пишут в stderr (это нормально, но PS считает это ошибкой)
function Run-Native {
    param(
        [Parameter(Mandatory=$true)][string]$Exe,
        [Parameter(Mandatory=$true)][string[]]$Arguments,
        [switch]$Silent
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $out = ""
    $rc = 1
    try {
        if ($Silent) {
            $out = & $Exe @Arguments 2>$null | Out-String
        } else {
            $out = & $Exe @Arguments 2>&1 | Out-String
        }
        $rc = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    return [pscustomobject]@{ Output = $out.Trim(); ExitCode = $rc }
}

function Find-Python {
    $cands = @()
    foreach ($pat in @(
        "$env:LOCALAPPDATA\Programs\Python\Python*\python.exe",
        "$env:LOCALAPPDATA\Python\pythoncore-*\python.exe",
        "$env:LOCALAPPDATA\Python\bin\python.exe",
        "$env:ProgramFiles\Python*\python.exe",
        "${env:ProgramFiles(x86)}\Python*\python.exe",
        "C:\Python*\python.exe"
    )) {
        Get-ChildItem $pat -ErrorAction SilentlyContinue | ForEach-Object {
            if ($_.FullName -notlike "*WindowsApps*") { $cands += $_.FullName }
        }
    }
    foreach ($c in $cands) { return $c }
    # py launcher
    $py = (Get-Command py -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if ($py) {
        $r = Run-Native -Exe $py -Arguments @("-c", "import sys; print(sys.executable)") -Silent
        if ($r.ExitCode -eq 0 -and $r.Output) {
            $c = $r.Output.Trim().Split("`n")[-1].Trim()
            if ($c -and (Test-Path $c) -and $c -notlike "*WindowsApps*") { return $c }
        }
    }
    # where.exe python
    $whereOut = & where.exe python 2>$null
    foreach ($line in $whereOut) {
        $line = "$line".Trim()
        if ($line -and (Test-Path $line) -and $line -notlike "*WindowsApps*") { return $line }
    }
    return $null
}

function Find-AgentPort {
    if ($Port -ne 0) { return $Port }
    $proc = Get-CimInstance Win32_Process -Filter "Name='PhoneBoxAgent.exe'" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($proc -and $proc.CommandLine -match '--port\s+(\d+)') { return [int]$Matches[1] }
    return 8765
}

function Get-Local { param($name)
    $local = Join-Path $PSScriptRoot $name
    if (Test-Path $local) { return (Get-Content $local -Raw -Encoding UTF8) }
    return (Invoke-WebRequest "$repoRaw/$name" -UseBasicParsing).Content
}

function Test-YmToken {
    param([string]$tok, [string]$pyExe)
    $result = [pscustomobject]@{ ok = $false; login = ""; err = "" }

    # Надёжный временный файл: через .NET, без $env:TEMP и без $PID_
    $tmpDir = [System.IO.Path]::GetTempPath()
    $tmpName = "ym_token_" + [System.Guid]::NewGuid().ToString("N").Substring(0, 8) + ".py"
    $checkFile = [System.IO.Path]::Combine($tmpDir, $tmpName)

    $checkCode = @'
import os, sys
from yandex_music import Client
try:
    c = Client(os.environ['YM_TOKEN']).init()
    me = c.me
    login = getattr(me, 'login', None) or getattr(me, 'uid', None) or 'ok'
    print(f"LOGIN:{login}")
    sys.exit(0)
except Exception as e:
    print(f"ERR:{type(e).__name__}:{e}")
    sys.exit(1)
'@

    try {
        Set-Content -LiteralPath $checkFile -Value $checkCode -Encoding UTF8 -ErrorAction Stop
    } catch {
        $result.err = "не удалось создать временный файл: $($_.Exception.Message)"
        return $result
    }

    $oldToken = $env:YM_TOKEN
    $env:YM_TOKEN = $tok
    try {
        $r = Run-Native -Exe $pyExe -Arguments @($checkFile)
    } finally {
        if ($null -eq $oldToken) { Remove-Item Env:\YM_TOKEN -ErrorAction SilentlyContinue }
        else { $env:YM_TOKEN = $oldToken }
        try { Remove-Item -LiteralPath $checkFile -Force -ErrorAction Stop } catch { }
    }

    if ($r.ExitCode -eq 0 -and $r.Output -match 'LOGIN:(\S+)') {
        $result.ok = $true
        $result.login = $Matches[1]
    } else {
        $result.ok = $false
        if ($r.Output -match 'ERR:([^\r\n]+)') { $result.err = $Matches[1] } else { $result.err = $r.Output }
    }
    return $result
}
if ($Uninstall) {
    Write-Host "Удаляю..." -ForegroundColor Cyan
    Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    Get-CimInstance Win32_Process -Filter "Name='python.exe' OR Name='pythonw.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*ym_watch.py*' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    $backup = Join-Path $installDir "config.json.bak"
    if (Test-Path $backup) {
        Get-Process -Name PhoneBoxAgent -ErrorAction SilentlyContinue | Stop-Process -Force
        Start-Sleep 2
        Copy-Item $backup $cfgPath -Force
        $agent = "$env:LOCALAPPDATA\PhoneBox\app\PhoneBoxAgent.exe"
        if (Test-Path $agent) { Start-Process $agent -WindowStyle Hidden }
        Write-Host "Config восстановлен из бэкапа." -ForegroundColor Green
    }
    Remove-Item $ymWatchDst, $ymCmdDst, $widgetDst -Force -ErrorAction SilentlyContinue
    Write-Host "Удалено." -ForegroundColor Green
    exit 0
}

Write-Host "=== PhoneBox + Yandex Music Installer ===" -ForegroundColor Cyan

# 1. Python
$py = Find-Python
if (-not $py) {
    Write-Host "Python 3 не найден. Установи с https://www.python.org/downloads/" -ForegroundColor Red
    exit 1
}
$pyw = Join-Path (Split-Path $py) "pythonw.exe"
Write-Host "Python: $py"

# 2. Пакеты
Write-Host "Проверяю пакеты..." -ForegroundColor Cyan
$chk = Run-Native -Exe $py -Arguments @("-c", "import yandex_music, winrt.windows.media.control, winrt.windows.storage.streams, pycaw, comtypes") -Silent
if ($chk.ExitCode -ne 0) {
    Write-Host "Ставлю пакеты (1-2 мин)..." -ForegroundColor Cyan
    $pipr = Run-Native -Exe $py -Arguments @("-m", "pip", "install", "--quiet", "--upgrade",
        "yandex-music", "winrt-Windows.Media.Control", "winrt-Windows.Foundation",
        "winrt-Windows.Foundation.Collections", "winrt-Windows.Storage.Streams", "pycaw", "comtypes")
    if ($pipr.ExitCode -ne 0) {
        Write-Host "Ошибка pip install." -ForegroundColor Red
        Write-Host $pipr.Output -ForegroundColor DarkRed
        exit 1
    }
}
Write-Host "Пакеты OK."

# 3. Порт и проверка агента
$agentPort = Find-AgentPort
Write-Host "Порт агента: $agentPort"
try {
    Invoke-RestMethod "http://127.0.0.1:$agentPort/api/config" -TimeoutSec 3 | Out-Null
} catch {
    Write-Host "PhoneBoxAgent не отвечает на порту $agentPort. Запусти PhoneBox." -ForegroundColor Red
    exit 1
}

# 4. Исходники
$ymWatchSrc = Get-Local "ym_watch.py"
$ymCmdSrc   = Get-Local "ym_cmd.py"
$widgetSrc  = Get-Local "widget.html"

# 5. Токен
$oauthUrl = "https://oauth.yandex.ru/authorize?response_type=token&client_id=23cabbbdc6cd418abb4b39c32c41195d"
$token = $Token
$tokenVerified = $false

if ($token) {
    Write-Host "Проверяю переданный токен..." -ForegroundColor Cyan
    $check = Test-YmToken -tok $token -pyExe $py
    if ($check.ok) {
        Write-Host "✓ Токен рабочий: $($check.login)" -ForegroundColor Green
        $tokenVerified = $true
    } else {
        Write-Host "✗ Токен НЕ рабочий: $($check.err)" -ForegroundColor Red
        exit 1
    }
}

if (-not $tokenVerified) {
    Write-Host ""
    Write-Host "=== Токен Яндекс.Музыки ===" -ForegroundColor Yellow

    $existing = $null
    if (Test-Path $ymWatchDst) {
        $m = Select-String -Path $ymWatchDst -Pattern 'TOKEN\s*=\s*"([^"]+)"' | Select-Object -First 1
        if ($m -and $m.Matches[0].Groups[1].Value.Length -gt 20) {
            $existing = $m.Matches[0].Groups[1].Value
        }
    }
    if ($existing) {
        $short = $existing.Substring(0, 8) + "..." + $existing.Substring($existing.Length - 4)
        Write-Host "На этом ПК уже сохранён токен: $short" -ForegroundColor DarkCyan
        Write-Host "Проверяю его..." -ForegroundColor Cyan
        $checkExisting = Test-YmToken -tok $existing -pyExe $py
        if ($checkExisting.ok) {
            Write-Host "✓ Он рабочий: $($checkExisting.login)" -ForegroundColor Green
            $useExisting = (Read-Host "Использовать его? (y — да, n — введу новый)").Trim()
            if ($useExisting -in @('y','Y','да','д','')) {
                $token = $existing
                $tokenVerified = $true
            }
        } else {
            Write-Host "✗ Сохранённый токен НЕ рабочий: $($checkExisting.err)" -ForegroundColor Red
            Write-Host "Нужно ввести новый." -ForegroundColor Yellow
        }
    }

    while (-not $tokenVerified) {
        $hasToken = (Read-Host "У вас есть токен Яндекс.Музыки? Введите y (есть) или n (получить)").Trim()
        while ($hasToken -notin @('y','Y','n','N','да','нет','д','н')) {
            $hasToken = (Read-Host "Нужно ввести y или n").Trim()
        }

        if ($hasToken -in @('n','N','нет','н')) {
            Write-Host ""
            $copied = $false
            try {
                Set-Clipboard -Value $oauthUrl -ErrorAction Stop
                $copied = $true
            } catch {}
            if ($copied) {
                Write-Host "✓ Ссылка СКОПИРОВАНА в буфер обмена" -ForegroundColor Green
            } else {
                Write-Host "⚠ Не удалось скопировать. Скопируй вручную:" -ForegroundColor Yellow
            }
            Write-Host ""
            Write-Host "Открой в браузере (Ctrl+V в адресной строке):" -ForegroundColor Cyan
            Write-Host "  $oauthUrl" -ForegroundColor White
            Write-Host ""
            Write-Host "Что делать:" -ForegroundColor Yellow
            Write-Host "  1. Войди в свой аккаунт Яндекс (если ещё не вошёл)"
            Write-Host "  2. Нажми «Разрешить» на странице подтверждения"
            Write-Host "  3. Браузер перекинет на страницу, адрес которой начинается так:"
            Write-Host "       https://music.yandex.ru/#access_token=y0__...&token_type=bearer"
            Write-Host "  4. Скопируй из адресной строки фрагмент ПОСЛЕ access_token= и ДО &"
            Write-Host "     (начинается с y0__, обычно ~50-60 символов, без пробелов)"
            Write-Host "  5. Вернись сюда, вставь в поле ниже и нажми Enter"
            Write-Host ""
        }

        while (-not $tokenVerified) {
            $raw = Read-Host "Вставь токен (Ctrl+V / правый клик → Вставить, потом Enter)"
            $tok = $raw.Trim()
            if (-not $tok) {
                Write-Host "Пусто. Попробуй ещё раз." -ForegroundColor Yellow
                continue
            }
            if ($tok -match '\s') {
                Write-Host "⚠ В токене были пробелы — убрал." -ForegroundColor Yellow
                $tok = $tok -replace '\s', ''
            }
            if ($tok -match '["'']') {
                Write-Host "⚠ В токене были кавычки — убрал." -ForegroundColor Yellow
                $tok = $tok -replace '["'']', ''
            }
            if (-not $tok.StartsWith("y0__")) {
                Write-Host "⚠ Токен обычно начинается с y0__ — возможно, скопирован не тот фрагмент." -ForegroundColor Yellow
            }

            Write-Host "Проверяю токен..." -ForegroundColor Cyan
            $check = Test-YmToken -tok $tok -pyExe $py
            if ($check.ok) {
                Write-Host "✓ Токен рабочий: $($check.login)" -ForegroundColor Green
                $token = $tok
                $tokenVerified = $true
            } else {
                Write-Host "✗ Токен НЕ рабочий." -ForegroundColor Red
                Write-Host "  Причина: $($check.err)" -ForegroundColor DarkRed
                Write-Host ""
                $retry = (Read-Host "Попробовать другой токен? (y — ввести заново, n — выйти)").Trim()
                if ($retry -notin @('y','Y','да','д')) {
                    Write-Host "Установка прервана. Ничего не изменено." -ForegroundColor Red
                    exit 1
                }
                Write-Host ""
                break
            }
        }
    }
}

Write-Host "Токен принят." -ForegroundColor Green

# Подставляем токен ТОЛЬКО в ym_watch.py (в ym_cmd.py токена нет)
$ymWatchSrc = $ymWatchSrc -replace 'TOKEN\s*=\s*"[^"]*"', "TOKEN = `"$token`""

# 6. Копирование файлов
Set-Content -Path $ymWatchDst -Value $ymWatchSrc -Encoding UTF8
Set-Content -Path $ymCmdDst   -Value $ymCmdSrc   -Encoding UTF8
Set-Content -Path $widgetDst  -Value $widgetSrc  -Encoding UTF8
Write-Host "Файлы: $ymWatchDst, $ymCmdDst, $widgetDst"

# 7. Бэкап + патч конфига
New-Item -ItemType Directory -Path $installDir -Force | Out-Null
$backup = Join-Path $installDir "config.json.bak"
if (-not (Test-Path $backup)) {
    Copy-Item $cfgPath $backup -Force
    Write-Host "Бэкап: $backup"
}

Get-Process -Name PhoneBoxAgent -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep 2

$patchPy = @'
import json, sys
from pathlib import Path
cfg_path = Path(sys.argv[1])
pythonw = sys.argv[2]
ym_cmd_path = sys.argv[3]
widget_html_path = Path(sys.argv[4])
no_rule = sys.argv[5] == "1"

with open(cfg_path, "r", encoding="utf-8") as f:
    cfg = json.load(f)

controls = cfg.setdefault("controls", {})
actions = controls.setdefault("actions", [])
existing = {a.get("id") for a in actions}
new_actions = [
    {"id": "ym-toggle", "label": "пауза/плей", "kind": "task", "target": pythonw, "argument": f"{ym_cmd_path} toggle", "value": 0, "enabled": True},
    {"id": "ym-next", "label": "дальше", "kind": "task", "target": pythonw, "argument": f"{ym_cmd_path} next", "value": 0, "enabled": True},
    {"id": "ym-prev", "label": "назад", "kind": "task", "target": pythonw, "argument": f"{ym_cmd_path} prev", "value": 0, "enabled": True},
    {"id": "ym-like", "label": "лайк", "kind": "task", "target": pythonw, "argument": f"{ym_cmd_path} like", "value": 0, "enabled": True},
    {"id": "ym-dislike", "label": "дизлайк", "kind": "task", "target": pythonw, "argument": f"{ym_cmd_path} dislike", "value": 0, "enabled": True},
    {"id": "ym-seek", "label": "перемотка", "kind": "task", "target": pythonw, "argument": f"{ym_cmd_path} seek {{value}}", "value": 0, "enabled": True},
    {"id": "ym-volume", "label": "звук", "kind": "task", "target": pythonw, "argument": f"{ym_cmd_path} volume {{value}}", "value": 0, "enabled": True},
]
added_a = 0
for a in new_actions:
    if a["id"] not in existing:
        actions.append(a); added_a += 1
    else:
        for e in actions:
            if e.get("id") == a["id"]:
                e["target"] = pythonw
                e["argument"] = a["argument"]

shortcuts = cfg.setdefault("shortcuts", [])
existing_s = {s.get("id") for s in shortcuts}
new_s = [
    {"id": "ym-toggle", "label": "пауза/плей", "icon": "🎮", "color": "#0ea5e9", "iconSize": None, "iconStyle": None, "toggle": False, "hold": False, "subPage": None, "subPageHold": False, "cycle": False, "iconRev": 0, "iconUpload": False},
    {"id": "ym-next", "label": "дальше", "icon": "⭐", "color": "#0ea5e9", "iconSize": None, "iconStyle": None, "toggle": False, "hold": False, "subPage": None, "subPageHold": False, "cycle": False, "iconRev": 0, "iconUpload": False},
    {"id": "ym-prev", "label": "назад", "icon": "🔙", "color": "#0ea5e9", "iconSize": None, "iconStyle": None, "toggle": False, "hold": False, "subPage": None, "subPageHold": False, "cycle": False, "iconRev": 0, "iconUpload": False},
    {"id": "ym-like", "label": "лайк", "icon": "👍", "color": "#0ea5e9", "iconSize": None, "iconStyle": None, "toggle": False, "hold": False, "subPage": None, "subPageHold": False, "cycle": False, "iconRev": 0, "iconUpload": False},
    {"id": "ym-dislike", "label": "дизлайк", "icon": "👎", "color": "#0ea5e9", "iconSize": None, "iconStyle": None, "toggle": False, "hold": False, "subPage": None, "subPageHold": False, "cycle": False, "iconRev": 0, "iconUpload": False},
    {"id": "ym-seek", "label": "перемотка", "icon": "⏩", "color": "#0ea5e9", "iconSize": None, "iconStyle": None, "toggle": False, "hold": False, "subPage": None, "subPageHold": False, "cycle": False, "iconRev": 0, "iconUpload": False},
    {"id": "ym-volume", "label": "звук", "icon": "🔊", "color": "#0ea5e9", "iconSize": None, "iconStyle": None, "toggle": False, "hold": False, "subPage": None, "subPageHold": False, "cycle": False, "iconRev": 0, "iconUpload": False},
]
added_s = 0
for s in new_s:
    if s["id"] not in existing_s:
        shortcuts.append(s); added_s += 1

pages = cfg.setdefault("pages", [])
def find_html():
    for p in pages:
        for w in p.get("widgets", []):
            h = (w.get("options") or {}).get("html", "")
            if h and "btnPause" in h and "yandex-music" in h:
                return w
    return None
existing_w = find_html()
if existing_w:
    status = "exists"
elif widget_html_path.exists():
    html_code = widget_html_path.read_text(encoding="utf-8")
    home = None
    for p in pages:
        if p.get("id") == "home":
            home = p; break
    if home is None:
        home = {"id": "home", "name": "", "widgets": []}
        pages.insert(0, home)
    home.setdefault("widgets", []).append({
        "id": "ym-html", "type": "html",
        "x": 0, "y": 0, "w": 6, "h": 4,
        "appearance": None, "upright": None, "landscapeHidden": None,
        "minW": 1, "minH": 1,
        "options": {"html": html_code, "url": "", "transparent": False, "swipe": False, "spectrum": False},
    })
    status = "added"
else:
    status = "skipped_no_html"

if not no_rule:
    rules = cfg.setdefault("rules", [])
    if not any(r.get("id") == "ym-music-playing" for r in rules):
        rules.append({
            "id": "ym-music-playing",
            "name": "Music playing -> Music tab",
            "enabled": True,
            "when": "push",
            "then": "goto"
        })
    print("Rule: added (or exists)")

with open(cfg_path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
print(f"PATCH OK: +{added_a} actions, +{added_s} shortcuts, widget={status}")
'@
$patchFile = Join-Path $installDir "patch.py"
Set-Content -Path $patchFile -Value $patchPy -Encoding UTF8
$noRuleArg = if ($NoRule) { "1" } else { "0" }
$patchRes = Run-Native -Exe $py -Arguments @($patchFile, $cfgPath, $pyw, $ymCmdDst, $widgetDst, $noRuleArg)
Write-Host $patchRes.Output
if ($patchRes.ExitCode -ne 0) {
    Write-Host "Ошибка патча, откатываю..." -ForegroundColor Red
    Copy-Item $backup $cfgPath -Force
    exit 1
}

# 8. Запуск агента
$agent = "$env:LOCALAPPDATA\PhoneBox\app\PhoneBoxAgent.exe"
if (Test-Path $agent) { Start-Process $agent -WindowStyle Hidden; Start-Sleep 3 }

# 9. Scheduled task
$vbs = Join-Path $installDir "start_watch.vbs"
$vbsContent = "CreateObject(""WScript.Shell"").Run """"""$pyw"" """"$ymWatchDst"""""", 0, False"
Set-Content -Path $vbs -Value $vbsContent -Encoding ASCII

$action = New-ScheduledTaskAction -Execute "wscript.exe" -Argument "`"$vbs`""
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit 0
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
Write-Host "Задача: $taskName"

# 10. Запуск сейчас
Get-CimInstance Win32_Process -Filter "Name='python.exe' OR Name='pythonw.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -like '*ym_watch.py*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Start-Sleep 1
Start-Process -FilePath $pyw -ArgumentList "`"$ymWatchDst`"" -WindowStyle Hidden

Write-Host ""
Write-Host "================================================" -ForegroundColor Green
Write-Host " ГОТОВО" -ForegroundColor Green
Write-Host "================================================" -ForegroundColor Green
Write-Host "Открой PhoneBox на телефоне — виджет на домашней странице."
Write-Host "Бэкап конфига: $backup"
Write-Host "Удалить всё: powershell -ExecutionPolicy Bypass -File .\install.ps1 -Uninstall"