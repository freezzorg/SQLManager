#Requires -Version 7.0
######################################################################
# Восстановление РАБОЧЕЙ базы из бэкапов, сделанных Backup.ps1, с сохранением цепочки бэкапов.
#
#   pwsh .\Restore-Production.ps1 -Database enterprise -StopAt '2026-12-03 14:30:00' -WhatIf   # только показать план
#   pwsh .\Restore-Production.ps1 -Database enterprise -StopAt '2026-12-03 14:30:00'           # восстановить на момент
#   pwsh .\Restore-Production.ps1 -Database enterprise -Latest                                 # пересоздать базу на текущий момент
#   pwsh .\Restore-Production.ps1 -Database enterprise -LocalPath D:\Backup                    # из локального полного бэкапа
#
# Что делает скрипт:
#   1. Подбирает цепочку (полный -> дифференциальный -> журналы) по backup_metadata.json
#      и проверяет, что на нужный момент восстановить можно. Если нельзя - называет ближайший момент.
#   2. Ставит отметку restore.lock: плановые бэкапы этой базы на время восстановления пропускаются.
#   3. Переводит базу в однопользовательский режим и делает бэкап "хвоста" журнала (WITH NORECOVERY)
#      в каталог бэкапов, с метаданными. Изменения после выбранного момента не теряются:
#      из этого бэкапа их можно достать.
#   4. Восстанавливает базу (RESTORE ... NORECOVERY, последний журнал - со STOPAT), затем WITH RECOVERY.
#   5. Переводит базу в многопользовательский режим.
#   6. Сразу делает полный бэкап через Backup.ps1-логику: с него начинается новая цепочка бэкапов.
#   7. Сообщает о каждом шаге в лог и Telegram.
#
# Параметры:
#   -Database   имя базы (как -Db для Backup.ps1)
#   -StopAt     момент восстановления, формат 'yyyy-MM-dd HH:mm:ss' (местное время сервера)
#   -Latest     восстановить на текущий момент (после бэкапа хвоста журнала)
#   -LocalPath  экстренное восстановление из полного бэкапа на локальном диске сервера
#               (сделанного Backup.ps1 -type Full -LocalPath). Файл .bak или каталог: из каталога берётся
#               самый свежий полный бэкап этой базы. Журналы не применяются: база восстанавливается на момент
#               окончания этого бэкапа. Бэкап хвоста журнала и полный бэкап после восстановления - на шару.
#   -NoTailLog  не делать бэкап хвоста журнала (если база повреждена и бэкап хвоста невозможен).
#               Изменения после последнего бэкапа журнала будут потеряны.
#   -WhatIf     показать план и выйти, ничего не меняя
#   -Confirm:$false  не спрашивать подтверждение
######################################################################
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High', DefaultParameterSetName = 'PointInTime')]
Param (
    # Не -Db: у скрипта с [CmdletBinding] есть общий параметр -Debug с псевдонимом -db
    [Parameter(Mandatory)][string]$Database,
    [Parameter(Mandatory, ParameterSetName = 'PointInTime')][datetime]$StopAt,
    [Parameter(Mandatory, ParameterSetName = 'Latest')][switch]$Latest,
    [Parameter(Mandatory, ParameterSetName = 'LocalFull')][string]$LocalPath,
    [switch]$NoTailLog
)

Import-Module DBATools -ErrorAction Stop
. (Join-Path $PSScriptRoot 'BackupCommon.ps1')
$null = Import-BackupSettings

$Db = Resolve-DbName $Database
if (Test-SystemDb $Db) { throw "Скрипт не предназначен для системных баз ($Db)" }
$BackupDir = Get-BackupDir $Db
$Instance  = $Settings.SqlInstance
$Fmt       = 'yyyy-MM-ddTHH:mm:ss'

######################################################################

# Подбор цепочки восстановления на момент $Target (та же логика, что в SQLManager).
# Возвращает @{ Ok; Chain; StopAt; RestorePoint; Nearest }.
function Get-RestoreChain {
    param([object[]]$Metadata, [datetime]$Target)

    $t      = $Target.ToString($Fmt)
    $newest = (@($Metadata | Sort-Object -Property End -Descending))[0].End
    $logs   = @($Metadata | Where-Object { $_.Type -eq 'Transaction Log' } | Sort-Object -Property Start)
    $byFirst = @{}
    for ($i = 0; $i -lt $logs.Count; $i++) {
        $k = "$(ConvertTo-Lsn $logs[$i].FirstLSN)"
        if (-not $byFirst.ContainsKey($k)) { $byFirst[$k] = [System.Collections.Generic.List[int]]::new() }
        $byFirst[$k].Add($i)
    }

    # Журналы после базы: первый - FirstLSN <= LastLSN базы < LastLSN, далее FirstLSN = LastLSN предыдущего.
    # При развилке (одинаковый FirstLSN после восстановления базы) перебираются варианты, сначала более ранний.
    $walk = {
        param($Base)
        $baseLast = ConvertTo-Lsn $Base.LastLSN
        $stack = [System.Collections.Generic.Stack[object]]::new()
        $firsts = @(for ($i = 0; $i -lt $logs.Count; $i++) {
            $l = $logs[$i]
            if ($l.Start -lt $Base.Start) { continue }
            if ((ConvertTo-Lsn $l.FirstLSN) -gt $baseLast) { break }
            if ((ConvertTo-Lsn $l.LastLSN) -gt $baseLast -and (Test-ForkCompatible $Base $l)) { $i }
        })
        for ($j = $firsts.Count - 1; $j -ge 0; $j--) { $stack.Push(@{ I = $firsts[$j]; Path = @() }) }
        $best = @()
        while ($stack.Count -gt 0) {
            $item = $stack.Pop()
            $i = $item.I; $path = $item.Path
            while ($true) {
                $l = $logs[$i]
                $path = @($path) + $l
                if ($l.End -ge $t) { return @{ Ok = $true; Path = $path } }
                $next = @()
                $cand = $byFirst["$(ConvertTo-Lsn $l.LastLSN)"]
                if ($cand) { $next = @($cand | Where-Object { $logs[$_].Start -gt $l.Start -and (Test-ForkCompatible $l $logs[$_]) }) }
                if ($next.Count -eq 0) {
                    if ($best.Count -eq 0 -or $path[-1].End -gt $best[-1].End) { $best = $path }
                    break
                }
                for ($j = $next.Count - 1; $j -ge 1; $j--) { $stack.Push(@{ I = $next[$j]; Path = $path }) }
                $i = $next[0]
            }
        }
        return @{ Ok = $false; Path = $best }
    }

    $nearest = $null
    $fulls = @($Metadata | Where-Object { $_.Type -eq 'Database' -and $_.End -le $t } | Sort-Object -Property End -Descending)
    foreach ($full in $fulls) {
        $candidates = [System.Collections.Generic.List[object]]::new()
        if (-not $full.IsCopyOnly) {
            $cp = ConvertTo-Lsn $full.CheckpointLSN
            $diffs = @($Metadata | Where-Object {
                    $_.Type -eq 'Database Differential' -and -not $_.IsCopyOnly -and $_.Start -ge $full.Start -and
                    $_.End -le $t -and (ConvertTo-Lsn $_.DatabaseBackupLSN) -eq $cp
                } | Sort-Object -Property End -Descending)
            foreach ($d in $diffs) { $candidates.Add(@($full, $d)) }
        }
        $candidates.Add(@($full))

        foreach ($c in $candidates) {
            $base  = $c[-1]
            $chain = @($c)
            $ok    = $base.End -ge $t
            if (-not $ok) {
                $r = & $walk $base
                $chain = @($c) + @($r.Path)
                $ok = $r.Ok
            }
            $last = $chain[-1]
            if ($ok -or $last.End -eq $newest) {
                $useStopAt = $last.Type -eq 'Transaction Log' -and $t -lt $last.End
                return @{
                    Ok = $true; Chain = $chain; StopAt = $(if ($useStopAt) { $t } else { $null })
                    RestorePoint = $(if ($useStopAt) { $t } else { $last.End })
                }
            }
            if (-not $nearest -or $last.End -gt $nearest) { $nearest = $last.End }
        }
    }
    return @{ Ok = $false; Chain = @(); Nearest = $nearest }
}

function Format-Point([string]$IsoTime) {
    if (-not $IsoTime) { return '' }
    return ([datetime]::Parse($IsoTime, [cultureinfo]::InvariantCulture)).ToString('dd.MM.yyyy HH:mm:ss')
}

function Invoke-Sql([string]$Query, [int]$Timeout = 86400) {
    Invoke-DbaQuery -SqlInstance $Instance -Database master -Query $Query -QueryTimeout $Timeout -EnableException
}

function Get-DbState {
    $r = @(Invoke-Sql "SELECT state_desc, user_access_desc, recovery_model_desc FROM sys.databases WHERE name = N'$($Db.Replace("'", "''"))'" 60)
    if ($r.Count -eq 0) { return $null }
    return $r[0]
}

# Полный бэкап этой базы на локальном диске: заданный файл или самый свежий в каталоге
function Find-LocalFullBackup([string]$Path) {
    if (Test-Path -LiteralPath $Path -PathType Container) {
        $files = @(Get-ChildItem -LiteralPath $Path -File -Filter '*.bak')
    } elseif (Test-Path -LiteralPath $Path -PathType Leaf) {
        $files = @(Get-Item -LiteralPath $Path)
    } else {
        throw "Нет файла или каталога $Path"
    }
    $found = foreach ($f in $files) {
        try { $e = Get-BackupFileEntry $f.FullName } catch { Write-Warning "Не удалось прочитать заголовок $($f.FullName): $($_.Exception.Message)"; continue }
        if ($e.DatabaseName -ne $Db -or $e.Type -ne 'Database') { continue }
        $e | Add-Member -NotePropertyName SourcePath -NotePropertyValue $f.FullName -Force
        $e
    }
    $best = @($found | Sort-Object -Property End -Descending | Select-Object -First 1)
    if ($best.Count -eq 0) { throw "В $Path нет полного бэкапа базы $Db" }
    return $best[0]
}

function Assert-ChainOk($Plan, [string]$TargetText) {
    if ($Plan.Ok) { return }
    $msg = "Восстановление базы $Db на $TargetText невозможно: цепочка бэкапов прервана."
    if ($Plan.Nearest) { $msg += " Ближайший более ранний момент, на который можно восстановить базу: $(Format-Point $Plan.Nearest)." }
    throw $msg
}

######################################################################
# 1. План

if ($LocalPath) {
    # Только полный бэкап с локального диска, без журналов
    $localFull  = Find-LocalFullBackup $LocalPath
    $plan       = @{ Ok = $true; Chain = @($localFull); StopAt = $null; RestorePoint = $localFull.End }
    $targetText = "момент окончания полного бэкапа $($localFull.FileName) ($(Format-Point $localFull.End))"
} else {
    $metadata = @(Read-Metadata $BackupDir)
    if ($metadata.Count -eq 0) { throw "В каталоге $BackupDir нет метаданных бэкапов (backup_metadata.json)" }
    $newestEnd = (@($metadata | Sort-Object -Property End -Descending))[0].End

    if ($Latest) {
        if ($NoTailLog) { $targetText = "последний бэкап ($(Format-Point $newestEnd))" } else { $targetText = 'текущий момент' }
        $prelimTarget = [datetime]::Parse($newestEnd, [cultureinfo]::InvariantCulture)
    } else {
        if ($StopAt -gt (Get-Date)) { throw "Момент восстановления $StopAt ещё не наступил" }
        $targetText   = $StopAt.ToString('dd.MM.yyyy HH:mm:ss')
        $prelimTarget = $StopAt
        if ($StopAt.ToString($Fmt) -gt $newestEnd) {
            if ($NoTailLog) { throw "Момент $targetText позже последнего бэкапа ($(Format-Point $newestEnd)); без бэкапа хвоста журнала на него не восстановить" }
            $prelimTarget = [datetime]::Parse($newestEnd, [cultureinfo]::InvariantCulture)   # остаток покроет бэкап хвоста
        }
    }

    # Предварительная проверка: доходит ли цепочка хотя бы до последнего существующего бэкапа / до нужного момента
    $plan = Get-RestoreChain -Metadata $metadata -Target $prelimTarget
    Assert-ChainOk $plan $targetText
}

$state = Get-DbState
Write-Host ''
Write-Host "Сервер:              $Instance"
Write-Host "База:                $Db ($(if ($state) { "$($state.state_desc), $($state.user_access_desc), модель $($state.recovery_model_desc)" } else { 'не существует' }))"
Write-Host "Восстановить на:     $targetText"
Write-Host "Бэкап хвоста журнала: $(if ($NoTailLog) { 'НЕТ - изменения после последнего бэкапа журнала будут потеряны' } else { 'да' })"
Write-Host "Цепочка (предварительно, файлов $($plan.Chain.Count)):"
$plan.Chain | ForEach-Object { Write-Host "   $($_.FileName)  ($($_.Type), окончание $(Format-Point $_.End))$(if ($_.SourcePath) { "  [локально: $($_.SourcePath)]" })" }
Write-Host ''

$action = "Отключить пользователей, $(if (-not $NoTailLog) { 'сделать бэкап хвоста журнала, ' })восстановить базу на $targetText и сделать полный бэкап"
if (-not $PSCmdlet.ShouldProcess("рабочая база $Db на $Instance", $action)) { return }

######################################################################
# 2-7. Восстановление

$lockFile = Get-RestoreLockPath $BackupDir
if (Test-Path -LiteralPath $lockFile) {
    throw "Уже есть отметка $lockFile ($(Get-Content -LiteralPath $lockFile -Raw)). Если восстановление не идёт, удалите файл вручную."
}
$operator = "$env:USERDOMAIN\$env:USERNAME"
Set-Content -LiteralPath $lockFile -Value "Restore-Production.ps1, $operator, начато $(Get-Date -Format 'dd.MM.yyyy HH:mm:ss'), на $targetText" -Encoding utf8

$lock = $null
$stage = 'подготовка'
$dbRestoring = $false
try {
    $lock = Enter-DbLock $Db
    $startMsg = "Начато восстановление рабочей базы $Db на $targetText. Оператор: $operator"
    WriteLog $startMsg
    Send-Telegram 'WARNING' $startMsg

    $qDb = "[$($Db.Replace(']', ']]'))]"

    # Бэкап хвоста журнала: в одном пакете с переводом в однопользовательский режим,
    # чтобы никто не успел занять единственное подключение.
    if (-not $NoTailLog) {
        $stage = 'бэкап хвоста журнала'
        $tailName = '{0}_{1}.trn' -f $Db, (Get-Date -Format 'yyyyMMdd_HHmmss')
        $tailPath = Join-Path $BackupDir $tailName
        WriteLog "Бэкап хвоста журнала базы ${Db}: $tailName"
        Invoke-Sql "ALTER DATABASE $qDb SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
                    BACKUP LOG $qDb TO DISK = N'$($tailPath.Replace("'", "''"))' WITH NORECOVERY, INIT, COMPRESSION, CHECKSUM;"
        $dbRestoring = $true
        $tail = Get-BackupFileEntry $tailPath
        $metadata = @(Read-Metadata $BackupDir | Where-Object { $_.FileName -ne $tail.FileName }) + $tail
        Save-Metadata $BackupDir $metadata
        WriteLog "Бэкап хвоста журнала создан и записан в метаданные: $tailName (окончание $(Format-Point $tail.End))"
    }

    # Окончательная цепочка (с учётом бэкапа хвоста). Для локального полного бэкапа она уже известна.
    $stage = 'подбор цепочки'
    if (-not $LocalPath) {
        $target = if ($Latest) { [datetime]::Parse((@($metadata | Sort-Object -Property End -Descending))[0].End, [cultureinfo]::InvariantCulture) } else { $StopAt }
        $plan = Get-RestoreChain -Metadata $metadata -Target $target
        Assert-ChainOk $plan $targetText
    }
    foreach ($b in $plan.Chain) {
        $src = if ($b.SourcePath) { $b.SourcePath } else { Join-Path $BackupDir $b.FileName }
        if (-not (Test-Path -LiteralPath $src)) { throw "Нет файла цепочки $src" }
    }
    WriteLog "Цепочка восстановления базы $Db на $(Format-Point $plan.RestorePoint): $(($plan.Chain | ForEach-Object FileName) -join ', ')"

    # Восстановление
    $stage = 'восстановление'
    $n = 0
    foreach ($b in $plan.Chain) {
        $n++
        $file = $(if ($b.SourcePath) { $b.SourcePath } else { Join-Path $BackupDir $b.FileName }).Replace("'", "''")
        if ($n -eq 1) {
            $prefix = if ($NoTailLog -and $state -and $state.state_desc -eq 'ONLINE') { "ALTER DATABASE $qDb SET SINGLE_USER WITH ROLLBACK IMMEDIATE;`n" } else { '' }
            $q = "${prefix}RESTORE DATABASE $qDb FROM DISK = N'$file' WITH FILE = 1, NORECOVERY, REPLACE, STATS = 10;"
        } elseif ($b.Type -eq 'Transaction Log') {
            $stop = if ($n -eq $plan.Chain.Count -and $plan.StopAt) { ", STOPAT = N'$($plan.StopAt)'" } else { '' }
            $q = "RESTORE LOG $qDb FROM DISK = N'$file' WITH FILE = 1, NORECOVERY${stop};"
        } else {
            $q = "RESTORE DATABASE $qDb FROM DISK = N'$file' WITH FILE = 1, NORECOVERY, STATS = 10;"
        }
        WriteLog "RESTORE ($n/$($plan.Chain.Count)): $($b.FileName)"
        $dbRestoring = $true
        Invoke-Sql $q
    }
    Invoke-Sql "RESTORE DATABASE $qDb WITH RECOVERY;"
    $dbRestoring = $false
    Invoke-Sql "ALTER DATABASE $qDb SET MULTI_USER;"
    $msg = "База $Db восстановлена на $(Format-Point $plan.RestorePoint) и переведена в многопользовательский режим"
    WriteLog $msg

    $state = Get-DbState
    if ($state.recovery_model_desc -ne 'FULL') {
        Send-Telegram 'WARNING' "База ${Db}: после восстановления модель восстановления $($state.recovery_model_desc), а не FULL. Бэкапы журналов работать не будут."
    }

    # Новая цепочка бэкапов начинается с полного бэкапа сразу после восстановления
    $stage = 'полный бэкап после восстановления'
    $full = Invoke-DbBackup -Db $Db -Type Full -Reason 'после восстановления базы'
    Send-Telegram 'OK' "$msg. Полный бэкап после восстановления: $($full.FileName)."
} catch {
    $err = $_.Exception.Message
    $msg = "ОШИБКА восстановления рабочей базы $Db на этапе '$stage': $err"
    if ($dbRestoring -and $stage -ne 'восстановление') {
        # Хвост журнала снят, но восстановление не начиналось: возвращаем базу в рабочее состояние
        try {
            Invoke-Sql "RESTORE DATABASE [$($Db.Replace(']', ']]'))] WITH RECOVERY; ALTER DATABASE [$($Db.Replace(']', ']]'))] SET MULTI_USER;"
            $msg += ". База возвращена в рабочее состояние (на момент бэкапа хвоста журнала)."
        } catch {
            $msg += ". Вернуть базу в рабочее состояние не удалось: $($_.Exception.Message)"
        }
    } elseif ($stage -eq 'бэкап хвоста журнала') {
        # Бэкап хвоста не удался, база в рабочем состоянии, но в однопользовательском режиме
        try {
            Invoke-Sql "ALTER DATABASE [$($Db.Replace(']', ']]'))] SET MULTI_USER;"
            $msg += ". База осталась в рабочем состоянии, многопользовательский режим возвращён."
        } catch {
            $msg += ". Не удалось вернуть многопользовательский режим: $($_.Exception.Message)"
        }
    } elseif ($stage -eq 'восстановление') {
        $st = 'неизвестно'
        try { $s = Get-DbState; $st = "$($s.state_desc), $($s.user_access_desc)" } catch { }
        $msg += ". Состояние базы: $st. Исправьте причину и повторите запуск скрипта с -NoTailLog$(if ($LocalPath) { " -LocalPath $LocalPath" }) (хвост журнала уже сохранён в каталоге бэкапов)."
    } elseif ($stage -eq 'полный бэкап после восстановления') {
        $msg += ". База восстановлена, но полного бэкапа нет - запустите вручную: pwsh Backup.ps1 -Db $Db -type Full"
    }
    WriteLog $msg
    Send-Telegram 'DISASTER' $msg
    throw
} finally {
    Exit-DbLock $lock
    Remove-Item -LiteralPath $lockFile -Force -ErrorAction SilentlyContinue
}
