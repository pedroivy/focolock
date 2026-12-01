package state

import (
	"reflect"
	"slices"
	"testing"
	"time"

	"github.com/pedroivy/focolock/internal/sites"
)

func chatgpt() Budget {
	return Budget{ID: "b", Sites: []string{"chatgpt.com"}, Minutes: 10, TZ: "America/Sao_Paulo"}
}

// Gasta-se aos bocados: 1 min, 3 min, 1 min... e só bloqueia quando acaba.
func TestBudgetSpendInPieces(t *testing.T) {
	now := at(5, 9, 0)
	st := &State{Budgets: []Budget{chatgpt()}, WatcherOK: true}
	if got := st.ActiveSites(now); len(got) != 0 {
		t.Fatalf("com saldo devia estar aberto: %v", got)
	}
	st.SpendHost("chatgpt.com", 60, now)
	st.SpendHost("www.chatgpt.com", 180, now.Add(time.Hour))
	st.SpendHost("outro.com", 600, now.Add(time.Hour))
	if r := st.Budgets[0].Remaining(now.Add(time.Hour)); r != 6*60 {
		t.Fatalf("restam %d s, deviam ser 360", r)
	}
	st.SpendHost("chatgpt.com", 10*60, now.Add(2*time.Hour)) // passa do saldo
	if r := st.Budgets[0].Remaining(now.Add(2 * time.Hour)); r != 0 {
		t.Fatalf("restam %d s", r)
	}
	if got := st.ActiveSites(now.Add(2 * time.Hour)); !reflect.DeepEqual(got, []string{"chatgpt.com"}) {
		t.Fatalf("esgotado devia bloquear: %v", got)
	}
	// No dia seguinte o saldo volta.
	if got := st.ActiveSites(at(6, 0, 1)); len(got) != 0 {
		t.Fatalf("dia novo devia estar aberto: %v", got)
	}
}

// Sem vigia não há como contar o tempo: os sites ficam bloqueados.
func TestBudgetFailsClosedWithoutWatcher(t *testing.T) {
	st := &State{Budgets: []Budget{chatgpt()}}
	if got := st.ActiveSites(at(5, 9, 0)); !reflect.DeepEqual(got, []string{"chatgpt.com"}) {
		t.Fatalf("sem vigia devia bloquear: %v", got)
	}
	if !st.Guarded(at(5, 9, 0)) {
		t.Fatal("limite devia proteger contra desinstalação")
	}
}

// Com saldo, o site abre por cima do bloqueio de conteúdo adulto e do da internet.
func TestBudgetOpensOverAdultAndInternet(t *testing.T) {
	now := at(5, 9, 0)
	b := chatgpt()
	b.Sites = []string{"site-adulto.com"}
	st := &State{
		Locks:     []Lock{{ID: "a", Sites: []string{sites.Adult, sites.Internet}, Start: now, End: now.Add(time.Hour)}},
		Budgets:   []Budget{b},
		WatcherOK: true,
	}
	if got := st.ActiveAdultAllow(now); !slices.Contains(got, "site-adulto.com") {
		t.Fatalf("adult allow = %v", got)
	}
	if got := st.ActiveAllow(now); !slices.Contains(got, "site-adulto.com") {
		t.Fatalf("internet allow = %v", got)
	}
	st.WatcherOK = false
	if got := st.ActiveAdultAllow(now); slices.Contains(got, "site-adulto.com") {
		t.Fatalf("sem vigia não devia abrir: %v", got)
	}
}

func TestBudgetRemovalAndPrune(t *testing.T) {
	now := at(5, 9, 0)
	st := &State{Budgets: []Budget{chatgpt()}, WatcherOK: true}
	st.SpendHost("chatgpt.com", 60, at(3, 9, 0))
	st.SpendHost("chatgpt.com", 60, now)
	if !st.Prune(now) || len(st.Budgets[0].Used) != 1 {
		t.Fatalf("devia guardar só hoje e ontem: %v", st.Budgets[0].Used)
	}
	if _, err := st.RequestRemoval("b", now); err != nil {
		t.Fatal(err)
	}
	if st.Prune(now.Add(23 * time.Hour)); len(st.Budgets) != 1 {
		t.Fatal("ainda não devia sair")
	}
	if st.Prune(now.Add(24 * time.Hour)); len(st.Budgets) != 0 {
		t.Fatal("devia ter saído")
	}
}

// Ficheiro antigo ou mexido: o gasto não volta atrás e o saldo é o menor.
func TestMergeBudgets(t *testing.T) {
	a, b := chatgpt(), chatgpt()
	a.Used = map[string]int{"2026-01-05": 300}
	b.Used = map[string]int{"2026-01-05": 100}
	b.Minutes = 30
	got := Merge(&State{Budgets: []Budget{a}}, &State{Budgets: []Budget{b}}).Budgets
	if len(got) != 1 || got[0].Used["2026-01-05"] != 300 || got[0].Minutes != 10 {
		t.Fatalf("merge = %+v", got)
	}
}
