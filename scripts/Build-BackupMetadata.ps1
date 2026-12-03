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

    $removed = $metadata.Count - @($metadata | Where-Object { $_.FileName -in $backupFiles.Name }).Count
    Save-Metadata $BackupDir $newMeta
    Write-Host "Добавлено: $added, обновлено: $refreshed, удалено записей без файлов: $removed, ошибок чтения: $failed"
    Write-Host "Готово! backup_metadata.json актуален: $(Get-MetaFile $BackupDir)"
} finally {
    Exit-DbLock $lock
}
