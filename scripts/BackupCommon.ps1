#Requires -Version 7.0
######################################################################
# Общие функции для Backup.ps1, Restore-Production.ps1 и Build-BackupMetadata.ps1.
# Подключается так:  . (Join-Path $PSScriptRoot 'BackupCommon.ps1')
# Настройки сервера читаются из backup-settings.psd1 рядом со скриптами
# (образец: backup-settings.example.psd1).
######################################################################

$script:Settings   = $null
$script:Invariant  = [cultureinfo]::InvariantCulture
$script:DateFormat = 'yyyy-MM-ddTHH:mm:ss'

# Типы бэкапов: параметр скрипта -> тип в заголовке бэкапа (так их пишет и читает SQLManager)
$script:HeaderType = @{ Full = 'Database'; Differential = 'Database Differential'; Log = 'Transaction Log' }
$script:Extension  = @{ Full = 'bak';      Differential = 'diff';                  Log = 'trn' }
$script:TypeTitle  = @{ Full = 'Полный бэкап базы'; Differential = 'Дифференциальный бэкап базы'; Log = 'Бэкап журнала транзакций базы' }

#region Настройки, лог, Telegram

function Import-BackupSettings {
    $path = Join-Path $PSScriptRoot 'backup-settings.psd1'
    if (-not (Test-Path -LiteralPath $path)) {
        throw "Не найден файл настроек $path. Скопируйте backup-settings.example.psd1 в backup-settings.psd1 и заполните его."
    }
    $s = Import-PowerShellDataFile -LiteralPath $path
    foreach ($key in 'ServerName', 'SqlInstance', 'BackupRoot', 'LogFile') {
        if (-not $s[$key]) { throw "В $path не задан параметр $key" }
    }
    # Токен можно не хранить в файле, а передать через переменную окружения
    if ($env:BACKUP_TELEGRAM_TOKEN) { $s.TelegramToken = $env:BACKUP_TELEGRAM_TOKEN }
    if (-not $s.ContainsKey('SystemDirSuffix'))       { $s.SystemDirSuffix = '' }
    if (-not $s.ContainsKey('DbAliases'))             { $s.DbAliases = @{} }
    if (-not $s.ContainsKey('Retention'))             { $s.Retention = @(@{ Pattern = '*'; Days = 7 }) }
    if (-not $s.ContainsKey('FullOnBrokenChain'))     { $s.FullOnBrokenChain = $true }
    if (-not $s.ContainsKey('LockTimeoutMinutes'))    { $s.LockTimeoutMinutes = 180 }
    if (-not $s.ContainsKey('RestoreLockMaxHours'))   { $s.RestoreLockMaxHours = 12 }
    # Доверять сертификату SQL Server (самоподписанному или выданному внутренним ЦС, которому
    # не доверяет компьютер). Действует только на время работы скрипта и не зависит от того,
    # под какой учётной записью он запущен.
    if ($s.TrustServerCertificate) {
        Set-DbatoolsConfig -FullName sql.connection.trustcert -Value $true | Out-Null
    }
    $script:Settings = $s
    return $s
}

function WriteLog([string]$message) {
    $line = "[$(Get-Date -Format 'dd.MM.yyyy HH:mm:ss')]: ${message}"
    try { Add-Content -LiteralPath $script:Settings.LogFile -Value $line -Encoding utf8 } catch { Write-Warning "Не удалось записать в лог: $_" }
    Write-Host $line
}

# Отправка сообщения в Telegram. Ошибки отправки пишутся в лог и не прерывают работу скрипта.
function Send-Telegram {
    param(
        [ValidateSet('OK', 'PROBLEM', 'INFO', 'WARNING', 'DISASTER')][string]$Level,
        [string]$Message
    )
    $s = $script:Settings
    if (-not $s.TelegramToken -or -not $s.TelegramChatId) {
        WriteLog "Telegram не настроен, сообщение не отправлено: $Message"
        return
    }
    $emoji = @{ OK = [char]0x2705; PROBLEM = [char]0x2757; INFO = [char]0x2139; WARNING = [char]0x26A0; DISASTER = [char]0x274C }
    $body = @{
        chat_id = $s.TelegramChatId
        text    = "$($emoji[$Level]) [$(Get-Date -Format 'dd.MM.yyyy HH:mm:ss')]: [$($s.ServerName)]`n$Message"
    } | ConvertTo-Json
    try {
        $null = Invoke-RestMethod -Uri "https://api.telegram.org/bot$($s.TelegramToken)/sendMessage" -Method Post `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -ContentType 'application/json; charset=utf-8' -TimeoutSec 30
    } catch {
        WriteLog "Не удалось отправить сообщение в Telegram: $($_.Exception.Message)"
    }
}

#endregion

#region Базы и каталоги

function Resolve-DbName([string]$Db) {
    $aliases = $script:Settings.DbAliases
    if ($aliases -and $aliases.ContainsKey($Db)) { return $aliases[$Db] }
    return $Db
}

function Test-SystemDb([string]$Db) { return ($Db -like 'master*' -or $Db -like 'msdb*') }

function Get-BackupDir([string]$Db) {
    $dir = Join-Path $script:Settings.BackupRoot $Db
    if ($Db -in 'master', 'msdb') { $dir += $script:Settings.SystemDirSuffix }
    return $dir
}

# Правило хранения базы: первое правило из Retention, шаблон которого подходит к имени.
#   Days          - сколько дней хранить все бэкапы (восстановление на любой момент)
#   MonthlyMonths - сколько месяцев хранить ежемесячный полный бэкап (0 - не хранить)
function Get-RetentionPolicy([string]$Db) {
    foreach ($r in $script:Settings.Retention) {
        if ($Db -like $r.Pattern) {
            return [pscustomobject]@{
                Days          = [int]$r.Days
                MonthlyMonths = if ($r.ContainsKey('MonthlyMonths')) { [int]$r.MonthlyMonths } else { 0 }
            }
        }
    }
    return [pscustomobject]@{ Days = 7; MonthlyMonths = 0 }
}

function Get-RetentionDays([string]$Db) { return (Get-RetentionPolicy $Db).Days }

# Ежемесячные полные бэкапы, которые хранятся дольше обычного срока.
# Для каждого месяца не старше MonthlyMonths берётся полный бэкап (не copy-only), сделанный
# в первое воскресенье месяца; если его нет (бэкап не удался или сделан в другой день) -
# самый ранний полный бэкап этого месяца. Возвращает записи метаданных.
function Get-MonthlyKeepers {
    param([object[]]$Metadata, [int]$Months, [datetime]$Now = (Get-Date))

    if ($Months -le 0) { return @() }
    $since = $Now.AddMonths(-$Months)
    $fulls = @(foreach ($m in $Metadata) {
        if ($m.Type -ne 'Database' -or $m.IsCopyOnly -or -not $m.Start) { continue }
        $start = [datetime]::Parse($m.Start, [cultureinfo]::InvariantCulture)
        if ($start -lt $since) { continue }
        [pscustomobject]@{ Entry = $m; Start = $start; Month = $start.ToString('yyyy-MM') }
    })
    if ($fulls.Count -eq 0) { return @() }
    foreach ($g in @($fulls | Group-Object Month)) {
        $firstSunday = @($g.Group | Where-Object { $_.Start.DayOfWeek -eq [DayOfWeek]::Sunday -and $_.Start.Day -le 7 } |
                         Sort-Object Start | Select-Object -First 1)
        $pick = if ($firstSunday.Count -gt 0) { $firstSunday[0] } else { @($g.Group | Sort-Object Start)[0] }
        $pick.Entry
    }
}

function Get-RestoreLockPath([string]$BackupDir) { return (Join-Path $BackupDir 'restore.lock') }

#endregion

#region Блокировки

# Блокировка на базу: одновременно для одной базы работает только один скрипт
# (бэкап журнала ждёт окончания полного бэкапа, восстановление ждёт окончания бэкапа).
# Это исключает одновременную запись backup_metadata.json и ложные срабатывания проверки цепочки.
function Enter-DbLock([string]$Db) {
    $name  = 'Global\SQLBackup_' + ($Db.ToLowerInvariant() -replace '[^a-z0-9_\-]', '_')
    $mutex = [System.Threading.Mutex]::new($false, $name)
    $timeout = [TimeSpan]::FromMinutes([int]$script:Settings.LockTimeoutMinutes)
    try {
        $acquired = $mutex.WaitOne($timeout)
    } catch {
        # PowerShell оборачивает исключения .NET; ищем AbandonedMutexException внутри
        $ex = $_.Exception
        while ($ex -and $ex -isnot [System.Threading.AbandonedMutexException]) { $ex = $ex.InnerException }
        if (-not $ex) { $mutex.Dispose(); throw }
        $acquired = $true   # предыдущий процесс завершился аварийно, блокировка наша
    }
    if (-not $acquired) {
        $mutex.Dispose()
        throw "Не дождались освобождения блокировки базы $Db за $($script:Settings.LockTimeoutMinutes) мин."
    }
    return $mutex
}

function Exit-DbLock($Mutex) {
    if ($Mutex) {
        try { $Mutex.ReleaseMutex() } catch { }
        $Mutex.Dispose()
    }
}

#endregion

#region Метаданные (backup_metadata.json)

function ConvertTo-Lsn($Value) {
    $s = "$Value".Trim()
    if ($s -match '^\d+$') { return [decimal]::Parse($s, $script:Invariant) }
    return $null
}

function ConvertTo-MetaDate($Value) {
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    if ($Value -is [datetime]) { $d = $Value }
    elseif ($Value -is [string]) { $d = [datetime]::Parse($Value, $script:Invariant) }
    else { $d = [datetime]$Value }   # DbaDateTime и т.п.
    return $d.ToString($script:DateFormat, $script:Invariant)
}

function Get-NormType($Entry) {
    switch ("$($Entry.Type)") {
        { $_ -in 'Database', 'Full', 'D', '1' }                          { return 'Full' }
        { $_ -in 'Database Differential', 'Differential', 'I', '5' }     { return 'Differential' }
        { $_ -in 'Transaction Log', 'Log', 'L', '2' }                    { return 'Log' }
    }
    return $null
}

function Get-OptionalProperty($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

# Приводит запись к единому виду: даты строкой "yyyy-MM-ddTHH:mm:ss", LSN строкой, тип как в заголовке бэкапа
function ConvertTo-MetaEntry($Entry) {
    $type = Get-NormType $Entry
    $o = [ordered]@{
        FileName          = "$($Entry.FileName)"
        Start             = ConvertTo-MetaDate $Entry.Start
        End               = ConvertTo-MetaDate $Entry.End
        Type              = if ($type) { $script:HeaderType[$type] } else { "$($Entry.Type)" }
        FirstLSN          = "$($Entry.FirstLSN)"
        DatabaseBackupLSN = "$($Entry.DatabaseBackupLSN)"
        CheckpointLSN     = "$($Entry.CheckpointLSN)"
        LastLSN           = "$($Entry.LastLSN)"
        IsCopyOnly        = [bool]$Entry.IsCopyOnly
    }
    $firstFork = Get-OptionalProperty $Entry 'FirstRecoveryForkID'
    $lastFork  = Get-OptionalProperty $Entry 'RecoveryForkID'
    if ($firstFork) { $o.FirstRecoveryForkID = "$firstFork" }
    if ($lastFork)  { $o.RecoveryForkID      = "$lastFork" }
    return [PSCustomObject]$o
}

function Get-MetaFile([string]$BackupDir) { return (Join-Path $BackupDir 'backup_metadata.json') }

# Всегда возвращает массив нормализованных записей (вызывать как @(Read-Metadata $dir))
function Read-Metadata([string]$BackupDir) {
    $f = Get-MetaFile $BackupDir
    if (-not (Test-Path -LiteralPath $f)) { return @() }
    $raw = Get-Content -LiteralPath $f -Raw -Encoding utf8
    if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
    $items = @($raw | ConvertFrom-Json | ForEach-Object { $_ })   # разворачиваем массив при любой версии PowerShell
    return @($items | Where-Object { $_ -and $_.FileName } | ForEach-Object { ConvertTo-MetaEntry $_ })
}

# Атомарная запись: во временный файл, затем замена. Всегда JSON-массив, UTF-8 без BOM.
function Save-Metadata([string]$BackupDir, [object[]]$Metadata) {
    $f   = Get-MetaFile $BackupDir
    $tmp = "$f.tmp"
    $items = @(@($Metadata) | Where-Object { $_ -and $_.FileName } | ForEach-Object { ConvertTo-MetaEntry $_ } |
               Sort-Object -Property Start, FileName)
    $json = ConvertTo-Json -InputObject $items -Depth 5
    [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::Move($tmp, $f, $true)   # замена существующего файла одной операцией
}

# Читает заголовок файла бэкапа (RESTORE HEADERONLY), включая идентификаторы веток восстановления
function Get-BackupFileEntry([string]$Path) {
    $sqlPath = $Path.Replace("'", "''")
    $h = @(Invoke-DbaQuery -SqlInstance $script:Settings.SqlInstance -Database master -QueryTimeout 600 -EnableException `
            -Query "RESTORE HEADERONLY FROM DISK = N'$sqlPath'")
    if ($h.Count -eq 0) { throw "RESTORE HEADERONLY не вернул данных для $Path" }
    $info = $h[-1]   # в файле один бэкап; если их несколько - последний
    $type = switch ([int]$info.BackupType) { 1 { 'Database' } 5 { 'Database Differential' } 2 { 'Transaction Log' } default { "Unknown ($($info.BackupType))" } }
    $entry = ConvertTo-MetaEntry ([PSCustomObject]@{
        FileName            = Split-Path -Path $Path -Leaf
        Start               = $info.BackupStartDate
        End                 = $info.BackupFinishDate
        Type                = $type
        FirstLSN            = $info.FirstLSN
        DatabaseBackupLSN   = $info.DatabaseBackupLSN
        CheckpointLSN       = $info.CheckpointLSN
        LastLSN             = $info.LastLSN
        IsCopyOnly          = [bool]$info.IsCopyOnly
        FirstRecoveryForkID = if ($info.FirstRecoveryForkID -is [DBNull]) { $null } else { "$($info.FirstRecoveryForkID)" }
        RecoveryForkID      = if ($info.RecoveryForkID -is [DBNull]) { $null } else { "$($info.RecoveryForkID)" }
    })
    # Имя базы - только для проверок в скриптах; в backup_metadata.json не записывается (Save-Metadata его отбрасывает)
    $entry | Add-Member -NotePropertyName DatabaseName -NotePropertyValue "$($info.DatabaseName)"
    return $entry
}

function Test-ForkCompatible($Prev, $Next) {
    $a = Get-OptionalProperty $Prev 'RecoveryForkID'
    $b = Get-OptionalProperty $Next 'FirstRecoveryForkID'
    if (-not $a -or -not $b) { return $true }
    return ($a -eq $b)
}

#endregion

#region Проверка цепочки

# Проверяет только что созданный бэкап относительно уже записанных метаданных.
# Возвращает $null, если всё в порядке, иначе объект { Level; Message; NeedFull }.
function Test-BackupChain {
    param([object[]]$Metadata, $Entry, [string]$Db)

    $type   = Get-NormType $Entry
    $others = @($Metadata | Where-Object { $_.FileName -ne $Entry.FileName })
    $ownFullCheckpoints = @($others | Where-Object { $_.Type -eq 'Database' -and -not $_.IsCopyOnly } |
                            ForEach-Object { ConvertTo-Lsn $_.CheckpointLSN })

    if ($type -eq 'Differential') {
        if ((ConvertTo-Lsn $Entry.DatabaseBackupLSN) -in $ownFullCheckpoints) { return $null }
        return [PSCustomObject]@{
            Level = 'DISASTER'; NeedFull = $true
            Message = "База ${Db}: дифференциальный бэкап $($Entry.FileName) основан на полном бэкапе, которого нет в каталоге бэкапов " +
                      "(DatabaseBackupLSN=$($Entry.DatabaseBackupLSN)). Кто-то сделал полный бэкап не скриптом и без COPY_ONLY. " +
                      "Без нового полного бэкапа восстановить базу из дифференциальных бэкапов невозможно."
        }
    }
    if ($type -ne 'Log') { return $null }

    $first = ConvertTo-Lsn $Entry.FirstLSN
    $last  = ConvertTo-Lsn $Entry.LastLSN
    $prev  = @($others | Where-Object { $_.Type -eq 'Transaction Log' -and $_.Start -lt $Entry.Start } |
               Sort-Object -Property Start -Descending | Select-Object -First 1)

    if ($prev.Count -gt 0 -and (ConvertTo-Lsn $prev[0].LastLSN) -eq $first -and (Test-ForkCompatible $prev[0] $Entry)) {
        # Цепочка журналов непрерывна. Проверяем, что последний полный бэкап базы - наш.
        if ((ConvertTo-Lsn $Entry.DatabaseBackupLSN) -notin $ownFullCheckpoints) {
            return [PSCustomObject]@{
                Level = 'WARNING'; NeedFull = $true
                Message = "База ${Db}: был сделан полный бэкап не скриптом и без COPY_ONLY (DatabaseBackupLSN=$($Entry.DatabaseBackupLSN) нет в каталоге бэкапов). " +
                          "Журналы в порядке, но следующие дифференциальные бэкапы будут без базы."
            }
        }
        return $null
    }

    # Журнал не продолжает предыдущий: допустимо, если цепочка начата заново от полного/дифф. бэкапа в каталоге
    $prevStart = if ($prev.Count -gt 0) { $prev[0].Start } else { '' }
    $base = @($others | Where-Object {
            $_.Type -in 'Database', 'Database Differential' -and $_.Start -gt $prevStart -and $_.Start -le $Entry.Start -and
            (ConvertTo-Lsn $_.LastLSN) -ge $first -and (ConvertTo-Lsn $_.LastLSN) -lt $last -and (Test-ForkCompatible $_ $Entry)
        } | Sort-Object -Property Start -Descending | Select-Object -First 1)
    if ($base.Count -gt 0) {
        if ($prev.Count -gt 0) {
            WriteLog "База ${Db}: цепочка журналов начата заново от бэкапа $($base[0].FileName)"
        }
        return $null
    }
    if ($prev.Count -eq 0) {
        return [PSCustomObject]@{
            Level = 'DISASTER'; NeedFull = $true
            Message = "База ${Db}: для журнала $($Entry.FileName) в каталоге нет полного бэкапа, с которого начинается цепочка."
        }
    }
    return [PSCustomObject]@{
        Level = 'DISASTER'; NeedFull = $true
        Message = "База ${Db}: РАЗРЫВ ЦЕПОЧКИ ЖУРНАЛОВ. Журнал $($Entry.FileName) начинается с LSN $($Entry.FirstLSN), " +
                  "а предыдущий $($prev[0].FileName) закончился на $($prev[0].LastLSN). " +
                  "Похоже, базу восстанавливали или переключали модель восстановления. " +
                  "Восстановить базу на моменты после $($prev[0].End) без нового полного бэкапа невозможно."
    }
}

#endregion

#region Бэкап

# Делает бэкап базы в каталог на шаре, записывает метаданные и проверяет цепочку.
# Вызывать под блокировкой Enter-DbLock. Возвращает запись метаданных (для системных баз - $null).
function Invoke-DbBackup {
    param(
        # Без [Parameter(...)]: иначе функция становится расширенной и получает общий параметр
        # -Debug с псевдонимом -db, который конфликтует с -Db
        [string]$Db,
        [ValidateSet('Full', 'Differential', 'Log')][string]$Type,
        [string]$Reason = '',
        # Каталог на локальном диске сервера вместо шары (экстренные работы: так быстрее).
        # Файл в метаданные на шаре не записывается.
        [string]$Directory = '',
        # Бэкап COPY_ONLY (только для Full): не меняет базу для дифференциальных бэкапов
        [switch]$CopyOnly
    )
    if (-not $Db -or -not $Type) { throw 'Invoke-DbBackup: не заданы -Db и -Type' }
    $s        = $script:Settings
    $shareDir = Get-BackupDir $Db
    $dir      = if ($Directory) { $Directory } else { $shareDir }
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }

    $fileName = '{0}_{1}.{2}' -f $Db, (Get-Date -Format 'yyyyMMdd_HHmmss'), $script:Extension[$Type]
    $filePath = Join-Path $dir $fileName
    $why = if ($Reason) { " ($Reason)" } else { '' }
    if ($CopyOnly) { $why += ' [COPY_ONLY]' }
    if ($Directory) { $why += " [локально: $dir]" }

    $params = @{
        SqlInstance     = $s.SqlInstance
        Database        = $Db
        BackupDirectory = $dir
        BackupFileName  = $fileName
        Type            = $Type
        CompressBackup  = $true
        Checksum        = $true
        Verify          = $true
        EnableException = $true
    }
    if ($CopyOnly -and $Type -eq 'Full') { $params.CopyOnly = $true }
    try {
        $result = Backup-DbaDatabase @params
        $verified = Get-OptionalProperty $result 'Verified'
        if ($null -ne $verified -and -not $verified) { throw "проверка файла бэкапа (RESTORE VERIFYONLY) не пройдена" }
        WriteLog "$($script:TypeTitle[$Type]) ${Db}: ${fileName} успешно создан${why}"
    } catch {
        $msg = "Ошибка создания бэкапа $Type базы ${Db}${why}"
        WriteLog "${msg}`n$_"
        Send-Telegram 'DISASTER' "${msg}: $($_.Exception.Message)"
        throw
    }

    if ($Directory) {
        WriteLog "Файл $filePath оставлен на локальном диске и в метаданные на шаре не записан"
        return [PSCustomObject]@{ FileName = $fileName; Path = $filePath }
    }

    if (Test-SystemDb $Db) { return $null }

    # Метаданные и проверка цепочки
    try {
        $entry    = Get-BackupFileEntry $filePath
        $metadata = @(Read-Metadata $dir | Where-Object { $_.FileName -ne $entry.FileName })
        $problem  = Test-BackupChain -Metadata $metadata -Entry $entry -Db $Db
        Save-Metadata $dir (@($metadata) + $entry)
        WriteLog "Обновлены метаданные для файла: ${fileName}"
    } catch {
        $msg = "Ошибка записи метаданных бэкапа ${fileName} базы ${Db}. SQLManager не увидит этот файл, пока не будет запущен Build-BackupMetadata.ps1"
        WriteLog "${msg}`n$_"
        Send-Telegram 'PROBLEM' "${msg}: $($_.Exception.Message)"
        return $null
    }

    if ($problem) {
        WriteLog $problem.Message
        Send-Telegram $problem.Level $problem.Message
        if ($problem.NeedFull -and $Type -ne 'Full' -and $s.FullOnBrokenChain) {
            WriteLog "База ${Db}: запускается внеплановый полный бэкап, чтобы начать цепочку заново"
            $full = Invoke-DbBackup -Db $Db -Type Full -Reason 'внеплановый, после разрыва цепочки'
            if ($full) { Send-Telegram 'OK' "База ${Db}: внеплановый полный бэкап $($full.FileName) создан, цепочка начата заново." }
        }
    }
    return $entry
}

#endregion
