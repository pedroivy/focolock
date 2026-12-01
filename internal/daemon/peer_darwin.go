package daemon

import (
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"
)

// verifyWatcher confirma que quem enviou o relatório é o próprio binário
// instalado (o mesmo do serviço): um script não pode fingir ser o vigia e
// mantê-lo "vivo" sem medir nada.
func verifyWatcher(conn net.Conn) error {
	uc, ok := conn.(*net.UnixConn)
	if !ok {
		return fmt.Errorf("ligação inesperada")
	}
	raw, err := uc.SyscallConn()
	if err != nil {
		return err
	}
	pid := 0
	var serr error
	if err := raw.Control(func(fd uintptr) {
		pid, serr = unix.GetsockoptInt(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERPID)
	}); err != nil {
		return err
	}
	if serr != nil || pid <= 0 {
		return fmt.Errorf("não consegui identificar o processo")
	}
	out, err := exec.Command("/bin/ps", "-o", "comm=", "-p", fmt.Sprint(pid)).Output()
	if err != nil {
		return fmt.Errorf("processo %d não encontrado", pid)
	}
	peer := resolve(strings.TrimSpace(string(out)))
	self, err := os.Executable()
	if err != nil {
		return err
	}
	if peer != resolve(self) {
		return fmt.Errorf("não é o vigia instalado (%s)", peer)
	}
	return nil
}

func resolve(p string) string {
	if r, err := filepath.EvalSymlinks(p); err == nil {
		return r
	}
	return p
}
