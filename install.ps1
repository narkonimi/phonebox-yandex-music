<#
.SYNOPSIS
  Виджет Яндекс Музыки для PhoneBox: ставит пакеты, виджет и 7 ярлыков.

.DESCRIPTION
  Запуск из обычного PowerShell (не от админа):

    irm https://raw.githubusercontent.com/narkonimi/phonebox-yandex-music/main/install.ps1 | iex

  Удаление:

    & ([scriptblock]::Create((irm https://raw.githubusercontent.com/narkonimi/phonebox-yandex-music/main/install.ps1))) -Uninstall

.PARAMETER Uninstall
  Удалить всё: виджет, ярлыки, задачу в Task Scheduler, файлы, восстановить config.json из бэкапа.

.PARAMETER NoRule
  Не добавлять правило «музыка играет → перейти на Music».

.PARAMETER Port
  Порт PhoneBox-агента (если не 8765).

.PARAMETER Token
  Токен Яндекс.Музыки (если передан, вопросы пропускаются).
#>
param(
    [switch]$Uninstall,
    [switch]$NoRule,
    [int]$Port,
    [string]$Token
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$repoRaw = "https://raw.githubusercontent.com/narkonimi/phonebox-yandex-music/main"
$installDir = Join-Path $env:LOCALAPPDATA "PhoneBoxYandexMusic"
$ymWatchDst = Join-Path $env:USERPROFILE "ym_watch.py"
$ymCmdDst   = Join-Path $env:USERPROFILE "ym_cmd.py"
$widgetDst  = Join-Path $env:USERPROFILE "widget.html"
$cfgPath    = Join-Path $env:APPDATA "PhoneBox\config.json"
$taskName   = "PhoneBox Yandex Music"

function Write-Step([string]$Text) { Write-Host ""; Write-Host "==> $Text" -ForegroundColor Cyan }
function Write-Info([string]$Text) { Write-Host "    $Text" }
function Write-Ok([string]$Text) { Write-Host "    OK  $Text" -ForegroundColor Green }
function Write-Caution([string]$Text) { Write-Host "    !   $Text" -ForegroundColor Yellow }

function Invoke-Native {
    param(
        [Parameter(Mandatory=$true)][string]$File,
        [Parameter(Mandatory=$true)][string[]]$Arguments,
        [switch]$Silent
    )
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $out = @()
    $code = 1
    try {
        if ($Silent) {
            $out = & $File @Arguments 2>$null | ForEach-Object { "$_" }
        } else {
            $out = & $File @Arguments 2>&1 | ForEach-Object { "$_" }
        }
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $old
    }
    return [pscustomobject]@{ Code = $code; Output = ($out -join "`n") }
}

function Find-Python {
    $cands = @()
    foreach ($pat in @(
        (Join-Path $env:LOCALAPPDATA "Programs\Python\Python*\python.exe"),
        (Join-Path $env:LOCALAPPDATA "Python\pythoncore-*\python.exe"),
        (Join-Path $env:LOCALAPPDATA "Python\bin\python.exe"),
        (Join-Path $env:ProgramFiles "Python*\python.exe"),
        (Join-Path ${env:ProgramFiles(x86)} "Python*\python.exe"),
        "C:\Python*\python.exe"
    )) {
        Get-ChildItem $pat -ErrorAction SilentlyContinue | ForEach-Object {
            if ($_.FullName -notlike "*WindowsApps*") { $cands += $_.FullName }
        }
    }
    foreach ($c in $cands) { return $c }
    $py = (Get-Command py -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if ($py) {
        $r = Invoke-Native -File $py -Arguments @("-c", "import sys; print(sys.executable)") -Silent
        if ($r.Code -eq 0 -and $r.Output) {
            $lines = $r.Output -split "`n"
            $c = $lines[-1].Trim()
            if ($c -and (Test-Path $c) -and $c -notlike "*WindowsApps*") { return $c }
        }
    }
    $whereOut = & where.exe python 2>$null
    foreach ($line in $whereOut) {
        $line = "$line".Trim()
        if ($line -and (Test-Path $line) -and $line -notlike "*WindowsApps*") { return $line }
    }
    return $null
}

function Find-AgentPort {
    if ($Port) { return $Port }
    $proc = Get-CimInstance Win32_Process -Filter "Name='PhoneBoxAgent.exe'" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($proc -and $proc.CommandLine -match '--port\s+(\d+)') { return [int]$Matches[1] }
    return 8765
}

function Get-Remote { param([string]$Name)
    return (Invoke-WebRequest -UseBasicParsing -Uri "$repoRaw/$Name" -Headers @{ "User-Agent" = "phonebox-ym-setup" }).Content
}

function Test-YmToken {
    param([string]$tok, [string]$pyExe)
    $result = [pscustomobject]@{ ok = $false; login = ""; err = "" }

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
        $r = Invoke-Native -File $pyExe -Arguments @($checkFile)
    } finally {
        if ($null -eq $oldToken) { Remove-Item Env:\YM_TOKEN -ErrorAction SilentlyContinue }
        else { $env:YM_TOKEN = $oldToken }
        try { Remove-Item -LiteralPath $checkFile -Force -ErrorAction Stop } catch { }
    }

    if ($r.Code -eq 0 -and $r.Output -match "LOGIN:(\S+)") {
        $result.ok = $true
        $result.login = $Matches[1]
    } else {
        $result.ok = $false
        if ($r.Output -match "ERR:([^\r\n]+)") { $result.err = $Matches[1] } else { $result.err = $r.Output }
    }
    return $result
}

function Uninstall-Ym {
    Write-Step "Удаляю"
    Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    Get-CimInstance Win32_Process -Filter "Name='python.exe' OR Name='pythonw.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like "*ym_watch.py*" } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    # старый VBS (от прежних версий установщика) — больше не нужен
    $oldVbs = Join-Path $installDir "start_watch.vbs"
    if (Test-Path $oldVbs) { Remove-Item $oldVbs -Force -ErrorAction SilentlyContinue }

    $backup = Join-Path $installDir "config.json.bak"
    if (Test-Path $backup) {
        Get-Process -Name PhoneBoxAgent -ErrorAction SilentlyContinue | Stop-Process -Force
        Start-Sleep 2
        Copy-Item $backup $cfgPath -Force
        $agent = Join-Path $env:LOCALAPPDATA "PhoneBox\app\PhoneBoxAgent.exe"
        if (Test-Path $agent) { Start-Process -FilePath $agent -WindowStyle Hidden }
        Write-Ok "Config восстановлен из бэкапа"
    }
    Remove-Item $ymWatchDst, $ymCmdDst, $widgetDst -Force -ErrorAction SilentlyContinue
    Write-Ok "Удалено"
}

function Install-Ym {
    Write-Host ""
    Write-Host "PhoneBox + Yandex Music setup" -ForegroundColor Cyan

    # 1. Python
    Write-Step "Проверяю Python"
    $py = Find-Python
    if (-not $py) { throw "Python 3 не найден. Установи с https://www.python.org/downloads/ (галочка 'Add python.exe to PATH')" }
    $pyw = Join-Path (Split-Path $py) "pythonw.exe"
    if (-not (Test-Path $pyw)) { $pyw = $py }
    Write-Ok $py

    # 2. Пакеты
    Write-Step "Проверяю пакеты"
    $chk = Invoke-Native -File $py -Arguments @("-c", "import yandex_music, winrt.windows.media.control, winrt.windows.storage.streams, pycaw, comtypes") -Silent
    if ($chk.Code -ne 0) {
        Write-Info "Ставлю пакеты (1-2 мин)..."
        $pipr = Invoke-Native -File $py -Arguments @(
            "-m", "pip", "install", "--quiet", "--upgrade",
            "yandex-music", "winrt-Windows.Media.Control", "winrt-Windows.Foundation",
            "winrt-Windows.Foundation.Collections", "winrt-Windows.Storage.Streams",
            "pycaw", "comtypes"
        )
        if ($pipr.Code -ne 0) {
            Write-Host $pipr.Output -ForegroundColor DarkRed
            throw "pip install завершился с ошибкой"
        }
    }
    Write-Ok "Пакеты готовы"

    # 3. Порт и PhoneBox
    Write-Step "Проверяю PhoneBox"
    $agentPort = Find-AgentPort
    try {
        Invoke-RestMethod -Uri "http://127.0.0.1:$agentPort/api/config" -TimeoutSec 3 | Out-Null
    } catch {
        throw "PhoneBoxAgent не отвечает на порту $agentPort. Запусти PhoneBox и повтори."
    }
    if (-not (Test-Path $cfgPath)) { throw "Не найден $cfgPath" }
    Write-Ok "Порт $agentPort, конфиг на месте"

    # 4. Исходники
    Write-Step "Скачиваю файлы с GitHub"
    $ymWatchSrc = Get-Remote "ym_watch.py"
    $ymCmdSrc   = Get-Remote "ym_cmd.py"
    $widgetSrc  = Get-Remote "widget.html"
    Write-Ok "ym_watch.py, ym_cmd.py, widget.html"

    # 5. Токен
    Write-Step "Токен Яндекс.Музыки"
    $oauthUrl = "https://oauth.yandex.ru/authorize?response_type=token&client_id=23cabbbdc6cd418abb4b39c32c41195d"
    $token = $Token
    $tokenVerified = $false

    if ($token) {
        Write-Info "Проверяю переданный токен..."
        $check = Test-YmToken -tok $token -pyExe $py
        if ($check.ok) { Write-Ok "Токен рабочий: $($check.login)"; $tokenVerified = $true }
        else { throw "Токен не рабочий: $($check.err)" }
    }

    if (-not $tokenVerified) {
        $existing = $null
        if (Test-Path $ymWatchDst) {
            $m = Select-String -Path $ymWatchDst -Pattern 'TOKEN\s*=\s*"([^"]+)"' | Select-Object -First 1
            if ($m -and $m.Matches[0].Groups[1].Value.Length -gt 20) { $existing = $m.Matches[0].Groups[1].Value }
        }
        if ($existing) {
            $short = $existing.Substring(0, 8) + "..." + $existing.Substring($existing.Length - 4)
            Write-Info "На этом ПК уже сохранён токен: $short"
            $checkExisting = Test-YmToken -tok $existing -pyExe $py
            if ($checkExisting.ok) {
                Write-Ok "Он рабочий: $($checkExisting.login)"
                $ans = (Read-Host "    Использовать его? [Y/n]").Trim().ToLower()
                if ($ans -eq "" -or $ans -eq "y" -or $ans -eq "yes" -or $ans -eq "д" -or $ans -eq "да") {
                    $token = $existing; $tokenVerified = $true
                }
            } else {
                Write-Caution "Сохранённый токен НЕ рабочий: $($checkExisting.err)"
                Write-Info "Нужно ввести новый."
            }
        }
    }

    while (-not $tokenVerified) {
        $has = (Read-Host "    У вас есть токен? y — есть, n — получить").Trim().ToLower()
        while ($has -notin @('y','n','д','н','yes','no','да','нет')) {
            $has = (Read-Host "    Введите y или n").Trim().ToLower()
        }
        if ($has -in @('n','no','нет','н')) {
            $copied = $false
            try { Set-Clipboard -Value $oauthUrl -ErrorAction Stop; $copied = $true } catch {}
            if ($copied) { Write-Ok "Ссылка скопирована в буфер обмена" }
            else { Write-Caution "Скопируй вручную: $oauthUrl" }
            Write-Info "Открой в браузере (Ctrl+V в адресной строке):"
            Write-Host "    $oauthUrl" -ForegroundColor White
            Write-Info "1. Войди в Яндекс. 2. Нажми «Разрешить»."
            Write-Info "3. В адресной строке будет https://music.yandex.ru/#access_token=y0__...&token_type=bearer"
            Write-Info "4. Скопируй фрагмент ПОСЛЕ access_token= и ДО & (начинается с y0__)"
            Write-Info "5. Вернись сюда, вставь и нажми Enter"
        }
        while (-not $tokenVerified) {
            $raw = Read-Host "    Вставь токен (Ctrl+V → Enter)"
            $tok = $raw.Trim()
            if (-not $tok) { Write-Caution "Пусто"; continue }
            if ($tok -match '\s') { Write-Caution "Убрал пробелы"; $tok = $tok -replace '\s', '' }
            if ($tok -match '["'']') { Write-Caution "Убрал кавычки"; $tok = $tok -replace '["'']', '' }
            if (-not $tok.StartsWith("y0__")) { Write-Caution "Токен обычно начинается с y0__ — возможно, не тот фрагмент" }
            $check = Test-YmToken -tok $tok -pyExe $py
            if ($check.ok) {
                Write-Ok "Токен рабочий: $($check.login)"
                $token = $tok; $tokenVerified = $true
            } else {
                Write-Caution "Токен НЕ рабочий: $($check.err)"
                $retry = (Read-Host "    Попробовать другой? y — заново, n — выйти").Trim().ToLower()
                if ($retry -notin @('y','yes','да','д')) { throw "Установка прервана. Ничего не изменено." }
                break
            }
        }
    }
    Write-Ok "Токен принят"

    # Подставляем токен ТОЛЬКО в ym_watch.py
    $ymWatchSrc = $ymWatchSrc -replace 'TOKEN\s*=\s*"[^"]*"', "TOKEN = `"$token`""

    # 6. Копируем файлы
    Write-Step "Раскладываю файлы"
    Set-Content -Path $ymWatchDst -Value $ymWatchSrc -Encoding UTF8
    Set-Content -Path $ymCmdDst   -Value $ymCmdSrc   -Encoding UTF8
    Set-Content -Path $widgetDst  -Value $widgetSrc  -Encoding UTF8
    Write-Ok "$ymWatchDst"
    Write-Ok "$ymCmdDst"
    Write-Ok "$widgetDst"

    # 7. Бэкап + патч
    Write-Step "Патчу config.json"
    New-Item -ItemType Directory -Path $installDir -Force | Out-Null
    $backup = Join-Path $installDir "config.json.bak"
    if (-not (Test-Path $backup)) {
        Copy-Item $cfgPath $backup -Force
        Write-Info "Бэкап: $backup"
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
    {"id": "ym-toggle", "label": "\u043f\u0430\u0443\u0437\u0430/\u043f\u043b\u0435\u0439", "kind": "task", "target": pythonw, "argument": f"{ym_cmd_path} toggle", "value": 0, "enabled": True},
    {"id": "ym-next", "label": "\u0434\u0430\u043b\u044c\u0448\u0435", "kind": "task", "target": pythonw, "argument": f"{ym_cmd_path} next", "value": 0, "enabled": True},
    {"id": "ym-prev", "label": "\u043d\u0430\u0437\u0430\u0434", "kind": "task", "target": pythonw, "argument": f"{ym_cmd_path} prev", "value": 0, "enabled": True},
    {"id": "ym-like", "label": "\u043b\u0430\u0439\u043a", "kind": "task", "target": pythonw, "argument": f"{ym_cmd_path} like", "value": 0, "enabled": True},
    {"id": "ym-dislike", "label": "\u0434\u0438\u0437\u043b\u0430\u0439\u043a", "kind": "task", "target": pythonw, "argument": f"{ym_cmd_path} dislike", "value": 0, "enabled": True},
    {"id": "ym-seek", "label": "\u043f\u0435\u0440\u0435\u043c\u043e\u0442\u043a\u0430", "kind": "task", "target": pythonw, "argument": f"{ym_cmd_path} seek {{value}}", "value": 0, "enabled": True},
    {"id": "ym-volume", "label": "\u0437\u0432\u0443\u043a", "kind": "task", "target": pythonw, "argument": f"{ym_cmd_path} volume {{value}}", "value": 0, "enabled": True},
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
    {"id": "ym-toggle", "label": "\u043f\u0430\u0443\u0437\u0430/\u043f\u043b\u0435\u0439", "icon": "\U0001f3ae", "color": "#0ea5e9", "iconSize": None, "iconStyle": None, "toggle": False, "hold": False, "subPage": None, "subPageHold": False, "cycle": False, "iconRev": 0, "iconUpload": False},
    {"id": "ym-next", "label": "\u0434\u0430\u043b\u044c\u0448\u0435", "icon": "\u2b50", "color": "#0ea5e9", "iconSize": None, "iconStyle": None, "toggle": False, "hold": False, "subPage": None, "subPageHold": False, "cycle": False, "iconRev": 0, "iconUpload": False},
    {"id": "ym-prev", "label": "\u043d\u0430\u0437\u0430\u0434", "icon": "\U0001f519", "color": "#0ea5e9", "iconSize": None, "iconStyle": None, "toggle": False, "hold": False, "subPage": None, "subPageHold": False, "cycle": False, "iconRev": 0, "iconUpload": False},
    {"id": "ym-like", "label": "\u043b\u0430\u0439\u043a", "icon": "\U0001f44d", "color": "#0ea5e9", "iconSize": None, "iconStyle": None, "toggle": False, "hold": False, "subPage": None, "subPageHold": False, "cycle": False, "iconRev": 0, "iconUpload": False},
    {"id": "ym-dislike", "label": "\u0434\u0438\u0437\u043b\u0430\u0439\u043a", "icon": "\U0001f44e", "color": "#0ea5e9", "iconSize": None, "iconStyle": None, "toggle": False, "hold": False, "subPage": None, "subPageHold": False, "cycle": False, "iconRev": 0, "iconUpload": False},
    {"id": "ym-seek", "label": "\u043f\u0435\u0440\u0435\u043c\u043e\u0442\u043a\u0430", "icon": "\u23e9", "color": "#0ea5e9", "iconSize": None, "iconStyle": None, "toggle": False, "hold": False, "subPage": None, "subPageHold": False, "cycle": False, "iconRev": 0, "iconUpload": False},
    {"id": "ym-volume", "label": "\u0437\u0432\u0443\u043a", "icon": "\U0001f50a", "color": "#0ea5e9", "iconSize": None, "iconStyle": None, "toggle": False, "hold": False, "subPage": None, "subPageHold": False, "cycle": False, "iconRev": 0, "iconUpload": False},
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
    $patchRes = Invoke-Native -File $py -Arguments @($patchFile, $cfgPath, $pyw, $ymCmdDst, $widgetDst, $noRuleArg)
    Write-Host $patchRes.Output
    if ($patchRes.Code -ne 0) {
        Copy-Item $backup $cfgPath -Force
        throw "Ошибка патча, откатил config.json из бэкапа"
    }
    Write-Ok "Конфиг обновлён"

    # 8. Запуск агента
    $agent = Join-Path $env:LOCALAPPDATA "PhoneBox\app\PhoneBoxAgent.exe"
    if (Test-Path $agent) {
        Start-Process -FilePath $agent -WindowStyle Hidden
        Start-Sleep 3
        Write-Ok "PhoneBoxAgent запущен"
    } else {
        Write-Caution "$agent не найден — запусти PhoneBox вручную"
    }

    # 9. Scheduled Task — напрямую pythonw.exe, без VBS-обёртки.
    # Автовосстановление при падении, без лимита времени, не запускать второй экземпляр.
    Write-Step "Настраиваю автозапуск (Task Scheduler)"
    # удалить старый VBS от прежних версий установщика
    $oldVbs = Join-Path $installDir "start_watch.vbs"
    if (Test-Path $oldVbs) { Remove-Item $oldVbs -Force -ErrorAction SilentlyContinue }

    $action = New-ScheduledTaskAction -Execute $pyw -Argument "`"$ymWatchDst`""
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable `
        -RestartCount 999 `
        -RestartInterval (New-TimeSpan -Minutes 1) `
        -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Write-Ok "Задача: $taskName (перезапуск при падении через 1 мин, без лимита времени)"

    # 10. Запуск ym_watch.py
    Get-CimInstance Win32_Process -Filter "Name='python.exe' OR Name='pythonw.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like "*ym_watch.py*" } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep 1
    Start-Process -FilePath $pyw -ArgumentList "`"$ymWatchDst`"" -WindowStyle Hidden
    Write-Ok "ym_watch.py запущен"

    Write-Host ""
    Write-Host "================================================" -ForegroundColor Green
    Write-Host " ГОТОВО" -ForegroundColor Green
    Write-Host "================================================" -ForegroundColor Green
    Write-Info "Открой PhoneBox на телефоне — виджет на home-странице."
    Write-Info "Бэкап конфига: $backup"
    Write-Info "Удалить: & ([scriptblock]::Create((irm $repoRaw/install.ps1))) -Uninstall"
}

try {
    if ($Uninstall) {
        Uninstall-Ym
    } else {
        Install-Ym
    }
    $global:LASTEXITCODE = 0
} catch {
    Write-Host ""
    Write-Host "Установка остановлена: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "Подробности: https://github.com/narkonimi/phonebox-yandex-music" -ForegroundColor Red
    $global:LASTEXITCODE = 1
    throw
}
