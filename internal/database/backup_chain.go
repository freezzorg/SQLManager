package database

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// Типы бэкапов в том виде, в котором их пишут Backup.ps1 (DBATools) и getBackupHeaderInfo.
const (
	BackupTypeFull = "Database"
	BackupTypeDiff = "Database Differential"
	BackupTypeLog  = "Transaction Log"
)

// metadataFileName - имя файла метаданных в каталоге бэкапов базы
const metadataFileName = "backup_metadata.json"

// normalizeBackupType приводит разные варианты записи типа бэкапа к одному виду.
func normalizeBackupType(t string) string {
	switch strings.ToLower(strings.TrimSpace(t)) {
	case "database", "full", "d", "1":
		return BackupTypeFull
	case "database differential", "differential", "diff", "i", "5":
		return BackupTypeDiff
	case "transaction log", "log", "l", "2":
		return BackupTypeLog
	}
	return t
}

// compareLSN сравнивает LSN как десятичные числа (строки могут быть разной длины).
func compareLSN(a, b string) int {
	a = strings.TrimLeft(strings.TrimSpace(a), "0")
	b = strings.TrimLeft(strings.TrimSpace(b), "0")
	if len(a) != len(b) {
		if len(a) < len(b) {
			return -1
		}
		return 1
	}
	return strings.Compare(a, b)
}

// lsnKey - канонический вид LSN для использования в качестве ключа map.
func lsnKey(s string) string {
	return strings.TrimLeft(strings.TrimSpace(s), "0")
}

// LoadBackupMetadata читает backup_metadata.json из каталога бэкапов базы.
func LoadBackupMetadata(backupDir string) ([]BackupMetadata, error) {
	metadataPath := filepath.Join(backupDir, metadataFileName)
	data, err := os.ReadFile(metadataPath)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, fmt.Errorf("файл метаданных %s не найден", metadataPath)
		}
		return nil, fmt.Errorf("ошибка чтения файла метаданных %s: %w", metadataPath, err)
	}
	return parseBackupMetadata(data, metadataPath)
}

func parseBackupMetadata(data []byte, source string) ([]BackupMetadata, error) {
	data = bytes.TrimPrefix(data, []byte("\xef\xbb\xbf")) // BOM
	data = bytes.TrimSpace(data)
	var entries []BackupMetadata
	if len(data) == 0 {
		return entries, nil
	}
	if data[0] == '{' {
		// PowerShell пишет одиночный объект вместо массива из одного элемента
		var single BackupMetadata
		if err := json.Unmarshal(data, &single); err != nil {
			return nil, fmt.Errorf("ошибка парсинга файла метаданных %s: %w", source, err)
		}
		entries = []BackupMetadata{single}
	} else if err := json.Unmarshal(data, &entries); err != nil {
		return nil, fmt.Errorf("ошибка парсинга файла метаданных %s: %w", source, err)
	}

	result := entries[:0]
	for _, e := range entries {
		if e.FileName == "" {
			continue
		}
		e.Type = normalizeBackupType(e.Type)
		result = append(result, e)
	}
	return result, nil
}

// writeBackupMetadata атомарно записывает метаданные (временный файл + переименование).
func writeBackupMetadata(backupDir string, entries []BackupMetadata) error {
	sort.SliceStable(entries, func(i, j int) bool { return entries[i].Start.Before(entries[j].Start.Time) })
	if entries == nil {
		entries = []BackupMetadata{}
	}
	data, err := json.MarshalIndent(entries, "", "  ")
	if err != nil {
		return fmt.Errorf("ошибка сериализации метаданных в JSON: %w", err)
	}
	metadataPath := filepath.Join(backupDir, metadataFileName)
	tmp := metadataPath + ".tmp"
	if err := os.WriteFile(tmp, data, 0644); err != nil {
		return fmt.Errorf("ошибка записи файла метаданных %s: %w", tmp, err)
	}
	if err := os.Rename(tmp, metadataPath); err != nil {
		os.Remove(tmp)
		return fmt.Errorf("ошибка замены файла метаданных %s: %w", metadataPath, err)
	}
	return nil
}

// RestorePlan - результат подбора цепочки восстановления
type RestorePlan struct {
	Chain        []BackupMetadata // файлы в порядке применения
	StopAt       *time.Time       // если не nil - последний журнал применяется с STOPAT
	RestorePoint time.Time        // момент, на который будет восстановлена база
}

// ChainBreakError - восстановление на запрошенный момент невозможно из-за разрыва цепочки
type ChainBreakError struct {
	Requested time.Time
	Nearest   *time.Time // ближайший более ранний момент, на который восстановление возможно
}

func (e *ChainBreakError) Error() string {
	msg := fmt.Sprintf("восстановление на %s невозможно: цепочка бэкапов прервана (нет полного бэкапа, от которого журналы транзакций непрерывно доходят до этого момента)",
		e.Requested.Format("02.01.2006 15:04:05"))
	if e.Nearest != nil {
		msg += fmt.Sprintf(". Ближайший более ранний момент, на который можно восстановить базу: %s", e.Nearest.Format("02.01.2006 15:04:05"))
	}
	return msg
}

// chainIndex - индексы для быстрого построения цепочек
type chainIndex struct {
	newest      time.Time
	fulls       []BackupMetadata            // по убыванию End
	logs        []BackupMetadata            // по возрастанию Start
	logsByFirst map[string][]int            // FirstLSN -> индексы в logs (по возрастанию Start)
	diffsByBase map[string][]BackupMetadata // DatabaseBackupLSN -> дифференциальные бэкапы
}

func newChainIndex(entries []BackupMetadata) *chainIndex {
	idx := &chainIndex{
		logsByFirst: make(map[string][]int),
		diffsByBase: make(map[string][]BackupMetadata),
	}
	for _, e := range entries {
		if e.End.After(idx.newest) {
			idx.newest = e.End.Time
		}
		switch normalizeBackupType(e.Type) {
		case BackupTypeFull:
			idx.fulls = append(idx.fulls, e)
		case BackupTypeDiff:
			if !e.IsCopyOnly {
				k := lsnKey(e.DatabaseBackupLSN)
				idx.diffsByBase[k] = append(idx.diffsByBase[k], e)
			}
		case BackupTypeLog:
			idx.logs = append(idx.logs, e)
		}
	}
	sort.SliceStable(idx.fulls, func(i, j int) bool { return idx.fulls[i].End.AfterCT(idx.fulls[j].End) })
	sort.SliceStable(idx.logs, func(i, j int) bool { return idx.logs[i].Start.BeforeCT(idx.logs[j].Start) })
	for i, l := range idx.logs {
		k := lsnKey(l.FirstLSN)
		idx.logsByFirst[k] = append(idx.logsByFirst[k], i)
	}
	return idx
}

// maxLogSteps ограничивает перебор при развилках цепочки журналов
const maxLogSteps = 200000

// forkCompatible - может ли бэкап next применяться после prev с точки зрения ветки восстановления
// (recovery fork). После каждого RESTORE ... WITH RECOVERY база начинает новую ветку, и журналы
// разных веток могут иметь пересекающиеся LSN. Если идентификаторы веток не записаны
// (старые записи метаданных), проверка пропускается.
func forkCompatible(prev, next BackupMetadata) bool {
	if prev.RecoveryForkID == "" || next.FirstRecoveryForkID == "" {
		return true
	}
	return strings.EqualFold(prev.RecoveryForkID, next.FirstRecoveryForkID)
}

// chainFrom строит цепочку от полного бэкапа full до момента target.
// Пробует базы по очереди: самый поздний подходящий дифференциальный бэкап, более ранние, сам полный.
// Возвращает цепочку, дошедшую до target, либо дошедшую дальше всех по времени.
func (idx *chainIndex) chainFrom(full BackupMetadata, target time.Time) []BackupMetadata {
	var diffs []BackupMetadata
	// Дифференциальный бэкап привязан к CheckpointLSN полного (copy-only полный не может быть базой)
	if !full.IsCopyOnly {
		for _, d := range idx.diffsByBase[lsnKey(full.CheckpointLSN)] {
			if !d.Start.BeforeCT(full.Start) && !d.End.After(target) {
				diffs = append(diffs, d)
			}
		}
		sort.SliceStable(diffs, func(i, j int) bool { return diffs[i].End.AfterCT(diffs[j].End) })
	}

	steps := 0
	var best []BackupMetadata
	try := func(chain []BackupMetadata) ([]BackupMetadata, bool) {
		base := chain[len(chain)-1]
		if !base.End.Before(target) {
			return chain, true
		}
		tail, ok := idx.logsAfter(base, target, &steps)
		chain = append(chain, tail...)
		return chain, ok
	}
	for _, d := range diffs {
		chain, ok := try([]BackupMetadata{full, d})
		if ok {
			return chain
		}
		if best == nil || chain[len(chain)-1].End.AfterCT(best[len(best)-1].End) {
			best = chain
		}
	}
	chain, ok := try([]BackupMetadata{full})
	if ok || best == nil || chain[len(chain)-1].End.AfterCT(best[len(best)-1].End) {
		return chain
	}
	return best
}

// logsAfter подбирает журналы после базы (полного или дифференциального бэкапа).
// Первый журнал: FirstLSN <= LastLSN базы < LastLSN журнала.
func (idx *chainIndex) logsAfter(base BackupMetadata, target time.Time, steps *int) ([]BackupMetadata, bool) {
	start := sort.Search(len(idx.logs), func(i int) bool { return !idx.logs[i].Start.BeforeCT(base.Start) })
	var bestTail []BackupMetadata
	for i := start; i < len(idx.logs); i++ {
		l := idx.logs[i]
		if compareLSN(l.FirstLSN, base.LastLSN) > 0 {
			break
		}
		if compareLSN(l.LastLSN, base.LastLSN) <= 0 || !forkCompatible(base, l) {
			continue
		}
		tail, ok := idx.walkLogs(i, target, steps)
		if ok {
			return tail, true
		}
		if bestTail == nil || tail[len(tail)-1].End.AfterCT(bestTail[len(bestTail)-1].End) {
			bestTail = tail
		}
	}
	return bestTail, false
}

// walkLogs идёт по журналам начиная с logs[i], пока не достигнет target.
// При развилке (несколько журналов с одинаковым FirstLSN - база восстанавливалась)
// перебирает варианты, начиная с более раннего. Возвращает (цепочка, достигнут ли target).
func (idx *chainIndex) walkLogs(i int, target time.Time, steps *int) ([]BackupMetadata, bool) {
	var path []BackupMetadata
	cur := i
	for {
		*steps++
		l := idx.logs[cur]
		path = append(path, l)
		if !l.End.Before(target) || *steps > maxLogSteps {
			return path, !l.End.Before(target)
		}
		var next []int
		for _, j := range idx.logsByFirst[lsnKey(l.LastLSN)] {
			if idx.logs[j].Start.AfterCT(l.Start) && forkCompatible(l, idx.logs[j]) {
				next = append(next, j)
			}
		}
		switch len(next) {
		case 0:
			return path, false
		case 1:
			cur = next[0]
		default:
			var best []BackupMetadata
			for _, j := range next {
				tail, ok := idx.walkLogs(j, target, steps)
				if ok {
					return append(path, tail...), true
				}
				if best == nil || tail[len(tail)-1].End.AfterCT(best[len(best)-1].End) {
					best = tail
				}
			}
			return append(path, best...), false
		}
	}
}

// plan подбирает цепочку восстановления на момент restoreTime (nil - на самый поздний момент).
func (idx *chainIndex) plan(restoreTime *time.Time) (*RestorePlan, error) {
	if idx.newest.IsZero() {
		return nil, fmt.Errorf("в метаданных нет ни одного бэкапа")
	}
	target := idx.newest
	if restoreTime != nil {
		target = *restoreTime
	}

	var nearest *time.Time
	foundFull := false
	for _, full := range idx.fulls {
		if full.End.After(target) {
			continue
		}
		foundFull = true
		chain := idx.chainFrom(full, target)
		last := chain[len(chain)-1]
		reachedTarget := !last.End.Before(target)
		// Запрошен момент позже последнего бэкапа - восстанавливаем на последний, если цепочка до него доходит
		reachedNewest := last.End.Equal(idx.newest)
		if reachedTarget || reachedNewest {
			p := &RestorePlan{Chain: chain, RestorePoint: last.End.Time}
			if restoreTime != nil && last.Type == BackupTypeLog && restoreTime.Before(last.End.Time) {
				t := *restoreTime
				p.StopAt = &t
				p.RestorePoint = t
			}
			return p, nil
		}
		if nearest == nil || last.End.After(*nearest) {
			t := last.End.Time
			nearest = &t
		}
	}
	if !foundFull {
		return nil, fmt.Errorf("нет полного бэкапа, завершённого до %s", target.Format("02.01.2006 15:04:05"))
	}
	return nil, &ChainBreakError{Requested: target, Nearest: nearest}
}

// BuildRestorePlan подбирает цепочку восстановления по метаданным.
func BuildRestorePlan(entries []BackupMetadata, restoreTime *time.Time) (*RestorePlan, error) {
	return newChainIndex(entries).plan(restoreTime)
}

// BackupMetadataView - запись метаданных для веб-интерфейса
type BackupMetadataView struct {
	BackupMetadata
	Restorable bool `json:"Restorable"` // можно ли восстановить базу на момент End этого бэкапа
}

// AnnotateRestorable помечает записи, на момент окончания которых базу восстановить нельзя.
// Один проход по журналам вместо подбора цепочки для каждой записи.
func AnnotateRestorable(entries []BackupMetadata) []BackupMetadataView {
	idx := newChainIndex(entries)

	// Контрольные точки полных бэкапов, которые могут быть базой для дифференциальных
	fullCheckpoints := make(map[string]bool)
	var bases []BackupMetadata // полные и дифференциальные бэкапы, от которых можно начать цепочку журналов
	for _, f := range idx.fulls {
		bases = append(bases, f)
		if !f.IsCopyOnly {
			fullCheckpoints[lsnKey(f.CheckpointLSN)] = true
		}
	}
	for k, diffs := range idx.diffsByBase {
		if fullCheckpoints[k] {
			bases = append(bases, diffs...)
		}
	}

	// Журнал доступен, если он продолжает доступный журнал или начинается от доступной базы.
	// since - самый ранний момент, начиная с которого цепочка до этого журнала непрерывна.
	since := make(map[string]time.Time)                // FileName доступного журнала -> since
	reachableLast := make(map[string][]BackupMetadata) // LastLSN -> доступные журналы
	var reachableLogs []BackupMetadata
	for _, l := range idx.logs {
		var from time.Time
		ok := false
		for _, p := range reachableLast[lsnKey(l.FirstLSN)] {
			if p.Start.BeforeCT(l.Start) && forkCompatible(p, l) {
				if s := since[p.FileName]; !ok || s.Before(from) {
					from = s
				}
				ok = true
			}
		}
		for _, b := range bases {
			if !b.Start.After(l.Start.Time) && compareLSN(l.FirstLSN, b.LastLSN) <= 0 &&
				compareLSN(b.LastLSN, l.LastLSN) < 0 && forkCompatible(b, l) {
				if !ok || b.End.Before(from) {
					from = b.End.Time
				}
				ok = true
			}
		}
		if ok {
			since[l.FileName] = from
			k := lsnKey(l.LastLSN)
			reachableLast[k] = append(reachableLast[k], l)
			reachableLogs = append(reachableLogs, l)
		}
	}

	views := make([]BackupMetadataView, len(entries))
	for i, e := range entries {
		var ok bool
		switch normalizeBackupType(e.Type) {
		case BackupTypeFull:
			ok = true
		case BackupTypeLog:
			_, ok = since[e.FileName]
		default:
			ok = !e.IsCopyOnly && fullCheckpoints[lsnKey(e.DatabaseBackupLSN)]
			if !ok { // дифференциальный без базы: момент может быть доступен через журналы
				for _, l := range reachableLogs {
					if !since[l.FileName].After(e.End.Time) && !l.End.Before(e.End.Time) {
						ok = true
						break
					}
				}
			}
		}
		views[i] = BackupMetadataView{BackupMetadata: e, Restorable: ok}
	}
	return views
}

// annotateRestorableSlow - эталон для тестов: подбор цепочки для каждой записи
func annotateRestorableSlow(entries []BackupMetadata) []bool {
	idx := newChainIndex(entries)
	res := make([]bool, len(entries))
	for i, e := range entries {
		t := e.End.Time
		_, err := idx.plan(&t)
		res[i] = err == nil
	}
	return res
}
