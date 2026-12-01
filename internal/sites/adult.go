package sites

import (
	"bufio"
	"bytes"
	"compress/gzip"
	_ "embed"
	"sort"
	"strings"
	"sync"
)

// Adult é o "site" especial que bloqueia os sites de conteúdo adulto (a lista
// embutida abaixo). Tal como Internet, aceita exceções: os sites que continuam
// a abrir.
const Adult = "+adulto"

// Lista de domínios de conteúdo adulto, comprimida e embutida no binário para
// funcionar sem internet e não haver um ficheiro externo que se possa apagar.
//
// Fonte: StevenBlack/hosts, extensão "porn" (alternates/porn-only), licença
// MIT — https://github.com/StevenBlack/hosts. Para atualizar: `make adulto`.
//
//go:embed adult_domains.txt.gz
var adultGz []byte

var (
	adultOnce  sync.Once
	adultHosts []string
)

// AdultList devolve os hostnames da lista (ordenados), cada domínio principal
// também com "www.". O /etc/hosts não aceita curingas.
func AdultList() []string {
	adultOnce.Do(func() {
		zr, err := gzip.NewReader(bytes.NewReader(adultGz))
		if err != nil {
			return
		}
		defer zr.Close()
		seen := map[string]bool{}
		sc := bufio.NewScanner(zr)
		for sc.Scan() {
			h := strings.TrimSpace(sc.Text())
			if h == "" || strings.HasPrefix(h, "#") || forbidden[h] || !hostRe.MatchString(h) {
				continue
			}
			seen[h] = true
			if !strings.HasPrefix(h, "www.") {
				seen["www."+h] = true
			}
		}
		out := make([]string, 0, len(seen))
		for h := range seen {
			out = append(out, h)
		}
		sort.Strings(out)
		adultHosts = out
	})
	return adultHosts
}

// AdultHosts devolve os hostnames de conteúdo adulto a bloquear, sem os das
// exceções: cada exceção abre o próprio domínio, o domínio principal e todos
// os subdomínios (como no bloqueio de toda a internet, ver AllowDomains).
func AdultHosts(allow []string) []string {
	all := AdultList()
	if len(allow) == 0 {
		return all
	}
	open := AllowDomains(allow)
	out := make([]string, 0, len(all))
	for _, h := range all {
		if !coveredBy(h, open) {
			out = append(out, h)
		}
	}
	return out
}

// coveredBy diz se h é um dos domínios ou subdomínio de um deles.
func coveredBy(h string, domains []string) bool {
	for _, d := range domains {
		if h == d || strings.HasSuffix(h, "."+d) {
			return true
		}
	}
	return false
}
