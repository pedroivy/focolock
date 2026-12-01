// Package api é o protocolo entre a CLI e o daemon: JSON por um socket Unix.
//
// Repare que não existe comando para cancelar ou encurtar um bloqueio — só
// para criar. Por isso o socket pode ser aberto a qualquer usuário.
package api

import (
	"encoding/json"
	"fmt"
	"net"
	"time"

	"github.com/pedroivy/focolock/internal/state"
)

const SocketPath = "/var/run/focolock.sock"

// TokenPath guarda o token da API web local. A app nativa lê daqui; sites
// abertos no navegador não conseguem ler ficheiros, então não conseguem
// criar bloqueios em seu nome.
const TokenPath = "/var/run/focolock.token"

const (
	CmdStatus         = "status"
	CmdLock           = "lock"
	CmdScheduleAdd    = "schedule_add"
	CmdScheduleRemove = "schedule_remove"
	CmdScheduleDelay  = "schedule_delay"
	CmdTimerAdd       = "timer_add"
	CmdTimerUse       = "timer_use"
	CmdTimerRemove    = "timer_remove"
	CmdTimerEmergency = "timer_emergency"
	CmdBudgetAdd      = "budget_add"
	CmdBudgetRemove   = "budget_remove"
	// CmdWatchReport: o vigia diz o que está à frente no ecrã (só pelo socket
	// e só do próprio binário instalado; ver daemon.verifyWatcher).
	CmdWatchReport = "watch_report"
)

type Request struct {
	Cmd   string   `json:"cmd"`
	Sites []string `json:"sites,omitempty"`
	// Allow: com Sites = ["*"] (toda a internet) ou ["+adulto"] (conteúdo
	// adulto), sites que continuam acessíveis.
	Allow []string `json:"allow,omitempty"`

	// lock: duração OU horário de término "HH:MM" (próxima ocorrência, no fuso TZ).
	For   time.Duration `json:"for,omitempty"`
	Until string        `json:"until,omitempty"`

	// schedule_add
	Name string         `json:"name,omitempty"`
	Days []time.Weekday `json:"days,omitempty"`
	From string         `json:"from,omitempty"`
	To   string         `json:"to,omitempty"`
	TZ   string         `json:"tz,omitempty"`

	// schedule_remove, timer_use, timer_remove
	ID string `json:"id,omitempty"`

	// timer_add (usa também Name e Sites)
	Periods []Period `json:"periods,omitempty"`
	// timer_use: índice do período em Periods
	Period int `json:"period,omitempty"`
	// schedule_delay: minutos a adiar a janela de hoje; budget_add: minutos por dia
	Minutes int `json:"minutes,omitempty"`

	// watch_report (vigia): app à frente (bundle id), site do separador ativo
	// (ou o site da app, ex.: ChatGPT), se deu para ler o site, e segundos sem
	// mexer no rato/teclado.
	App      string `json:"app,omitempty"`
	Host     string `json:"host,omitempty"`
	Readable bool   `json:"readable,omitempty"`
	Idle     int    `json:"idle,omitempty"`
}

// Period é um período de um temporizador como chega da app/CLI.
type Period struct {
	From    string `json:"from"` // "HH:MM"
	To      string `json:"to"`   // "HH:MM"; "23:59" ou "24:00" para o fim do dia
	Minutes int    `json:"minutes"`
}

// WatcherStatus: estado do vigia que mede o tempo dos limites diários.
type WatcherStatus struct {
	OK      bool      `json:"ok"`
	At      time.Time `json:"at,omitempty"` // último relatório
	App     string    `json:"app,omitempty"`
	Host    string    `json:"host,omitempty"`
	Problem string    `json:"problem,omitempty"`
}

type Response struct {
	OK      bool      `json:"ok"`
	Error   string    `json:"error,omitempty"`
	Message string    `json:"message,omitempty"`
	Now     time.Time `json:"now"`
	Active  []string  `json:"active,omitempty"`
	Allow   []string  `json:"allow,omitempty"` // exceções ativas ao bloqueio da internet
	// AdultAllow: exceções ativas ao bloqueio do conteúdo adulto.
	AdultAllow []string `json:"adultAllow,omitempty"`
	// Watcher: estado do vigia (limites diários).
	Watcher *WatcherStatus `json:"watcher,omitempty"`
	// Track (resposta ao vigia): há limites diários; sem eles o vigia só
	// diz que está vivo, sem ler o browser.
	Track bool `json:"track,omitempty"`
	// Leave (resposta ao vigia): o site à frente acabou os minutos de hoje;
	// o vigia troca o separador pela página de limite atingido.
	Leave   bool         `json:"leave,omitempty"`
	Guarded bool         `json:"guarded"`
	State   *state.State `json:"state,omitempty"`
}

// Call envia uma requisição ao daemon.
func Call(req Request, timeout time.Duration) (*Response, error) {
	conn, err := net.DialTimeout("unix", SocketPath, timeout)
	if err != nil {
		return nil, fmt.Errorf("não consegui falar com o daemon (%v). Ele está instalado? Rode: sudo focolock instalar", err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(timeout))
	if err := json.NewEncoder(conn).Encode(req); err != nil {
		return nil, err
	}
	var resp Response
	if err := json.NewDecoder(conn).Decode(&resp); err != nil {
		return nil, err
	}
	if !resp.OK {
		return &resp, fmt.Errorf("%s", resp.Error)
	}
	return &resp, nil
}
