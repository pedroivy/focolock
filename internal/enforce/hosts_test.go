package enforce

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/pedroivy/focolock/internal/sites"
)

const original = "127.0.0.1 localhost\n255.255.255.255 broadcasthost\n::1 localhost\n"

func TestRenderHostsRoundTrip(t *testing.T) {
	blocked := RenderHosts([]byte(original), []string{"x.com", "www.x.com"})
	s := string(blocked)
	if !strings.HasPrefix(s, original) || !strings.Contains(s, "0.0.0.0 x.com\n") || !strings.Contains(s, "::0 www.x.com\n") {
		t.Fatalf("hosts inesperado:\n%s", s)
	}
	// Idempotente.
	if again := RenderHosts(blocked, []string{"x.com", "www.x.com"}); string(again) != s {
		t.Fatalf("não idempotente:\n%s", again)
	}
	// Remover restaura o original.
	if cleared := RenderHosts(blocked, nil); string(cleared) != original {
		t.Fatalf("não restaurou:\n%q", cleared)
	}
}

func TestRenderHostsNoTrailingNewline(t *testing.T) {
	got := string(RenderHosts([]byte("127.0.0.1 localhost"), []string{"a.com"}))
	if !strings.HasPrefix(got, "127.0.0.1 localhost\n# >>> focolock") {
		t.Fatalf("got %q", got)
	}
}

func TestRenderPF(t *testing.T) {
	got := RenderPF([]string{"1.2.3.4"}, []string{"8.8.8.8"}, false, false, nil)
	for _, want := range []string{"<focolock_sites> const { 1.2.3.4 }", "to <focolock_doh> port 443"} {
		if !strings.Contains(got, want) {
			t.Errorf("faltou %q em:\n%s", want, got)
		}
	}
	if strings.Contains(RenderPF(nil, nil, false, false, nil), "block") {
		t.Error("sem sites não deveria haver regras")
	}
	all := RenderPF([]string{"1.2.3.4"}, []string{"8.8.8.8"}, true, false, nil)
	// O loopback tem de passar antes do bloqueio total, senão a app perde o serviço.
	if i, j := strings.Index(all, "pass out quick on lo0"), strings.Index(all, "block drop out quick all"); i < 0 || j < 0 || i > j {
		t.Errorf("regras de internet erradas:\n%s", all)
	}
}

func TestRenderPFInternetWithExceptions(t *testing.T) {
	got := RenderPF(nil, []string{"8.8.8.8"}, true, true, []string{"1.2.3.4", "2001:db8::1"})
	order := []string{
		"table <focolock_allow> persist { 1.2.3.4, 2001:db8::1 }",
		"table <focolock_doh> const { 8.8.8.8 }",
		"pass out quick on lo0 all no state",
		"to <focolock_doh> port { 443, 853 }",
		"pass out quick proto { tcp, udp } from any to any port 53",
		"pass out quick from any to <focolock_allow>",
		"block drop out quick all",
	}
	last := -1
	for _, want := range order {
		i := strings.Index(got, want)
		if i < 0 || i < last {
			t.Fatalf("faltou ou fora de ordem %q em:\n%s", want, got)
		}
		last = i
	}
	// Sem exceções, nem o DNS passa.
	if strings.Contains(RenderPF(nil, nil, true, false, nil), "port 53") {
		t.Error("sem exceções o DNS não deveria passar")
	}
}

func TestRenderPFExceptionsWithoutIPsYet(t *testing.T) {
	got := RenderPF(nil, nil, true, true, nil)
	for _, want := range []string{"table <focolock_allow> persist\n", "pass out quick from any to <focolock_allow>", "port 53"} {
		if !strings.Contains(got, want) {
			t.Errorf("faltou %q em:\n%s", want, got)
		}
	}
}

func TestApplyAdult(t *testing.T) {
	dir := t.TempDir()
	hf := filepath.Join(dir, "hosts")
	if err := os.WriteFile(hf, []byte("127.0.0.1 localhost\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	e := &Enforcer{HostsFile: hf}
	read := func() string { b, _ := os.ReadFile(hf); return string(b) }

	e.Apply([]string{sites.Adult}, nil, []string{"xhamster.com"})
	h := read()
	for _, want := range []string{"127.0.0.1 localhost", "0.0.0.0 pornhub.com\n", "0.0.0.0 dns.google\n"} {
		if !strings.Contains(h, want) {
			t.Fatalf("falta %q", want)
		}
	}
	if strings.Contains(h, " xhamster.com\n") || strings.Contains(h, " www.xhamster.com\n") {
		t.Fatal("exceção não devia estar bloqueada")
	}

	// Alguém apaga a secção: volta no ciclo seguinte (mesmo com a cache).
	if err := os.WriteFile(hf, []byte("127.0.0.1 localhost\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	e.Apply([]string{sites.Adult}, nil, []string{"xhamster.com"})
	if !strings.Contains(read(), "0.0.0.0 pornhub.com\n") {
		t.Fatal("bloqueio devia voltar")
	}

	// Mudar a exceção muda o ficheiro.
	e.Apply([]string{sites.Adult}, nil, nil)
	if !strings.Contains(read(), "0.0.0.0 xhamster.com\n") {
		t.Fatal("sem exceção, xhamster.com devia estar bloqueado")
	}

	// Fim do bloqueio: o hosts volta ao original.
	e.Apply(nil, nil, nil)
	if got := read(); got != "127.0.0.1 localhost\n" {
		t.Fatalf("hosts = %q", got)
	}
}
