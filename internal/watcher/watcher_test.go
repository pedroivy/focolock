package watcher

import (
	"errors"
	"testing"

	"github.com/pedroivy/focolock/internal/api"
)

type fake struct {
	app      string
	appErr   error
	url      string
	noWindow bool
	urlErr   error
	left     string
}

func (f *fake) FrontApp() (string, error) { return f.app, f.appErr }
func (f *fake) TabURL(string, Kind) (string, bool, error) {
	return f.url, f.noWindow, f.urlErr
}
func (f *fake) IdleSeconds() int { return 7 }
func (f *fake) Leave(_ string, _ Kind, to string) error {
	f.left = to
	return nil
}

func TestObserve(t *testing.T) {
	cases := []struct {
		name     string
		p        fake
		host     string
		readable bool
	}{
		{"chrome", fake{app: "com.google.Chrome", url: "https://www.ChatGPT.com/c/1"}, "www.chatgpt.com", true},
		{"safari", fake{app: "com.apple.Safari", url: "https://x.com/home"}, "x.com", true},
		{"sem janelas", fake{app: "com.apple.Safari", noWindow: true}, "", true},
		{"sem permissão", fake{app: "com.brave.Browser", urlErr: errors.New("-1743")}, "", false},
		{"firefox", fake{app: "org.mozilla.firefox"}, "", false},
		{"app chatgpt", fake{app: "com.openai.chat"}, "chatgpt.com", true},
		{"outra app", fake{app: "com.apple.Terminal"}, "", true},
		{"sem app", fake{appErr: errors.New("x")}, "", false},
		{"about:blank", fake{app: "com.google.Chrome", url: "about:blank"}, "", true},
	}
	for _, c := range cases {
		r := Observe(&c.p)
		if r.Host != c.host || r.Readable != c.readable || r.Idle != 7 {
			t.Errorf("%s: %+v", c.name, r)
		}
	}
}

func TestAfterReportLeaves(t *testing.T) {
	f := &fake{}
	req := api.Request{App: "com.google.Chrome", Host: "gemini.google.com", Readable: true}
	AfterReport(f, req, &api.Response{OK: true})
	if f.left != "" {
		t.Fatal("com saldo não devia sair")
	}
	AfterReport(f, req, &api.Response{OK: true, Leave: true})
	if f.left != "http://127.0.0.1:47811/limite?site=gemini.google.com" {
		t.Fatalf("left = %q", f.left)
	}
}
