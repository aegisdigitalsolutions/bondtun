package core

import (
	"testing"
	"time"
)

// End to end through a real echo server: lanes mode must deliver every
// packet exactly once and spread a single big connection over both lanes.
func TestLanesModeStripesOneConnection(t *testing.T) {
	sink, cl, relayed := runFlowTest(t, ModeLanes, 1, 1200)
	defer cl.Close()
	got := sink.n.Load()
	t.Logf("echoed %d, socks relayed %d\n%s", got, relayed, cl.Stats())
	if got < 3900 || got > 4000 {
		t.Fatalf("echoed %d of 4000", got)
	}
	if relayed < 200 || relayed > 3900 {
		t.Fatalf("one big connection was not striped across both lanes: socks relayed %d", relayed)
	}
}

// A gap in one connection must not hold up another connection.
func TestLaneReorderIsPerConnection(t *testing.T) {
	ci, _ := NewCipher("k")
	var got [][]byte
	e := NewEndpoint(ci, 1, false, func(p []byte) { got = append(got, p) })
	defer e.Close()
	e.ro.timeout = time.Second
	mk := func(fid, seq uint32, tag byte) []byte {
		b := make([]byte, laneHdr+1)
		b[0], b[1], b[2], b[3] = byte(fid>>24), byte(fid>>16), byte(fid>>8), byte(fid)
		b[4], b[5], b[6], b[7] = byte(seq>>24), byte(seq>>16), byte(seq>>8), byte(seq)
		b[8] = tag
		return b
	}
	now := time.Now()
	e.mu.Lock()
	out := e.receiveLane(mk(7, 2, 'b'), now) // connection 7: packet 1 still on a slow lane
	out = append(out, e.receiveLane(mk(9, 1, 'x'), now)...)
	out = append(out, e.receiveLane(mk(9, 2, 'y'), now)...)
	e.mu.Unlock()
	if len(out) != 2 || out[0][0] != 'x' || out[1][0] != 'y' {
		t.Fatalf("connection 9 was held up by connection 7's gap: %q", out)
	}
	e.mu.Lock()
	out = e.receiveLane(mk(7, 1, 'a'), now)
	e.mu.Unlock()
	if len(out) != 2 || out[0][0] != 'a' || out[1][0] != 'b' {
		t.Fatalf("connection 7 not delivered in order: %q", out)
	}
}

// An older peer that never says it understands lanes gets Streaming instead.
func TestLanesFallsBackForOldPeer(t *testing.T) {
	ci, _ := NewCipher("k")
	e := NewEndpoint(ci, 1, true, func([]byte) {})
	defer e.Close()
	e.SetMode(ModeLanes)
	if m := e.sendMode(); m != ModeStreaming {
		t.Fatalf("mode %d before the peer confirmed lanes", m)
	}
	e.handleTrailer([]byte{v2Magic, ModeLanes, trailerLanes}, nil)
	if m := e.sendMode(); m != ModeLanes {
		t.Fatalf("mode %d after the peer confirmed lanes", m)
	}
}

// Calls go out on the two best lanes only.
func TestLanesCallsUseTwoBestLanes(t *testing.T) {
	ci, _ := NewCipher("k")
	e := NewEndpoint(ci, 1, true, func([]byte) {})
	defer e.Close()
	sent := map[byte]int{}
	for i, rtt := range []time.Duration{90, 30, 50} {
		id := byte(i + 1)
		e.SetPath(id, string(rune('a'+i)), func([]byte) error { sent[id]++; return nil })
		e.byID[id].srtt = rtt * time.Millisecond
	}
	e.v2, e.lanesOK = true, true
	e.SetMode(ModeLanes)
	e.Send(ipv4(17, 5060, 5060, 200))
	if sent[2] != 1 || sent[3] != 1 || sent[1] != 0 {
		t.Fatalf("call copies went to %v, want lanes 2 and 3", sent)
	}
}
