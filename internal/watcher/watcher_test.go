package watcher

import (
	"errors"
	"testing"
)

type fake struct {
	app      string
	appErr   error
	url      string
	noWindow bool
	urlErr   error
}

func (f fake) FrontApp() (string, error) { return f.app, f.appErr }
func (f fake) TabURL(string, Kind) (string, bool, error) {
	return f.url, f.noWindow, f.urlErr
}
func (f fake) IdleSeconds() int { return 7 }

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
		r := Observe(c.p)
		if r.Host != c.host || r.Readable != c.readable || r.Idle != 7 {
			t.Errorf("%s: %+v", c.name, r)
		}
	}
}
