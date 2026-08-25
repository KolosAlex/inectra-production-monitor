param(
    [ValidateSet('Install', 'Uninstall', 'Status')]
    [string]$Action = 'Install',
    [string]$BotToken = '',
    [string]$ChatId = '',
    [string]$InputRoot = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$SourceRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$SourceScript = Join-Path $SourceRoot 'TelegramBot.ps1'
$TargetRoot = Join-Path $env:LOCALAPPDATA 'InectraTelegramBot'
$TargetScript = Join-Path $TargetRoot 'TelegramBot.ps1'
$ConfigPath = Join-Path $TargetRoot 'telegram-config.json'
$PidPath = Join-Path $TargetRoot 'telegram-bot.pid'
$LogPath = Join-Path $TargetRoot 'telegram-bot.log'
$StartupPath = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup\InectraTelegramBot.cmd'

function Get-DefaultInputRoot {
    $share = ([string][char]0x0443) + ([string][char]0x043F)
    return '\\192.168.31.185\' + $share + '\_INECTRA_MONITOR'
}

function Stop-FromPidFile {
    if (-not (Test-Path -LiteralPath $PidPath)) { return }
    try {
        $targetPid = [int](Get-Content -LiteralPath $PidPath -Raw -Encoding ASCII)
        Stop-Process -Id $targetPid -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 700
    }
    catch {}
}

function Convert-SecureToText {
    param([Security.SecureString]$Secure)
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
}

function Normalize-BotToken {
    param([string]$Value)
    if (-not $Value) { return '' }
    $matches = [regex]::Matches($Value, '(?<![A-Za-z0-9_-])(\d{6,}:[A-Za-z0-9_-]{20,})(?![A-Za-z0-9_-])')
    if ($matches.Count -gt 0) { return $matches[0].Groups[1].Value }
    $trimmed = $Value.Trim().Trim('"').Trim("'")
    if ($trimmed.StartsWith('bot', [StringComparison]::OrdinalIgnoreCase)) {
        $trimmed = $trimmed.Substring(3).Trim()
    }
    return $trimmed
}

function Invoke-Api {
    param([string]$Token, [string]$Method, [hashtable]$Body, [int]$TimeoutSeconds = 30)
    $uri = 'https://api.telegram.org/bot{0}/{1}' -f $Token, $Method
    $json = $Body | ConvertTo-Json -Depth 10 -Compress
    $response = Invoke-RestMethod -Method Post -Uri $uri -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($json)) -TimeoutSec $TimeoutSeconds
    if (-not $response.ok) { throw ('Telegram API error in ' + $Method) }
    return $response.result
}

function Get-ObjectValue {
    param([object]$Object, [string]$Name, [object]$Default = $null)
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return $Default }
    return $property.Value
}

if ($Action -eq 'Uninstall') {
    Stop-FromPidFile
    if (Test-Path -LiteralPath $StartupPath) { Remove-Item -LiteralPath $StartupPath -Force }
    foreach ($file in @($TargetScript, $ConfigPath, $PidPath)) {
        if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
    }
    Write-Host 'Telegram bot removed. Log and state history were preserved.'
    exit 0
}

if ($Action -eq 'Status') {
    Write-Host ('Installed: ' + (Test-Path -LiteralPath $TargetScript))
    if (Test-Path -LiteralPath $PidPath) {
        $targetPid = [int](Get-Content -LiteralPath $PidPath -Raw -Encoding ASCII)
        $process = Get-Process -Id $targetPid -ErrorAction SilentlyContinue
        Write-Host ('PID: ' + $targetPid)
        Write-Host ('Running: ' + [bool]$process)
    }
    else { Write-Host 'PID: missing' }
    if (Test-Path -LiteralPath $LogPath) { Get-Content -LiteralPath $LogPath -Tail 20 }
    exit 0
}

if (-not (Test-Path -LiteralPath $SourceScript)) { throw 'TelegramBot.ps1 is missing next to the installer.' }
if (-not $InputRoot) { $InputRoot = Get-DefaultInputRoot }

if (-not $BotToken) {
    Write-Host ''
    Write-Host 'Открой в Telegram бота @BotFather, отправь /newbot и получи токен.' -ForegroundColor Cyan
    Write-Host 'Токен останется только в локальной папке этого компьютера.'
    Write-Host 'Скопируй сообщение с токеном. Можно вставить весь текст — лишнее будет удалено.'
    $secureToken = Read-Host 'Вставь токен Telegram-бота' -AsSecureString
    $BotToken = Normalize-BotToken (Convert-SecureToText $secureToken)

    if ($BotToken -notmatch '^\d{6,}:[A-Za-z0-9_-]{20,}$') {
        try {
            $clipboardText = Get-Clipboard -Raw -ErrorAction Stop
            $BotToken = Normalize-BotToken ([string]$clipboardText)
            if ($BotToken -match '^\d{6,}:[A-Za-z0-9_-]{20,}$') {
                Write-Host 'Токен найден в буфере обмена.' -ForegroundColor Green
                Set-Clipboard -Value ''
            }
        }
        catch {}
    }
}
$BotToken = Normalize-BotToken $BotToken
if ($BotToken -notmatch '^\d{6,}:[A-Za-z0-9_-]{20,}$') {
    throw 'Telegram token has an invalid format. Copy the token line from @BotFather and run the installer again.'
}

Write-Host 'Проверяю токен через Telegram...'
$bot = Invoke-Api $BotToken 'getMe' @{} 30
Write-Host ('Бот: @' + $bot.username) -ForegroundColor Green
$null = Invoke-Api $BotToken 'deleteWebhook' @{ drop_pending_updates=$false } 30

if (-not $ChatId) {
    while (-not $ChatId) {
        Write-Host ''
        Write-Host ('Открой https://t.me/{0} и отправь ему /start.' -f $bot.username) -ForegroundColor Yellow
        $null = Read-Host 'После отправки нажми Enter здесь'
        $updates = @(Invoke-Api $BotToken 'getUpdates' @{ offset=-100; timeout=3; allowed_updates=@('message') } 15)
        $chats = @{}
        foreach ($update in $updates) {
            $message = Get-ObjectValue $update 'message' $null
            $chat = Get-ObjectValue $message 'chat' $null
            if ($null -eq $chat) { continue }
            $id = [string](Get-ObjectValue $chat 'id' '')
            $chatTitle = [string](Get-ObjectValue $chat 'title' '')
            $username = [string](Get-ObjectValue $chat 'username' '')
            $firstName = [string](Get-ObjectValue $chat 'first_name' '')
            $lastName = [string](Get-ObjectValue $chat 'last_name' '')
            $title = if ($chatTitle) { $chatTitle } elseif ($username) { '@' + $username } else { (($firstName + ' ' + $lastName).Trim()) }
            $chats[$id] = $title
        }
        if ($chats.Count -eq 1) {
            $ChatId = [string]@($chats.Keys)[0]
        }
        elseif ($chats.Count -gt 1) {
            Write-Host 'Найдено несколько чатов:'
            foreach ($id in $chats.Keys) { Write-Host ('  {0}  {1}' -f $id, $chats[$id]) }
            $ChatId = Read-Host 'Введи нужный Chat ID'
        }
        else {
            Write-Host 'Сообщение пока не найдено. Попробуй ещё раз.' -ForegroundColor Yellow
        }
    }
}

New-Item -ItemType Directory -Path $TargetRoot -Force | Out-Null
Stop-FromPidFile
Copy-Item -LiteralPath $SourceScript -Destination $TargetScript -Force

$config = [ordered]@{
    BotToken = $BotToken
    ChatIds = @([string]$ChatId)
    InputRoot = $InputRoot
    OfflineAfterSeconds = 180
    ScanSeconds = 20
    LongPollSeconds = 20
    SendChangeNotifications = $true
    SummaryTimes = @('08:00', '20:00')
    ExpectedMachines = @('ТИТАН', 'ДРАКОН', 'ХИМЕРА', 'ОРЁЛ', 'ПЕГАС')
    ScreenshotWaitSeconds = 45
}
$config | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ConfigPath -Encoding UTF8

$commands = @(
    @{ command='status'; description='Полная сводка по станкам' },
    @{ command='details'; description='Подробная диагностика станков' },
    @{ command='work'; description='Работает или стоит' },
    @{ command='loaded'; description='Загруженные изделия и УП' },
    @{ command='help'; description='Список команд' }
)
$null = Invoke-Api $BotToken 'setMyCommands' @{ commands=$commands } 30

$startupLines = @(
    '@echo off',
    ('start "" /min powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode Run' -f $TargetScript)
)
$startupLines | Set-Content -LiteralPath $StartupPath -Encoding ASCII

$arguments = @(
    '-NoProfile',
    '-ExecutionPolicy', 'Bypass',
    '-WindowStyle', 'Hidden',
    '-File', ('"{0}"' -f $TargetScript),
    '-Mode', 'Run'
) -join ' '
Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -WindowStyle Hidden
Start-Sleep -Seconds 3

Write-Host ''
Write-Host ('Установлено: ' + $TargetScript)
Write-Host ('Telegram: https://t.me/' + $bot.username)
Write-Host ('Chat ID: ' + $ChatId)
if (Test-Path -LiteralPath $PidPath) {
    Write-Host ('PID: ' + (Get-Content -LiteralPath $PidPath -Raw -Encoding ASCII)) -ForegroundColor Green
    Write-Host 'Готово. В Telegram уже должна прийти первая сводка.' -ForegroundColor Green
}
else {
    Write-Warning ('PID не создан. Проверь журнал: ' + $LogPath)
}
