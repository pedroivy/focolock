package state

import (
	"sort"
	"strings"
	"time"
)

// Budget (limite diário, como o Tempo de Ecrã da Apple): os sites ficam
// abertos e o tempo em que estão À FRENTE no ecrã (medido pelo vigia, ver
// `focolock vigiar`) desconta de um saldo diário. Gasto o saldo, ficam
// bloqueados até à meia-noite (no fuso do limite).
//
// Sem vigia a funcionar não há como contar o tempo, por isso os sites ficam
// bloqueados (falha fechada): desligar o vigia não dá tempo extra.
type Budget struct {
	ID      string    `json:"id"`
	Name    string    `json:"name"`
	Sites   []string  `json:"sites"`
	Minutes int       `json:"minutes"` // saldo por dia
	TZ      string    `json:"tz"`
	Created time.Time `json:"created"`
	// Used: segundos gastos por dia (AAAA-MM-DD no fuso do limite).
	Used        map[string]int `json:"used,omitempty"`
	RemoveAfter *time.Time     `json:"remove_after,omitempty"`
}

// MaxBudgetMinutes: um limite de 24 h não limita nada.
const MaxBudgetMinutes = 23*60 + 59

func (b Budget) location() *time.Location {
	if loc, err := time.LoadLocation(b.TZ); err == nil {
		return loc
	}
	return time.Local
}

// Day é o dia (AAAA-MM-DD) de now no fuso do limite.
func (b Budget) Day(now time.Time) string { return now.In(b.location()).Format("2006-01-02") }

// UsedToday: segundos já gastos hoje.
func (b Budget) UsedToday(now time.Time) int { return b.Used[b.Day(now)] }

// Remaining: segundos que ainda restam hoje.
func (b Budget) Remaining(now time.Time) int {
	if r := b.Minutes*60 - b.UsedToday(now); r > 0 {
		return r
	}
	return 0
}

// Exhausted: o saldo de hoje acabou.
func (b Budget) Exhausted(now time.Time) bool { return b.Remaining(now) == 0 }

// Removed diz se o limite já pode ser descartado.
func (b Budget) Removed(now time.Time) bool {
	return b.RemoveAfter != nil && !now.Before(*b.RemoveAfter)
}

// Blocking: os sites estão bloqueados (saldo esgotado ou vigia parado).
func (b Budget) Blocking(now time.Time, watcherOK bool) bool {
	return !b.Removed(now) && (b.Exhausted(now) || !watcherOK)
}

// Open: os sites estão abertos e a contar.
func (b Budget) Open(now time.Time, watcherOK bool) bool {
	return !b.Removed(now) && !b.Exhausted(now) && watcherOK
}

// Matches diz se o host (ex.: "www.chatgpt.com") é de um dos sites do limite.
func (b Budget) Matches(host string) bool {
	host = strings.TrimSuffix(strings.ToLower(host), ".")
	for _, s := range b.Sites {
		if host == s || strings.HasSuffix(host, "."+s) {
			return true
		}
	}
	return false
}

// Spend desconta secs segundos de hoje (nunca passa do saldo).
func (b *Budget) Spend(now time.Time, secs int) {
	if secs <= 0 || b.Removed(now) {
		return
	}
	if b.Used == nil {
		b.Used = map[string]int{}
	}
	day := b.Day(now)
	b.Used[day] = min(b.Used[day]+secs, b.Minutes*60)
}

// pruneUsed guarda só hoje e ontem.
func (b *Budget) pruneUsed(now time.Time) bool {
	keep := map[string]bool{b.Day(now): true, b.Day(now.Add(-24 * time.Hour)): true}
	changed := false
	for d := range b.Used {
		if !keep[d] {
			delete(b.Used, d)
			changed = true
		}
	}
	return changed
}

// SpendHost desconta secs de todos os limites de que host faz parte. Devolve
// true se algum limite mudou.
func (st *State) SpendHost(host string, secs int, now time.Time) bool {
	changed := false
	for i := range st.Budgets {
		b := &st.Budgets[i]
		if b.Matches(host) && b.Open(now, true) {
			b.Spend(now, secs)
			changed = true
		}
	}
	return changed
}

func mergeBudgets(a, b []Budget) []Budget {
	byID := map[string]Budget{}
	var order []string
	for _, x := range append(append([]Budget{}, a...), b...) {
		cur, ok := byID[x.ID]
		if !ok {
			x.Used = copyUsed(x.Used)
			byID[x.ID] = x
			order = append(order, x.ID)
			continue
		}
		// Gasto num dos ficheiros = gasto (fica o maior); saldo: o menor.
		used := copyUsed(cur.Used)
		for d, s := range x.Used {
			used[d] = max(used[d], s)
		}
		minutes := min(cur.Minutes, x.Minutes)
		// Prevalece o pedido de remoção mais tardio (ou nenhum).
		if cur.RemoveAfter != nil && (x.RemoveAfter == nil || x.RemoveAfter.After(*cur.RemoveAfter)) {
			cur = x
		}
		cur.Used, cur.Minutes = used, minutes
		byID[x.ID] = cur
	}
	out := make([]Budget, 0, len(order))
	for _, id := range order {
		out = append(out, byID[id])
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].Created.Before(out[j].Created) })
	return out
}

func copyUsed(m map[string]int) map[string]int {
	out := make(map[string]int, len(m))
	for k, v := range m {
		out[k] = v
	}
	return out
}
