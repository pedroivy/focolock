package sites

import (
	"slices"
	"testing"
)

func TestNormalizeAdult(t *testing.T) {
	for _, in := range []string{"adulto", "Adult", "conteúdo adulto", "porn", Adult} {
		if got, err := Normalize(in); err != nil || got != Adult {
			t.Fatalf("%q -> %q, %v", in, got, err)
		}
	}
	allow, err := NormalizeAllow([]string{Adult}, []string{"https://www.ivyflash.com/video/1"})
	if err != nil || !slices.Equal(allow, []string{"ivyflash.com"}) {
		t.Fatalf("allow = %v, %v", allow, err)
	}
	if _, err := NormalizeAllow([]string{Adult}, []string{"adulto"}); err == nil {
		t.Fatal("a exceção não pode ser a categoria")
	}
	if _, err := NormalizeAllow([]string{"x.com"}, []string{"y.com"}); err == nil {
		t.Fatal("exceções só com internet ou conteúdo adulto")
	}
	if got := Expand([]string{Adult, "x.com"}); slices.Contains(got, Adult) || !slices.Contains(got, "x.com") {
		t.Fatalf("expand = %v", got)
	}
}

func TestAdultList(t *testing.T) {
	all := AdultList()
	if len(all) < 50000 {
		t.Fatalf("lista pequena demais: %d", len(all))
	}
	for _, h := range []string{"pornhub.com", "www.pornhub.com", "xvideos.com", "xhamster.com"} {
		if !slices.Contains(all, h) {
			t.Fatalf("falta %s", h)
		}
	}
	for _, h := range []string{"google.com", "youtube.com", "apple.com", "github.com", "wikipedia.org"} {
		if slices.Contains(all, h) {
			t.Fatalf("%s não é conteúdo adulto", h)
		}
	}
	if !slices.IsSorted(all) {
		t.Fatal("lista tem de estar ordenada")
	}
}

func TestAdultHostsAllow(t *testing.T) {
	got := AdultHosts([]string{"xhamster.com"})
	for _, h := range got {
		if h == "xhamster.com" || h == "www.xhamster.com" || len(h) > len(".xhamster.com") && h[len(h)-len(".xhamster.com"):] == ".xhamster.com" {
			t.Fatalf("%s devia estar aberto", h)
		}
	}
	if !slices.Contains(got, "pornhub.com") {
		t.Fatal("o resto continua bloqueado")
	}
	if len(got) >= len(AdultList()) {
		t.Fatal("a exceção devia tirar nomes da lista")
	}
}
