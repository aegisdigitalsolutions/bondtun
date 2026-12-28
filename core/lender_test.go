package core

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"net"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

type lendHost struct{ mask int }

func (h lendHost) Bind(fd int, uplink int) bool { return h.mask&(1<<uplink) != 0 }
func (h lendHost) Uplinks() int                 { return h.mask }

func udpEcho(t *testing.T) *net.UDPAddr {
	c, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	go func() {
		b := make([]byte, 2048)
		for {
			n, a, err := c.ReadFromUDP(b)
			if err != nil {
				return
			}
			_, _ = c.WriteToUDP(append([]byte("echo:"), b[:n]...), a)
		}
	}()
	return c.LocalAddr().(*net.UDPAddr)
}

func helloMsg(tok [8]byte, uplink byte, target *net.UDPAddr) []byte {
	m := []byte{0x00, 'H', lendVer}
	m = append(m, tok[:]...)
	m = append(m, uplink, 4)
	m = append(m, target.IP.To4()...)
	return binary.BigEndian.AppendUint16(m, uint16(target.Port))
}

func readMsg(t *testing.T, c *net.UDPConn) []byte {
	t.Helper()
	_ = c.SetReadDeadline(time.Now().Add(2 * time.Second))
	b := make([]byte, 2048)
	n, err := c.Read(b)
	if err != nil {
		t.Fatal(err)
	}
	return b[:n]
}

func TestLenderForwardsAfterHello(t *testing.T) {
	echo := udpEcho(t)
	l, err := StartLender("127.0.0.1:0", "team", "S26", lendHost{mask: 1})
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	la, _ := net.ResolveUDPAddr("udp", l.Addr())
	c, _ := net.DialUDP("udp", nil, la)
	defer c.Close()
	tok := LendToken("team")

	// probe -> offer with the cellular uplink only
	_, _ = c.Write(append([]byte{0x00, 'P', lendVer}, tok[:]...))
	if m := readMsg(t, c); m[1] != 'O' || m[3] != 1 || string(m[5:]) != "S26" {
		t.Fatalf("offer %q", m)
	}
	// data before hello is dropped (nothing comes back)
	_, _ = c.Write([]byte{lendData, 0x41})
	// hello on an uplink this phone does not have -> down
	_, _ = c.Write(helloMsg(tok, LendWiFi, echo))
	if m := readMsg(t, c); m[1] != 'A' || m[4] != ackDown {
		t.Fatalf("want ack down, got %q", m)
	}
	// hello on cellular -> up, then data flows both ways
	_, _ = c.Write(helloMsg(tok, LendCell, echo))
	if m := readMsg(t, c); m[1] != 'A' || m[4] != ackUp {
		t.Fatalf("want ack up, got %q", m)
	}
	_, _ = c.Write([]byte{lendData, 0x41, 0x42})
	if m := readMsg(t, c); !bytes.Equal(m, []byte("echo:AB")) {
		t.Fatalf("relayed %q", m)
	}
	// wrong team key -> refused
	bad := LendToken("other")
	_, _ = c.Write(helloMsg(bad, LendCell, echo))
	if m := readMsg(t, c); m[1] != 'A' || m[4] != ackBadToken {
		t.Fatalf("want bad token, got %q", m)
	}

	var st LenderStats
	if err := json.Unmarshal([]byte(l.StatsJson()), &st); err != nil {
		t.Fatal(err)
	}
	if st.Name != "S26" || st.Uplinks != 1 || len(st.Devices) != 1 || st.Flows != 1 ||
		st.CellUp != 2 || st.CellDown != 7 || st.Refused != 1 {
		t.Fatalf("stats %+v", st)
	}
}

// netHost stands in for Android's networks: an uplink socket is pinned to the
// source address of the network that uplink is on right now (nil: none), the
// way Network.bindSocket pins it to one mobile data connection.
type netHost struct {
	mu sync.Mutex
	ip [2]net.IP
}

func (h *netHost) Bind(fd int, uplink int) bool {
	h.mu.Lock()
	ip := h.ip[uplink]
	h.mu.Unlock()
	if ip == nil {
		return false
	}
	sa := &syscall.SockaddrInet4{}
	copy(sa.Addr[:], ip.To4())
	return syscall.Bind(fd, sa) == nil
}

func (h *netHost) Uplinks() int {
	h.mu.Lock()
	defer h.mu.Unlock()
	m := 0
	for u, ip := range h.ip {
		if ip != nil {
			m |= 1 << u
		}
	}
	return m
}

func (h *netHost) use(uplink int, ip net.IP) {
	h.mu.Lock()
	h.ip[uplink] = ip
	h.mu.Unlock()
}

// liveNet is the one network whose packets still get anywhere.
type liveNet struct {
	mu sync.Mutex
	ip net.IP
}

func (n *liveNet) set(ip net.IP) { n.mu.Lock(); n.ip = ip; n.mu.Unlock() }
func (n *liveNet) has(ip net.IP) bool {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.ip.Equal(ip)
}

// echoOn answers like udpEcho on addr. With live set, it answers only packets
// that left through the live network: one sent out of a gone network goes
// nowhere.
func echoOn(t *testing.T, addr *net.UDPAddr, live *liveNet) *net.UDPConn {
	c, err := net.ListenUDP("udp", addr)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	go func() {
		b := make([]byte, 2048)
		for {
			n, a, err := c.ReadFromUDP(b)
			if err != nil {
				return
			}
			if live != nil && !live.has(a.IP) {
				continue
			}
			_, _ = c.WriteToUDP(append([]byte("echo:"), b[:n]...), a)
		}
	}()
	return c
}

func startLending(t *testing.T, host LenderHost) (*Lender, *net.UDPConn, [8]byte) {
	l, err := StartLender("127.0.0.1:0", "team", "S26", host)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.Close)
	la, _ := net.ResolveUDPAddr("udp", l.Addr())
	c, err := net.DialUDP("udp", nil, la)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	return l, c, LendToken("team")
}

// borrow says hello for uplink and wants the line up.
func borrow(t *testing.T, c *net.UDPConn, tok [8]byte, uplink byte, target *net.UDPAddr) {
	t.Helper()
	_, _ = c.Write(helloMsg(tok, uplink, target))
	if m := readMsg(t, c); m[1] != 'A' || m[3] != uplink || m[4] != ackUp {
		t.Fatalf("want ack up, got %q", m)
	}
}

// through sends s down the borrowed line and wants the exit's answer back.
func through(t *testing.T, c *net.UDPConn, s string) {
	t.Helper()
	_, _ = c.Write(append([]byte{lendData}, s...))
	if m := readMsg(t, c); string(m) != "echo:"+s {
		t.Fatalf("relayed %q, want %q", m, "echo:"+s)
	}
}

// Android hands the S26 a new mobile data connection (after a drop, say) and
// the old one is gone: borrowed lines must move to the new one, not keep
// sending into the old one while the S26 still answers hellos with "up".
func TestLenderMovesLinesToANewMobileDataConnection(t *testing.T) {
	oldNet, newNet := net.IPv4(127, 0, 0, 2), net.IPv4(127, 0, 0, 3)
	live := &liveNet{}
	live.set(oldNet)
	exit := echoOn(t, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)}, live)
	h := &netHost{}
	h.use(LendCell, oldNet)
	l, c, tok := startLending(t, h)
	borrow(t, c, tok, LendCell, exit.LocalAddr().(*net.UDPAddr))
	through(t, c, "A")

	h.use(LendCell, newNet)
	live.set(newNet)
	l.UplinkChanged(LendCell)

	through(t, c, "B")
	_, _ = c.Write(helloMsg(tok, LendCell, exit.LocalAddr().(*net.UDPAddr)))
	if m := readMsg(t, c); m[1] != 'A' || m[4] != ackUp {
		t.Fatalf("want the line still up, got %q", m)
	}
}

// The exit server restarts: for a moment its port is closed and a packet
// sent then is refused. That is news about one packet, not a dead line: once
// the server is back, the line must carry downloads again.
func TestLenderKeepsLinesThroughAServerRestart(t *testing.T) {
	exit := echoOn(t, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)}, nil)
	addr := exit.LocalAddr().(*net.UDPAddr)
	_, c, tok := startLending(t, lendHost{mask: 1})
	borrow(t, c, tok, LendCell, addr)
	through(t, c, "A")

	exit.Close()
	_, _ = c.Write([]byte{lendData, 'B'}) // refused: nothing listening
	time.Sleep(200 * time.Millisecond)
	echoOn(t, addr, nil)

	through(t, c, "C")
}

// Mobile data goes away on the S26: devices borrowing it are told the line is
// down right away, so they stop using it and pick it up again when it's back.
func TestLenderTellsBorrowersWhenMobileDataIsGone(t *testing.T) {
	exit := echoOn(t, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)}, nil)
	h := &netHost{}
	h.use(LendCell, net.IPv4(127, 0, 0, 2))
	l, c, tok := startLending(t, h)
	borrow(t, c, tok, LendCell, exit.LocalAddr().(*net.UDPAddr))
	through(t, c, "A")

	h.use(LendCell, nil)
	l.UplinkChanged(LendCell)

	if m := readMsg(t, c); m[1] != 'A' || m[3] != LendCell || m[4] != ackDown {
		t.Fatalf("want ack down, got %q", m)
	}
	var st LenderStats
	_ = json.Unmarshal([]byte(l.StatsJson()), &st)
	if st.Flows != 0 {
		t.Fatalf("line still held: %+v", st)
	}
}

// breakLines closes every borrowed line's socket under the lender, the way a
// socket fails when the network it was pinned to disappears.
func breakLines(l *Lender) {
	l.mu.Lock()
	for _, p := range l.peers {
		p.up.Close()
	}
	l.mu.Unlock()
}

// A line's socket breaks: the line moves to a new socket on the network the
// uplink has now, instead of staying listed while carrying nothing.
func TestLenderReopensALineWhoseSocketBroke(t *testing.T) {
	exit := echoOn(t, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)}, nil)
	h := &netHost{}
	h.use(LendCell, net.IPv4(127, 0, 0, 2))
	l, c, tok := startLending(t, h)
	borrow(t, c, tok, LendCell, exit.LocalAddr().(*net.UDPAddr))
	through(t, c, "A")

	breakLines(l)
	time.Sleep(100 * time.Millisecond)

	through(t, c, "B")
}

// A line's socket breaks and the uplink has no network to move to: the
// borrower is told the line is down.
func TestLenderReportsDownWhenABrokenLineHasNoNetwork(t *testing.T) {
	exit := echoOn(t, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)}, nil)
	h := &netHost{}
	h.use(LendCell, net.IPv4(127, 0, 0, 2))
	l, c, tok := startLending(t, h)
	borrow(t, c, tok, LendCell, exit.LocalAddr().(*net.UDPAddr))
	through(t, c, "A")

	h.use(LendCell, nil) // gone, and Android hasn't said so yet
	breakLines(l)

	if m := readMsg(t, c); m[1] != 'A' || m[3] != LendCell || m[4] != ackDown {
		t.Fatalf("want ack down, got %q", m)
	}
}

// A panic inside the lender (any of its goroutines) must stay there: the
// lender shares the S26 app's process with that phone's own tunnel.
func TestLenderSpawnSurvivesPanic(t *testing.T) {
	l, err := StartLender("127.0.0.1:0", "k", "S26", nil)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	done := make(chan struct{})
	l.spawn("move", func() { defer close(done); var m map[string]int; m["x"] = 1 })
	<-done
	deadline := time.Now().Add(2 * time.Second)
	for {
		l.mu.Lock()
		n, last := l.panics, l.lastPanic
		l.mu.Unlock()
		if n == 1 {
			if !strings.HasPrefix(last, "move: ") {
				t.Fatalf("last panic %q", last)
			}
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("panic not counted")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if !strings.Contains(l.StatsJson(), `"panics":1`) {
		t.Fatalf("stats: %s", l.StatsJson())
	}
	// a panicking read loop comes back
	runs := make(chan int, 4)
	calls := 0
	l.spawn("read", func() {
		calls++
		runs <- calls
		if calls == 1 {
			panic("boom")
		}
	})
	if <-runs != 1 {
		t.Fatal("first run")
	}
	select {
	case n := <-runs:
		if n != 2 {
			t.Fatalf("second run %d", n)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("read loop was not started again")
	}
}

// "Only pull from it" on this phone: that device gets nothing here, the others
// keep their lines, and turning it back on lets it borrow again.
func TestLenderLeavesOutADeviceByName(t *testing.T) {
	echo := udpEcho(t)
	l, err := StartLender("127.0.0.1:0", "team", "S26", lendHost{mask: 1})
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	la, _ := net.ResolveUDPAddr("udp", l.Addr())
	tok := LendToken("team")
	who := func(name string) []byte { return append([]byte{byte(len(name))}, name...) }
	dial := func() *net.UDPConn {
		c, err := net.DialUDP("udp", nil, la)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.Close() })
		return c
	}
	probe := func(c *net.UDPConn, name string) byte {
		_, _ = c.Write(append(append([]byte{0x00, 'P', lendVer}, tok[:]...), who(name)...))
		return readMsg(t, c)[3]
	}
	hello := func(c *net.UDPConn, name string) byte {
		_, _ = c.Write(append(helloMsg(tok, LendCell, echo), who(name)...))
		return readMsg(t, c)[4]
	}
	iphone, ipad, old := dial(), dial(), dial()
	if hello(iphone, "AT&T | iPhone") != ackUp || hello(ipad, "iPad") != ackUp {
		t.Fatal("both should borrow")
	}
	_, _ = iphone.Write([]byte{lendData, 1, 2, 3})
	readMsg(t, iphone)
	var st LenderStats
	if err := json.Unmarshal([]byte(l.StatsJson()), &st); err != nil {
		t.Fatal(err)
	}
	want := []LenderBorrower{{Name: "AT&T | iPhone", Up: 3, Down: 8}, {Name: "iPad"}}
	if len(st.Borrowers) != 2 || st.Borrowers[0] != want[0] || st.Borrowers[1] != want[1] {
		t.Fatalf("borrowers %+v", st.Borrowers)
	}

	l.SetBlocked("AT&T | iPhone\nMac")
	if m := probe(iphone, "AT&T | iPhone"); m != offerNotYou {
		t.Fatalf("offer to a device left out: %#x", m)
	}
	if hello(iphone, "AT&T | iPhone") != ackDown {
		t.Fatal("a device left out still borrows")
	}
	_, _ = iphone.Write([]byte{lendData, 1})
	_ = iphone.SetReadDeadline(time.Now().Add(100 * time.Millisecond))
	if n, err := iphone.Read(make([]byte, 100)); err == nil {
		t.Fatalf("%d bytes came back for a device left out", n)
	}
	if hello(ipad, "iPad") != ackUp || probe(ipad, "iPad") != 1 {
		t.Fatal("the iPad lost its line")
	}
	// a version that doesn't say its name can't be told apart: as before
	_, _ = old.Write(helloMsg(tok, LendCell, echo))
	if m := readMsg(t, old); m[4] != ackUp {
		t.Fatal("an older version should still borrow")
	}

	l.SetBlocked("")
	if hello(iphone, "AT&T | iPhone") != ackUp {
		t.Fatal("not lent to again")
	}
}

func TestCutName(t *testing.T) {
	for in, want := range map[string]string{
		" S26 ":                             "S26",
		"0123456789012345678901234567890":   "0123456789012345678901234567890",
		"012345678901234567890123456789é":   "012345678901234567890123456789",
		"01234567890123456789012345678é..x": "01234567890123456789012345678é",
	} {
		if got := CutName(in); got != want {
			t.Errorf("CutName(%q) = %q, want %q", in, got, want)
		}
	}
}
