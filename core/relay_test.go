package core

import (
	"testing"
	"time"
)

type allowBinder struct{ deny int }

func (a allowBinder) Bind(fd int, uplink int) bool { return uplink != a.deny }

// iPhone -> relay (two uplinks) -> bond server, plus one direct path.
func TestRelayPaths(t *testing.T) {
	srv := startEchoServer(t, "k")
	r, err := StartRelay("127.0.0.1:0", srv, allowBinder{deny: -1})
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	sink := &countSink{}
	cl, _ := NewClient("k", srv, sink)
	defer cl.Close()
	cl.SetMode(ModeSpeed)
	cl.AddPath("cell", "")
	if err := cl.AddRelayPath("s26-tmo", r.Addr(), UplinkCell, ""); err != nil {
		t.Fatal(err)
	}
	if err := cl.AddRelayPath("s26-wifi", r.Addr(), UplinkWiFi, ""); err != nil {
		t.Fatal(err)
	}
	time.Sleep(400 * time.Millisecond)
	for i := 0; i < 3000; i++ {
		cl.SendPacket(ipv4(6, uint16(40000+i%24), 443, 1200))
		if i%50 == 0 {
			time.Sleep(5 * time.Millisecond)
		}
	}
	time.Sleep(700 * time.Millisecond)
	t.Logf("echoed %d\n%s\n%s", sink.n.Load(), cl.Stats(), r.Stats())
	if sink.n.Load() < 2950 {
		t.Fatalf("lost packets: %d", sink.n.Load())
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.upB[UplinkCell] < 100_000 || r.upB[UplinkWiFi] < 100_000 {
		t.Fatalf("relay uplinks not both used: %v", r.upB)
	}
}

// An uplink that can't be bound shows as dead; the others carry the load.
func TestRelayMissingUplink(t *testing.T) {
	srv := startEchoServer(t, "k")
	r, _ := StartRelay("127.0.0.1:0", srv, allowBinder{deny: UplinkWiFi})
	defer r.Close()
	sink := &countSink{}
	cl, _ := NewClient("k", srv, sink)
	defer cl.Close()
	cl.SetMode(ModeStreaming)
	cl.AddRelayPath("s26-tmo", r.Addr(), UplinkCell, "")
	cl.AddRelayPath("s26-wifi", r.Addr(), UplinkWiFi, "")
	time.Sleep(2 * time.Second) // let the dead path time out
	for i := 0; i < 2000; i++ {
		cl.SendPacket(ipv4(6, uint16(40000+i%8), 443, 1000))
	}
	time.Sleep(700 * time.Millisecond)
	t.Logf("echoed %d\n%s\n%s", sink.n.Load(), cl.Stats(), r.Stats())
	if sink.n.Load() < 1950 {
		t.Fatalf("lost packets with one uplink down: %d", sink.n.Load())
	}
}
