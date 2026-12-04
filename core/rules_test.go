package core

import (
	"encoding/binary"
	"strings"
	"testing"
	"time"
)

const sampleConfig = `
[General]
profile = sip
exit = tokyo

[Exit]
miami = 104.64.96.147:4443, KEY1
tokyo = 10.0.0.9:4443, KEY2

[Rule]
DOMAIN-SUFFIX,chase.com,MONEY
DOMAIN-KEYWORD,voip,SIP
DOMAIN,speed.cloudflare.com,SPEED
IP-CIDR,8.8.8.0/24,DIRECT
DST-PORT,5060-5061,SIP
FINAL,PROFILE
`

func TestParseConfig(t *testing.T) {
	c, err := ParseConfig(sampleConfig)
	if err != nil {
		t.Fatal(err)
	}
	ex, ok := c.ChosenExit()
	if !ok || ex.Addr != "10.0.0.9:4443" || ex.Key != "KEY2" {
		t.Fatalf("exit %+v", ex)
	}
	if c.Profile != "sip" || c.KillSwitch || c.AppleDirect || strings.Join(c.Direct, ",") != "8.8.8.0/24" {
		t.Fatalf("parsed %+v", c)
	}
	m, _ := ParseConfig("[General]\nprofile = money\n")
	if !m.AppleDirect || m.Direct[0] != "17.0.0.0/8" {
		t.Fatalf("money profile should send Apple direct: %+v", m)
	}
	for _, bad := range []string{
		"[Rule]\nDOMAIN,x.com,DIRECT",
		"[Rule]\nDOMAIN,x.com",
		"[General]\nprofile = turbo",
		"[Exit]\nmiami = nope",
		"profile = speed",
	} {
		if _, err := ParseConfig(bad); err == nil {
			t.Fatalf("accepted bad config %q", bad)
		}
	}
}

func dnsAnswer(name string, ip [4]byte) []byte {
	var q []byte
	for _, l := range strings.Split(name, ".") {
		q = append(q, byte(len(l)))
		q = append(q, l...)
	}
	q = append(q, 0, 0, 1, 0, 1)
	msg := []byte{0x12, 0x34, 0x81, 0x80, 0, 1, 0, 1, 0, 0, 0, 0}
	msg = append(msg, q...)
	msg = append(msg, 0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4)
	msg = append(msg, ip[:]...)
	p := make([]byte, 28+len(msg))
	p[0] = 0x45
	binary.BigEndian.PutUint16(p[2:], uint16(len(p)))
	p[9] = 17
	binary.BigEndian.PutUint16(p[20:], 53)
	binary.BigEndian.PutUint16(p[22:], 5353)
	copy(p[28:], msg)
	return p
}

func pktTo(ip [4]byte, proto byte, dport uint16) []byte {
	p := ipv4(proto, 50000, dport, 100)
	copy(p[16:20], ip[:])
	return p
}

func TestRulesPickPolicyByDomain(t *testing.T) {
	c, _ := ParseConfig(sampleConfig)
	var d dnsCache
	bank, voip, cf, other := [4]byte{1, 2, 3, 4}, [4]byte{5, 6, 7, 8}, [4]byte{9, 9, 9, 9}, [4]byte{7, 7, 7, 7}
	d.sniff(dnsAnswer("secure.chase.com", bank))
	d.sniff(dnsAnswer("myvoipline.net", voip))
	d.sniff(dnsAnswer("speed.cloudflare.com", cf))
	cases := []struct {
		pkt  []byte
		want byte
	}{
		{pktTo(bank, 6, 443), PolSticky},
		{pktTo(voip, 17, 9000), PolCall},
		{pktTo(cf, 6, 443), PolAuto},
		{pktTo(other, 17, 5060), PolCall},
		{pktTo(other, 6, 443), PolSticky}, // FINAL,PROFILE under the SIP profile
	}
	for i, tc := range cases {
		if got := c.Policy(tc.pkt, d.name); got != tc.want {
			t.Fatalf("case %d: policy %d, want %d", i, got, tc.want)
		}
	}
}

// The phone tells the server a connection's policy; the server follows it
// for that connection's downlink (the connection hashes the same both ways).
func TestServerLearnsPolicy(t *testing.T) {
	ci, _ := NewCipher("k")
	var srv *Endpoint
	cli := NewEndpoint(ci, 1, true, func([]byte) {})
	srv = NewEndpoint(ci, 1, false, func([]byte) {})
	defer cli.Close()
	defer srv.Close()
	cli.SetPath(1, "a", func(b []byte) error {
		f, err := ci.Open(b)
		if err == nil {
			srv.Receive(f, len(b))
		}
		return nil
	})
	cli.v2, cli.lanesOK = true, true
	cli.SetClassifier(func([]byte) byte { return PolSticky }, PolAuto, 2)
	cli.SetMode(ModeLanes)
	up := ipv4(6, 40000, 443, 200)
	cli.Send(up)
	down := ipv4(6, 443, 40000, 200)
	copy(down[12:16], up[16:20])
	copy(down[16:20], up[12:16])
	key := flowKey(down)
	if key != flowKey(up) {
		t.Fatal("connection hashes differently in each direction")
	}
	srv.mu.Lock()
	pol, _ := srv.flowPolicy(down, key, uint32(key)^uint32(key>>32), time.Now())
	srv.mu.Unlock()
	if pol != PolSticky {
		t.Fatalf("server policy %d, want sticky", pol)
	}
}

// Whole path with a config applied: rules running, every packet echoed once.
func TestClientWithConfig(t *testing.T) {
	srv := startEchoServer(t, "k")
	socks, _ := startSocks(t)
	sink := &countSink{}
	cl, err := NewClient("k", srv, sink)
	if err != nil {
		t.Fatal(err)
	}
	defer cl.Close()
	c, err := ParseConfig(sampleConfig)
	if err != nil {
		t.Fatal(err)
	}
	cl.SetConfig(c)
	if err := cl.AddPath("cell", ""); err != nil {
		t.Fatal(err)
	}
	if err := cl.AddSocksPath("s26", socks, ""); err != nil {
		t.Fatal(err)
	}
	time.Sleep(400 * time.Millisecond)
	for i := 0; i < 3000; i++ {
		cl.SendPacket(ipv4(6, uint16(40000+i%8), 443, 1000))
		if i%50 == 0 {
			time.Sleep(5 * time.Millisecond)
		}
	}
	time.Sleep(700 * time.Millisecond)
	if got := sink.n.Load(); got < 2950 || got > 3000 {
		t.Fatalf("echoed %d of 3000\n%s", got, cl.Stats())
	}
	if s := cl.Snapshot(); s.Mode != "lanes" || len(s.Lanes) != 2 {
		t.Fatalf("snapshot %+v", s)
	}
}
