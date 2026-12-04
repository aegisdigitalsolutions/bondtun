package core

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"net"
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
