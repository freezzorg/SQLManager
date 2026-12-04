#Requires -Version 7.0
######################################################################
# Бэкап базы MS SQL в каталог на шаре + метаданные для SQLManager.
#
#   pwsh Backup.ps1 -Db enterprise                       # журнал транзакций (по умолчанию)
#   pwsh Backup.ps1 -Db enterprise -type Differential
#   pwsh Backup.ps1 -Db enterprise -type Full -delete    # полный + удаление старых бэкапов
#   pwsh Backup.ps1 -Db enterprise -type Full -delete -DryRun   # только показать, что будет удалено
#   pwsh Backup.ps1 -Db msdb -type Full -delete
#
# Экстренные работы - полный бэкап на локальный диск сервера (быстрее, чем на шару):
#   pwsh Backup.ps1 -Db enterprise -type Full -LocalPath D:\Backup
# Делается с COPY_ONLY и в метаданные на шаре не записывается, цепочку на шаре не меняет.
# Восстановление из него: Restore-Production.ps1 -Database enterprise -LocalPath D:\Backup
#
# Перед первым запуском:
#   Install-Module -Name DBATools -AllowClobber
#   скопировать backup-settings.example.psd1 в backup-settings.psd1 и заполнить
#
# ВАЖНО: все бэкапы рабочих баз делаются только этим скриптом.
# Ручные бэкапы (SSMS и т.п.) - только с COPY_ONLY. Восстановление рабочей базы - только
# через Restore-Production.ps1. Подробности в README.md.
######################################################################
Param (
    [string]$Db   = '',
    [ValidateSet('Full', 'Differential', 'Log')]
    [string]$type = 'Log',
    [switch]$delete,
    [switch]$DryRun,     # с -delete: ничего не удалять, только записать в лог, что было бы удалено
    [string]$LocalPath = '',   # только с -type Full: каталог на локальном диске сервера вместо шары
    [switch]$confirm     # оставлен для совместимости со старыми заданиями, не используется
)

# Без цветовых escape-последовательностей в выводе (иначе в истории SQL Server Agent видны [32;1m и т.п.)
if ($PSStyle) { $PSStyle.OutputRendering = 'PlainText' }

# Запуск: модуль, общие функции, настройки. Ошибку на этом этапе нельзя записать в обычный лог
# (его путь - в настройках), поэтому она пишется в поток ошибок (попадает в историю задания
# SQL Server Agent / Планировщика) и в backup-startup-errors.log рядом со скриптом.
try {
    Import-Module DBATools -ErrorAction Stop
    . (Join-Path $PSScriptRoot 'BackupCommon.ps1')
    $null = Import-BackupSettings
} catch {
    $startupError = "[$(Get-Date -Format 'dd.MM.yyyy HH:mm:ss')]: Backup.ps1 не запущен (база '$Db', тип '$type', " +
                    "пользователь $env:USERDOMAIN\$env:USERNAME, PowerShell $($PSVersionTable.PSVersion)): $_"
    # SQL Server Agent (шаг CmdExec) сохраняет в истории только стандартный вывод, поэтому пишем и туда
    [Console]::Out.WriteLine($startupError)
    [Console]::Error.WriteLine($startupError)
    try { Add-Content -LiteralPath (Join-Path $PSScriptRoot 'backup-startup-errors.log') -Value $startupError -Encoding utf8 } catch { }
    exit 1
}

######################################################################

# Удаление старых бэкапов пользовательской базы.
# Правило: находим самый поздний полный бэкап (не copy-only), начатый раньше границы хранения ("якорь"),
# и удаляем всё, что начато раньше якоря. Цепочка от якоря остаётся целой, поэтому восстановить
# базу можно на любой момент в пределах срока хранения. Заодно удаляются файлы бэкапов без метаданных,
# изменённые раньше якоря.
# MonthlyMonths > 0: ежемесячные полные бэкапы (первое воскресенье месяца) за последние MonthlyMonths
# месяцев не удаляются. Из них базу можно восстановить на момент окончания бэкапа.
function Remove-OldBackups {
    param([string]$BackupDir, [datetime]$CutoffDate, [int]$MonthlyMonths = 0, [switch]$DryRun)

    $prefix   = if ($DryRun) { '[DRY-RUN] ' } else { '' }
    $metadata = @(Read-Metadata $BackupDir)
    $cut      = $CutoffDate.ToString('yyyy-MM-ddTHH:mm:ss')

    $anchor = @($metadata | Where-Object { $_.Type -eq 'Database' -and -not $_.IsCopyOnly -and $_.Start -lt $cut } |
                Sort-Object -Property Start -Descending | Select-Object -First 1)
    if ($anchor.Count -eq 0) {
        WriteLog "${prefix}Нет полного бэкапа старше $($CutoffDate.ToString('dd.MM.yyyy HH:mm')), удалять нечего"
        return
    }
    $anchor = $anchor[0]
    if (-not (Test-Path -LiteralPath (Join-Path $BackupDir $anchor.FileName))) {
        $msg = "Удаление старых бэкапов в $BackupDir отменено: нет файла полного бэкапа $($anchor.FileName), от которого должна начинаться цепочка"
        WriteLog $msg
        Send-Telegram 'WARNING' $msg
        return
    }
    WriteLog "${prefix}Граница хранения $($CutoffDate.ToString('dd.MM.yyyy HH:mm')), якорь $($anchor.FileName): удаляются бэкапы, начатые раньше $($anchor.Start)"

    $keep = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($m in @(Get-MonthlyKeepers -Metadata $metadata -Months $MonthlyMonths)) {
        if ($m.Start -lt $anchor.Start -and (Test-Path -LiteralPath (Join-Path $BackupDir $m.FileName))) {
            [void]$keep.Add($m.FileName)
            WriteLog "${prefix}Сохраняется ежемесячный полный бэкап: $($m.FileName)"
        }
    }

    $toRemove = @($metadata | Where-Object { $_.Start -lt $anchor.Start -and -not $keep.Contains($_.FileName) } | ForEach-Object FileName)
    $known    = [System.Collections.Generic.HashSet[string]]::new([string[]]@($metadata | ForEach-Object FileName), [StringComparer]::OrdinalIgnoreCase)
    $anchorStart = [datetime]::Parse($anchor.Start, [cultureinfo]::InvariantCulture)
    $untracked = @(Get-ChildItem -LiteralPath $BackupDir -File |
                   Where-Object { $_.Extension -in '.bak', '.diff', '.trn' -and -not $known.Contains($_.Name) -and $_.LastWriteTime -lt $anchorStart } |
                   ForEach-Object Name)

    $removed = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $errors  = 0
    foreach ($file in @($toRemove) + @($untracked)) {
        $path = Join-Path $BackupDir $file
        $note = if ($untracked -contains $file) { ' (файл без метаданных)' } else { '' }
        if (-not (Test-Path -LiteralPath $path)) {
            WriteLog "${prefix}Файл не найден при удалении: ${file}"
            [void]$removed.Add($file)
            continue
        }
        if ($DryRun) {
            WriteLog "${prefix}Будет удалён файл: ${file}${note}"
            continue
        }
        try {
            Remove-Item -LiteralPath $path -Force -ErrorAction Stop
            WriteLog "Удалён файл: ${file}${note}"
            [void]$removed.Add($file)
        } catch {
            WriteLog "Ошибка удаления файла ${file}: $_"
            $errors++
        }
    }

    if (-not $DryRun -and $removed.Count -gt 0) {
        Save-Metadata $BackupDir @($metadata | Where-Object { -not $removed.Contains($_.FileName) })
    }
    WriteLog "${prefix}Удаление завершено: файлов $(@($toRemove).Count + @($untracked).Count), ошибок ${errors}"
    if ($errors -gt 0) { Send-Telegram 'PROBLEM' "Ошибки при удалении старых бэкапов в ${BackupDir}: ${errors}. Подробности в логе." }
}

# Удаление старых бэкапов системных баз (метаданных нет): по дате изменения файла.
# Самый свежий файл не удаляется никогда.
function Remove-OldSystemBackups {
    param([string]$Path, [datetime]$CutoffDate, [string]$Database, [switch]$DryRun)

    $prefix = if ($DryRun) { '[DRY-RUN] ' } else { '' }
    $files  = @(Get-ChildItem -LiteralPath $Path -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
    foreach ($f in @($files | Select-Object -Skip 1 | Where-Object { $_.LastWriteTime -lt $CutoffDate })) {
        if ($DryRun) { WriteLog "${prefix}Будет удалён старый системный бэкап базы ${Database}: $($f.Name)"; continue }
        try {
            Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
            WriteLog "Удалён старый системный бэкап базы ${Database}: $($f.Name)"
        } catch {
            WriteLog "Ошибка удаления файла $($f.Name): $_"
        }
    }
}

######################################################################

if ($Db -eq '') {
    $logMessage = 'Не задано имя базы для выполнения операции: Создание бэкапа базы данных'
    WriteLog $logMessage
    Send-Telegram 'DISASTER' $logMessage
    exit 1
}

$Db        = Resolve-DbName $Db
$BackupDir = Get-BackupDir $Db

# Полный бэкап на локальный диск (экстренные работы). COPY_ONLY: не становится базой для
# дифференциальных бэкапов, поэтому цепочка на шаре не меняется. В метаданные на шаре не записывается.
$backupOptions = @{}
if ($LocalPath) {
    $problem = $null
    if ($type -ne 'Full') { $problem = 'на локальный диск делается только полный бэкап (-type Full)' }
    elseif ($delete) { $problem = 'ключи -LocalPath и -delete вместе не используются' }
    elseif (-not (Test-Path -LiteralPath $LocalPath -PathType Container)) { $problem = "нет каталога $LocalPath" }
    if ($problem) {
        WriteLog "Бэкап $type базы $Db не выполнен: $problem"
        exit 1
    }
    $backupOptions = @{ Directory = $LocalPath; CopyOnly = $true }
}

# Идёт восстановление рабочей базы (Restore-Production.ps1) - бэкапы этой базы пропускаем
$restoreLock = Get-RestoreLockPath $BackupDir
if (Test-Path -LiteralPath $restoreLock) {
    $age = (Get-Date) - (Get-Item -LiteralPath $restoreLock).LastWriteTime
    if ($age.TotalHours -lt $Settings.RestoreLockMaxHours) {
        WriteLog "Бэкап $type базы $Db пропущен: идёт восстановление базы ($(Get-Content -LiteralPath $restoreLock -Raw))"
        exit 0
    }
    $msg = "Файл $restoreLock существует больше $($Settings.RestoreLockMaxHours) ч. Восстановление базы $Db, вероятно, прервано. Бэкап выполняется, файл нужно проверить и удалить."
    WriteLog $msg
    Send-Telegram 'WARNING' $msg
}

$lock = $null
$exitCode = 0
try {
    $lock = Enter-DbLock $Db
    try {
        $null = Invoke-DbBackup -Db $Db -Type $type @backupOptions
    } catch {
        # Ошибки самого BACKUP уже записаны в Invoke-DbBackup; здесь фиксируем любые, с местом возникновения
        WriteLog "Бэкап $type базы $Db не выполнен: $_ ($($_.InvocationInfo.PositionMessage -replace '\s+', ' '))"
        $exitCode = 1
    }

    # Удаляем старые бэкапы и связанные метаданные, если задан флаг (и только после успешного бэкапа)
    if ($delete -and $exitCode -eq 0) {
        $policy     = Get-RetentionPolicy $Db
        $daysToKeep = $policy.Days
        $cutoffDate = (Get-Date).AddDays(-$daysToKeep)
        $monthly    = if ($policy.MonthlyMonths -gt 0) { ", ежемесячные полные - $($policy.MonthlyMonths) мес." } else { '' }
        if (Test-SystemDb $Db) {
            Remove-OldSystemBackups -Path $BackupDir -CutoffDate $cutoffDate -Database $Db -DryRun:$DryRun
        } else {
            Remove-OldBackups -BackupDir $BackupDir -CutoffDate $cutoffDate -MonthlyMonths $policy.MonthlyMonths -DryRun:$DryRun
        }
        WriteLog "Удаление старых бэкапов завершено (база $Db, хранение $daysToKeep дней$monthly)"
    }
} catch {
    WriteLog "Ошибка выполнения скрипта для базы ${Db}: $_ ($($_.InvocationInfo.PositionMessage -replace '\s+', ' '))"
    Send-Telegram 'DISASTER' "Ошибка выполнения Backup.ps1 для базы ${Db}: $($_.Exception.Message)"
    $exitCode = 1
} finally {
    Exit-DbLock $lock
}
exit $exitCode
