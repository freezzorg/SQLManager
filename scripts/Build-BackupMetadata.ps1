#Requires -Version 7.0
####################################################################################################
# Сервисный скрипт: приводит backup_metadata.json в соответствие с файлами в каталоге бэкапов.
#   - добавляет записи для файлов без метаданных (читает заголовок бэкапа);
#   - удаляет записи о файлах, которых уже нет;
#   - приводит все записи к единому формату.
#
#   pwsh .\Build-BackupMetadata.ps1 -Db enterprise
#   pwsh .\Build-BackupMetadata.ps1 -Db enterprise -BackupDir "\\server\share\enterprise"
#   pwsh .\Build-BackupMetadata.ps1 -Db enterprise -RefreshForkInfo   # дописать ветки восстановления
#                                                                     # в старые записи (читает заголовки всех файлов)
# Каталог по умолчанию: BackupRoot из backup-settings.psd1 + имя базы.
####################################################################################################

Param (
    [string]$Db = '',
    [string]$BackupDir = '',
    [switch]$RefreshForkInfo
)

Import-Module DBATools -ErrorAction Stop
. (Join-Path $PSScriptRoot 'BackupCommon.ps1')
$null = Import-BackupSettings

if (-not $Db) {
    Write-Host 'Не указано имя базы!'
    exit 1
}
$Db = Resolve-DbName $Db
if (-not $BackupDir) { $BackupDir = Get-BackupDir $Db }

# Заголовки файлов читает SQL Server (RESTORE HEADERONLY) под учётной записью, от которой запущен скрипт.
# Нужны вход на сервер и право CREATE DATABASE (роль dbcreator или sysadmin); проверяем до начала работы.
$who = "$env:USERDOMAIN\$env:USERNAME"
try {
    $acc = @(Invoke-DbaQuery -SqlInstance $Settings.SqlInstance -Database master -EnableException -QueryTimeout 60 -Query `
        "SELECT SUSER_SNAME() AS LoginName, HAS_PERMS_BY_NAME(NULL, NULL, 'CREATE ANY DATABASE') AS CanCreate")[0]
} catch {
    Write-Host "Не удалось подключиться к $($Settings.SqlInstance) под учётной записью ${who}: $($_.Exception.Message)"
    Write-Host 'Запустите скрипт от учётной записи, у которой есть вход на этот SQL Server (например, служебной, от которой работают задания),'
    Write-Host "или создайте вход: CREATE LOGIN [$who] FROM WINDOWS; ALTER SERVER ROLE dbcreator ADD MEMBER [$who];"
    exit 1
}
if (-not $acc.CanCreate) {
    Write-Host "У входа $($acc.LoginName) на $($Settings.SqlInstance) нет права CREATE DATABASE: SQL Server не даст прочитать заголовки бэкапов."
    Write-Host "Добавьте вход в роль dbcreator: ALTER SERVER ROLE dbcreator ADD MEMBER [$($acc.LoginName)];"
    exit 1
}

$lock = Enter-DbLock $Db
try {
    $backupFiles = @(Get-ChildItem -LiteralPath $BackupDir -File | Where-Object { $_.Extension -in '.bak', '.diff', '.trn' })
    Write-Host "Найдено файлов бэкапов: $($backupFiles.Count)"

    $metadata = @(Read-Metadata $BackupDir)
    Write-Host "Записей в метаданных: $($metadata.Count)"

    $metaHash = @{}
    foreach ($entry in $metadata) { $metaHash[$entry.FileName] = $entry }

    $newMeta  = [System.Collections.Generic.List[object]]::new()
    $added = 0; $refreshed = 0; $failed = 0
    foreach ($file in $backupFiles) {
        $existing = $metaHash[$file.Name]
        $needRead = -not $existing -or ($RefreshForkInfo -and -not (Get-OptionalProperty $existing 'RecoveryForkID'))
        if (-not $needRead) { $newMeta.Add($existing); continue }
        try {
            $newMeta.Add((Get-BackupFileEntry $file.FullName))
            if ($existing) { $refreshed++ } else { $added++; Write-Host "Добавлены метаданные для файла: $($file.Name)" }
        } catch {
            $failed++
            Write-Host "Ошибка чтения заголовка файла $($file.Name): $_"
            if ($existing) { $newMeta.Add($existing) }
        }
    }

    $fileNames = [System.Collections.Generic.HashSet[string]]::new([string[]]@($backupFiles.Name), [StringComparer]::OrdinalIgnoreCase)
    $removed = @($metadata | Where-Object { -not $fileNames.Contains($_.FileName) }).Count
    Save-Metadata $BackupDir $newMeta
    Write-Host "Добавлено: $added, обновлено: $refreshed, удалено записей без файлов: $removed, ошибок чтения: $failed"
    Write-Host "Готово! backup_metadata.json актуален: $(Get-MetaFile $BackupDir)"
} finally {
    Exit-DbLock $lock
}
