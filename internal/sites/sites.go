// Package sites normaliza domínios e gera as variantes que são bloqueadas.
package sites

import (
	"fmt"
	"net/url"
	"regexp"
	"sort"
	"strings"

	"golang.org/x/net/publicsuffix"
)

var hostRe = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$`)

// Nunca bloqueamos estes (quebrariam o sistema ou o próprio bloqueador).
var forbidden = map[string]bool{
	"localhost":    true,
	"apple.com":    true,
	"icloud.com":   true,
	"pool.ntp.org": true,
}

// Internet é o "site" especial que bloqueia toda a ligação à internet.
const Internet = "*"

// Normalize aceita "https://www.YouTube.com/watch?v=1" e devolve "youtube.com".
// "internet" ou "*" viram Internet; "adulto" vira Adult.
func Normalize(raw string) (string, error) {
	s := strings.TrimSpace(strings.ToLower(raw))
	if s == "" {
		return "", fmt.Errorf("site vazio")
	}
	if s == Internet || s == "internet" || s == "toda a internet" {
		return Internet, nil
	}
	switch s {
	case Adult, "adulto", "adult", "conteudo adulto", "conteúdo adulto", "sites adultos", "porno", "porn":
		return Adult, nil
	}
	if !strings.Contains(s, "://") {
		s = "http://" + s
	}
	u, err := url.Parse(s)
	if err != nil {
		return "", fmt.Errorf("site inválido %q: %w", raw, err)
	}
	h := strings.TrimSuffix(u.Hostname(), ".")
	h = strings.TrimPrefix(h, "*.")
	h = strings.TrimPrefix(h, "www.")
	if !hostRe.MatchString(h) {
		return "", fmt.Errorf("site inválido %q", raw)
	}
	if forbidden[h] {
		return "", fmt.Errorf("o site %q não pode ser bloqueado", h)
	}
	return h, nil
}

// NormalizeAll normaliza, remove duplicados e ordena.
func NormalizeAll(raw []string) ([]string, error) {
	seen := map[string]bool{}
	var out []string
	for _, r := range raw {
		h, err := Normalize(r)
		if err != nil {
			return nil, err
		}
		if !seen[h] {
			seen[h] = true
			out = append(out, h)
		}
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("informe pelo menos um site")
	}
	sort.Strings(out)
	return out, nil
}

// NormalizeAllow normaliza as exceções ao bloqueio de toda a internet ou do
// conteúdo adulto. Só faz sentido se sites contiver Internet ou Adult; a
// lista pode ser vazia.
func NormalizeAllow(sites, raw []string) ([]string, error) {
	if len(raw) == 0 {
		return nil, nil
	}
	special := false
	for _, s := range sites {
		special = special || s == Internet || s == Adult
	}
	if !special {
		return nil, fmt.Errorf("exceções só existem no bloqueio de toda a internet ou do conteúdo adulto")
	}
	seen := map[string]bool{}
	var out []string
	for _, r := range raw {
		h, err := Normalize(r)
		if err != nil && !strings.Contains(err.Error(), "não pode ser bloqueado") {
			return nil, err
		}
		if h == Internet || h == Adult {
			return nil, fmt.Errorf("a exceção tem de ser um site")
		}
		if h == "" || forbidden[h] {
			continue // nunca são bloqueados, não precisam de exceção
		}
		if !seen[h] {
			seen[h] = true
			out = append(out, h)
		}
	}
	sort.Strings(out)
	return out, nil
}

// O /etc/hosts não aceita curingas, então cobrimos os subdomínios mais comuns.
var commonSubdomains = []string{"", "www.", "m.", "mobile.", "web.", "app.", "api."}

// Expand devolve todos os hostnames a serem bloqueados para os domínios dados.
func Expand(domains []string) []string {
	seen := map[string]bool{}
	var out []string
	for _, d := range domains {
		if d == Internet || d == Adult {
			continue
		}
		for _, p := range commonSubdomains {
			h := p + d
			if !seen[h] {
				seen[h] = true
				out = append(out, h)
			}
		}
	}
	sort.Strings(out)
	return out
}

// Companions: domínios de que um site precisa para funcionar (scripts,
// login, vídeo). Permitir o site permite-os também.
var Companions = map[string][]string{
	"chatgpt.com": {"openai.com", "oaistatic.com", "oaiusercontent.com", "challenges.cloudflare.com"},
	"openai.com":  {"chatgpt.com", "oaistatic.com", "oaiusercontent.com", "challenges.cloudflare.com"},
	"claude.ai":   {"anthropic.com", "claudeusercontent.com", "challenges.cloudflare.com"},
	"youtube.com": {"googlevideo.com", "ytimg.com", "ggpht.com", "youtube-nocookie.com", "gstatic.com"},
	// cloudfront.net é um sufixo público: só este CDN do Duolingo é aberto.
	"duolingo.com": {"d35aaqx5ub95lt.cloudfront.net"},
}

// UploadHosts: serviços de armazenamento para onde os sites costumam mandar
// os ficheiros enviados (vídeos, imagens). O endereço exato só aparece no
// momento do envio, por isso, durante a pausa de um temporizador com a
// internet bloqueada, abrem-se estes serviços inteiros. Não são sites que se
// possam "navegar".
var UploadHosts = []string{
	"amazonaws.com", "cloudfront.net", "r2.cloudflarestorage.com", "storage.googleapis.com",
	"b-cdn.net", "bunnycdn.com", "backblazeb2.com", "digitaloceanspaces.com",
	"wasabisys.com", "blob.core.windows.net", "akamaized.net",
}

// IsUploadHost diz se d é um dos UploadHosts.
func IsUploadHost(d string) bool {
	for _, h := range UploadHosts {
		if d == h {
			return true
		}
	}
	return false
}

// AllowDomains devolve os domínios (cada um com todos os subdomínios) que
// uma lista de exceções abre: os próprios, o domínio principal de cada um
// (permitir "app.exemplo.com" abre "exemplo.com", onde costumam estar a API
// e o login) e os Companions.
func AllowDomains(allow []string) []string {
	seen := map[string]bool{}
	var out []string
	add := func(d string) {
		if !seen[d] {
			seen[d] = true
			out = append(out, d)
		}
	}
	for _, d := range allow {
		add(d)
		root, err := publicsuffix.EffectiveTLDPlusOne(d)
		if err == nil {
			add(root)
		} else {
			root = d
		}
		for _, c := range Companions[root] {
			add(c)
		}
	}
	sort.Strings(out)
	return out
}

// ExpandAllow são os nomes resolvidos à partida para as exceções (os
// restantes subdomínios são abertos quando o Mac os resolve; ver
// enforce.DNSProxy).
func ExpandAllow(allow []string) []string {
	return Expand(AllowDomains(allow))
}

// Servidores de DNS-over-HTTPS. Navegadores com "DNS seguro" ignoram o
// /etc/hosts, então bloqueamos esses endpoints durante um bloqueio para forçar
// o navegador a voltar ao DNS do sistema.
var DoHHosts = []string{
	"dns.google", "dns.google.com", "8888.google",
	"cloudflare-dns.com", "mozilla.cloudflare-dns.com", "chrome.cloudflare-dns.com",
	"one.one.one.one", "1dot1dot1dot1.cloudflare-dns.com",
	"dns.quad9.net", "dns9.quad9.net", "dns10.quad9.net", "dns11.quad9.net",
	"doh.opendns.com", "dns.opendns.com", "doh.familyshield.opendns.com",
	"dns.nextdns.io", "doh.cleanbrowsing.org", "dns.adguard.com", "dns.adguard-dns.com",
	"doh.dns.sb", "dns.mullvad.net", "doh.mullvad.net",
	// iCloud Private Relay contorna o DNS do sistema no Safari.
	"mask.icloud.com", "mask-h2.icloud.com", "mask-api.icloud.com",
}

// DoHIPs são bloqueados apenas na porta 443 (DNS comum na 53 continua funcionando).
var DoHIPs = []string{
	"8.8.8.8", "8.8.4.4", "1.1.1.1", "1.0.0.1", "9.9.9.9", "149.112.112.112",
	"208.67.222.222", "208.67.220.220", "94.140.14.14", "94.140.15.15",
	"45.90.28.0", "45.90.30.0", "185.228.168.168", "185.222.222.222",
	"2001:4860:4860::8888", "2001:4860:4860::8844",
	"2606:4700:4700::1111", "2606:4700:4700::1001",
	"2620:fe::fe", "2620:fe::9",
}
