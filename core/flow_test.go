package core

import (
	"encoding/binary"
	"testing"
	"time"
)

func ipv4(proto byte, sport, dport uint16, size int) []byte {
	p := make([]byte, size)
	p[0] = 0x45
	binary.BigEndian.PutUint16(p[2:], uint16(size))
	p[9] = proto
	copy(p[12:16], []byte{10, 77, 0, 2})
	copy(p[16:20], []byte{1, 1, 1, 1})
	binary.BigEndian.PutUint16(p[20:], sport)
	binary.BigEndian.PutUint16(p[22:], dport)
	return p
}

func runFlowTest(t *testing.T, mode byte, nflows int, size int) (*countSink, *Client, int64) {
	srv := startEchoServer(t, "k")
	socks, relayed := startSocks(t)
	sink := &countSink{}
	cl, err := NewClient("k", srv, sink)
	if err != nil {
		t.Fatal(err)
	}
	cl.ep.SetMode(mode)
	if err := cl.AddPath("cell", ""); err != nil {
		t.Fatal(err)
	}
	if err := cl.AddSocksPath("s26", socks, ""); err != nil {
		t.Fatal(err)
	}
	time.Sleep(400 * time.Millisecond)
	const N = 4000
	for i := 0; i < N; i++ {
		cl.SendPacket(ipv4(6, uint16(40000+i%nflows), 443, size))
		if i%50 == 0 {
			time.Sleep(5 * time.Millisecond)
		}
	}
	time.Sleep(700 * time.Millisecond)
	return sink, cl, relayed.Load()
}

func TestFlowModeSpreadsConnections(t *testing.T) {
	sink, cl, relayed := runFlowTest(t, ModeSpeed, 16, 1200)
	defer cl.Close()
	got := sink.n.Load()
	t.Logf("echoed %d, socks relayed %d\n%s", got, relayed, cl.Stats())
	if got < 3900 || got > 4000 {
		t.Fatalf("echoed %d of 4000", got)
	}
	if relayed < 200 || relayed > 3900 {
		t.Fatalf("connections not spread across both paths: socks relayed %d", relayed)
	}
}

func TestRedundantNoDuplicates(t *testing.T) {
	sink, cl, relayed := runFlowTest(t, ModeRedundant, 4, 600)
	defer cl.Close()
	got := sink.n.Load()
	t.Logf("echoed %d, socks relayed %d\n%s", got, relayed, cl.Stats())
	if got != 4000 {
		t.Fatalf("expected exactly 4000 (dups removed), got %d", got)
	}
	if relayed < 3900 { // every packet also went over the socks path
		t.Fatalf("redundant mode didn't use both paths: %d", relayed)
	}
}

func TestBackupPathIdleWhilePrimaryUp(t *testing.T) {
	srv := startEchoServer(t, "k")
	socks, relayed := startSocks(t)
	sink := &countSink{}
	cl, _ := NewClient("k", srv, sink)
	defer cl.Close()
	cl.ep.SetMode(ModeSpeed)
	cl.ep.SetBackup("s26", true)
	cl.AddPath("cell", "")
	cl.AddSocksPath("s26", socks, "")
	time.Sleep(400 * time.Millisecond)
	base := relayed.Load()
	for i := 0; i < 2000; i++ {
		cl.SendPacket(ipv4(6, uint16(40000+i%16), 443, 1200))
	}
	time.Sleep(500 * time.Millisecond)
	extra := relayed.Load() - base
	t.Logf("echoed %d, backup path datagrams %d\n%s", sink.n.Load(), extra, cl.Stats())
	if extra > 200 { // only probes should use it
		t.Fatalf("backup path carried traffic: %d", extra)
	}
}

func TestRealtimeClassify(t *testing.T) {
	if !realtime(ipv4(17, 50000, 3478, 200)) || !realtime(ipv4(17, 5353, 53, 80)) {
		t.Fatal("call/DNS not realtime")
	}
	if realtime(ipv4(17, 50000, 443, 200)) || realtime(ipv4(17, 50000, 9000, 1300)) {
		t.Fatal("bulk marked realtime")
	}
	syn := ipv4(6, 50000, 443, 60)
	syn[20+13] = 0x02
	if !realtime(syn) || realtime(ipv4(6, 50000, 443, 1200)) {
		t.Fatal("tcp classify")
	}
}

func TestDedup(t *testing.T) {
	var d dedup
	for _, s := range []uint64{5, 6, 8, 7} {
		if d.seen(s) {
			t.Fatal("fresh marked seen", s)
		}
	}
	if !d.seen(6) || !d.seen(8) {
		t.Fatal("dup not caught")
	}
	if d.seen(70000) || !d.seen(70000) || d.seen(69999) {
		t.Fatal("advance")
	}
}
