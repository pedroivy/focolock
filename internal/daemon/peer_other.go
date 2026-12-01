//go:build !darwin

package daemon

import "net"

// verifyWatcher: só há vigia no macOS; noutros sistemas (testes) aceita.
func verifyWatcher(net.Conn) error { return nil }
