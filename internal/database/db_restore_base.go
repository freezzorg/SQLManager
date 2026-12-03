package database

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	_ "github.com/denisenkom/go-mssqldb"
	"github.com/freezzorg/SQLManager/internal/logging"
	"github.com/freezzorg/SQLManager/internal/utils"
)

// GetRestoreSequence - Определяет последовательность бэкапов для восстановления на указанный момент времени
// (restoreTime == nil - на самый поздний доступный момент).
func GetRestoreSequence(baseName string, restoreTime *time.Time, smbSharePath string) (*RestorePlan, error) {
	// 1. Проверяем и монтируем SMB-шару при необходимости
	if err := utils.EnsureSMBMounted(smbSharePath); err != nil {
		return nil, fmt.Errorf("не удалось смонтировать SMB-шару %s: %w", smbSharePath, err)
	}

	backupDir := filepath.Join(smbSharePath, baseName)
	entries, err := LoadBackupMetadata(backupDir)
	if err != nil {
		return nil, err
	}
	if len(entries) == 0 {
		return nil, fmt.Errorf("не найдено бэкапов для базы данных: %s", baseName)
	}

	// 2. Подбираем цепочку: полный -> дифференциальный -> непрерывные по LSN журналы
	plan, err := BuildRestorePlan(entries, restoreTime)
	if err != nil {
		return nil, err
	}

	// 3. Проверяем, что все файлы цепочки на месте
	var missing []string
	for _, b := range plan.Chain {
		if _, err := os.Stat(filepath.Join(backupDir, b.FileName)); err != nil {
			missing = append(missing, b.FileName)
		}
	}
	if len(missing) > 0 {
		return nil, fmt.Errorf("в каталоге %s нет файлов цепочки восстановления: %s", backupDir, strings.Join(missing, ", "))
	}

	var chainFileNames []string
	for _, backup := range plan.Chain {
		chainFileNames = append(chainFileNames, backup.FileName)
	}
	logging.LogDebug(fmt.Sprintf("Цепочка восстановления для базы %s на %s: %v", baseName,
		plan.RestorePoint.Format("2006-01-02 15:04:05"), chainFileNames))

	return plan, nil
}

// buildMoveClause формирует MOVE для всех файлов базы: каждый файл получает своё имя
func buildMoveClause(logicalFiles []BackupLogicalFile, newDBName, restorePath string) string {
	var moveParts []string
	dataN, logN := 0, 0
	for _, logicalFile := range logicalFiles {
		var physicalFileName string
		switch logicalFile.Type {
		case "DATA":
			if dataN == 0 {
				physicalFileName = fmt.Sprintf("%s.mdf", newDBName)
			} else {
				physicalFileName = fmt.Sprintf("%s_%d.ndf", newDBName, dataN)
			}
			dataN++
		case "LOG":
			if logN == 0 {
				physicalFileName = fmt.Sprintf("%s_log.ldf", newDBName)
			} else {
				physicalFileName = fmt.Sprintf("%s_log_%d.ldf", newDBName, logN)
			}
			logN++
		default:
			continue
		}
		physicalPath := filepath.Join(restorePath, physicalFileName)
		moveParts = append(moveParts, fmt.Sprintf("MOVE N'%s' TO N'%s'",
			strings.ReplaceAll(logicalFile.LogicalName, "'", "''"), physicalPath))
	}
	return strings.Join(moveParts, ", ")
}

// StartRestore - Запускает асинхронный процесс восстановления базы данных
func StartRestore(db *sql.DB, backupBaseName, newDBName string, restoreTime *time.Time, smbSharePath, restorePath string) (*RestorePlan, error) {
	// Подбираем цепочку до любых действий с базой: если восстановление невозможно,
	// пользователь сразу получит ошибку с ближайшим доступным моментом.
	plan, err := GetRestoreSequence(backupBaseName, restoreTime, smbSharePath)
	if err != nil {
		return nil, err
	}

	// Проверяем, существует ли база данных на сервере
	dbExists, err := checkDatabaseExists(db, newDBName)
	if err != nil {
		return nil, fmt.Errorf("ошибка проверки существования базы данных '%s': %w", newDBName, err)
	}
	
	// Если база существует, переводим её в однопользовательский режим перед восстановлением
	if dbExists {
		if err := SetSingleUserMode(db, newDBName); err != nil {
			return nil, fmt.Errorf("ошибка перевода базы '%s' в однопользовательский режим перед восстановлением: %w", newDBName, err)
		}
	}
	
	// Инициализация прогресса восстановления
	// Создаем контекст для отмены операции восстановления
	ctx, cancel := context.WithCancel(context.Background())

	RestoreProgressesMutex.Lock()
	RestoreProgresses[newDBName] = &RestoreProgress{
		Status:      "pending",
		StartTime:   time.Now(),
		TotalFiles:  len(plan.Chain),
		CurrentFile: "Инициализация...",
		Stage:       "Подготовка к восстановлению",
		CancelFunc:  cancel, // Сохраняем функцию отмены
	}
	RestoreProgressesMutex.Unlock()

	// Используем горутину, чтобы не блокировать обработчик HTTP-запросов
	go func(ctx context.Context, cancel context.CancelFunc) { // Передаем контекст и функцию отмены
		defer cancel() // Гарантируем вызов cancel при завершении горутины

		if restoreTime != nil {
			logging.LogWebInfo(fmt.Sprintf("Начато асинхронное восстановление базы '%s' из бэкапа '%s' на %s", newDBName, backupBaseName, restoreTime.Format("2006-01-02 15:04:05")))
			logging.LogDebug(fmt.Sprintf("Желаемое время восстановления (PIRT): %s", restoreTime.Format("2006-01-02 15:04:05")))
		} else {
			logging.LogWebInfo(fmt.Sprintf("Начато асинхронное восстановление базы '%s' из бэкапа '%s'.", newDBName, backupBaseName))
		}

		// Обновляем статус на "in_progress"
		RestoreProgressesMutex.Lock()
		progress := RestoreProgresses[newDBName]
		if progress != nil {
			progress.Status = "in_progress"
		}
		RestoreProgressesMutex.Unlock()

		// 1. Последовательность бэкапов подобрана заранее
		filesToRestore := plan.Chain
		logging.LogWebInfo(fmt.Sprintf("База '%s' будет восстановлена на %s, файлов в цепочке: %d",
			newDBName, plan.RestorePoint.Format("02.01.2006 15:04:05"), len(filesToRestore)))

		// Обновляем общее количество файлов
		RestoreProgressesMutex.Lock()
		if progress != nil {
			progress.TotalFiles = len(filesToRestore)
			progress.fileSizes = chainFileSizes(filepath.Join(smbSharePath, backupBaseName), filesToRestore)
			progress.Stage = "Чтение списка файлов базы из бэкапа"
		}
		RestoreProgressesMutex.Unlock()

		// 2. Определение первого файла и логических имен
		// Используем FileName из BackupMetadata
		startFile := filesToRestore[0]
		
		// Получаем логические имена файлов из первого файла в цепочке (startFile)
		backupFilePath := filepath.Join(smbSharePath, backupBaseName, startFile.FileName)
		logicalFiles, err := GetBackupLogicalFiles(db, backupFilePath)
		if err != nil {
			logging.LogError(fmt.Sprintf("Ошибка получения логических имен файлов бэкапа для %s: %v", backupBaseName, err))
			RestoreProgressesMutex.Lock()
			if progress != nil {
				progress.Status = "failed"
				progress.Error = err.Error()
				progress.EndTime = time.Now()
			}
			RestoreProgressesMutex.Unlock()
			return
		}
		logging.LogDebug(fmt.Sprintf("Успешно получены логические имена файлов из бэкапа: %+v", logicalFiles))

		// 3. Формируем MOVE-часть команды RESTORE
		moveClause := buildMoveClause(logicalFiles, newDBName, restorePath)

		// 4. Выполнение восстановления
		for i, file := range filesToRestore {
			// Проверяем контекст на отмену перед каждым шагом восстановления
			select {
			case <-ctx.Done():
				logging.LogError(fmt.Sprintf("Восстановление базы '%s' отменено пользователем.", newDBName))
				RestoreProgressesMutex.Lock()
				if progress != nil {
					progress.Status = "cancelled"
					progress.Error = "Отменено пользователем"
					progress.EndTime = time.Now()
				}
				RestoreProgressesMutex.Unlock()
				// Горутина восстановления просто завершается, удаление БД будет выполнено в cancelRestoreProcess
				// Не пытаемся перевести в EMERGENCY или удалять здесь.
				return
			default:
				// Продолжаем, если контекст не отменен
			}

			// Обновляем прогресс перед выполнением каждого RESTORE
			RestoreProgressesMutex.Lock()
			if progress != nil {
				progress.CompletedFiles = i
				progress.CurrentFile = filepath.Base(file.FileName)
				progress.Stage = fmt.Sprintf("Восстановление файла %d из %d: %s", i+1, len(filesToRestore), restoreStepTitle(file.Type))
				if p := progress.overallPercent(i, 0); p > progress.Percentage {
					progress.Percentage = p
				}
			}
			RestoreProgressesMutex.Unlock()

			isFirstFile := i == 0
			isLastFile := i == len(filesToRestore)-1
			var restoreQuery string
			
			var recoveryOption string
			// file.Position больше не доступен, так как мы используем BackupMetadata
			// Предполагаем, что каждый файл содержит один бэкап на позиции 1
			filePositionClause := ", FILE = 1"
			
			if isLastFile {
				recoveryOption = "RECOVERY"
				// Восстановление на момент времени внутри последнего журнала
				if plan.StopAt != nil && file.Type == BackupTypeLog {
					recoveryOption = fmt.Sprintf("RECOVERY, STOPAT = N'%s'", plan.StopAt.Format("2006-01-02T15:04:05"))
				}
				logging.LogDebug(fmt.Sprintf("Последний файл в цепочке, используется %s.", recoveryOption))
			} else {
				recoveryOption = "NORECOVERY"
				logging.LogDebug(fmt.Sprintf("Промежуточный файл в цепочке, используется NORECOVERY. Тип: %s", file.Type))
			}
			
			// Формирование команды RESTORE
			// Создаем полный путь к файлу бэкапа через smbSharePath
			backupFilePath := filepath.Join(smbSharePath, backupBaseName, file.FileName)
			
			if isFirstFile {
				// Первый файл (FULL/DIFF) использует MOVE и REPLACE
				restoreQuery = fmt.Sprintf("RESTORE DATABASE [%s] FROM DISK = N'%s' WITH %s, REPLACE%s, %s, STATS = 10", newDBName, backupFilePath, moveClause, filePositionClause, recoveryOption)
			} else {
				// Последующие файлы (DIFF/TRN). MOVE не нужен.
				switch file.Type {
				case BackupTypeLog:
					// LOG бэкап. 
					restoreQuery = fmt.Sprintf("RESTORE LOG [%s] FROM DISK = N'%s' WITH %s%s, STATS = 10", newDBName, backupFilePath, recoveryOption, filePositionClause)
				case BackupTypeDiff:
					// Дифференциальный бэкап. Используем RESTORE DATABASE
					restoreQuery = fmt.Sprintf("RESTORE DATABASE [%s] FROM DISK = N'%s' WITH %s%s, STATS = 10", newDBName, backupFilePath, recoveryOption, filePositionClause)
				default: // FULL, если он не первый
					// Используем RESTORE DATABASE
					restoreQuery = fmt.Sprintf("RESTORE DATABASE [%s] FROM DISK = N'%s' WITH %s%s, STATS = 10", newDBName, backupFilePath, recoveryOption, filePositionClause)
				}
			}
			
			logging.LogDebug(fmt.Sprintf("Выполнение RESTORE (%d/%d): %s", i+1, len(filesToRestore), restoreQuery))
			
			if _, err := db.Exec(restoreQuery); err != nil {
				logging.LogError(fmt.Sprintf("Ошибка RESTORE для %s (файл: %s): %s", newDBName, backupFilePath, describeSQLError(err)))
				logging.LogWebError(fmt.Sprintf("Ошибка восстановления базы '%s' на файле %s: %s", newDBName, filepath.Base(file.FileName), describeSQLError(err)))
				// Обновляем статус на "failed", удаление БД будет выполнено в cancelRestoreProcess
				RestoreProgressesMutex.Lock()
				if progress != nil {
					progress.Status = "failed"
					progress.Error = describeSQLError(err)
					progress.EndTime = time.Now()
				}
				RestoreProgressesMutex.Unlock()
				return
			}
		}
		
		logging.LogInfo(fmt.Sprintf("Процесс восстановления базы данных '%s' завершен.", newDBName))
		logging.LogWebInfo(fmt.Sprintf("Восстановление базы '%s' успешно завершено", newDBName))
		
		// Переводим базу данных на модель простого восстановления
		RestoreProgressesMutex.Lock()
		if progress != nil {
			progress.CompletedFiles = progress.TotalFiles
			progress.Percentage = 99
			progress.Stage = "Завершение: перевод в модель SIMPLE и многопользовательский режим"
		}
		RestoreProgressesMutex.Unlock()

		alterRecoveryModelQuery := fmt.Sprintf("ALTER DATABASE [%s] SET RECOVERY SIMPLE", newDBName)
		if _, err := db.Exec(alterRecoveryModelQuery); err != nil {
			logging.LogError(fmt.Sprintf("Ошибка при изменении модели восстановления для базы '%s': %v", newDBName, err))
			logging.LogWebError(fmt.Sprintf("Ошибка изменения модели восстановления для базы '%s': %v", newDBName, err))
			// Обновляем статус на "failed", несмотря на успешное восстановление
			RestoreProgressesMutex.Lock()
			if progress != nil {
				progress.Status = "failed"
				progress.Error = fmt.Sprintf("Ошибка изменения модели восстановления: %v", err)
				progress.EndTime = time.Now()
			}
			RestoreProgressesMutex.Unlock()
			return
		}
		
		logging.LogInfo(fmt.Sprintf("Модель восстановления для базы данных '%s' изменена на SIMPLE.", newDBName))
		
		// Переводим базу в многопользовательский режим после завершения восстановления
	if err := SetMultiUserMode(db, newDBName); err != nil {
			logging.LogError(fmt.Sprintf("Ошибка перевода базы '%s' в многопользовательский режим после восстановления: %v", newDBName, err))
			logging.LogWebError(fmt.Sprintf("Ошибка перевода базы '%s' в многопользовательский режим после восстановления: %v", newDBName, err))
			// Обновляем статус на "failed", несмотря на успешное восстановление
			RestoreProgressesMutex.Lock()
			if progress != nil {
				progress.Status = "failed"
				progress.Error = fmt.Sprintf("Ошибка перевода в многопользовательский режим: %v", err)
				progress.EndTime = time.Now()
			}
			RestoreProgressesMutex.Unlock()
			return
	}
		
		RestoreProgressesMutex.Lock()
		if progress != nil {
			progress.Status = "completed"
			progress.CompletedFiles = progress.TotalFiles // Все файлы завершены
			progress.Percentage = 100
			progress.Stage = "Восстановление завершено"
			progress.EndTime = time.Now()
		}
	RestoreProgressesMutex.Unlock()

	}(ctx, cancel) // Передаем контекст и функцию отмены в горутину

	return plan, nil
}

// GetRestoreProgress - Возвращает снимок прогресса восстановления для указанной БД.
// Пока идёт RESTORE, процент внутри текущего файла берётся из sys.dm_exec_requests,
// поэтому общий процент растёт непрерывно, а не скачками после каждого файла.
func GetRestoreProgress(db *sql.DB, dbName string) *RestoreProgress {
	RestoreProgressesMutex.Lock()
	progress, ok := RestoreProgresses[dbName]
	inRestore := ok && progress.Status == "in_progress" && progress.CompletedFiles < progress.TotalFiles &&
		progress.CurrentFile != "Инициализация..."
	RestoreProgressesMutex.Unlock()
	if !ok {
		return nil
	}

	if inRestore && db != nil {
		if filePercent, _, found := currentCommandPercent(db, "RESTORE", dbName); found {
			RestoreProgressesMutex.Lock()
			if p := progress.overallPercent(progress.CompletedFiles, filePercent); p > progress.Percentage && p < 100 {
				progress.Percentage = p
			}
			RestoreProgressesMutex.Unlock()
		}
	}

	RestoreProgressesMutex.Lock()
	defer RestoreProgressesMutex.Unlock()
	snapshot := *progress
	snapshot.CancelFunc = nil
	snapshot.fileSizes = nil
	snapshot.ElapsedSeconds = elapsedSeconds(progress.StartTime, progress.EndTime)
	return &snapshot
}

// chainFileSizes - размеры файлов цепочки (вес файла в общем прогрессе); недоступный файл весит 1 байт
func chainFileSizes(backupDir string, chain []BackupMetadata) []int64 {
	sizes := make([]int64, len(chain))
	for i, b := range chain {
		sizes[i] = 1
		if fi, err := os.Stat(filepath.Join(backupDir, b.FileName)); err == nil && fi.Size() > 0 {
			sizes[i] = fi.Size()
		}
	}
	return sizes
}

// restoreStepTitle - название шага для пользователя
func restoreStepTitle(backupType string) string {
	switch backupType {
	case BackupTypeFull:
		return "полный бэкап"
	case BackupTypeDiff:
		return "дифференциальный бэкап"
	case BackupTypeLog:
		return "журнал транзакций"
	}
	return backupType
}

// CancelRestoreProcess - Отмена восстановления
func CancelRestoreProcess(db *sql.DB, dbName string) error {
	RestoreProgressesMutex.Lock()
	progress, exists := RestoreProgresses[dbName]
	RestoreProgressesMutex.Unlock()

	if !exists {
		return fmt.Errorf("восстановление базы '%s' не найдено", dbName)
	}

	switch progress.Status {
	case "failed", "cancelled":
		delete(RestoreProgresses, dbName)
		return DeleteDatabase(db, dbName)
	case "completed":
		// При успешном завершении не удаляем базу, а просто удаляем запись о процессе
		delete(RestoreProgresses, dbName)
	return nil
	}

	if progress.CancelFunc != nil {
		progress.CancelFunc()
	} else {
		return fmt.Errorf("невозможно отменить восстановление для базы '%s': CancelFunc не установлен", dbName)
	}

	// Сразу пытаемся убить сессии и удалить базу, без таймаута и ожидания
	if err := KillRestoreSession(db, dbName); err != nil {
	}
	
	delete(RestoreProgresses, dbName)
	return DeleteDatabase(db, dbName)
}

// KillRestoreSession - Находит и завершает активные сессии восстановления для указанной БД
func KillRestoreSession(db *sql.DB, dbName string) error {
	query := `
		SELECT r.session_id, t.text
		FROM sys.dm_exec_requests r
		CROSS APPLY sys.dm_exec_sql_text(r.sql_handle) t
		WHERE r.command LIKE '%RESTORE%'
		   OR r.status = 'suspended';
	`
	
	rows, err := db.Query(query)
	if err != nil {
		return fmt.Errorf("ошибка при запросе активных сессий восстановления для БД '%s': %w", dbName, err)
	}
	defer rows.Close()

	var sessionIDsToKill []int
	for rows.Next() {
		var sessionID int
		var commandText sql.NullString
		if err := rows.Scan(&sessionID, &commandText); err != nil {
			continue
		}

		// Проверяем, содержит ли текст команды имя целевой базы данных
		if commandText.Valid && strings.Contains(commandText.String, fmt.Sprintf("DATABASE [%s]", dbName)) {
			sessionIDsToKill = append(sessionIDsToKill, sessionID)
	}
	}

	if len(sessionIDsToKill) == 0 {
		return nil
	}

	for _, sid := range sessionIDsToKill {
		killQuery := fmt.Sprintf("KILL %d", sid)
		if _, err := db.Exec(killQuery); err != nil {
			// Продолжаем, чтобы попытаться убить другие сессии
		}
	}

	return nil
}
