package core

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf8"
)

// Lender shares this phone's lines (its cellular, its Wi-Fi uplink) with
// other devices running Bondtun on the same local network. It is the Go
// twin of relay/bt_relay.c (same wire format, see bt_relay.h):
//
//	bonding device -> lender
//	  data  : 0xB7 | engine datagram
//	  hello : 0x00 'H' 1 | token[8] | uplink | fam | addr | port | who
//	  probe : 0x00 'P' 1 | token[8] | who
//	lender -> bonding device
//	  data  : engine datagram unchanged
//	  ack   : 0x00 'A' 1 | uplink | status
//	  offer : 0x00 'O' 1 | uplink mask | name len | name
//
// who = name length | name of the bonding device; versions before it send none.
//
// The engine datagrams are QUIC packets, encrypted end to end between the
// bonding device and its exit server; the lender only forwards them.

const (
	LendCell = 0
	LendWiFi = 1

	lendVer      = 1
	lendData     = 0xB7
	ackDown      = 0
	ackUp        = 1
	ackBadToken  = 2
	lendIdle     = 90 * time.Second
	lendMaxPeers = 32
	lendNow      = 10 * time.Second // a borrower says hello every 2 s
	lendNameMax  = 31
	offerNotYou  = 0x80 // in an offer's uplink mask: not lending to you
)

// LendToken is the first 8 bytes of SHA-256("bondtun-relay|" + teamKey).
func LendToken(teamKey string) [8]byte {
	d := sha256.Sum256([]byte("bondtun-relay|" + teamKey))
	var t [8]byte
	copy(t[:], d[:8])
	return t
}

// LenderHost is implemented by the app: pin a socket to an uplink (Android:
// Network.bindSocket) and say which uplinks are connected right now.
type LenderHost interface {
	Bind(fd int, uplink int) bool
	Uplinks() int // bit 0 = cellular, bit 1 = Wi-Fi uplink
}

type lendPeer struct {
	client *net.UDPAddr
	target *net.UDPAddr
	uplink int
	up     *net.UDPConn // pinned to the uplink's network when it was opened
	who    *borrower
	last   time.Time
	moved  time.Time // when up was last reopened (moveLine)
}

// borrower is a device using this phone's lines, by name ("": an older
// version, which doesn't say).
type borrower struct {
	up, down uint64
	last     time.Time // its last hello
}

type Lender struct {
	ln    *net.UDPConn
	token [8]byte
	name  string
	host  LenderHost

	mu       sync.Mutex
	peers    map[string]*lendPeer
	moveMu   sync.Mutex // one moveLine at a time
	who      map[string]*borrower
	blocked  map[string]bool // devices not to lend to, by name
	upB      [2]uint64
	downB    [2]uint64
	badToken uint64
	unknown  uint64
	closed   bool
	// panics caught by spawn, and the last one, for the stats
	panics    uint64
	lastPanic string
}

// StartLender listens on listen (e.g. "0.0.0.0:4600").
func StartLender(listen, teamKey, name string, host LenderHost) (*Lender, error) {
	la, err := net.ResolveUDPAddr("udp", listen)
	if err != nil {
		return nil, err
	}
	ln, err := net.ListenUDP("udp", la)
	if err != nil {
		return nil, err
	}
	_ = ln.SetReadBuffer(8 << 20)
	_ = ln.SetWriteBuffer(8 << 20)
	name = CutName(name)
	l := &Lender{ln: ln, token: LendToken(teamKey), name: name, host: host, peers: map[string]*lendPeer{}, who: map[string]*borrower{}}
	l.spawn("read", l.readLoop)
	l.spawn("janitor", l.janitor)
	return l, nil
}

// CutName is a device name as it goes over the wire: at most 31 bytes, whole
// characters. The iPhone cuts its own the same way (LinkPicks.wireName).
func CutName(name string) string {
	name = strings.TrimSpace(name)
	if len(name) <= lendNameMax {
		return name
	}
	n := lendNameMax
	for n > 0 && !utf8.RuneStart(name[n]) {
		n--
	}
	return name[:n]
}

// nameAt is the name in a probe or hello, from at on; "" when there is none.
func nameAt(b []byte, at int) string {
	if at >= len(b) || int(b[at]) > lendNameMax || at+1+int(b[at]) > len(b) {
		return ""
	}
	return string(b[at+1 : at+1+int(b[at])])
}

// SetBlocked says which devices not to lend to, by name, one per line; the
// rest may borrow. One that is borrowing is told its line is down with its
// next hello.
func (l *Lender) SetBlocked(names string) {
	m := map[string]bool{}
	for _, n := range strings.Split(names, "\n") {
		if n != "" {
			m[n] = true
		}
	}
	l.mu.Lock()
	l.blocked = m
	l.mu.Unlock()
}

func (l *Lender) isBlocked(name string) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.blocked[name]
}

// borrower finds name's row or makes one, and notes that it said hello. l.mu held.
func (l *Lender) borrower(name string) *borrower {
	b := l.who[name]
	if b == nil {
		b = &borrower{}
		l.who[name] = b
	}
	b.last = time.Now()
	return b
}

// spawn runs f on its own goroutine, and a panic in it stays there. The
// lender runs inside the S26 app, next to that phone's own tunnel: an
// unrecovered panic on any goroutine ends the whole process, so a bug in
// lending would take the S26's own connection down with it. Here it costs
// the borrowed lines at most (the borrowing devices drop them and keep their
// own), and the read loop and janitor start again unless the lender closed.
func (l *Lender) spawn(what string, f func()) {
	go func() {
		defer func() {
			r := recover()
			if r == nil {
				return
			}
			l.mu.Lock()
			l.panics++
			l.lastPanic = fmt.Sprintf("%s: %v", what, r)
			closed := l.closed
			l.mu.Unlock()
			if !closed && (what == "read" || what == "janitor") {
				time.Sleep(time.Second)
				l.spawn(what, f)
			}
		}()
		f()
	}()
}

func (l *Lender) Addr() string { return l.ln.LocalAddr().String() }

func (l *Lender) uplinks() int {
	if l.host == nil {
		return 3
	}
	return l.host.Uplinks()
}

func (l *Lender) readLoop() {
	buf := make([]byte, 65535)
	for {
		n, from, err := l.ln.ReadFromUDP(buf)
		if err != nil {
			return
		}
		b := buf[:n]
		if n == 0 {
			continue
		}
		if b[0] == 0x00 {
			if n >= 3 && b[2] != lendVer {
				continue
			}
			switch {
			case n >= 11 && b[1] == 'P':
				if bytes.Equal(b[3:11], l.token[:]) {
					l.sendOffer(from, l.isBlocked(nameAt(b, 11)))
				}
			case b[1] == 'H':
				l.hello(b, from)
			}
			continue
		}
		if b[0] != lendData || n < 2 {
			continue
		}
		l.mu.Lock()
		p := l.peers[from.String()]
		if p == nil {
			l.unknown++
			l.mu.Unlock()
			continue
		}
		p.last = time.Now()
		up := p.up
		u := p.uplink
		l.mu.Unlock()
		if _, err := up.Write(b[1:]); err == nil {
			l.mu.Lock()
			l.upB[u] += uint64(n - 1)
			p.who.up += uint64(n - 1)
			l.mu.Unlock()
		} else if !errors.Is(err, syscall.ECONNREFUSED) {
			// Refused is the exit's answer to an earlier packet (see
			// icmpReport); anything else is this socket failing.
			l.spawn("move", func() { l.moveLine(p, up) })
		}
	}
}

func (l *Lender) sendAck(to *net.UDPAddr, uplink, status byte) {
	_, _ = l.ln.WriteToUDP([]byte{0x00, 'A', lendVer, uplink, status}, to)
}

func (l *Lender) sendOffer(to *net.UDPAddr, blocked bool) {
	mask := byte(l.uplinks() & 3)
	if blocked {
		mask = offerNotYou
	}
	m := []byte{0x00, 'O', lendVer, mask, byte(len(l.name))}
	m = append(m, l.name...)
	_, _ = l.ln.WriteToUDP(m, to)
}

func (l *Lender) hello(b []byte, from *net.UDPAddr) {
	if len(b) < 13 {
		return
	}
	uplink := b[11]
	if !bytes.Equal(b[3:11], l.token[:]) {
		l.mu.Lock()
		l.badToken++
		l.mu.Unlock()
		l.sendAck(from, uplink, ackBadToken)
		return
	}
	if uplink > LendWiFi {
		return
	}
	var target *net.UDPAddr
	name := ""
	switch {
	case b[12] == 4 && len(b) >= 19:
		target = &net.UDPAddr{IP: net.IP(append([]byte{}, b[13:17]...)), Port: int(binary.BigEndian.Uint16(b[17:19]))}
		name = nameAt(b, 19)
	case b[12] == 6 && len(b) >= 31:
		target = &net.UDPAddr{IP: net.IP(append([]byte{}, b[13:29]...)), Port: int(binary.BigEndian.Uint16(b[29:31]))}
		name = nameAt(b, 31)
	default:
		return
	}
	key := from.String()
	if l.uplinks()&(1<<uplink) == 0 || l.isBlocked(name) {
		l.drop(key)
		l.sendAck(from, uplink, ackDown)
		return
	}
	l.mu.Lock()
	p := l.peers[key]
	if p != nil && (p.uplink != int(uplink) || !p.target.IP.Equal(target.IP) || p.target.Port != target.Port) {
		p.up.Close()
		delete(l.peers, key)
		p = nil
	}
	if p != nil {
		p.last = time.Now()
		p.who = l.borrower(name)
		l.mu.Unlock()
		l.sendAck(from, uplink, ackUp)
		return
	}
	if len(l.peers) >= lendMaxPeers {
		var oldest string
		var ot time.Time
		for k, q := range l.peers {
			if oldest == "" || q.last.Before(ot) {
				oldest, ot = k, q.last
			}
		}
		l.peers[oldest].up.Close()
		delete(l.peers, oldest)
	}
	l.mu.Unlock()

	up, err := l.dialUplink(int(uplink), target)
	if err != nil {
		l.sendAck(from, uplink, ackDown)
		return
	}
	p = &lendPeer{client: from, target: target, uplink: int(uplink), up: up, last: time.Now()}
	l.mu.Lock()
	if old := l.peers[key]; old != nil {
		old.up.Close()
	}
	p.who = l.borrower(name)
	l.peers[key] = p
	l.mu.Unlock()
	l.spawn("down", func() { l.downLoop(p, up) })
	l.sendAck(from, uplink, ackUp)
}

func (l *Lender) dialUplink(u int, target *net.UDPAddr) (*net.UDPConn, error) {
	d := net.Dialer{}
	if l.host != nil {
		d.Control = func(_, _ string, rc syscall.RawConn) error {
			ok := false
			if err := rc.Control(func(fd uintptr) { ok = l.host.Bind(int(fd), u) }); err != nil {
				return err
			}
			if !ok {
				return fmt.Errorf("uplink %d not available", u)
			}
			return nil
		}
	}
	c, err := d.Dial("udp", target.String())
	if err != nil {
		return nil, err
	}
	uc := c.(*net.UDPConn)
	_ = uc.SetReadBuffer(4 << 20)
	_ = uc.SetWriteBuffer(4 << 20)
	return uc, nil
}

// icmpReport: the exit side or a router answered an earlier packet with
// "nothing listening there" (the exit server restarting) or "can't get
// there". It is news about that packet, not about the socket, which still
// works: a line that stopped reading on it would stay listed as up while
// carrying no downloads for good.
func icmpReport(err error) bool {
	return errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, syscall.EHOSTUNREACH) ||
		errors.Is(err, syscall.ENETUNREACH) || errors.Is(err, syscall.EHOSTDOWN)
}

func (l *Lender) downLoop(p *lendPeer, up *net.UDPConn) {
	buf := make([]byte, 65535)
	for {
		n, err := up.Read(buf)
		if err != nil {
			if icmpReport(err) {
				continue
			}
			l.moveLine(p, up)
			return
		}
		if n == 0 || buf[0] == 0x00 {
			continue
		}
		if _, err := l.ln.WriteToUDP(buf[:n], p.client); err == nil {
			l.mu.Lock()
			l.downB[p.uplink] += uint64(n)
			p.who.down += uint64(n)
			l.mu.Unlock()
		}
	}
}

// UplinkChanged is told by the app whenever the network behind uplink
// changes: Android handed the phone a new connection (after a drop, say) or
// took it away. A socket pinned to the old network goes nowhere, so every
// line on uplink moves to a new socket on the network there now; with none,
// its device is told the line is down. Returns how many lines moved.
func (l *Lender) UplinkChanged(uplink int) int {
	l.mu.Lock()
	var ps []*lendPeer
	for _, p := range l.peers {
		if p.uplink == uplink {
			ps = append(ps, p)
		}
	}
	l.mu.Unlock()
	moved := 0
	for _, p := range ps {
		if l.moveLine(p, nil) {
			moved++
		}
	}
	return moved
}

// moveLine opens a new uplink socket for p on the network its uplink has now
// and swaps it in. failed is the socket that stopped working (nil: the
// network changed): nothing happens if p already moved off it or is gone.
// If the uplink has no network, or failed broke within a second of the last
// move, p is dropped and its device told the line is down, so it stops using
// it and borrows it again once the phone offers it. Returns true if p moved.
func (l *Lender) moveLine(p *lendPeer, failed *net.UDPConn) bool {
	l.moveMu.Lock()
	defer l.moveMu.Unlock()
	key := p.client.String()
	l.mu.Lock()
	if l.closed || l.peers[key] != p || (failed != nil && p.up != failed) {
		l.mu.Unlock()
		return false
	}
	if failed != nil && time.Since(p.moved) < time.Second {
		delete(l.peers, key)
		l.mu.Unlock()
		failed.Close()
		l.sendAck(p.client, byte(p.uplink), ackDown)
		return false
	}
	l.mu.Unlock()

	up, err := l.dialUplink(p.uplink, p.target)

	l.mu.Lock()
	if l.closed || l.peers[key] != p {
		l.mu.Unlock()
		if err == nil {
			up.Close()
		}
		return false
	}
	old := p.up
	if err != nil {
		delete(l.peers, key)
		l.mu.Unlock()
		old.Close()
		l.sendAck(p.client, byte(p.uplink), ackDown)
		return false
	}
	p.up = up
	p.moved = time.Now()
	l.mu.Unlock()
	old.Close() // its downLoop sees p moved on and ends
	l.spawn("down", func() { l.downLoop(p, up) })
	return true
}

func (l *Lender) drop(key string) {
	l.mu.Lock()
	if p := l.peers[key]; p != nil {
		p.up.Close()
		delete(l.peers, key)
	}
	l.mu.Unlock()
}

func (l *Lender) janitor() {
	for range time.Tick(10 * time.Second) {
		l.mu.Lock()
		if l.closed {
			l.mu.Unlock()
			return
		}
		for k, p := range l.peers {
			if time.Since(p.last) > lendIdle {
				p.up.Close()
				delete(l.peers, k)
			}
		}
		for n, b := range l.who {
			if time.Since(b.last) > 10*lendIdle {
				delete(l.who, n)
			}
		}
		l.mu.Unlock()
	}
}

// Stats is a short summary for the app screen.
func (l *Lender) Stats() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	var sb strings.Builder
	devs := map[string]bool{}
	for _, p := range l.peers {
		devs[p.client.IP.String()] = true
	}
	names := make([]string, 0, len(devs))
	for d := range devs {
		names = append(names, d)
	}
	sort.Strings(names)
	fmt.Fprintf(&sb, "sharing on %s as %q\n", l.ln.LocalAddr(), l.name)
	if len(names) == 0 {
		sb.WriteString("no devices using this phone's lines yet\n")
	} else {
		fmt.Fprintf(&sb, "devices using this phone: %s\n", strings.Join(names, ", "))
	}
	for u, n := range []string{"cellular", "wi-fi"} {
		fmt.Fprintf(&sb, "%-8s sent %d MB, received %d MB\n", n, l.upB[u]>>20, l.downB[u]>>20)
	}
	if l.badToken > 0 {
		fmt.Fprintf(&sb, "refused %d hellos with the wrong team key\n", l.badToken)
	}
	return sb.String()
}

// LenderStats is what StatsJson reports. Up is what the borrowing devices
// sent out through this phone, down what came back to them.
type LenderStats struct {
	Addr     string   `json:"addr"`
	Name     string   `json:"name"`
	Uplinks  int      `json:"uplinks"` // bit 0 cellular, bit 1 Wi-Fi, as offered now
	Devices  []string `json:"devices"`
	Flows    int      `json:"flows"`
	CellUp   uint64   `json:"cellUp"`
	CellDown uint64   `json:"cellDown"`
	WifiUp   uint64   `json:"wifiUp"`
	WifiDown uint64   `json:"wifiDown"`
	Refused  uint64   `json:"refused"` // hellos with the wrong team key
	// The devices using this phone's lines now, by name.
	Borrowers []LenderBorrower `json:"borrowers"`
	// Crashes inside the lender that were caught (spawn), and the last one.
	Panics    uint64 `json:"panics,omitempty"`
	LastPanic string `json:"lastPanic,omitempty"`
}

// LenderBorrower is one of them: what it sent and got, in bytes, since it was
// first seen. Name "": a version that doesn't say.
type LenderBorrower struct {
	Name string `json:"name"`
	Up   uint64 `json:"up"`
	Down uint64 `json:"down"`
}

// StatsJson is Stats as JSON (LenderStats), for apps that draw their own screen.
func (l *Lender) StatsJson() string {
	up := l.uplinks()
	l.mu.Lock()
	s := LenderStats{
		Addr:      l.ln.LocalAddr().String(),
		Name:      l.name,
		Uplinks:   up,
		Devices:   []string{},
		Flows:     len(l.peers),
		CellUp:    l.upB[LendCell],
		CellDown:  l.downB[LendCell],
		WifiUp:    l.upB[LendWiFi],
		WifiDown:  l.downB[LendWiFi],
		Refused:   l.badToken,
		Panics:    l.panics,
		LastPanic: l.lastPanic,
		Borrowers: []LenderBorrower{},
	}
	for n, b := range l.who {
		if time.Since(b.last) < lendNow {
			s.Borrowers = append(s.Borrowers, LenderBorrower{Name: n, Up: b.up, Down: b.down})
		}
	}
	seen := map[string]bool{}
	for _, p := range l.peers {
		ip := p.client.IP.String()
		if !seen[ip] {
			seen[ip] = true
			s.Devices = append(s.Devices, ip)
		}
	}
	l.mu.Unlock()
	sort.Strings(s.Devices)
	sort.Slice(s.Borrowers, func(i, k int) bool { return s.Borrowers[i].Name < s.Borrowers[k].Name })
	b, _ := json.Marshal(s)
	return string(b)
}

func (l *Lender) Close() {
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		return
	}
	l.closed = true
	for k, p := range l.peers {
		p.up.Close()
		delete(l.peers, k)
	}
	l.mu.Unlock()
	l.ln.Close()
}
