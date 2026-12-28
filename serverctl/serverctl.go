// Package serverctl is the app's own way into the server: SSH on the phone's
// real lines, outside the tunnel, so it still works when Bondtun is what's
// broken. The iPhone, iPad and Android apps share it (gomobile); the screens,
// the key's storage and the Face ID / fingerprint lock are each app's own.
package serverctl

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
)

// What stopped a connection (Login.Problem).
const (
	ProblemNone        = ""
	ProblemUnreachable = "unreachable"  // nothing answered
	ProblemNewHost     = "new-host"     // first time: show SeenFingerprint and ask
	ProblemChangedHost = "changed-host" // not the server that was approved
	ProblemAuth        = "auth"         // the server doesn't take this key or password
	ProblemOther       = "other"
)

// NewKey makes this device's own key (ed25519, OpenSSH format). The private
// part never leaves the device.
func NewKey(comment string) (string, error) {
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return "", err
	}
	block, err := ssh.MarshalPrivateKey(priv, cleanComment(comment))
	if err != nil {
		return "", err
	}
	return string(pem.EncodeToMemory(block)), nil
}

// PublicKey is the line that goes in the server's authorized_keys.
func PublicKey(privateKey, comment string) (string, error) {
	signer, err := ssh.ParsePrivateKey([]byte(privateKey))
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(string(ssh.MarshalAuthorizedKey(signer.PublicKey()))) + " " + cleanComment(comment), nil
}

// cleanComment keeps a device's name to what is safe in a shell and in
// authorized_keys: Damon's iPhone → bondtun-Damons-iPhone.
func cleanComment(name string) string {
	var b strings.Builder
	for _, r := range name {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == '-', r == '_':
			b.WriteRune(r)
		case r == ' ':
			b.WriteByte('-')
		}
	}
	return "bondtun-" + b.String()
}

// Login is one server and how to sign in to it. Connect fills in the Seen
// fields and Problem.
type Login struct {
	Host string
	Port int
	User string
	// PrivateKey is this device's key; Password is for the one time the key
	// is put on the server. Either may be empty.
	PrivateKey string
	Password   string
	// HostKey is the server's key as approved before; empty the first time.
	HostKey string

	SeenHostKey     string
	SeenFingerprint string
	Problem         string
}

func NewLogin() *Login { return &Login{} }

// Client is one connection to the server.
type Client struct {
	c    *ssh.Client
	line string
	once sync.Once
}

var errHostKey = errors.New("host key not approved")

// Connect signs in. The server's key is checked before the password or this
// device's key is used: an unknown or different one ends the connection there.
func Connect(l *Login, lines Lines) (*Client, error) {
	l.SeenHostKey, l.SeenFingerprint, l.Problem = "", "", ProblemNone
	if l.Port == 0 {
		l.Port = 22
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	conn, line, err := dial(ctx, lines, l.Host, l.Port)
	if err != nil {
		l.Problem = ProblemUnreachable
		return nil, fmt.Errorf("couldn't reach %s: %w", l.Host, err)
	}
	c, err := handshake(conn, l)
	if err != nil {
		conn.Close()
		if l.Problem == ProblemNone {
			l.Problem = ProblemOther
			if strings.Contains(err.Error(), "unable to authenticate") {
				l.Problem = ProblemAuth
			}
		}
		return nil, err
	}
	client := &Client{c: c, line: line}
	go client.keepAlive(15 * time.Second)
	return client, nil
}

func handshake(conn net.Conn, l *Login) (*ssh.Client, error) {
	cfg := &ssh.ClientConfig{
		User:          l.User,
		ClientVersion: "SSH-2.0-Bondtun",
		HostKeyCallback: func(_ string, _ net.Addr, key ssh.PublicKey) error {
			l.SeenHostKey = strings.TrimSpace(string(ssh.MarshalAuthorizedKey(key)))
			l.SeenFingerprint = ssh.FingerprintSHA256(key)
			switch l.HostKey {
			case "":
				l.Problem = ProblemNewHost
			case l.SeenHostKey:
				return nil
			default:
				l.Problem = ProblemChangedHost
			}
			return errHostKey
		},
	}
	if l.HostKey != "" {
		// ask for the kind of key that was approved, or a server with several
		// kinds could look like a different server
		known, _, _, _, err := ssh.ParseAuthorizedKey([]byte(l.HostKey))
		if err != nil {
			return nil, fmt.Errorf("the saved server key is damaged: %w", err)
		}
		if known.Type() == ssh.KeyAlgoRSA {
			cfg.HostKeyAlgorithms = []string{ssh.KeyAlgoRSASHA512, ssh.KeyAlgoRSASHA256}
		} else {
			cfg.HostKeyAlgorithms = []string{known.Type()}
		}
	}
	if l.PrivateKey != "" {
		signer, err := ssh.ParsePrivateKey([]byte(l.PrivateKey))
		if err != nil {
			return nil, fmt.Errorf("this device's key is damaged: %w", err)
		}
		cfg.Auth = append(cfg.Auth, ssh.PublicKeys(signer))
	}
	if l.Password != "" {
		cfg.Auth = append(cfg.Auth, ssh.Password(l.Password),
			ssh.KeyboardInteractive(func(_, _ string, questions []string, echos []bool) ([]string, error) {
				answers := make([]string, len(questions))
				for i := range questions {
					if !echos[i] {
						answers[i] = l.Password
					}
				}
				return answers, nil
			}))
	}
	conn.SetDeadline(time.Now().Add(20 * time.Second))
	sc, chans, reqs, err := ssh.NewClientConn(conn, l.Host, cfg)
	if err != nil {
		return nil, err
	}
	conn.SetDeadline(time.Time{})
	return ssh.NewClient(sc, chans, reqs), nil
}

// keepAlive notices a dead line: two questions in a row with no answer end
// the connection, so the app can say so instead of hanging.
func (c *Client) keepAlive(every time.Duration) {
	missed := 0
	for {
		time.Sleep(every)
		done := make(chan error, 1)
		go func() {
			_, _, err := c.c.SendRequest("keepalive@openssh.com", true, nil)
			done <- err
		}()
		select {
		case err := <-done:
			if err != nil {
				c.Close()
				return
			}
			missed = 0
		case <-time.After(every):
			if missed++; missed >= 2 {
				c.Close()
				return
			}
		}
	}
}

// Line is the line it runs on, or "" when none of the phone's own lines got
// through and it went the phone's normal way (the tunnel, while it is up).
func (c *Client) Line() string { return c.line }

// Alive asks the server for an answer within a few seconds: after the phone
// slept, a dead connection can still look open.
func (c *Client) Alive() bool {
	done := make(chan error, 1)
	go func() {
		_, _, err := c.c.SendRequest("keepalive@openssh.com", true, nil)
		done <- err
	}()
	select {
	case err := <-done:
		return err == nil
	case <-time.After(4 * time.Second):
		return false
	}
}

func (c *Client) Close() { c.once.Do(func() { c.c.Close() }) }

// output runs a command and returns what it printed.
func (c *Client) output(cmd string, timeout time.Duration) (string, error) {
	s, err := c.c.NewSession()
	if err != nil {
		return "", err
	}
	defer s.Close()
	timer := time.AfterFunc(timeout, func() { s.Close() })
	defer timer.Stop()
	out, err := s.CombinedOutput(cmd)
	return string(out), err
}

// InstallKey adds this device's public key to the account's authorized_keys
// (once: it is not added twice).
func (c *Client) InstallKey(publicKey string) error {
	line, err := checkKeyLine(publicKey)
	if err != nil {
		return err
	}
	out, err := c.output("sh -c "+quote(`set -e
umask 077
mkdir -p "$HOME/.ssh"
f="$HOME/.ssh/authorized_keys"
touch "$f"
if ! grep -qxF `+quote(line)+` "$f"; then
  if [ -s "$f" ] && [ -n "$(tail -c1 "$f")" ]; then echo >>"$f"; fi
  echo `+quote(line)+` >>"$f"
fi`), 20*time.Second)
	if err != nil {
		return fmt.Errorf("couldn't add the key: %s", firstLine(out, err))
	}
	return nil
}

// RemoveKey takes this device's key off the server, whatever its comment.
func (c *Client) RemoveKey(publicKey string) error {
	line, err := checkKeyLine(publicKey)
	if err != nil {
		return err
	}
	blob := strings.Fields(line)[1]
	// written back into the same file, so its owner and mode stay
	out, err := c.output("sh -c "+quote(`set -e
umask 077
f="$HOME/.ssh/authorized_keys"
[ -f "$f" ] || exit 0
t=$(mktemp "$HOME/.ssh/bondtun.XXXXXX")
trap 'rm -f "$t"' EXIT
cp "$f" "$t"
grep -vF `+quote(blob)+` "$t" >"$f" || [ $? = 1 ]`), 20*time.Second)
	if err != nil {
		return fmt.Errorf("couldn't remove the key: %s", firstLine(out, err))
	}
	return nil
}

func checkKeyLine(publicKey string) (string, error) {
	line := strings.TrimSpace(publicKey)
	if _, _, _, _, err := ssh.ParseAuthorizedKey([]byte(line)); err != nil || strings.ContainsAny(line, "\r\n") {
		return "", errors.New("that isn't a public key")
	}
	return line, nil
}

// InstallCommand is the same as InstallKey for pasting into a terminal that
// already gets in (Termius, or the hosting company's web console).
func InstallCommand(publicKey string) string {
	return "mkdir -p ~/.ssh && chmod 700 ~/.ssh && printf '\\n%s\\n' " + quote(strings.TrimSpace(publicKey)) +
		" >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
}

func firstLine(out string, err error) string {
	if s := strings.TrimSpace(out); s != "" {
		return strings.SplitN(s, "\n", 2)[0]
	}
	return err.Error()
}

// Stream is something running on the server: the terminal or a button's
// command. The app reads one piece at a time and asks for the next when it
// has shown it, so a flood of output waits on the server, not in memory.
type Stream struct {
	s    *ssh.Session
	in   io.WriteCloser
	out  *io.PipeReader
	buf  []byte
	mu   sync.Mutex
	err  error
	once sync.Once
}

func (c *Client) stream(cmd string, cols, rows int) (*Stream, error) {
	s, err := c.c.NewSession()
	if err != nil {
		return nil, err
	}
	in, err := s.StdinPipe()
	if err != nil {
		s.Close()
		return nil, err
	}
	r, w := io.Pipe()
	s.Stdout, s.Stderr = w, w
	if cols > 0 {
		modes := ssh.TerminalModes{ssh.ECHO: 1, ssh.TTY_OP_ISPEED: 115200, ssh.TTY_OP_OSPEED: 115200}
		if err = s.RequestPty("xterm-256color", rows, cols, modes); err != nil {
			s.Close()
			return nil, err
		}
	}
	if cmd == "" {
		err = s.Shell()
	} else {
		err = s.Start(cmd)
	}
	if err != nil {
		s.Close()
		return nil, err
	}
	st := &Stream{s: s, in: in, out: r, buf: make([]byte, 16<<10)}
	go func() {
		err := s.Wait()
		st.mu.Lock()
		st.err = err
		st.mu.Unlock()
		w.Close()
	}()
	return st, nil
}

// Shell opens the terminal: the account's own shell.
func (c *Client) Shell(cols, rows int) (*Stream, error) {
	return c.stream("", max(cols, 10), max(rows, 4))
}

// Read waits for the next output. An error means it ended (see Result).
func (s *Stream) Read() ([]byte, error) {
	n, err := s.out.Read(s.buf)
	if n > 0 {
		return append([]byte(nil), s.buf[:n]...), nil
	}
	if err == nil {
		err = io.EOF
	}
	return nil, err
}

func (s *Stream) Write(p []byte) error {
	_, err := s.in.Write(p)
	return err
}

func (s *Stream) Resize(cols, rows int) {
	if cols > 0 && rows > 0 {
		s.s.WindowChange(rows, cols)
	}
}

// Result, once Read has ended: "" when it worked, otherwise why not.
func (s *Stream) Result() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	var exit *ssh.ExitError
	switch {
	case s.err == nil:
		return ""
	case errors.As(s.err, &exit):
		return fmt.Sprintf("ended with code %d", exit.ExitStatus())
	default:
		return "the connection to the server was lost"
	}
}

func (s *Stream) Close() {
	s.once.Do(func() {
		s.s.Close()
		s.out.Close()
	})
}
