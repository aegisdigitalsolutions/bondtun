package serverctl

import (
	"context"
	"errors"
	"net"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// Lines is implemented by the app: the phone's own connections (Wi-Fi,
// cellular), so the server is reached on them and not through the tunnel.
type Lines interface {
	// List is the lines that are up, best first, separated by commas.
	List() string
	// Resolve looks host up for a line: IP addresses separated by commas.
	Resolve(line, host string) string
	// Bind ties the socket fd to a line, before it connects.
	Bind(fd int, line string) bool
}

const (
	dialTimeout = 12 * time.Second
	// how long a line gets on its own before the next one is tried beside it
	dialStagger = 900 * time.Millisecond
)

type dialed struct {
	conn net.Conn
	line string
	err  error
}

func split(s string) []string {
	var out []string
	for _, v := range strings.Split(s, ",") {
		if v = strings.TrimSpace(v); v != "" {
			out = append(out, v)
		}
	}
	return out
}

// dial connects on the phone's own lines, the first to answer wins. Only when
// none of them gets through does it use whatever route the phone has, which is
// the tunnel while Bondtun is up; line is "" then.
func dial(ctx context.Context, lines Lines, host string, port int) (net.Conn, string, error) {
	var names []string
	if lines != nil {
		names = split(lines.List())
	}
	conn, line, err := race(ctx, names, func(ctx context.Context, line string) (net.Conn, error) {
		return dialLine(ctx, lines, line, host, port)
	})
	if err == nil {
		return conn, line, nil
	}
	if ctx.Err() != nil {
		return nil, "", ctx.Err()
	}
	d := net.Dialer{Timeout: dialTimeout}
	conn, plainErr := d.DialContext(ctx, "tcp", net.JoinHostPort(host, strconv.Itoa(port)))
	if plainErr != nil {
		return nil, "", plainErr
	}
	return conn, "", nil
}

func race(ctx context.Context, names []string, try func(context.Context, string) (net.Conn, error)) (net.Conn, string, error) {
	if len(names) == 0 {
		return nil, "", errors.New("no line is up")
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	results := make(chan dialed, len(names))
	started, failed := 0, 0
	start := func() {
		line := names[started]
		started++
		go func() {
			c, err := try(ctx, line)
			results <- dialed{c, line, err}
		}()
	}
	start()
	tick := time.NewTicker(dialStagger)
	defer tick.Stop()
	var last error
	for {
		select {
		case r := <-results:
			if r.err == nil {
				// one that answers later is closed, not leaked
				go func(left int) {
					for ; left > 0; left-- {
						if late := <-results; late.conn != nil {
							late.conn.Close()
						}
					}
				}(started - failed - 1)
				return r.conn, r.line, nil
			}
			last = r.err
			failed++
			if started < len(names) {
				start()
			} else if failed == started {
				return nil, "", last
			}
		case <-tick.C:
			if started < len(names) {
				start()
			}
		}
	}
}

func dialLine(ctx context.Context, lines Lines, line, host string, port int) (net.Conn, error) {
	ips := []string{host}
	if net.ParseIP(host) == nil {
		ips = split(lines.Resolve(line, host))
	}
	err := errors.New("couldn't look up " + host)
	for _, ip := range ips {
		var conn net.Conn
		d := net.Dialer{
			Timeout: dialTimeout / time.Duration(len(ips)),
			Control: func(_, _ string, raw syscall.RawConn) error {
				bound := false
				if e := raw.Control(func(fd uintptr) { bound = lines.Bind(int(fd), line) }); e != nil {
					return e
				}
				if !bound {
					return errors.New(line + " is not available")
				}
				return nil
			},
		}
		if conn, err = d.DialContext(ctx, "tcp", net.JoinHostPort(ip, strconv.Itoa(port))); err == nil {
			return conn, nil
		}
	}
	return nil, err
}
