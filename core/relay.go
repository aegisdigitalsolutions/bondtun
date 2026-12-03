package core

import (
	"fmt"
	"net"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"
)

// The S26 relay turns one phone into several bond paths.
//
// A client (the iPhone) sends each bond frame to the relay prefixed with one
// byte: which of the relay phone's uplinks to use (0 = its cellular line,
// 1 = its Wi-Fi, e.g. the AT&T hotspot box). The relay forwards the frame
// unchanged to the bond server from a socket pinned to that uplink, and sends
// replies back with the same prefix. The frames are already encrypted; the
// relay never sees inside them. Traffic leaves from the relay phone itself,
// so the carrier sees phone traffic, not hotspot traffic.

const (
	UplinkCell = 0
	UplinkWiFi = 1
	relayIdle  = 2 * time.Minute
)

// Binder pins a socket to one of the relay phone's uplinks (on Android:
// Network.bindSocket). Return false if that uplink is not available.
type Binder interface {
	Bind(fd int, uplink int) bool
}

type relayKey struct {
	client string
	uplink byte
}

type relayConn struct {
	up   *net.UDPConn
	last time.Time
}

type Relay struct {
	ln     *net.UDPConn
	server *net.UDPAddr
	binder Binder

	mu     sync.Mutex
	conns  map[relayKey]*relayConn
	upB    [2]uint64 // bytes sent to the server per uplink
	downB  [2]uint64
	fails  [2]uint64
	closed bool
}

// StartRelay listens on listen (e.g. "0.0.0.0:4600") and relays to server.
func StartRelay(listen, server string, b Binder) (*Relay, error) {
	sa, err := net.ResolveUDPAddr("udp4", server)
	if err != nil {
		return nil, err
	}
	la, err := net.ResolveUDPAddr("udp4", listen)
	if err != nil {
		return nil, err
	}
	ln, err := net.ListenUDP("udp4", la)
	if err != nil {
		return nil, err
	}
	_ = ln.SetReadBuffer(8 << 20)
	_ = ln.SetWriteBuffer(8 << 20)
	r := &Relay{ln: ln, server: sa, binder: b, conns: map[relayKey]*relayConn{}}
	go r.readClients()
	go r.janitor()
	return r, nil
}

func (r *Relay) Addr() string { return r.ln.LocalAddr().String() }

func (r *Relay) readClients() {
	buf := make([]byte, 65535)
	for {
		n, from, err := r.ln.ReadFromUDP(buf)
		if err != nil {
			return
		}
		if n < 2 || buf[0] > UplinkWiFi {
			continue
		}
		u := buf[0]
		c := r.conn(from, u)
		if c == nil {
			continue
		}
		if _, err := c.up.WriteToUDP(buf[1:n], r.server); err == nil {
			r.mu.Lock()
			r.upB[u] += uint64(n - 1)
			r.mu.Unlock()
		}
	}
}

func (r *Relay) conn(from *net.UDPAddr, u byte) *relayConn {
	k := relayKey{from.String(), u}
	r.mu.Lock()
	if c := r.conns[k]; c != nil {
		c.last = time.Now()
		r.mu.Unlock()
		return c
	}
	r.mu.Unlock()

	lc := net.ListenConfig{}
	if r.binder != nil {
		lc.Control = func(_, _ string, rc syscall.RawConn) error {
			ok := false
			if err := rc.Control(func(fd uintptr) { ok = r.binder.Bind(int(fd), int(u)) }); err != nil {
				return err
			}
			if !ok {
				return fmt.Errorf("uplink %d not available", u)
			}
			return nil
		}
	}
	pc, err := lc.ListenPacket(nilCtx(), "udp4", "0.0.0.0:0")
	if err != nil {
		r.mu.Lock()
		r.fails[u]++
		r.mu.Unlock()
		return nil
	}
	up := pc.(*net.UDPConn)
	_ = up.SetReadBuffer(8 << 20)
	_ = up.SetWriteBuffer(8 << 20)
	c := &relayConn{up: up, last: time.Now()}
	r.mu.Lock()
	if old := r.conns[k]; old != nil { // lost a race
		r.mu.Unlock()
		up.Close()
		return old
	}
	r.conns[k] = c
	r.mu.Unlock()

	client := *from
	go func() {
		buf := make([]byte, 65535)
		buf[0] = u
		for {
			n, _, err := up.ReadFromUDP(buf[1:])
			if err != nil {
				return
			}
			if _, err := r.ln.WriteToUDP(buf[:n+1], &client); err == nil {
				r.mu.Lock()
				r.downB[u] += uint64(n)
				c.last = time.Now()
				r.mu.Unlock()
			}
		}
	}()
	return c
}

func (r *Relay) janitor() {
	for range time.Tick(15 * time.Second) {
		r.mu.Lock()
		if r.closed {
			r.mu.Unlock()
			return
		}
		for k, c := range r.conns {
			if time.Since(c.last) > relayIdle {
				c.up.Close()
				delete(r.conns, k)
			}
		}
		r.mu.Unlock()
	}
}

// Stats is a short human-readable summary for the relay app.
func (r *Relay) Stats() string {
	r.mu.Lock()
	defer r.mu.Unlock()
	names := []string{"cellular", "wifi"}
	var sb strings.Builder
	clients := map[string]bool{}
	for k := range r.conns {
		clients[k.client] = true
	}
	cl := make([]string, 0, len(clients))
	for c := range clients {
		cl = append(cl, c)
	}
	sort.Strings(cl)
	fmt.Fprintf(&sb, "listening %s -> %s\nclients: %s\n", r.ln.LocalAddr(), r.server, strings.Join(cl, ", "))
	for u, n := range names {
		fmt.Fprintf(&sb, "%-8s sent %d MB, received %d MB, bind failures %d\n", n, r.upB[u]>>20, r.downB[u]>>20, r.fails[u])
	}
	return sb.String()
}

func (r *Relay) Close() {
	r.mu.Lock()
	if r.closed {
		r.mu.Unlock()
		return
	}
	r.closed = true
	for k, c := range r.conns {
		c.up.Close()
		delete(r.conns, k)
	}
	r.mu.Unlock()
	r.ln.Close()
}
