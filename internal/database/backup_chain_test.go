package database

import (
	"encoding/json"
	"errors"
	"os"
	"strings"
	"testing"
	"time"
)

func ts(s string) CustomTime {
	t, err := time.Parse("2006-01-02T15:04:05", s)
	if err != nil {
		panic(err)
	}
	return CustomTime{t}
}

func entry(name, typ, start, end, first, last, dbBackup, checkpoint string) BackupMetadata {
	return BackupMetadata{FileName: name, Type: typ, Start: ts(start), End: ts(end),
		FirstLSN: first, LastLSN: last, DatabaseBackupLSN: dbBackup, CheckpointLSN: checkpoint}
}

func names(chain []BackupMetadata) string {
	var n []string
	for _, b := range chain {
		n = append(n, b.FileName)
	}
	return strings.Join(n, ",")
}

func ptr(t CustomTime) *time.Time { v := t.Time; return &v }

// Неделя: полный, дифф, журналы; затем разрыв (восстановление базы из чужого полного бэкапа)
func sampleChain() []BackupMetadata {
	return []BackupMetadata{
		entry("full1", BackupTypeFull, "2026-10-04T23:00:00", "2026-10-04T23:05:00", "1000", "1100", "500", "1000"),
		entry("log1", BackupTypeLog, "2026-10-05T01:00:00", "2026-10-05T01:00:05", "900", "1200", "1000", "1150"),
		entry("diff1", BackupTypeDiff, "2026-10-05T23:30:00", "2026-10-05T23:31:00", "1300", "1350", "1000", "1300"),
		entry("log2", BackupTypeLog, "2026-10-06T01:00:00", "2026-10-06T01:00:05", "1200", "1400", "1000", "1380"),
		entry("log3", BackupTypeLog, "2026-10-06T02:00:00", "2026-10-06T02:00:05", "1400", "1500", "1000", "1480"),
		// полный бэкап скрипта: цепочка журналов от него не прерывается
		entry("full2", BackupTypeFull, "2026-10-11T23:00:00", "2026-10-11T23:07:00", "1600", "1650", "1000", "1600"),
		// разрыв: следующий журнал начинается с LastLSN чужого полного бэкапа (на диске E:)
		entry("log4", BackupTypeLog, "2026-10-12T01:00:00", "2026-10-12T01:00:05", "9000", "9100", "8900", "9050"),
		entry("diff2", BackupTypeDiff, "2026-10-12T23:30:00", "2026-10-12T23:31:00", "9200", "9250", "8900", "9200"),
		entry("full3", BackupTypeFull, "2026-10-18T23:00:00", "2026-10-18T23:05:00", "9500", "9550", "8900", "9500"),
		entry("log5", BackupTypeLog, "2026-10-19T01:00:00", "2026-10-19T01:00:05", "9100", "9600", "9500", "9580"),
	}
}

func TestCompareLSN(t *testing.T) {
	if compareLSN("999", "1000") >= 0 || compareLSN("1000", "999") <= 0 || compareLSN("0042", "42") != 0 {
		t.Fatal("compareLSN должен сравнивать числа, а не строки")
	}
}

func TestPlanDiffAndStopAt(t *testing.T) {
	when := ts("2026-10-06T01:30:00")
	p, err := BuildRestorePlan(sampleChain(), ptr(when))
	if err != nil {
		t.Fatal(err)
	}
	if got := names(p.Chain); got != "full1,diff1,log2,log3" {
		t.Fatalf("цепочка %s", got)
	}
	if p.StopAt == nil || !p.StopAt.Equal(when.Time) {
		t.Fatalf("ожидался STOPAT %v, получено %v", when, p.StopAt)
	}
}

func TestPlanBrokenChainReportsNearest(t *testing.T) {
	_, err := BuildRestorePlan(sampleChain(), ptr(ts("2026-10-15T12:00:00")))
	var cb *ChainBreakError
	if !errors.As(err, &cb) {
		t.Fatalf("ожидалась ChainBreakError, получено %v", err)
	}
	if cb.Nearest == nil || !cb.Nearest.Equal(ts("2026-10-11T23:07:00").Time) {
		t.Fatalf("ближайшая точка %v", cb.Nearest)
	}
}

func TestPlanLatestAfterNewFull(t *testing.T) {
	p, err := BuildRestorePlan(sampleChain(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if got := names(p.Chain); got != "full3,log5" || p.StopAt != nil {
		t.Fatalf("цепочка %s, stopAt %v", got, p.StopAt)
	}
}

func TestPlanFork(t *testing.T) {
	// После восстановления базы появляются два журнала с одинаковым FirstLSN; нужная ветка - вторая
	e := []BackupMetadata{
		entry("full", BackupTypeFull, "2025-12-28T23:00:00", "2025-12-28T23:05:00", "100", "110", "1", "100"),
		entry("l1", BackupTypeLog, "2025-12-31T03:00:00", "2025-12-31T03:00:05", "50", "200", "100", "190"),
		entry("a1", BackupTypeLog, "2025-12-31T04:00:00", "2025-12-31T04:00:05", "200", "300", "100", "290"),
		entry("b1", BackupTypeLog, "2026-01-04T20:00:00", "2026-01-04T20:00:05", "200", "900", "100", "890"),
		entry("b2", BackupTypeLog, "2026-01-04T22:00:00", "2026-01-04T22:00:05", "900", "950", "100", "940"),
	}
	p, err := BuildRestorePlan(e, ptr(ts("2026-01-04T21:00:00")))
	if err != nil {
		t.Fatal(err)
	}
	if got := names(p.Chain); got != "full,l1,b1,b2" {
		t.Fatalf("цепочка %s", got)
	}
}

func TestAnnotateMatchesPlan(t *testing.T) {
	e := sampleChain()
	views := AnnotateRestorable(e)
	slow := annotateRestorableSlow(e)
	for i := range views {
		if views[i].Restorable != slow[i] {
			t.Errorf("%s: %v != %v", views[i].FileName, views[i].Restorable, slow[i])
		}
	}
	if views[6].Restorable || views[7].Restorable || !views[9].Restorable {
		t.Errorf("log4/diff2 должны быть недоступны, log5 - доступен: %+v", views)
	}
}

func TestPlanForkIDs(t *testing.T) {
	// Дифф d2 сделан на ветке A, журнал b1 - на ветке B, ответвившейся после l1.
	// Без идентификаторов веток по LSN подходит "full,d2,b1", но SQL Server такую цепочку не примет.
	mk := func(e BackupMetadata, first, last string) BackupMetadata {
		e.FirstRecoveryForkID, e.RecoveryForkID = first, last
		return e
	}
	e := []BackupMetadata{
		mk(entry("full", BackupTypeFull, "2025-12-28T23:00:00", "2025-12-28T23:05:00", "100", "110", "1", "100"), "A0", "A0"),
		mk(entry("d1", BackupTypeDiff, "2025-12-30T23:30:00", "2025-12-30T23:31:00", "150", "160", "100", "150"), "A0", "A0"),
		mk(entry("l1", BackupTypeLog, "2025-12-31T03:00:00", "2025-12-31T03:00:05", "120", "200", "100", "190"), "A0", "A0"),
		mk(entry("a1", BackupTypeLog, "2025-12-31T04:00:00", "2025-12-31T04:00:05", "200", "300", "100", "290"), "A0", "A"),
		mk(entry("d2", BackupTypeDiff, "2026-01-02T23:30:00", "2026-01-02T23:31:00", "400", "410", "100", "400"), "A", "A"),
		mk(entry("b1", BackupTypeLog, "2026-01-04T20:00:00", "2026-01-04T20:00:05", "200", "900", "100", "890"), "A0", "B"),
	}
	p, err := BuildRestorePlan(e, ptr(ts("2026-01-04T19:00:00")))
	if err != nil {
		t.Fatal(err)
	}
	if got := names(p.Chain); got != "full,d1,l1,b1" {
		t.Fatalf("цепочка %s", got)
	}
	views := AnnotateRestorable(e)
	slow := annotateRestorableSlow(e)
	for i := range views {
		if views[i].Restorable != slow[i] {
			t.Errorf("%s: %v != %v", views[i].FileName, views[i].Restorable, slow[i])
		}
	}
}

func TestCopyOnlyFullIsBase(t *testing.T) {
	e := []BackupMetadata{
		entry("copy", BackupTypeFull, "2026-01-01T10:00:00", "2026-01-01T10:05:00", "100", "110", "1", "100"),
	}
	e[0].IsCopyOnly = true
	p, err := BuildRestorePlan(e, nil)
	if err != nil || names(p.Chain) != "copy" {
		t.Fatalf("%v %v", err, p)
	}
}

func TestCustomTimeFormats(t *testing.T) {
	for _, s := range []string{`"2026-10-11T23:45:13"`, `"2026-10-11T23:45:13.123"`, `"2026-10-11T23:45:13+05:00"`, `"2026-10-11 23:45:13"`} {
		var ct CustomTime
		if err := json.Unmarshal([]byte(s), &ct); err != nil {
			t.Fatalf("%s: %v", s, err)
		}
		if ct.Format("2006-01-02T15:04:05") != "2026-10-11T23:45:13" {
			t.Fatalf("%s -> %v", s, ct)
		}
	}
	var ct CustomTime
	if err := json.Unmarshal([]byte(`null`), &ct); err != nil || !ct.IsZero() {
		t.Fatal("null должен давать нулевое время")
	}
}

func TestParseSingleObject(t *testing.T) {
	e, err := parseBackupMetadata([]byte("\xef\xbb\xbf{\"FileName\":\"a.bak\",\"Type\":\"Full\",\"Start\":\"2026-01-01T00:00:00\",\"End\":\"2026-01-01T00:01:00\"}"), "test")
	if err != nil || len(e) != 1 || e[0].Type != BackupTypeFull {
		t.Fatalf("%v %+v", err, e)
	}
}

// Проверка на реальном файле: SQLMANAGER_METADATA=/path/backup_metadata.json go test ./internal/database -run Real -v
func TestRealMetadata(t *testing.T) {
	path := os.Getenv("SQLMANAGER_METADATA")
	if path == "" {
		t.Skip("SQLMANAGER_METADATA не задан")
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	entries, err := parseBackupMetadata(data, path)
	if err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	views := AnnotateRestorable(entries)
	bad := 0
	for _, v := range views {
		if !v.Restorable {
			bad++
			t.Logf("недоступно: %s %s %s", v.End.Format("2006-01-02 15:04:05"), v.Type, v.FileName)
		}
	}
	t.Logf("записей %d, недоступных %d, расчёт %v", len(views), bad, time.Since(start))
	slow := annotateRestorableSlow(entries)
	for i := range views {
		if views[i].Restorable != slow[i] {
			t.Errorf("расхождение с эталоном: %s быстро=%v эталон=%v", views[i].FileName, views[i].Restorable, slow[i])
		}
	}
	for _, s := range []string{"2026-10-11T22:30:00", "2026-10-15T12:00:00", "2026-10-20T12:00:00", "2026-01-04T21:00:00"} {
		p, err := BuildRestorePlan(entries, ptr(ts(s)))
		if err != nil {
			t.Logf("%s: %v", s, err)
			continue
		}
		t.Logf("%s: точка %s, файлов %d, первый %s, последний %s", s, p.RestorePoint.Format("2006-01-02 15:04:05"),
			len(p.Chain), p.Chain[0].FileName, p.Chain[len(p.Chain)-1].FileName)
	}
}

func TestOverallPercent(t *testing.T) {
	// полный 800, дифф 150, два журнала по 25: прогресс пропорционален размеру
	p := &RestoreProgress{TotalFiles: 4, fileSizes: []int64{800, 150, 25, 25}}
	cases := []struct {
		idx  int
		pct  float64
		want int
	}{{0, 0, 0}, {0, 50, 40}, {1, 0, 80}, {1, 100, 95}, {3, 100, 100}}
	for _, c := range cases {
		if got := p.overallPercent(c.idx, c.pct); got != c.want {
			t.Errorf("overallPercent(%d, %v) = %d, ожидалось %d", c.idx, c.pct, got, c.want)
		}
	}
	// без размеров - равные доли
	q := &RestoreProgress{TotalFiles: 4}
	if got := q.overallPercent(2, 50); got != 62 {
		t.Errorf("без размеров: %d", got)
	}
}
