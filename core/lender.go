package core

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"net"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"
)

// Lender shares this phone's lines (its cellular, its Wi-Fi uplink) with
// other devices running Bondtun on the same local network. It is the Go
// twin of relay/bt_relay.c (same wire format, see bt_relay.h):
//
//	bonding device -> lender
//	  data  : 0xB7 | engine datagram
//	  hello : 0x00 'H' 1 | token[8] | uplink | fam | addr | port
//	  probe : 0x00 'P' 1 | token[8]
//	lender -> bonding device
//	  data  : engine datagram unchanged
//	  ack   : 0x00 'A' 1 | uplink | status
//	  offer : 0x00 'O' 1 | uplink mask | name len | name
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
	up     *net.UDPConn
	last   time.Time
}

type Lender struct {
	ln    *net.UDPConn
	token [8]byte
	name  string
	host  LenderHost

	mu       sync.Mutex
	peers    map[string]*lendPeer
	upB      [2]uint64
	downB    [2]uint64
	badToken uint64
	unknown  uint64
	closed   bool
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
	if len(name) > 32 {
		name = name[:32]
	}
	l := &Lender{ln: ln, token: LendToken(teamKey), name: name, host: host, peers: map[string]*lendPeer{}}
	go l.readLoop()
	go l.janitor()
	return l, nil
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
					l.sendOffer(from)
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
			l.mu.Unlock()
		}
	}
}

func (l *Lender) sendAck(to *net.UDPAddr, uplink, status byte) {
	_, _ = l.ln.WriteToUDP([]byte{0x00, 'A', lendVer, uplink, status}, to)
}

func (l *Lender) sendOffer(to *net.UDPAddr) {
	m := []byte{0x00, 'O', lendVer, byte(l.uplinks() & 3), byte(len(l.name))}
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
	switch {
	case b[12] == 4 && len(b) >= 19:
		target = &net.UDPAddr{IP: net.IP(append([]byte{}, b[13:17]...)), Port: int(binary.BigEndian.Uint16(b[17:19]))}
	case b[12] == 6 && len(b) >= 31:
		target = &net.UDPAddr{IP: net.IP(append([]byte{}, b[13:29]...)), Port: int(binary.BigEndian.Uint16(b[29:31]))}
	default:
		return
	}
	key := from.String()
	if l.uplinks()&(1<<uplink) == 0 {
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
	l.peers[key] = p
	l.mu.Unlock()
	go l.downLoop(p)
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

func (l *Lender) downLoop(p *lendPeer) {
	buf := make([]byte, 65535)
	for {
		n, err := p.up.Read(buf)
		if err != nil {
			return
		}
		if n == 0 || buf[0] == 0x00 {
			continue
		}
		if _, err := l.ln.WriteToUDP(buf[:n], p.client); err == nil {
			l.mu.Lock()
			l.downB[p.uplink] += uint64(n)
			l.mu.Unlock()
		}
	}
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
}

// StatsJson is Stats as JSON (LenderStats), for apps that draw their own screen.
func (l *Lender) StatsJson() string {
	up := l.uplinks()
	l.mu.Lock()
	s := LenderStats{
		Addr:     l.ln.LocalAddr().String(),
		Name:     l.name,
		Uplinks:  up,
		Devices:  []string{},
		Flows:    len(l.peers),
		CellUp:   l.upB[LendCell],
		CellDown: l.downB[LendCell],
		WifiUp:   l.upB[LendWiFi],
		WifiDown: l.downB[LendWiFi],
		Refused:  l.badToken,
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
