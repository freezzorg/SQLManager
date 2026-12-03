# Контекст: удаление старых бэкапов 1С (MSSQL) в Backup.ps1

## Окружение
- Скрипт `Backup.ps1`, PowerShell 7, модуль DBATools.
- Сервер `MSSQL2\MSSQLSERVER`, бэкапы в `\\veeamsrv.kcep.local\backup$\mssql\<Db>` (для master/msdb — каталог `<Db>-mssql`).
- Лог: `c:\scripts\PS\1c-backup.log`. Метаданные: `<BackupDir>\backup_metadata.json` (только для пользовательских баз).
- Расписание по логам (база `enterprise`):
  - Full — воскресенье 23:00, с `-delete`;
  - Diff — пн–сб 23:30;
  - Log — каждый час в будни, каждые 2 часа в выходные.
  - master — ежедневно 22:00 (вс 18:00), с `-delete`.
- Хранение: enterprise — 90 дней, msdb — 40, master и остальные — 7.

## Состояние на 03.12.2026
- **master — работает.** `Remove-OldSystemBackups` удаляет по `LastWriteTime`. 27.11.2026 был первый запуск новой версии, за один проход удалены файлы с 11.08 по 19.11. Дальше удаляет корректно, остаются последние 7 файлов.
- **enterprise — не удаляется ничего.** В логе после full-бэкапов нет ни одной строки «Удалён файл» или «Файл не найден», только «Удаление старых бэкапов завершено».
  - По последнему запуску (29.11.2026 23:16:47) граница — 31.08.2026 ~23:16.
  - Должны удаляться полные бэкапы старше границы (например, `enterprise_20260830_*.bak`) вместе с их цепочками diff и trn, то есть всё до полного бэкапа 06.09.2026.

## Найденные ошибки

### 1. Поля метаданных не совпадают (главная причина)
`$newEntry` записывает `Type` и `Start`, а `Remove-OldBackups` читает `BackupType` и `BackupTime`. Эти поля всегда `$null`, поэтому условия ни разу не выполняются.

### 2. Значения типа
`Get-DbaBackupInformation`, когда читает заголовок файла, пишет в `Type` значения:
- `Database`
- `Database Differential`
- `Transaction Log`

а не `Full` / `Differential` / `Log`. Нужна нормализация. Старые записи в JSON уже содержат такие значения.

### 3. LSN сравниваются не с тем полем
- У diff и trn `DatabaseBackupLSN` = `CheckpointLSN` базового полного бэкапа.
- У полного бэкапа `DatabaseBackupLSN` указывает на предыдущий полный.

Сейчас код сравнивает `DatabaseBackupLSN` с `DatabaseBackupLSN`. Из-за этого удаляется цепочка на одну позицию раньше, а цепочка самого старого полного остаётся. Нужно сравнивать с `CheckpointLSN` старых полных бэкапов, исключая copy-only.

### 4. `Remove-OldSystemBackups`, блок catch
Внутри `catch` переменная `$_` содержит ошибку, поэтому `$($_.Name)` пустое. Нужно сохранить файл в переменную до `try`.

### 5. Мелочи
- `SendTelegramMessage` ничего не возвращает. Проверка `-ne 200` всегда истинна, поэтому всегда пишется «Не удалось отправить…».
- В вызове передаётся `[${SrvName}]`, хотя функция сама его добавляет, поэтому имя сервера дублируется.
- Telegram-токен захардкожен в скрипте. Стоит вынести (SecretManagement, переменная окружения или файл с ACL) и перевыпустить токен.

## Предлагаемое исправление

```powershell
function Get-NormType($e) {
    $t = if ($e.PSObject.Properties['BackupType']) { $e.BackupType } else { $e.Type }
    switch ($t) {
        { $_ -in 'Full','Database' }                      { 'Full' }
        { $_ -in 'Differential','Database Differential' } { 'Differential' }
        { $_ -in 'Log','Transaction Log' }                { 'Log' }
        default { $null }
    }
}

function Remove-OldBackups {
    param([array]$metadata, [datetime]$cutoffDate)

    $oldFull = @($metadata | Where-Object {
        (Get-NormType $_) -eq 'Full' -and ([datetime]$_.Start) -lt $cutoffDate
    })
    $oldBaseLSNs = @($oldFull | Where-Object { -not $_.IsCopyOnly } | ForEach-Object { $_.CheckpointLSN })

    $toRemove = @(foreach ($e in $metadata) {
        $t = Get-NormType $e
        if ($t -eq 'Full' -and ([datetime]$e.Start) -lt $cutoffDate) { $e.FileName }
        elseif ($t -in 'Differential','Log' -and $oldBaseLSNs -contains $e.DatabaseBackupLSN) { $e.FileName }
    })

    foreach ($file in $toRemove) {
        $filepath = Join-Path $BackupDir $file
        if (Test-Path $filepath) {
            try   { Remove-Item $filepath -Force -ErrorAction Stop; WriteLog "Удалён файл: ${file}" }
            catch { WriteLog "Ошибка удаления файла ${file}: ${_}" }
        } else { WriteLog "Файл не найден при удалении: ${file}" }
    }
    return $metadata | Where-Object { $toRemove -notcontains $_.FileName }
}
```

Что ещё поправить:
- В `$newEntry` добавить `BackupType = $type`, то есть параметр скрипта со значением Full/Differential/Log.
- В `Remove-OldSystemBackups`: `$f = $_; try { … } catch { WriteLog "Ошибка удаления файла $($f.Name): $_" }`.

## Что проверить до включения
1. Посмотреть фактический `backup_metadata.json`:
   - какие значения в `Type`;
   - есть ли `Start`, и в каком формате дата после ConvertFrom-Json;
   - сколько записей.
2. Убедиться, что в JSON есть записи по всем файлам на шаре. Файлы, которых нет в метаданных (например, созданные до появления метаданных), этот механизм не удалит никогда. Для них, возможно, нужна отдельная зачистка по имени или по `LastWriteTime`.
3. Первый запуск сделать как dry-run: `Remove-Item -WhatIf` или только `WriteLog`. Ожидается удаление всего, что старше 06.09.2026.
4. Убедиться, что после зачистки остаётся хотя бы один полный бэкап с полной цепочкой.
5. Если нужно, переписать `Save-Metadata` атомарно (запись во временный файл, затем переименование), чтобы не повредить JSON при параллельном запуске Log и Full.

## Открытые вопросы
- Как запускается скрипт: Планировщик заданий или SQL Agent? Пересекаются ли запуски Log и Full/Diff? 22:00 и 23:00 стоят рядом.
- Нужна ли отдельная очистка для msdb: в логе стоит 31 день, в скрипте 40. Лог был от старой версии.

## Итог (03.12.2026)
- Причина разрывов: рабочую базу восстанавливали из полных бэкапов на диске E:, сделанных не скриптом
  (31.12.2025 и 12.10.2026 00:01, см. msdb.dbo.restorehistory). Неделя 12–18.10.2026 невосстановима:
  её базовый полный бэкап `e:\MSSQL\Backup\202610112345.bak` удалён.
- Скрипты переписаны (см. README.md): общий модуль BackupCommon.ps1, настройки в backup-settings.psd1,
  удаление по времени с якорем (-DryRun), проверка цепочки после каждого бэкапа, Restore-Production.ps1.
- SQLManager: подбор цепочки по LSN с учётом веток восстановления, STOPAT, пометка недоступных моментов.
