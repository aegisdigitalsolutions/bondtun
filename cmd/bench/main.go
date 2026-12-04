// bench: in-process emulation. Two endpoints joined by rate-limited, delayed
// links; floods traffic and reports delivered throughput and ordering.
package main

import (
	"encoding/binary"
	"flag"
	"fmt"
	"sync"
	"sync/atomic"
	"time"

	"bondtun/core"
)

type item struct {
	at time.Time
	b  []byte
}

type link struct {
	rate   float64 // bytes/s
	delay  time.Duration
	qmax   int
	mu     sync.Mutex
	qbytes int
	next   time.Time
	q      chan []byte
	dq     chan item
	out    func([]byte)
	drops  atomic.Int64
	dead   atomic.Bool
}

func newLink(mbps float64, delay time.Duration, out func([]byte)) *link {
	l := &link{rate: mbps * 1e6 / 8, delay: delay, out: out,
		q: make(chan []byte, 100000), dq: make(chan item, 100000)}
	l.qmax = int(l.rate * 0.08) // 80 ms of buffer, like a cellular bottleneck
	go l.serialize()
	go l.deliver()
	return l
}

func (l *link) send(b []byte) error {
	if l.dead.Load() {
		return nil
	}
	l.mu.Lock()
	if l.qbytes+len(b) > l.qmax {
		l.mu.Unlock()
		l.drops.Add(1)
		return nil
	}
	l.qbytes += len(b)
	l.mu.Unlock()
	l.q <- b
	return nil
}

func (l *link) serialize() {
	for b := range l.q {
		now := time.Now()
		if l.next.Before(now) {
			l.next = now
		}
		l.next = l.next.Add(time.Duration(float64(len(b)) / l.rate * float64(time.Second)))
		if d := time.Until(l.next); d > time.Millisecond {
			time.Sleep(d)
		}
		l.mu.Lock()
		l.qbytes -= len(b)
		l.mu.Unlock()
		l.dq <- item{l.next.Add(l.delay), b}
	}
}

func (l *link) deliver() {
	for it := range l.dq {
		if d := time.Until(it.at); d > 0 {
			time.Sleep(d)
		}
		l.out(it.b)
	}
}

type pathSpec struct {
	name     string
	down, up float64
	delay    time.Duration
}

var benchMode = flag.Int("mode", 2, "bonding mode: 1 speed, 2 streaming, 4 lanes")

func run(specs []pathSpec, offeredMbps float64, secs int, killPath int, killAt time.Duration) {
	ci, _ := core.NewCipher("bench")
	var got, inversions, last atomic.Uint64
	var gotBytes atomic.Uint64

	var cli, srv *core.Endpoint
	recvAt := func(ep **core.Endpoint, id byte) func([]byte) {
		return func(b []byte) {
			f, err := ci.Open(b)
			if err != nil {
				return
			}
			f.Path = id
			(*ep).Receive(f, len(b))
		}
	}
	cli = core.NewEndpoint(ci, 42, true, func(p []byte) {
		n := binary.BigEndian.Uint64(p)
		if n < last.Load() {
			inversions.Add(1)
		} else {
			last.Store(n)
		}
		got.Add(1)
		gotBytes.Add(uint64(len(p)))
	})
	srv = core.NewEndpoint(ci, 42, false, func([]byte) {})
	cli.SetMode(byte(*benchMode))
	var links []*link
	for i, s := range specs {
		id := byte(i + 1)
		up := newLink(s.up, s.delay, recvAt(&srv, id))
		down := newLink(s.down, s.delay, recvAt(&cli, id))
		links = append(links, up, down)
		cli.SetPath(id, s.name, up.send)
		srv.SetPath(id, s.name, down.send)
	}
	time.Sleep(500 * time.Millisecond) // let probes establish RTT

	const size = 1300
	pps := offeredMbps * 1e6 / 8 / size
	start := time.Now()
	var seq uint64
	prevBytes := uint64(0)
	nextReport := start.Add(time.Second)
	fmt.Printf("offered %.0f Mbps downlink for %ds\n", offeredMbps, secs)
	killed := false
	for time.Since(start) < time.Duration(secs)*time.Second {
		if killPath > 0 && !killed && time.Since(start) > killAt {
			killed = true
			links[2*(killPath-1)].dead.Store(true)
			links[2*(killPath-1)+1].dead.Store(true)
			fmt.Printf("  -- path %d went dead --\n", killPath)
		}
		want := uint64(time.Since(start).Seconds() * pps)
		for seq < want {
			seq++
			p := make([]byte, size)
			binary.BigEndian.PutUint64(p, seq)
			srv.Send(p)
		}
		if time.Now().After(nextReport) {
			b := gotBytes.Load()
			fmt.Printf("  t=%2.0fs delivered %6.1f Mbps\n", time.Since(start).Seconds(), float64(b-prevBytes)*8/1e6)
			prevBytes = b
			nextReport = nextReport.Add(time.Second)
		}
		time.Sleep(time.Millisecond)
	}
	time.Sleep(300 * time.Millisecond)
	total := time.Since(start).Seconds()
	fmt.Printf("  avg delivered %.1f Mbps, delivered %d/%d pkts, out-of-order %d\n",
		float64(gotBytes.Load())*8/1e6/total, got.Load(), seq, inversions.Load())
	fmt.Print("  server (downlink) view:\n", indent(srv.Stats()))
	cli.Close()
	srv.Close()
}

func indent(s string) string {
	out := ""
	for _, l := range splitLines(s) {
		out += "    " + l + "\n"
	}
	return out
}

func splitLines(s string) []string {
	var r []string
	cur := ""
	for _, c := range s {
		if c == '\n' {
			r = append(r, cur)
			cur = ""
		} else {
			cur += string(c)
		}
	}
	if cur != "" {
		r = append(r, cur)
	}
	return r
}

func main() {
	secs := flag.Int("secs", 8, "seconds per scenario")
	flag.Parse()
	hot := pathSpec{"hotspot", 150, 20, 30 * time.Millisecond}
	cell := pathSpec{"cellular", 80, 10, 40 * time.Millisecond}

	fmt.Println("== baseline: hotspot only (cap 150) ==")
	run([]pathSpec{hot}, 250, *secs, 0, 0)
	fmt.Println("\n== bonded: hotspot 150 + cellular 80 (cap 230) ==")
	run([]pathSpec{hot, cell}, 300, *secs, 0, 0)
	fmt.Println("\n== bonded, light load 100 Mbps (should be clean) ==")
	run([]pathSpec{hot, cell}, 100, *secs, 0, 0)
	fmt.Println("\n== failover: 100 Mbps, cellular dies at t=3s ==")
	run([]pathSpec{hot, cell}, 100, *secs, 2, 3*time.Second)
	slow := pathSpec{"s26-wifi", 40, 4, 90 * time.Millisecond}
	fmt.Println("\n== three lanes incl. a slow one: 150 + 80 + 40 (cap 270) ==")
	run([]pathSpec{hot, cell, slow}, 320, *secs, 0, 0)
}
