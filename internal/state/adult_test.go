package state

import (
	"reflect"
	"slices"
	"testing"
	"time"

	"github.com/pedroivy/focolock/internal/sites"
)

func TestAdultAllow(t *testing.T) {
	now := at(5, 10, 0)
	lock := func(id string, list, allow []string) Lock {
		return Lock{ID: id, Sites: list, Allow: allow, Start: now, End: now.Add(time.Hour)}
	}
	st := &State{Locks: []Lock{lock("a", []string{sites.Adult}, []string{"ivyflash.com", "x.com"})}}
	if got := st.ActiveAdultAllow(now); !reflect.DeepEqual(got, []string{"ivyflash.com", "x.com"}) {
		t.Fatalf("adult allow = %v", got)
	}
	if got := st.ActiveAllow(now); got != nil {
		t.Fatalf("sem bloqueio da internet não há exceções da internet: %v", got)
	}
	if got := st.ActiveSites(now); !reflect.DeepEqual(got, []string{sites.Adult}) {
		t.Fatalf("active = %v", got)
	}

	// Dois bloqueios de conteúdo adulto: só passa o que os dois permitem.
	st.Locks = append(st.Locks, lock("b", []string{sites.Adult}, []string{"ivyflash.com"}))
	if got := st.ActiveAdultAllow(now); !reflect.DeepEqual(got, []string{"ivyflash.com"}) {
		t.Fatalf("adult allow = %v", got)
	}

	// Um site bloqueado um a um por outra regra nunca é exceção.
	st.Locks = append(st.Locks, lock("c", []string{"ivyflash.com"}, nil))
	if got := st.ActiveAdultAllow(now); len(got) != 0 {
		t.Fatalf("adult allow = %v", got)
	}

	// Sem bloqueio de conteúdo adulto não há exceções.
	if got := (&State{Locks: []Lock{lock("d", []string{"x.com"}, nil)}}).ActiveAdultAllow(now); got != nil {
		t.Fatalf("adult allow = %v", got)
	}
}

// Conteúdo adulto bloqueado menos ivyflash.com, e um temporizador que dá
// 10 min de ivyflash.com por período: fora da pausa o site fica bloqueado
// (pelo temporizador); na pausa abre, por cima do bloqueio do conteúdo adulto.
func TestAdultWithTimer(t *testing.T) {
	now := at(5, 9, 0)
	tm := twoPeriods()
	tm.Sites = []string{"ivyflash.com"}
	st := &State{
		Locks:  []Lock{{ID: "a", Sites: []string{sites.Adult}, Allow: []string{"ivyflash.com"}, Start: now, End: now.Add(24 * time.Hour)}},
		Timers: []Timer{tm},
	}
	if got := st.ActiveSites(now); !reflect.DeepEqual(got, []string{sites.Adult, "ivyflash.com"}) {
		t.Fatalf("antes da pausa active = %v", got)
	}
	if _, err := st.UseTimer("t", 0, now); err != nil {
		t.Fatal(err)
	}
	during := now.Add(5 * time.Minute)
	if got := st.ActiveSites(during); !reflect.DeepEqual(got, []string{sites.Adult}) {
		t.Fatalf("na pausa active = %v", got)
	}
	if got := st.ActiveAdultAllow(during); !slices.Contains(got, "ivyflash.com") {
		t.Fatalf("na pausa adult allow = %v", got)
	}
	// Sem a pausa, o próprio temporizador bloqueia o site: deixa de ser exceção.
	if got := st.ActiveAdultAllow(now.Add(20 * time.Minute)); slices.Contains(got, "ivyflash.com") {
		t.Fatalf("depois da pausa adult allow = %v", got)
	}
}

// Temporizador do próprio conteúdo adulto: a pausa levanta o bloqueio.
func TestAdultTimerPause(t *testing.T) {
	now := at(5, 9, 0)
	tm := twoPeriods()
	tm.Sites = []string{sites.Adult}
	st := &State{Timers: []Timer{tm}}
	if got := st.ActiveSites(now); !reflect.DeepEqual(got, []string{sites.Adult}) {
		t.Fatalf("active = %v", got)
	}
	if _, err := st.UseTimer("t", 0, now); err != nil {
		t.Fatal(err)
	}
	if got := st.ActiveSites(now.Add(time.Minute)); len(got) != 0 {
		t.Fatalf("na pausa active = %v", got)
	}
}

// Horário de dia inteiro (das 00:00 às 00:00): sem nenhum minuto livre.
func TestAdultAllDaySchedule(t *testing.T) {
	sc := Schedule{ID: "a", Sites: []string{sites.Adult}, Allow: []string{"ivyflash.com"}, Days: []time.Weekday{0, 1, 2, 3, 4, 5, 6}, From: 0, To: 0, TZ: "America/Sao_Paulo"}
	st := &State{Schedules: []Schedule{sc}}
	for _, now := range []time.Time{at(5, 0, 0), at(5, 23, 59), at(5, 23, 59).Add(59 * time.Second), at(6, 0, 0), at(10, 12, 0)} {
		if got := st.ActiveSites(now); !reflect.DeepEqual(got, []string{sites.Adult}) {
			t.Fatalf("%v: active = %v", now, got)
		}
	}
}

// Um horário de dia inteiro sai 24 horas depois do pedido de remoção (antes
// nunca saía, porque está sempre numa janela ativa).
func TestAllDayScheduleCanBeRemoved(t *testing.T) {
	sc := Schedule{ID: "a", Sites: []string{sites.Adult}, Days: []time.Weekday{0, 1, 2, 3, 4, 5, 6}, From: 0, To: 0, TZ: "America/Sao_Paulo"}
	st := &State{Schedules: []Schedule{sc}}
	asked := at(5, 10, 0)
	if _, err := st.RequestRemoval("a", asked); err != nil {
		t.Fatal(err)
	}
	if got := st.ActiveSites(asked.Add(23 * time.Hour)); len(got) != 1 {
		t.Fatalf("ainda devia bloquear: %v", got)
	}
	if got := st.ActiveSites(asked.Add(24 * time.Hour)); len(got) != 0 {
		t.Fatalf("devia ter saído: %v", got)
	}
	// Um horário normal continua a não sair a meio da janela.
	w := workday()
	st2 := &State{Schedules: []Schedule{w}}
	if _, err := st2.RequestRemoval("a", at(5, 10, 0)); err != nil {
		t.Fatal(err)
	}
	if !w.WindowActive(at(6, 10, 0)) || len(st2.ActiveSites(at(6, 10, 0))) == 0 {
		t.Fatal("horário normal não sai a meio da janela")
	}
}
