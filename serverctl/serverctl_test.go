package serverctl

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

// fakeLines stands in for the phone: every line is this machine's network.
type fakeLines struct {
	list string
	bad  string // a line that can't be used
}

func (f fakeLines) List() string                 { return f.list }
func (f fakeLines) Resolve(_, _ string) string   { return "127.0.0.1" }
func (f fakeLines) Bind(_ int, line string) bool { return line != f.bad }

// sshd starts the real OpenSSH server on this machine for one test, with its
// own home folder and keys. Its login is whoever runs the test.
func sshd(t *testing.T) (l *Login, home string) {
	t.Helper()
	bin := "/usr/sbin/sshd"
	if _, err := os.Stat(bin); err != nil {
		t.Skip("no sshd here")
	}
	home = t.TempDir()
	os.MkdirAll("/run/sshd", 0o755)
	for _, kind := range []string{"ed25519", "rsa", "ecdsa"} {
		if out, err := exec.Command("ssh-keygen", "-q", "-t", kind, "-N", "", "-f", filepath.Join(home, "host_"+kind)).CombinedOutput(); err != nil {
			t.Fatal(string(out), err)
		}
	}
	probe, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := probe.Addr().(*net.TCPAddr).Port
	probe.Close()
	conf := filepath.Join(home, "sshd_config")
	os.WriteFile(conf, []byte(fmt.Sprintf(`ListenAddress 127.0.0.1
Port %d
HostKey %s/host_ed25519
HostKey %s/host_rsa
HostKey %s/host_ecdsa
AuthorizedKeysFile %s/.ssh/authorized_keys
SetEnv HOME=%s
PasswordAuthentication no
PermitRootLogin yes
StrictModes no
UsePAM no
PidFile none
`, port, home, home, home, home, home)), 0o600)
	cmd := exec.Command(bin, "-D", "-e", "-f", conf)
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { cmd.Process.Kill(); cmd.Wait() })
	for i := 0; i < 50; i++ {
		if c, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", port)); err == nil {
			c.Close()
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	me, _ := user.Current()
	key, err := NewKey("test phone")
	if err != nil {
		t.Fatal(err)
	}
	l = NewLogin()
	l.Host, l.Port, l.User, l.PrivateKey = "127.0.0.1", port, me.Username, key
	return l, home
}

func allow(t *testing.T, home string, l *Login) string {
	t.Helper()
	pub, err := PublicKey(l.PrivateKey, "test phone")
	if err != nil {
		t.Fatal(err)
	}
	os.MkdirAll(filepath.Join(home, ".ssh"), 0o700)
	if err := os.WriteFile(filepath.Join(home, ".ssh/authorized_keys"), []byte(pub+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	return pub
}

// approved connects the way the app does: refused at first, then with the
// server's key accepted.
func approved(t *testing.T, l *Login) *Client {
	t.Helper()
	if _, err := Connect(l, fakeLines{list: "wifi"}); err == nil || l.Problem != ProblemNewHost {
		t.Fatalf("a server never seen before was let in: %v %q", err, l.Problem)
	}
	if !strings.HasPrefix(l.SeenFingerprint, "SHA256:") {
		t.Fatalf("no fingerprint to show: %q", l.SeenFingerprint)
	}
	l.HostKey = l.SeenHostKey
	c, err := Connect(l, fakeLines{list: "wifi"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(c.Close)
	return c
}

func readAll(s *Stream) string {
	var b strings.Builder
	for {
		p, err := s.Read()
		if err != nil {
			return b.String()
		}
		b.Write(p)
	}
}

func TestShell(t *testing.T) {
	l, home := sshd(t)
	allow(t, home, l)
	c := approved(t, l)
	if c.Line() != "wifi" || !c.Alive() {
		t.Fatalf("line %q alive %v", c.Line(), c.Alive())
	}
	s, err := c.Shell(100, 30)
	if err != nil {
		t.Fatal(err)
	}
	s.Resize(71, 22)
	s.Write([]byte("stty size; echo term=$TERM; exit 3\n"))
	out := readAll(s)
	if !strings.Contains(out, "22 71") || !strings.Contains(out, "term=xterm-256color") {
		t.Fatalf("shell said %q", out)
	}
	if s.Result() != "ended with code 3" {
		t.Fatalf("result %q", s.Result())
	}
}

// A flood waits on the server until the app reads on.
func TestFloodIsHeldBack(t *testing.T) {
	l, home := sshd(t)
	allow(t, home, l)
	c := approved(t, l)
	s, err := c.stream("head -c 20000000 /dev/zero", 0, 0)
	if err != nil {
		t.Fatal(err)
	}
	time.Sleep(300 * time.Millisecond)
	if !c.Alive() {
		t.Fatal("the connection hangs while output waits")
	}
	if n := len(readAll(s)); n != 20000000 {
		t.Fatalf("got %d bytes", n)
	}
	if s.Result() != "" {
		t.Fatal(s.Result())
	}
}

func TestCloseEndsRead(t *testing.T) {
	l, home := sshd(t)
	allow(t, home, l)
	c := approved(t, l)
	s, err := c.stream("sleep 60", 0, 0)
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() { readAll(s); close(done) }()
	time.Sleep(100 * time.Millisecond)
	s.Close()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("Read still waits after Close")
	}
}

func TestLostConnectionIsSaid(t *testing.T) {
	l, home := sshd(t)
	allow(t, home, l)
	c := approved(t, l)
	s, _ := c.stream("sleep 60", 0, 0)
	c.Close()
	readAll(s)
	if s.Result() != "the connection to the server was lost" {
		t.Fatal(s.Result())
	}
	if c.Alive() {
		t.Fatal("a closed connection says it's alive")
	}
}

func TestChangedServerIsRefused(t *testing.T) {
	l, home := sshd(t)
	allow(t, home, l)
	approved(t, l)
	other, _ := NewKey("other")
	pub, _ := PublicKey(other, "")
	l.HostKey = strings.Join(strings.Fields(pub)[:2], " ")
	if _, err := Connect(l, fakeLines{list: "wifi"}); err == nil || l.Problem != ProblemChangedHost {
		t.Fatalf("a different server was let in: %v %q", err, l.Problem)
	}
}

// Whichever of the server's keys was approved, the next connection asks for that one.
func TestEveryKindOfHostKey(t *testing.T) {
	l, home := sshd(t)
	allow(t, home, l)
	for _, kind := range []string{"ed25519", "rsa", "ecdsa"} {
		pub, _ := os.ReadFile(filepath.Join(home, "host_"+kind+".pub"))
		l.HostKey = strings.Join(strings.Fields(string(pub))[:2], " ")
		c, err := Connect(l, fakeLines{list: "wifi"})
		if err != nil {
			t.Fatalf("%s: %v (%s)", kind, err, l.Problem)
		}
		c.Close()
	}
}

func TestWrongKey(t *testing.T) {
	l, home := sshd(t)
	allow(t, home, l)
	approved(t, l)
	l.PrivateKey, _ = NewKey("stranger")
	if _, err := Connect(l, fakeLines{list: "wifi"}); err == nil || l.Problem != ProblemAuth {
		t.Fatalf("%v %q", err, l.Problem)
	}
}

func TestInstallAndRemoveKey(t *testing.T) {
	l, home := sshd(t)
	allow(t, home, l)
	c := approved(t, l)
	file := filepath.Join(home, ".ssh/authorized_keys")
	mine, _ := os.ReadFile(file)
	// an older file with no newline at its end must not swallow the new key
	os.WriteFile(file, []byte(strings.TrimSpace(string(mine))), 0o600)

	phone, _ := NewKey("x")
	pub, _ := PublicKey(phone, "Damon's $(touch /tmp/no) iPhone")
	for i := 0; i < 2; i++ {
		if err := c.InstallKey(pub); err != nil {
			t.Fatal(err)
		}
	}
	after, _ := os.ReadFile(file)
	if string(after) != string(mine)+pub+"\n" {
		t.Fatalf("authorized_keys:\n%s", after)
	}
	l2 := *l
	l2.PrivateKey = phone
	c2, err := Connect(&l2, fakeLines{list: "wifi"})
	if err != nil {
		t.Fatal(err)
	}
	if err := c2.RemoveKey(pub); err != nil {
		t.Fatal(err)
	}
	c2.Close()
	if left, _ := os.ReadFile(file); string(left) != string(mine) {
		t.Fatalf("left:\n%s", left)
	}
	if err := c.InstallKey("ssh-ed25519 AAAA\nssh-rsa evil"); err == nil {
		t.Fatal("took something that isn't a key")
	}
	// the last key out leaves an empty file, not an error
	first, _ := PublicKey(l.PrivateKey, "")
	if err := c.RemoveKey(first); err != nil {
		t.Fatal(err)
	}
	if left, _ := os.ReadFile(file); len(left) != 0 {
		t.Fatalf("left:\n%s", left)
	}
	// the line shown for pasting does the same
	cmd := exec.Command("sh", "-c", InstallCommand(pub))
	cmd.Env = append(os.Environ(), "HOME="+home)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatal(string(out), err)
	}
	c3, err := Connect(&l2, fakeLines{list: "wifi"})
	if err != nil {
		t.Fatal("after pasting the command:", err)
	}
	c3.Close()
}

func TestLinesInTurn(t *testing.T) {
	l, home := sshd(t)
	allow(t, home, l)
	approved(t, l)
	for _, c := range []struct {
		lines Lines
		want  string
	}{
		{fakeLines{list: "wifi,cell", bad: "wifi"}, "cell"},
		{fakeLines{list: "wifi", bad: "wifi"}, ""}, // no line gets through: the phone's normal route
		{fakeLines{}, ""},
		{nil, ""},
	} {
		got, err := Connect(l, c.lines)
		if err != nil {
			t.Fatal(err)
		}
		if got.Line() != c.want {
			t.Errorf("%+v: line %q, want %q", c.lines, got.Line(), c.want)
		}
		got.Close()
	}
}

// A line that never answers doesn't hold up the next one.
func TestSilentLine(t *testing.T) {
	a, b := net.Pipe()
	defer b.Close()
	begin := time.Now()
	_, line, err := race(context.Background(), []string{"wifi", "cell"}, func(ctx context.Context, line string) (net.Conn, error) {
		if line == "wifi" {
			<-ctx.Done()
			return nil, ctx.Err()
		}
		return a, nil
	})
	if err != nil || line != "cell" || time.Since(begin) > 3*time.Second {
		t.Fatal(line, err, time.Since(begin))
	}
}

func TestUnreachable(t *testing.T) {
	l := NewLogin()
	l.Host, l.Port = "127.0.0.1", 1
	if _, err := Connect(l, fakeLines{list: "wifi"}); err == nil || l.Problem != ProblemUnreachable {
		t.Fatal(err, l.Problem)
	}
}

// The password must never reach a server whose key wasn't approved.
func TestPassword(t *testing.T) {
	asked := make(chan string, 4)
	cfg := &ssh.ServerConfig{PasswordCallback: func(_ ssh.ConnMetadata, p []byte) (*ssh.Permissions, error) {
		asked <- string(p)
		if string(p) == "right" {
			return nil, nil
		}
		return nil, errors.New("no")
	}}
	key, _ := NewKey("host")
	signer, _ := ssh.ParsePrivateKey([]byte(key))
	cfg.AddHostKey(signer)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go ssh.NewServerConn(c, cfg)
		}
	}()
	l := NewLogin()
	l.Host, l.Port, l.User, l.Password = "127.0.0.1", ln.Addr().(*net.TCPAddr).Port, "root", "right"
	if _, err := Connect(l, nil); err == nil || l.Problem != ProblemNewHost {
		t.Fatal(err, l.Problem)
	}
	if len(asked) != 0 {
		t.Fatal("the password went to a server that wasn't approved")
	}
	l.HostKey = l.SeenHostKey
	c, err := Connect(l, nil)
	if err != nil {
		t.Fatal(err)
	}
	c.Close()
	l.Password = "wrong"
	if _, err := Connect(l, nil); err == nil || l.Problem != ProblemAuth {
		t.Fatal(err, l.Problem)
	}
}

// Every button's script is valid shell, and the dangerous ones ask first.
func TestActions(t *testing.T) {
	var shown []action
	if err := json.Unmarshal([]byte(Actions()), &shown); err != nil || len(shown) != len(actions) {
		t.Fatal(err)
	}
	for _, a := range actions {
		for _, sh := range [][]string{{"bash", "-n", "-c", a.script}, {"sh", "-n", "-c", asRoot(a.script)}} {
			if out, err := exec.Command(sh[0], sh[1:]...).CombinedOutput(); err != nil {
				t.Errorf("%s: %s", a.ID, out)
			}
		}
		if asks := a.Confirm != ""; asks != (a.ID != "log" && a.ID != "check") {
			t.Errorf("%s: confirm %q", a.ID, a.Confirm)
		}
	}
}

func TestStatus(t *testing.T) {
	l, home := sshd(t)
	allow(t, home, l)
	c := approved(t, l)
	out, err := c.Status()
	if err != nil {
		t.Fatal(err)
	}
	var rows []statusRow
	if err := json.Unmarshal([]byte(out), &rows); err != nil || len(rows) < 4 {
		t.Fatal(out, err)
	}
	t.Log(out)

	good := fmt.Sprint(statusRows("active=active\nsince=1000000000\nrestarts=0\nuptime=8200\nload=0.10\ncpus=2\nmemtotal=2000000\nmemfree=1000000\ndisk=40\nagent=active\nbuilt=1000\nnow=91000\nreboot=0\n"))
	want := "[{Bondtun Running for 2 h 0 min good} {Server up 2 h 16 min } {Load 0.10 on 2 CPU good} {Memory free 976 of 1953 MB good} {Disk used 40% good} {Engine installed 1 d 1 h ago }]"
	if good != want {
		t.Errorf("got  %s\nwant %s", good, want)
	}
	bad := fmt.Sprint(statusRows("active=failed\nrestarts=7\nuptime=60\nload=9\ncpus=2\nmemtotal=1000000\nmemfree=1000\ndisk=96\nagent=failed\nreboot=1\n"))
	for _, s := range []string{"NOT running (failed) bad", "7× warn", "9 on 2 CPU warn", "96% bad", "Waiting for a reboot warn"} {
		if !strings.Contains(bad, s) {
			t.Errorf("%q missing in %s", s, bad)
		}
	}
}

// runWithFakes runs a button's script where systemctl and the rest are
// stand-ins: ACTIVE is mqvpn-server's state, JOB how an engine job ends, and
// NIGHTLY the nightly update's state. It returns what was shown and called.
func runWithFakes(t *testing.T, id string, env ...string) (out, calls string, ok bool) {
	t.Helper()
	dir := t.TempDir()
	fakes := map[string]string{
		"systemctl": `echo "systemctl $*" >>"$DIR/calls"
case "$*" in
  *MainPID*) echo 42 ;;
  *ActiveState*bondtun-engine-update*) cat "$DIR/nightly" 2>/dev/null || echo "${NIGHTLY:-inactive}"; echo inactive >"$DIR/nightly" ;;
  *ActiveState*mqvpn-server*) echo "${ACTIVE:-active}" ;;
  *ActiveState*) if [ -f "$DIR/started" ]; then rm "$DIR/started"; echo active; else echo inactive; fi ;;
  is-active*mqvpn-server*) [ "${ACTIVE:-active}" = active ] ;;
  is-failed*) [ "${JOB:-ok}" = failed ] ;;
esac`,
		"systemd-run": `echo "systemd-run $*" >>"$DIR/calls"; touch "$DIR/started"`,
		"journalctl":  `echo "journalctl $*" >>"$DIR/calls"; echo "a log line"; exec sleep 30`,
		"sleep":       `[ "$1" = 30 ] && exec /bin/sleep 30; exec /bin/sleep 0.1`,
	}
	for name, body := range fakes {
		os.WriteFile(filepath.Join(dir, name), []byte("#!/bin/bash\n"+body+"\n"), 0o755)
	}
	for _, a := range actions {
		if a.ID != id {
			continue
		}
		if id == "restart" && len(env) > 0 {
			a.script = strings.ReplaceAll(a.script, "journalctl", "echo journalctl")
		}
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, "bash", "-c", a.script)
		cmd.Env = append(append(os.Environ(), "DIR="+dir, "PATH="+dir+":"+os.Getenv("PATH")), env...)
		cmd.WaitDelay = time.Second
		b, err := cmd.CombinedOutput()
		if ctx.Err() != nil {
			t.Fatalf("%s never ends: %s", id, b)
		}
		log, _ := os.ReadFile(filepath.Join(dir, "calls"))
		return string(b), string(log), err == nil
	}
	t.Fatal("no button", id)
	return
}

func TestButtonsDo(t *testing.T) {
	for _, c := range []struct {
		id          string
		env         []string
		ok          bool
		shows, runs string
	}{
		{"restart", nil, true, "running again and staying up", "systemctl restart mqvpn-server"},
		{"restart", []string{"ACTIVE=failed"}, false, "NOT staying up", "systemctl restart mqvpn-server"},
		{"update", nil, true, "a log line", "server-engine.sh -o /run/bondtun-app-update.sh && bash /run/bondtun-app-update.sh --auto"},
		{"update", nil, true, "Done. Bondtun is active.", "systemd-run"},
		{"update", []string{"JOB=failed"}, false, "It failed.", "systemd-run"},
		{"rollback", nil, true, "Done. Bondtun is active.", "bondtun-app-rollback.sh --rollback"},
		{"rollback", []string{"NIGHTLY=activating"}, true, "nothing new was started", "journalctl -u bondtun-engine-update"},
	} {
		out, calls, ok := runWithFakes(t, c.id, c.env...)
		if ok != c.ok || !strings.Contains(out, c.shows) || !strings.Contains(calls, c.runs) {
			t.Errorf("%s %v: ok=%v\n%s\n%s", c.id, c.env, ok, out, calls)
		}
		if len(c.env) == 1 && c.env[0] == "NIGHTLY=activating" && strings.Contains(calls, "systemd-run") {
			t.Error("started a second engine job beside the nightly one")
		}
	}
}
