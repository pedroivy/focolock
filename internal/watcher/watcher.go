// Package watcher é o vigia dos limites diários: corre na sessão do
// utilizador (LaunchAgent), vê a cada poucos segundos que app está à frente e,
// num browser, o site do separador ativo, e diz isso ao serviço. O serviço é
// que conta o tempo (ver daemon.watchReport).
package watcher

import (
	"log"
	"net/url"
	"os/exec"
	"strings"
	"time"

	"github.com/pedroivy/focolock/internal/api"
)

const (
	interval      = 3 * time.Second  // com limites diários
	idleInterval  = 10 * time.Second // sem limites: só diz que está vivo
	reportTimeout = 3 * time.Second
)

// Kind: como ler o site de um browser.
type Kind int

const (
	NotBrowser Kind = iota
	Safari          // URL of front document
	Chromium        // URL of active tab of front window
	Unreadable      // browser sem AppleScript (ex.: Firefox)
)

// Browsers: bundle id -> como ler o separador ativo.
var Browsers = map[string]Kind{
	"com.apple.Safari":                    Safari,
	"com.apple.SafariTechnologyPreview":   Safari,
	"com.google.Chrome":                   Chromium,
	"com.google.Chrome.beta":              Chromium,
	"com.google.Chrome.dev":               Chromium,
	"com.google.Chrome.canary":            Chromium,
	"org.chromium.Chromium":               Chromium,
	"com.brave.Browser":                   Chromium,
	"com.brave.Browser.beta":              Chromium,
	"com.microsoft.edgemac":               Chromium,
	"com.microsoft.edgemac.Beta":          Chromium,
	"company.thebrowser.Browser":          Chromium, // Arc
	"com.operasoftware.Opera":             Chromium,
	"com.vivaldi.Vivaldi":                 Chromium,
	"org.mozilla.firefox":                 Unreadable,
	"org.mozilla.firefoxdeveloperedition": Unreadable,
	"org.mozilla.nightly":                 Unreadable,
	"org.torproject.torbrowser":           Unreadable,
	"app.zen-browser.zen":                 Unreadable,
	"com.duckduckgo.macos.browser":        Unreadable,
	"com.kagi.kagimacOS":                  Unreadable, // Orion
	"org.waterfoxproject.waterfox":        Unreadable,
	"io.sidekick.mac":                     Unreadable,
}

// Apps: apps de sites (o tempo nelas conta para o site).
var Apps = map[string]string{
	"com.openai.chat":                 "chatgpt.com",
	"com.anthropic.claudefordesktop":  "claude.ai",
	"com.hnc.Discord":                 "discord.com",
	"com.tinyspeck.slackmacgap":       "slack.com",
	"net.whatsapp.WhatsApp":           "whatsapp.com",
	"desktop.WhatsApp":                "whatsapp.com",
	"com.spotify.client":              "spotify.com",
	"ru.keepcoder.Telegram":           "telegram.org",
	"org.telegram.desktop":            "telegram.org",
	"com.facebook.archon.developerID": "messenger.com",
	"com.netflix.Netflix":             "netflix.com",
}

// Probe lê o que está à frente (implementação por sistema).
type Probe interface {
	FrontApp() (string, error)
	// TabURL: URL do separador ativo; noWindow = browser sem janelas.
	TabURL(bundle string, k Kind) (u string, noWindow bool, err error)
	IdleSeconds() int
	// Leave troca o separador ativo por outro URL.
	Leave(bundle string, k Kind, to string) error
}

// LimitURL: página de limite atingido (servida pelo serviço).
func LimitURL(host string) string {
	return "http://127.0.0.1:47811/limite?site=" + url.QueryEscape(host)
}

// AfterReport: se o site à frente acabou os minutos, tira-o do ecrã (a
// página já aberta continuaria a funcionar até ser recarregada).
func AfterReport(p Probe, req api.Request, resp *api.Response) {
	if resp == nil || !resp.Leave || req.Host == "" {
		return
	}
	switch k := Browsers[req.App]; k {
	case Safari, Chromium:
		if err := p.Leave(req.App, k, LimitURL(req.Host)); err != nil {
			log.Printf("vigia: fechar %s: %v", req.Host, err)
		}
	case NotBrowser:
		// App de um site (ex.: ChatGPT): esconde-a.
		if req.App != "" {
			_ = exec.Command("/usr/bin/osascript", "-e", `tell application id "`+req.App+`" to hide`).Run()
		}
	}
}

// Observe monta o relatório.
func Observe(p Probe) api.Request {
	req := api.Request{Cmd: api.CmdWatchReport, Idle: p.IdleSeconds()}
	app, err := p.FrontApp()
	if err != nil {
		// Sem saber o que está à frente não dá para contar: falha fechada.
		return req
	}
	req.App = app
	switch k := Browsers[app]; k {
	case NotBrowser:
		req.Readable = true
		req.Host = Apps[app]
	case Unreadable:
		req.Readable = false
	default:
		u, noWindow, err := p.TabURL(app, k)
		switch {
		case noWindow:
			req.Readable = true
		case err != nil:
			req.Readable = false
		default:
			req.Readable = true
			req.Host = Host(u)
		}
	}
	return req
}

// Host extrai o host de um URL ("" para páginas internas como about:blank).
func Host(raw string) string {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return ""
	}
	return strings.TrimSuffix(strings.ToLower(u.Hostname()), ".")
}

// Run é o ciclo do vigia (focolock vigiar).
func Run() error {
	p := NewProbe()
	track := true
	lastErr := ""
	for {
		var req api.Request
		if track {
			req = Observe(p)
		} else {
			// Nada a medir: diz só que está vivo (sem perguntar nada ao browser).
			req = api.Request{Cmd: api.CmdWatchReport, Readable: true, Idle: p.IdleSeconds()}
		}
		resp, err := api.Call(req, reportTimeout)
		if err != nil {
			if err.Error() != lastErr {
				log.Printf("vigia: %v", err)
				lastErr = err.Error()
			}
		} else {
			lastErr = ""
			track = resp.Track
			AfterReport(p, req, resp)
		}
		if track {
			time.Sleep(interval)
		} else {
			time.Sleep(idleInterval)
		}
	}
}
