package enforce

import (
	"bytes"
	"log"
	"net/netip"
	"net/url"
	"os"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/pedroivy/focolock/internal/sites"
	"github.com/pedroivy/focolock/internal/state"
)

const HostsPath = "/etc/hosts"

// IPRefresh: com que frequência re-resolvemos os IPs dos sites (CDNs mudam).
const IPRefresh = 10 * time.Minute

// AllowRefresh: as exceções ao bloqueio da internet são re-resolvidas mais
// vezes, porque um IP que mudou deixa o site permitido inacessível.
const AllowRefresh = 2 * time.Minute

// Enforcer mantém o sistema de acordo com a lista de domínios ativos.
// Apply é chamado a cada poucos segundos: se alguém editar o /etc/hosts ou
// limpar o firewall, o bloqueio volta no próximo ciclo.
type Enforcer struct {
	BlockIPs  bool   // também bloquear por IP no firewall (mais forte, pode afetar CDNs compartilhadas)
	HostsFile string // padrão: /etc/hosts
	// ResolverDir: onde escrever /etc/resolver/<domínio> para as exceções
	// (vazio = não escrever). DNS recebe as consultas desses domínios.
	ResolverDir string
	DNS         *DNSProxy
	// Discover: abrir também os domínios de que as páginas permitidas
	// precisam (ver Discover). Fetch substitui o download (testes).
	Discover bool
	Fetch    func(u *url.URL) (string, error)

	lastDomains []string
	lastAllow   []string
	// Conteúdo adulto: a lista (~150 mil nomes) só é filtrada de novo quando
	// as exceções mudam.
	lastAdultAllow []string
	adultHosts     []string
	adultReady     bool
	// Último /etc/hosts escrito/conferido: se as regras e o ficheiro (tamanho
	// e data) não mudaram, não é preciso lê-lo e compará-lo outra vez.
	hostsKey  string
	hostsSize int64
	hostsMod  time.Time
	lastPF    string
	ips       []string
	ipsAt     time.Time
	allowIPs  []string
	allowAt   time.Time

	dynMu  sync.Mutex
	dynIPs map[string]map[string]bool // exceção -> IPs vistos pelo DNSProxy
	// lastAllowIPs: IPs abertos no último carregamento (para cortar ligações
	// aos que deixarem de estar, ex.: fim de uma pausa do temporizador).
	lastAllowIPs []string
	found        map[string][]string  // exceção -> domínios descobertos
	seenAt       map[string]time.Time // exceção -> última descoberta (ou a decorrer)
}

// discovered devolve os domínios descobertos para as exceções e lança a
// descoberta das que ainda não foram vistas (ou já há DiscoverEvery).
func (e *Enforcer) discovered(allow, blocked []string) []string {
	if !e.Discover {
		return nil
	}
	e.dynMu.Lock()
	defer e.dynMu.Unlock()
	if e.found == nil {
		e.found, e.seenAt = map[string][]string{}, map[string]time.Time{}
	}
	var out []string
	for _, site := range allow {
		if sites.IsUploadHost(site) {
			continue // armazenamento, não há página para ver
		}
		out = append(out, e.found[site]...)
		if at, ok := e.seenAt[site]; ok && time.Since(at) < DiscoverEvery {
			continue
		}
		e.seenAt[site] = time.Now()
		go func(site string) {
			fetch := e.Fetch
			if fetch == nil {
				fetch = e.discoverFetch
				// Deixa o firewall das exceções assentar antes de ligar.
				time.Sleep(3 * time.Second)
			}
			hosts, err := Discover(site, blocked, fetch)
			e.dynMu.Lock()
			defer e.dynMu.Unlock()
			if err != nil {
				log.Printf("descoberta %s: %v (nova tentativa em 1 h)", site, err)
				// Sites que recusam visitas automáticas (403) recusam sempre:
				// tentar de novo daqui a uma hora chega.
				e.seenAt[site] = time.Now().Add(time.Hour - DiscoverEvery)
				return
			}
			log.Printf("descoberta %s: %v", site, hosts)
			e.found[site] = hosts
		}(site)
	}
	return out
}

// AllowIPs abre já no firewall IPs de uma exceção que o Mac acabou de
// resolver. É chamado pelo DNSProxy, fora do ciclo de Apply.
func (e *Enforcer) AllowIPs(domain string, ips []netip.Addr) {
	e.dynMu.Lock()
	if e.dynIPs == nil {
		e.dynIPs = map[string]map[string]bool{}
	}
	if e.dynIPs[domain] == nil {
		e.dynIPs[domain] = map[string]bool{}
	}
	var added []string
	for _, ip := range ips {
		if s := ip.Unmap().String(); ip.IsGlobalUnicast() && !e.dynIPs[domain][s] {
			e.dynIPs[domain][s] = true
			added = append(added, s)
		}
	}
	e.dynMu.Unlock()
	if len(added) > 0 {
		pfAddAllow(added)
	}
}

// minus devolve os elementos de a que não estão em b.
func minus(a, b []string) []string {
	var out []string
	for _, s := range a {
		if !slices.Contains(b, s) {
			out = append(out, s)
		}
	}
	return out
}

func mergeSorted(a, b []string) []string {
	set := map[string]bool{}
	for _, s := range append(append([]string(nil), a...), b...) {
		set[s] = true
	}
	return sortedSet(set)
}

// allowSet junta os IPs resolvidos à partida com os vistos pelo DNSProxy
// para os domínios ainda permitidos; os dos outros são esquecidos.
func (e *Enforcer) allowSet(static, domains []string) []string {
	e.dynMu.Lock()
	defer e.dynMu.Unlock()
	keep := map[string]bool{}
	for _, d := range domains {
		keep[d] = true
	}
	set := map[string]bool{}
	for _, ip := range static {
		set[ip] = true
	}
	for d, ips := range e.dynIPs {
		if !keep[d] {
			delete(e.dynIPs, d)
			continue
		}
		for ip := range ips {
			set[ip] = true
		}
	}
	out := make([]string, 0, len(set))
	for ip := range set {
		out = append(out, ip)
	}
	sort.Strings(out)
	return out
}

// Apply bloqueia domains. Se domains contiver sites.Internet, allow são os
// sites que continuam acessíveis. Se contiver sites.Adult, bloqueia a lista
// de sites de conteúdo adulto menos adultAllow.
//
// A lista de conteúdo adulto vai só para o /etc/hosts (e o DNS seguro dos
// navegadores fica bloqueado, como em qualquer bloqueio): resolver os IPs de
// ~150 mil nomes para o firewall seria lento e inútil.
func (e *Enforcer) Apply(domains, allow, adultAllow []string) {
	changed := !slices.Equal(domains, e.lastDomains)
	blockAll := slices.Contains(domains, sites.Internet)
	wasBlockingAll := slices.Contains(e.lastDomains, sites.Internet)
	if !blockAll {
		allow = nil
	}
	allowChanged := !slices.Equal(allow, e.lastAllow)
	var hosts []string
	if len(domains) > 0 {
		hosts = append(sites.Expand(domains), sites.DoHHosts...)
	}
	adultChanged := false
	if slices.Contains(domains, sites.Adult) {
		if !e.adultReady || !slices.Equal(adultAllow, e.lastAdultAllow) {
			e.adultHosts, e.adultReady = sites.AdultHosts(adultAllow), true
			adultChanged = true
		}
		hosts = append(hosts, e.adultHosts...)
	} else {
		adultAllow = nil
		if e.adultReady {
			e.adultHosts, e.adultReady = nil, false
		}
	}

	var allowDomains []string
	if len(allow) > 0 {
		var blocked []string
		for _, d := range domains {
			if d != sites.Internet {
				blocked = append(blocked, d)
			}
		}
		allowDomains = mergeSorted(sites.AllowDomains(allow), e.discovered(allow, blocked))
	}
	if e.DNS != nil {
		e.DNS.SetDomains(allowDomains)
	}
	resolversChanged := e.ResolverDir != "" && writeResolvers(e.ResolverDir, allowDomains)

	hostsKey := strings.Join(domains, ",") + "\x00" + strings.Join(adultAllow, ",")
	if e.writeHosts(hosts, hostsKey) || changed || resolversChanged {
		flushDNS()
	}

	var ips, doh []string
	if len(domains) > 0 {
		doh = sites.DoHIPs
		if e.BlockIPs {
			if changed || time.Since(e.ipsAt) > IPRefresh {
				e.ips, e.ipsAt = ResolveIPs(sites.Expand(domains)), time.Now()
			}
			ips = e.ips
		}
	}
	var allowIPs []string
	if len(allow) > 0 && e.BlockIPs {
		if allowChanged || time.Since(e.allowAt) > AllowRefresh {
			e.allowIPs, e.allowAt = ResolveAllowIPs(sites.ExpandAllow(allow)), time.Now()
		}
		allowIPs = e.allowSet(e.allowIPs, allowDomains)
	} else {
		e.allowSet(nil, nil)
	}
	rules := RenderPF(ips, doh, blockAll, len(allow) > 0, allowIPs)
	if rules != e.lastPF || !pfIntact(len(domains) > 0) {
		if err := loadPF(rules, len(domains) > 0); err != nil {
			log.Printf("pf: %v", err)
		} else {
			e.lastPF = rules
			// Conexões já abertas (HTTP/2, websockets) sobreviveriam ao bloqueio.
			// O loopback não guarda estado no pf, por isso a ligação da app ao
			// serviço sobrevive a isto.
			switch {
			case blockAll && !wasBlockingAll:
				killAllStates()
			case blockAll:
				killStates(minus(e.lastAllowIPs, allowIPs))
			default:
				killStates(ips)
			}
			e.lastAllowIPs = allowIPs
		}
	}
	if changed || allowChanged || adultChanged {
		log.Printf("sites bloqueados agora: %v (exceções: %v; exceções ao conteúdo adulto: %v)", domains, allow, adultAllow)
	}
	e.lastDomains, e.lastAllow, e.lastAdultAllow = domains, allow, adultAllow
}

// writeHosts reescreve o /etc/hosts só se o conteúdo divergir. Retorna true se escreveu.
// key identifica as regras que geraram hosts: com a mesma key e o ficheiro
// intacto desde a última vez (tamanho e data iguais), não há nada a fazer.
func (e *Enforcer) writeHosts(hosts []string, key string) bool {
	path := e.HostsFile
	if path == "" {
		path = HostsPath
	}
	if key == e.hostsKey && e.hostsKey != "" {
		if fi, err := os.Stat(path); err == nil && fi.Size() == e.hostsSize && fi.ModTime().Equal(e.hostsMod) {
			return false
		}
	}
	defer func() {
		if fi, err := os.Stat(path); err == nil {
			e.hostsKey, e.hostsSize, e.hostsMod = key, fi.Size(), fi.ModTime()
		} else {
			e.hostsKey = ""
		}
	}()
	cur, err := os.ReadFile(path)
	if err != nil && !os.IsNotExist(err) {
		log.Printf("hosts: %v", err)
		return false
	}
	want := RenderHosts(cur, hosts)
	if bytes.Equal(cur, want) {
		return false
	}
	if err := state.WriteAtomic(path, want, 0o644); err != nil {
		log.Printf("hosts: %v", err)
		return false
	}
	return true
}
