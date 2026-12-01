//go:build !darwin

package watcher

import "fmt"

type noProbe struct{}

func NewProbe() Probe { return noProbe{} }

func (noProbe) FrontApp() (string, error) { return "", fmt.Errorf("só no macOS") }
func (noProbe) TabURL(string, Kind) (string, bool, error) {
	return "", false, fmt.Errorf("só no macOS")
}
func (noProbe) IdleSeconds() int                 { return 0 }
func (noProbe) Leave(string, Kind, string) error { return fmt.Errorf("só no macOS") }
