package handlers

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/freezzorg/SQLManager/internal/config"
	"github.com/freezzorg/SQLManager/internal/database"
	"github.com/freezzorg/SQLManager/internal/logging"
	"github.com/freezzorg/SQLManager/internal/utils"
)

// Структура для запроса на восстановление, согласованная с фронтендом
type RestoreRequest struct {
	BackupBaseName  string `json:"backupBaseName"`  // Имя директории бэкапа (например, "Edelweis")
	NewDBName       string `json:"newDbName"`       // Имя новой/восстанавливаемой базы
	RestoreDateTime string `json:"restoreDateTime"` // Дата и время для PIRT (DD.MM.YYYY HH:MM:SS)
}

// Структура для запроса на бэкап
type BackupRequest struct {
    DBName string `json:"dbName"` // Имя базы данных для бэкапа
}

// AppHandlers - Структура для хранения зависимостей обработчиков, таких как *sql.DB
type AppHandlers struct {
	DB       *sql.DB
	AppConfig *config.Config
}

// Middleware для проверки IP-адреса клиента
func (h *AppHandlers) AuthMiddleware(next http.HandlerFunc) http.HandlerFunc {
    return func(w http.ResponseWriter, r *http.Request) {
        remoteAddr := r.RemoteAddr
        ip, _, err := net.SplitHostPort(remoteAddr)
        if err != nil {
            // Если не удалось распарсить адрес, берем его как есть (например, из прокси)
            ip = remoteAddr
        }

        // Проверка IP в белом списке
        isAllowed := false
        for _, allowed := range h.AppConfig.Whitelist {
            if allowed == ip {
                isAllowed = true
                break
            }
        }

        if !isAllowed {
            logging.LogWebError(fmt.Sprintf("Доступ запрещен для клиента: %s", ip))
            http.Error(w, "Доступ запрещен. Ваш IP/хост не в белом списке.", http.StatusForbidden)
            return
        }

        // Продолжаем выполнение, если разрешено
        next.ServeHTTP(w, r)
    }
}

// Вспомогательная функция для получения списка имен директорий (названий баз)
func (h *AppHandlers) getBackupBaseNames(root string, blacklist []string) ([]config.BackupFile, error) {
    var baseNames []config.BackupFile
    entries, err := os.ReadDir(root)
    if err != nil {
        return nil, fmt.Errorf("ошибка чтения каталога бэкапов %s: %w", root, err)
    }

    for _, entry := range entries {
        if entry.IsDir() {
            dirName := entry.Name()
            // Проверка на черный список
            isBlacklisted := false
            for _, blName := range blacklist {
                if strings.Contains(dirName, blName) {
                    isBlacklisted = true
                    logging.LogDebug(fmt.Sprintf("Директория бэкапа '%s' находится в черном списке и будет пропущена.", dirName))
                    break
                }
            }
            if isBlacklisted {
                continue
            }
            logging.LogDebug(fmt.Sprintf("Добавлена директория бэкапа: '%s'", dirName)) 
            baseNames = append(baseNames, config.BackupFile{BaseName: dirName})
        }
    }
    return baseNames, nil
}

// API для получения списка баз данных
func (h *AppHandlers) HandleGetDatabases(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "Метод не поддерживается", http.StatusMethodNotAllowed)
	return
	}

	databases, err := database.GetDatabases(h.DB)
	if err != nil {
		logging.LogWebError(fmt.Sprintf("Не удалось получить список баз данных: %v", err))
		http.Error(w, "Ошибка сервера при получении списка баз данных", http.StatusInternalServerError)
	return
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(databases)
}

// API для удаления базы данных
func (h *AppHandlers) HandleDeleteDatabase(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodDelete {
		http.Error(w, "Метод не поддерживается", http.StatusMethodNotAllowed)
		return
	}

	dbName := r.URL.Query().Get("name")
	if dbName == "" {
		http.Error(w, "Имя базы данных не указано.", http.StatusBadRequest)
		return
	}
	// Валидация dbName
	if !h.isValidDBName(dbName) {
		logging.LogWebError(fmt.Sprintf("Недопустимое имя базы данных: %s", dbName))
		http.Error(w, "Недопустимое имя базы данных.", http.StatusBadRequest)
		return
	}

	if err := database.DeleteDatabase(h.DB, dbName); err != nil {
		logging.LogWebError(fmt.Sprintf("Не удалось удалить базу данных %s: %v", dbName, err))
		http.Error(w, fmt.Sprintf("Ошибка удаления базы данных: %v", err), http.StatusInternalServerError)
		return
	}

	w.WriteHeader(http.StatusOK)
	// Сообщение об успешном удалении теперь генерируется внутри функции DeleteDatabase
	json.NewEncoder(w).Encode(map[string]string{"message": fmt.Sprintf("База данных '%s' успешно удалена.", dbName)})
}

// API для получения списка бэкапов (директорий)
func (h *AppHandlers) HandleGetBackups(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "Метод не поддерживается", http.StatusMethodNotAllowed)
		return
	}

	mountPoint := h.AppConfig.SMBShare.LocalMountPoint
	
	// Проверяем и монтируем SMB-шару при необходимости
	if err := utils.EnsureSMBMounted(mountPoint); err != nil {
		logging.LogWebError(fmt.Sprintf("Не удалось смонтировать SMB-шару %s: %v", mountPoint, err))
		http.Error(w, "Точка монтирования SMB-шары недоступна и не удалось смонтировать.", http.StatusInternalServerError)
		return
	}

	// Получаем список директорий (базовых имен бэкапов)
	baseNames, err := h.getBackupBaseNames(mountPoint, h.AppConfig.App.BackupBlacklist)
	if err != nil {
	logging.LogWebError(fmt.Sprintf("Не удалось получить список бэкапов: %v", err))
		http.Error(w, "Ошибка сервера при получении списка бэкапов", http.StatusInternalServerError)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(baseNames)
}

// API для запуска восстановления базы данных
func (h *AppHandlers) HandleStartRestore(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "Метод не поддерживается", http.StatusMethodNotAllowed)
		return
	}

	var req RestoreRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, "Неверный формат запроса: "+err.Error(), http.StatusBadRequest)
		return
	}

	if req.BackupBaseName == "" || req.NewDBName == "" {
		http.Error(w, "Не указано имя бэкапа или имя восстанавливаемой базы.", http.StatusBadRequest)
		return
	}
	// Валидация имен
	if !h.isValidDBName(req.NewDBName) {
		logging.LogWebError(fmt.Sprintf("Недопустимое имя новой базы данных: %s", req.NewDBName))
		http.Error(w, "Недопустимое имя новой базы данных.", http.StatusBadRequest)
		return
	}
	if !h.isValidBackupBaseName(req.BackupBaseName) {
		logging.LogWebError(fmt.Sprintf("Недопустимое имя базового бэкапа: %s", req.BackupBaseName))
		http.Error(w, "Недопустимое имя базового бэкапа.", http.StatusBadRequest)
		return
	}

	// Тестовую базу не стоит называть именем рабочей (каталог бэкапов с таким именем есть на шаре)
	if fi, err := os.Stat(filepath.Join(h.AppConfig.SMBShare.LocalMountPoint, req.NewDBName)); err == nil && fi.IsDir() {
		logging.LogWebInfo(fmt.Sprintf("ВНИМАНИЕ: база '%s' восстанавливается под именем рабочей базы. Тестовые базы лучше называть иначе (например, '%s_test').", req.NewDBName, req.NewDBName))
	}

	var restoreTime *time.Time
	if req.RestoreDateTime != "" {
		t, err := parseRestoreDateTime(req.RestoreDateTime)
		if err != nil {
			logging.LogWebError(fmt.Sprintf("Ошибка парсинга времени восстановления %s: %v", req.RestoreDateTime, err))
			http.Error(w, fmt.Sprintf("Неверный формат даты/времени. Ожидается: YYYY-MM-DD HH:MM:SS. Ошибка: %v", err), http.StatusBadRequest)
			return
		}
		restoreTime = &t
	}

	plan, err := database.StartRestore(h.DB, req.BackupBaseName, req.NewDBName, restoreTime, h.AppConfig.SMBShare.LocalMountPoint, h.AppConfig.MSSQL.RestorePath)
	if err != nil {
		logging.LogWebError(fmt.Sprintf("Не удалось начать восстановление базы данных %s: %v", req.NewDBName, err))
		status := http.StatusInternalServerError
		var chainErr *database.ChainBreakError
		if errors.As(err, &chainErr) {
			status = http.StatusUnprocessableEntity
		}
		http.Error(w, fmt.Sprintf("Ошибка запуска восстановления: %v", err), status)
		return
	}

	w.WriteHeader(http.StatusOK)
	json.NewEncoder(w).Encode(map[string]string{
		"message":      fmt.Sprintf("Восстановление базы данных '%s' из бэкапа '%s' запущено.", req.NewDBName, req.BackupBaseName),
		"restorePoint": plan.RestorePoint.Format("2006-01-02T15:04:05"),
	})
}

// API для запуска создания бэкапа базы данных
func (h *AppHandlers) HandleStartBackup(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "Метод не поддерживается", http.StatusMethodNotAllowed)
		return
	}

	var req BackupRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, "Неверный формат запроса: "+err.Error(), http.StatusBadRequest)
		return
	}

	if req.DBName == "" {
		http.Error(w, "Не указано имя базы данных для бэкапа.", http.StatusBadRequest)
		return
	}
	// Валидация dbName
	if !h.isValidDBName(req.DBName) {
		logging.LogWebError(fmt.Sprintf("Недопустимое имя базы данных для бэкапа: %s", req.DBName))
		http.Error(w, "Недопустимое имя базы данных для бэкапа.", http.StatusBadRequest)
		return
	}

	if err := database.StartBackup(h.DB, req.DBName, h.AppConfig.SMBShare.LocalMountPoint, h.AppConfig.App.OwnBackupSuffix); err != nil {
		logging.LogWebError(fmt.Sprintf("Не удалось начать создание бэкапа базы данных %s: %v", req.DBName, err))
		http.Error(w, fmt.Sprintf("Ошибка запуска создания бэкапа: %v", err), http.StatusInternalServerError)
		return
	}

	w.WriteHeader(http.StatusOK)
	json.NewEncoder(w).Encode(map[string]string{"message": fmt.Sprintf("Создание бэкапа базы данных '%s' запущено.", req.DBName)})
}

// API для отмены восстановления базы данных (УДАЛЕНИЕ БД)
func (h *AppHandlers) HandleCancelRestoreProcess(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "Метод не поддерживается", http.StatusMethodNotAllowed)
		return
	}

	dbName := r.URL.Query().Get("name")
	if dbName == "" {
		http.Error(w, "Имя базы данных не указано.", http.StatusBadRequest)
		return
	}
	// Валидация dbName
	if !h.isValidDBName(dbName) {
		logging.LogWebError(fmt.Sprintf("Недопустимое имя базы данных для отмены восстановления: %s", dbName))
		http.Error(w, "Недопустимое имя базы данных.", http.StatusBadRequest)
	return
	}

	if err := database.CancelRestoreProcess(h.DB, dbName); err != nil {
		logging.LogWebError(fmt.Sprintf("Не удалось отменить восстановление (удалить БД %s): %v", dbName, err))
		http.Error(w, fmt.Sprintf("Ошибка отмены восстановления: %v", err), http.StatusInternalServerError)
		return
	}

	w.WriteHeader(http.StatusOK)
	logging.LogWebInfo(fmt.Sprintf("Восстановление базы данных '%s' отменено (БД удалена).", dbName))
	json.NewEncoder(w).Encode(map[string]string{"message": fmt.Sprintf("Восстановление базы данных '%s' отменено (БД удалена).", dbName)})
}

// API для получения прогресса восстановления конкретной базы данных
func (h *AppHandlers) HandleGetRestoreProgress(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "Метод не поддерживается", http.StatusMethodNotAllowed)
		return
	}

	dbName := r.URL.Query().Get("name")
	if dbName == "" {
		http.Error(w, "Имя базы данных не указано.", http.StatusBadRequest)
		return
	}
	// Валидация dbName
	if !h.isValidDBName(dbName) {
		logging.LogWebError(fmt.Sprintf("Недопустимое имя базы данных для получения прогресса восстановления: %s", dbName))
		http.Error(w, "Недопустимое имя базы данных.", http.StatusBadRequest)
		return
	}

	progress := database.GetRestoreProgress(h.DB, dbName)
	if progress == nil {
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(&database.RestoreProgress{Status: "not_found"})
		return
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(progress)
}

// API для получения прогресса создания бэкапа конкретной базы данных
func (h *AppHandlers) HandleGetBackupProgress(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "Метод не поддерживается", http.StatusMethodNotAllowed)
		return
	}

	dbName := r.URL.Query().Get("name")
	if dbName == "" {
		http.Error(w, "Имя базы данных не указано.", http.StatusBadRequest)
		return
	}
	// Валидация dbName
	if !h.isValidDBName(dbName) {
		logging.LogWebError(fmt.Sprintf("Недопустимое имя базы данных для получения прогресса бэкапа: %s", dbName))
		http.Error(w, "Недопустимое имя базы данных.", http.StatusBadRequest)
		return
	}

	progress := database.GetBackupProgress(h.DB, dbName)
	if progress == nil {
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(&database.BackupProgress{Status: "not_found"})
		return
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(progress)
}

// API для получения краткого лога
func (h *AppHandlers) HandleGetLog(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "Метод не поддерживается", http.StatusMethodNotAllowed)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	logEntries := logging.GetFullHistoryLog()
	json.NewEncoder(w).Encode(logEntries)
}

// API для получения метаданных бэкапа
func (h *AppHandlers) HandleGetBackupMetadata(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "Метод не поддерживается", http.StatusMethodNotAllowed)
		return
	}

	backupBaseName := r.URL.Query().Get("name")
	if backupBaseName == "" {
		http.Error(w, "Имя базы бэкапа не указано.", http.StatusBadRequest)
		return
	}
	// Валидация backupBaseName
	if !h.isValidBackupBaseName(backupBaseName) {
		logging.LogWebError(fmt.Sprintf("Недопустимое имя базы бэкапа: %s", backupBaseName))
		http.Error(w, "Недопустимое имя базы бэкапа.", http.StatusBadRequest)
		return
	}

	mountPoint := h.AppConfig.SMBShare.LocalMountPoint
	
	// Проверяем и монтируем SMB-шару при необходимости
	if err := utils.EnsureSMBMounted(mountPoint); err != nil {
		logging.LogWebError(fmt.Sprintf("Не удалось смонтировать SMB-шару %s: %v", mountPoint, err))
		http.Error(w, "Точка монтирования SMB-шары недоступна и не удалось смонтировать.", http.StatusInternalServerError)
		return
	}

	// Читаем метаданные и помечаем моменты, на которые восстановить базу нельзя (разрыв цепочки)
	backupDir := filepath.Join(mountPoint, backupBaseName)
	if _, err := os.Stat(filepath.Join(backupDir, "backup_metadata.json")); os.IsNotExist(err) {
		http.Error(w, fmt.Sprintf("Файл метаданных в каталоге %s не найден", backupDir), http.StatusNotFound)
		return
	}
	entries, err := database.LoadBackupMetadata(backupDir)
	if err != nil {
		logging.LogWebError(fmt.Sprintf("Ошибка чтения метаданных бэкапа %s: %v", backupBaseName, err))
		http.Error(w, fmt.Sprintf("Ошибка чтения файла метаданных: %v", err), http.StatusInternalServerError)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(database.AnnotateRestorable(entries))
}

// parseRestoreDateTime - разбор времени восстановления из запроса
func parseRestoreDateTime(s string) (time.Time, error) {
	s = strings.TrimSpace(s)
	var lastErr error
	for _, layout := range []string{"2006-01-02 15:04:05", "2006-01-02T15:04:05", "2006-01-02 15:04", "2006-01-02T15:04"} {
		t, err := time.Parse(layout, s)
		if err == nil {
			return t, nil
		}
		lastErr = err
	}
	return time.Time{}, lastErr
}

// isValidDBName - Простая валидация имени базы данных
func (h *AppHandlers) isValidDBName(name string) bool {
	// Имя базы данных должно состоять из букв, цифр, подчеркиваний и дефисов.
	// Длина от 1 до 128 символов (стандартное ограничение SQL Server).
	// Не должно начинаться с цифры или дефиса.
	// Более строгая валидация может включать проверку на зарезервированные слова SQL.
	if len(name) == 0 || len(name) > 128 {
		return false
	}
	// Проверка на первый символ
	firstChar := rune(name[0])
	if !((firstChar >= 'a' && firstChar <= 'z') || (firstChar >= 'A' && firstChar <= 'Z') || firstChar == '_') {
		return false
	}
	// Проверка остальных символов
	for _, r := range name {
		if !((r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '_' || r == '-') {
			return false
		}
	}
	return true
}

// isValidBackupBaseName - Простая валидация имени базового бэкапа (имени директории)
func (h *AppHandlers) isValidBackupBaseName(name string) bool {
	// Имя директории бэкапа должно быть безопасным для файловой системы и не содержать спецсимволов.
	// Для простоты, ограничимся буквенно-цифровыми символами, подчеркиваниями и дефисами.
	// Длина от 1 до 255 символов (стандартное ограничение для имен файлов/директорий).
	if len(name) == 0 || len(name) > 255 {
		return false
	}
	for _, r := range name {
		if !((r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '_' || r == '-') {
			return false
		}
	}
	return true
}
