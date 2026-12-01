package daemon

import (
	"net"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/pedroivy/focolock/internal/api"
)

func TestDailyBudgetWithWatcher(t *testing.T) {
	verifyPeer = func(net.Conn) error { return nil }
	t.Cleanup(func() { verifyPeer = verifyWatcher })
	d, hosts := newTestDaemon(t)
	resp := d.Handle(api.Request{Cmd: api.CmdBudgetAdd, Sites: []string{"chatgpt.com"}, Minutes: 1, Name: "chatgpt"})
	if !resp.OK {
		t.Fatal(resp.Error)
	}
	read := func() string { b, _ := os.ReadFile(hosts); return string(b) }

	// Sem vigia: bloqueado (falha fechada) e o estado diz porquê.
	d.tick()
	if !strings.Contains(read(), "0.0.0.0 chatgpt.com\n") {
		t.Fatal("sem vigia devia bloquear")
	}
	if st := d.Handle(api.Request{Cmd: api.CmdStatus}).Watcher; st == nil || st.OK || st.Problem == "" {
		t.Fatalf("watcher = %+v", st)
	}

	// O vigia reporta: abre. 5 s à frente no ChatGPT descontam 5 s.
	now := d.clock.Now()
	d.watch = watchState{at: now.Add(-5 * time.Second), host: "chatgpt.com", readable: true}
	if r := d.watchReport(nil, api.Request{Cmd: api.CmdWatchReport, App: "com.google.Chrome", Host: "www.chatgpt.com", Readable: true}); !r.OK {
		t.Fatal(r.Error)
	}
	if used := d.st.Budgets[0].UsedToday(now); used < 4 || used > 6 {
		t.Fatalf("usado = %d s", used)
	}
	d.tick()
	if strings.Contains(read(), " chatgpt.com\n") {
		t.Fatal("com saldo devia estar aberto")
	}

	// Ausente (sem mexer no rato há muito): não conta.
	before := d.st.Budgets[0].UsedToday(now)
	d.watch = watchState{at: d.clock.Now().Add(-5 * time.Second), host: "chatgpt.com", readable: true, idle: 3600}
	d.watchReport(nil, api.Request{Host: "chatgpt.com", Readable: true})
	if d.st.Budgets[0].UsedToday(now) != before {
		t.Fatal("tempo ausente não devia contar")
	}

	// Outro site à frente: não conta.
	d.watch = watchState{at: d.clock.Now().Add(-5 * time.Second), host: "github.com", readable: true}
	d.watchReport(nil, api.Request{Host: "chatgpt.com", Readable: true})
	if d.st.Budgets[0].UsedToday(now) != before {
		t.Fatal("outro site não devia contar")
	}

	// Gasta o resto: bloqueia.
	d.st.Budgets[0].Used[d.st.Budgets[0].Day(now)] = 58
	d.watch = watchState{at: d.clock.Now().Add(-5 * time.Second), host: "chatgpt.com", readable: true}
	d.watchReport(nil, api.Request{Host: "chatgpt.com", Readable: true})
	d.tick()
	if !strings.Contains(read(), "0.0.0.0 chatgpt.com\n") {
		t.Fatal("esgotado devia bloquear")
	}
	if r := d.watchReport(nil, api.Request{Host: "chatgpt.com", Readable: true}); !r.Leave {
		t.Fatal("o vigia devia tirar o site esgotado do ecrã")
	}
	if r := d.watchReport(nil, api.Request{Host: "github.com", Readable: true}); r.Leave {
		t.Fatal("outro site não deve sair")
	}

	// Browser que não dá para ler (ex.: Firefox): falha fechada.
	d.st.Budgets[0].Used[d.st.Budgets[0].Day(now)] = 0
	d.watchReport(nil, api.Request{App: "org.mozilla.firefox", Readable: false})
	d.tick()
	if strings.Contains(read(), " chatgpt.com\n") {
		t.Fatal("uma falha pontual não devia bloquear logo")
	}
	d.watch.unreadableSince = d.clock.Now().Add(-11 * time.Second)
	d.watchReport(nil, api.Request{App: "org.mozilla.firefox", Readable: false})
	d.tick()
	if !strings.Contains(read(), "0.0.0.0 chatgpt.com\n") {
		t.Fatal("sem conseguir ler o site devia bloquear")
	}
	if st := d.Handle(api.Request{Cmd: api.CmdStatus}).Watcher; st.OK || !strings.Contains(st.Problem, "Automação") {
		t.Fatalf("watcher = %+v", st)
	}
}

func TestWatchReportOnlyBySocket(t *testing.T) {
	d, _ := newTestDaemon(t)
	if r := d.Handle(api.Request{Cmd: api.CmdWatchReport, Host: "x.com", Readable: true}); r.OK {
		t.Fatal("a API web não pode aceitar relatórios do vigia")
	}
}

func TestBudgetValidation(t *testing.T) {
	d, _ := newTestDaemon(t)
	for _, req := range []api.Request{
		{Cmd: api.CmdBudgetAdd, Sites: []string{"x.com"}},
		{Cmd: api.CmdBudgetAdd, Sites: []string{"x.com"}, Minutes: 24 * 60},
		{Cmd: api.CmdBudgetAdd, Sites: []string{"internet"}, Minutes: 10},
		{Cmd: api.CmdBudgetAdd, Sites: []string{"adulto"}, Minutes: 10},
	} {
		if r := d.Handle(req); r.OK {
			t.Fatalf("devia recusar %+v", req)
		}
	}
}
