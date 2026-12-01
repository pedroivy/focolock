package daemon

import (
	"log"
	"net"
	"strings"
	"time"

	"github.com/pedroivy/focolock/internal/api"
)

const (
	// watchAlive: sem relatório há mais do que isto, o vigia conta como parado
	// (os limites diários bloqueiam). O vigia reporta a cada ~3 s.
	watchAlive = 15 * time.Second
	// watchMaxGap: no máximo isto é descontado entre dois relatórios (o Mac
	// pode ter adormecido entre eles).
	watchMaxGap = 10 * time.Second
	// watchIdle: sem mexer no rato/teclado há mais do que isto, a pessoa não
	// está a usar o site (ex.: saiu da frente do Mac) e o tempo não conta.
	watchIdle = 10 * time.Minute
	// watchUnreadableGrace: uma falha pontual a ler o browser (ex.: o
	// osascript demorou) não bloqueia logo os sites com limite.
	watchUnreadableGrace = 10 * time.Second
)

// watchState: o último relatório do vigia.
type watchState struct {
	at       time.Time // hora confiável do último relatório
	app      string
	host     string
	readable bool
	idle     int
	problem  string // última recusa (ex.: não é o vigia instalado)
	// unreadableSince: desde quando os relatórios dizem que não dá para ler.
	unreadableSince time.Time
}

// ok: o vigia está a reportar e consegue ler o que está à frente.
func (w watchState) ok(now time.Time) bool {
	alive := !w.at.IsZero() && now.Sub(w.at) < watchAlive && now.Sub(w.at) >= -time.Second
	return alive && (w.readable || now.Sub(w.unreadableSince) < watchUnreadableGrace)
}

func (w watchState) status(now time.Time, haveBudgets bool) *api.WatcherStatus {
	if !haveBudgets && w.at.IsZero() {
		return nil
	}
	st := &api.WatcherStatus{OK: w.ok(now), At: w.at, App: w.app, Host: w.host}
	switch {
	case w.problem != "":
		st.Problem = w.problem
	case w.at.IsZero():
		st.Problem = "O vigia não está a correr. Volte a instalar o serviço (sudo focolock instalar) e confirme que tem sessão iniciada."
	case now.Sub(w.at) >= watchAlive:
		st.Problem = "O vigia parou de responder."
	case !w.ok(now):
		st.Problem = "Não consigo ler o site do browser à frente. Dê permissão ao focolock em Definições do Sistema › Privacidade e segurança › Automação, ou use o Safari, Chrome, Brave, Edge ou Arc."
	}
	return st
}

// verifyPeer confirma quem envia o relatório (substituível nos testes).
var verifyPeer = verifyWatcher

// watchReport recebe o relatório do vigia: desconta o tempo do site que
// estava à frente desde o relatório anterior e atualiza o estado do vigia.
func (d *Daemon) watchReport(conn net.Conn, req api.Request) *api.Response {
	now := d.clock.Now()
	if err := verifyPeer(conn); err != nil {
		d.mu.Lock()
		d.watch.problem = "Relatório recusado: " + err.Error()
		d.mu.Unlock()
		log.Printf("vigia: relatório recusado: %v", err)
		return &api.Response{Error: err.Error(), Now: now}
	}
	host := strings.TrimSuffix(strings.ToLower(strings.TrimSpace(req.Host)), ".")

	d.mu.Lock()
	prev := d.watch
	wasOK := prev.ok(now)
	// O tempo desde o relatório anterior foi passado no site de ENTÃO.
	exhausted, spent := false, false
	if wasOK && prev.host != "" && prev.idle < int(watchIdle/time.Second) {
		gap := now.Sub(prev.at)
		if gap > watchMaxGap {
			gap = watchMaxGap
		}
		if secs := int(gap.Round(time.Second) / time.Second); secs > 0 {
			d.st.WatcherOK = true
			before := openBudgets(d, now)
			if d.st.SpendHost(prev.host, secs, now) {
				spent = true
				exhausted = openBudgets(d, now) < before
			}
		}
	}
	d.watch = watchState{at: now, app: req.App, host: host, readable: req.Readable, idle: req.Idle}
	if !req.Readable {
		d.watch.unreadableSince = now
		if !prev.readable && !prev.unreadableSince.IsZero() {
			d.watch.unreadableSince = prev.unreadableSince
		}
	}
	isOK := d.watch.ok(now)
	d.st.WatcherOK = isOK
	track := len(d.st.Budgets) > 0
	leave := false
	for _, b := range d.st.Budgets {
		if b.Matches(host) && !b.Removed(now) && b.Exhausted(now) {
			leave = true
		}
	}
	d.mu.Unlock()

	// Guarda logo: reiniciar o serviço não pode devolver tempo gasto.
	if spent {
		d.save()
	}
	if exhausted || wasOK != isOK {
		select {
		case d.kick <- struct{}{}:
		default:
		}
	}
	return &api.Response{OK: true, Now: now, Track: track, Leave: leave}
}

// openBudgets conta os limites com saldo (para saber se algum acabou agora).
func openBudgets(d *Daemon, now time.Time) int {
	n := 0
	for _, b := range d.st.Budgets {
		if b.Open(now, true) {
			n++
		}
	}
	return n
}
