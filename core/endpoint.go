package core

import (
	"encoding/binary"
	"fmt"
	"math"
	"sort"
	"strings"
	"sync"
	"time"
)

// SendFunc writes one sealed datagram onto a specific network path.
type SendFunc func(b []byte) error

const (
	probeEvery   = 100 * time.Millisecond
	deadAfter    = 1500 * time.Millisecond
	minWeight    = 0.10
	reorderMax   = 4096
	reorderFloor = 15 * time.Millisecond
	reorderCeil  = 200 * time.Millisecond
)

type path struct {
	id   byte
	name string
	send SendFunc

	tx      uint64 // datagrams we sent on this path (= last path seq used)
	txBytes uint64
	rx      uint64 // datagrams we received from peer on this path
	rxBytes uint64
	rxHigh  uint32 // highest path seq received from peer on this path

	srtt, minRTT time.Duration
	minWinStart  time.Time
	minWin       time.Duration
	lastHeard    time.Time
	lastRepRx    uint64
	lastRepHigh  uint32
	lastRepAt    time.Time
	haveRep      bool
	rate         float64 // datagrams/s the peer actually received on this path

	loss   float64
	weight float64
	cur    float64 // smooth weighted round-robin state
}

// alive: we've heard from the peer on this path recently. Probes flow every
// 100 ms in both directions, so silence for ~4 RTTs means the path is gone.
func (p *path) alive(now time.Time) bool {
	if p.lastHeard.IsZero() {
		return false
	}
	limit := 4*p.srtt + 150*time.Millisecond
	if limit < 300*time.Millisecond {
		limit = 300 * time.Millisecond
	}
	if limit > deadAfter {
		limit = deadAfter
	}
	return now.Sub(p.lastHeard) < limit
}

// Endpoint is one side of a bonded session (identical logic on client and server).
type Endpoint struct {
	c       *Cipher
	sid     uint64
	deliver func([]byte)

	mu       sync.Mutex
	paths    []*path
	byID     map[byte]*path
	seq      uint64
	ro       reorder
	lastRx   time.Time
	closed   bool
	optimist bool // client: treat new paths as alive before the first reply
	done     chan struct{}
}

func NewEndpoint(c *Cipher, sid uint64, optimistic bool, deliver func([]byte)) *Endpoint {
	e := &Endpoint{c: c, sid: sid, deliver: deliver, byID: map[byte]*path{},
		optimist: optimistic, done: make(chan struct{})}
	e.ro.buf = map[uint64]roEntry{}
	go e.loop()
	return e
}

func (e *Endpoint) SID() uint64 { return e.sid }

// SetPath adds or updates the send function of a path.
func (e *Endpoint) SetPath(id byte, name string, send SendFunc) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if p, ok := e.byID[id]; ok {
		p.send = send
		if name != "" {
			p.name = name
		}
		return
	}
	p := &path{id: id, name: name, send: send, weight: 1000}
	if e.optimist {
		p.lastHeard = time.Now()
	}
	e.byID[id] = p
	e.paths = append(e.paths, p)
}

func (e *Endpoint) RemovePath(id byte) {
	e.mu.Lock()
	defer e.mu.Unlock()
	delete(e.byID, id)
	for i, p := range e.paths {
		if p.id == id {
			e.paths = append(e.paths[:i], e.paths[i+1:]...)
			break
		}
	}
}

// PathNames lists the names of the paths currently attached.
func (e *Endpoint) PathNames() []string {
	e.mu.Lock()
	defer e.mu.Unlock()
	out := make([]string, 0, len(e.paths))
	for _, p := range e.paths {
		out = append(out, p.name)
	}
	return out
}

func (e *Endpoint) Close() {
	e.mu.Lock()
	if !e.closed {
		e.closed = true
		close(e.done)
	}
	e.mu.Unlock()
}

func (e *Endpoint) Idle() time.Duration {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.lastRx.IsZero() {
		return 0
	}
	return time.Since(e.lastRx)
}

// pick chooses a path by smooth weighted round-robin over live paths.
func (e *Endpoint) pick(now time.Time) *path {
	var best *path
	total := 0.0
	for _, p := range e.paths {
		if !p.alive(now) || p.send == nil {
			continue
		}
		p.cur += p.weight
		total += p.weight
		if best == nil || p.cur > best.cur {
			best = p
		}
	}
	if best == nil {
		// nothing confirmed alive: fall back to any path
		for _, p := range e.paths {
			if p.send != nil {
				return p
			}
		}
		return nil
	}
	best.cur -= total
	return best
}

// Send transmits one inner packet over the bonded paths.
func (e *Endpoint) Send(pkt []byte) {
	now := time.Now()
	e.mu.Lock()
	p := e.pick(now)
	if p == nil {
		e.mu.Unlock()
		return
	}
	e.seq++
	p.tx++
	f := &Frame{Type: TData, SID: e.sid, Seq: e.seq, Path: p.id, PSeq: uint32(p.tx), Payload: pkt}
	b := e.c.Seal(f)
	p.txBytes += uint64(len(b))
	send := p.send
	e.mu.Unlock()
	_ = send(b)
}

// Receive handles one already-decrypted frame that arrived on path f.Path.
func (e *Endpoint) Receive(f *Frame, wireLen int) {
	now := time.Now()
	var out [][]byte
	e.mu.Lock()
	e.lastRx = now
	p := e.byID[f.Path]
	if p != nil {
		p.rx++
		p.rxBytes += uint64(wireLen)
		p.lastHeard = now
		if f.PSeq > p.rxHigh {
			p.rxHigh = f.PSeq
		}
	}
	switch f.Type {
	case TData:
		out = e.ro.push(f.Seq, f.Payload, now)
	case TProbe:
		if p != nil && p.send != nil && len(f.Payload) >= 8 {
			p.tx++
			ack := &Frame{Type: TProbeAck, SID: e.sid, Path: p.id, PSeq: uint32(p.tx),
				Payload: append(append([]byte{}, f.Payload[:8]...), e.report()...)}
			b := e.c.Seal(ack)
			p.txBytes += uint64(len(b))
			send := p.send
			e.mu.Unlock()
			_ = send(b)
			e.mu.Lock()
			if len(f.Payload) > 8 {
				e.applyReport(f.Payload[8:], now, p)
			}
		}
	case TProbeAck:
		if p != nil && len(f.Payload) >= 8 {
			sent := time.Unix(0, int64(binary.BigEndian.Uint64(f.Payload)))
			rtt := now.Sub(sent)
			if rtt > 0 && rtt < 10*time.Second {
				p.updateRTT(rtt, now)
			}
			e.applyReport(f.Payload[8:], now, p)
		}
	}
	e.mu.Unlock()
	for _, pkt := range out {
		e.deliver(pkt)
	}
}

func (p *path) updateRTT(rtt time.Duration, now time.Time) {
	if p.srtt == 0 {
		p.srtt = rtt
	} else {
		p.srtt = (7*p.srtt + rtt) / 8
	}
	if p.minWinStart.IsZero() || now.Sub(p.minWinStart) > 20*time.Second {
		if p.minWin > 0 {
			p.minRTT = p.minWin
		}
		p.minWinStart = now
		p.minWin = rtt
	}
	if rtt < p.minWin {
		p.minWin = rtt
	}
	if p.minRTT == 0 || rtt < p.minRTT {
		p.minRTT = rtt
	}
}

// report encodes how many datagrams we have received from the peer per path.
func (e *Endpoint) report() []byte {
	b := make([]byte, 0, 1+13*len(e.paths))
	b = append(b, byte(len(e.paths)))
	for _, p := range e.paths {
		b = append(b, p.id)
		b = binary.BigEndian.AppendUint64(b, p.rx)
		b = binary.BigEndian.AppendUint32(b, p.rxHigh)
	}
	return b
}

// applyReport adapts path weights from the peer's receive counters.
func (e *Endpoint) applyReport(b []byte, now time.Time, via *path) {
	if len(b) < 1 {
		return
	}
	n := int(b[0])
	b = b[1:]
	changed := false
	for i := 0; i < n && len(b) >= 13; i++ {
		id := b[0]
		rx := binary.BigEndian.Uint64(b[1:9])
		high := binary.BigEndian.Uint32(b[9:13])
		b = b[13:]
		p := e.byID[id]
		if p == nil {
			continue
		}
		if p.haveRep && (rx < p.lastRepRx || high < p.lastRepHigh) {
			continue // stale report that overtook a newer one on another path
		}
		if !p.haveRep {
			p.haveRep, p.lastRepRx, p.lastRepHigh, p.lastRepAt = true, rx, high, now
			continue
		}
		// Exact accounting: of the path sequence numbers the peer could have
		// seen (up to its highest), how many actually arrived?
		dsent := float64(high - p.lastRepHigh)
		drx := float64(rx - p.lastRepRx)
		if dsent < 40 {
			continue // not enough traffic to judge
		}
		dt := now.Sub(p.lastRepAt).Seconds()
		sample := math.Max(0, math.Min(1, 1-drx/dsent))
		p.loss = 0.75*p.loss + 0.25*sample
		if dt > 0 {
			r := drx / dt
			if p.rate == 0 {
				p.rate = r
			} else {
				p.rate = 0.7*p.rate + 0.3*r
			}
		}
		p.lastRepRx, p.lastRepHigh, p.lastRepAt = rx, high, now

		// Weights are in "datagrams per second" units. A congested path is
		// pinned to what it actually delivers; a clean path is allowed to grow
		// so it can absorb more of the load.
		// Shares move AIMD-style: a path showing loss or queueing delay gives
		// up share, a clean one gains share. (Pinning a congested path to its
		// current rate froze the split at whatever it happened to be.)
		inflated := p.minRTT > 0 && p.srtt > p.minRTT*2+40*time.Millisecond
		if p.loss > 0.05 || inflated {
			p.weight = math.Max(p.weight*0.85, 1)
		} else {
			p.weight = math.Min(p.weight*1.10, 1e7)
		}
		changed = true
	}
	if changed {
		e.normalize()
	}
}

// normalize keeps every live path at a small minimum share so it keeps
// being probed with real traffic and can recover.
func (e *Endpoint) normalize() {
	max := 0.0
	for _, p := range e.paths {
		if p.weight > max {
			max = p.weight
		}
	}
	if max <= 0 {
		return
	}
	for _, p := range e.paths {
		// rescale so the biggest path sits at 1000: shares are all that matter,
		// and this stops the numbers drifting to the floor or the ceiling
		p.weight = p.weight * 1000 / max
		if p.weight < 1000*minWeight {
			p.weight = 1000 * minWeight
		}
	}
}

func (e *Endpoint) loop() {
	probe := time.NewTicker(probeEvery)
	tick := time.NewTicker(5 * time.Millisecond)
	defer probe.Stop()
	defer tick.Stop()
	for {
		select {
		case <-e.done:
			return
		case now := <-tick.C:
			e.mu.Lock()
			e.ro.timeout = e.reorderTimeout(now)
			out := e.ro.expire(now)
			e.mu.Unlock()
			for _, pkt := range out {
				e.deliver(pkt)
			}
		case now := <-probe.C:
			e.mu.Lock()
			type job struct {
				send SendFunc
				b    []byte
			}
			var jobs []job
			rep := e.report()
			for _, p := range e.paths {
				if p.send == nil {
					continue
				}
				var ts [8]byte
				binary.BigEndian.PutUint64(ts[:], uint64(now.UnixNano()))
				p.tx++
				f := &Frame{Type: TProbe, SID: e.sid, Path: p.id, PSeq: uint32(p.tx), Payload: append(ts[:], rep...)}
				b := e.c.Seal(f)
				p.txBytes += uint64(len(b))
				jobs = append(jobs, job{p.send, b})
			}
			e.mu.Unlock()
			for _, j := range jobs {
				_ = j.send(j.b)
			}
		}
	}
}

func (e *Endpoint) reorderTimeout(now time.Time) time.Duration {
	var lo, hi time.Duration
	for _, p := range e.paths {
		if !p.alive(now) || p.srtt == 0 {
			continue
		}
		if lo == 0 || p.srtt < lo {
			lo = p.srtt
		}
		if p.srtt > hi {
			hi = p.srtt
		}
	}
	t := (hi - lo) + reorderFloor
	if t > reorderCeil {
		t = reorderCeil
	}
	return t
}

// Stats returns a human-readable line per path.
func (e *Endpoint) Stats() string {
	e.mu.Lock()
	defer e.mu.Unlock()
	now := time.Now()
	var sb strings.Builder
	ps := append([]*path{}, e.paths...)
	tw := 0.0
	for _, p := range ps {
		if p.alive(now) {
			tw += p.weight
		}
	}
	if tw == 0 {
		tw = 1
	}
	sort.Slice(ps, func(i, j int) bool { return ps[i].id < ps[j].id })
	for _, p := range ps {
		fmt.Fprintf(&sb, "path %d %-10s alive=%-5v rtt=%-6v loss=%4.1f%% share=%3.0f%% tx=%dMB rx=%dMB\n",
			p.id, p.name, p.alive(now), p.srtt.Round(time.Millisecond), p.loss*100, 100*p.weight/tw,
			p.txBytes>>20, p.rxBytes>>20)
	}
	return sb.String()
}

// ---- reorder buffer ----

type roEntry struct {
	pkt []byte
	at  time.Time
}

type reorder struct {
	next    uint64
	started bool
	buf     map[uint64]roEntry
	timeout time.Duration
}

func (r *reorder) push(seq uint64, pkt []byte, now time.Time) [][]byte {
	if !r.started {
		r.started, r.next = true, seq
	}
	if seq < r.next {
		// Arrived after we gave up waiting for it: hand it over anyway.
		// TCP copes with a reordered packet far better than with a lost one.
		return [][]byte{pkt}
	}
	if seq == r.next {
		out := [][]byte{pkt}
		r.next++
		return r.drain(out)
	}
	r.buf[seq] = roEntry{pkt, now}
	if len(r.buf) > reorderMax {
		r.next = r.minSeq()
		return r.drain(nil)
	}
	return nil
}

func (r *reorder) drain(out [][]byte) [][]byte {
	for {
		e, ok := r.buf[r.next]
		if !ok {
			return out
		}
		delete(r.buf, r.next)
		out = append(out, e.pkt)
		r.next++
	}
}

func (r *reorder) minSeq() uint64 {
	min := uint64(math.MaxUint64)
	for s := range r.buf {
		if s < min {
			min = s
		}
	}
	return min
}

// expire skips over a gap once the oldest waiting packet has waited too long.
func (r *reorder) expire(now time.Time) [][]byte {
	var out [][]byte
	for len(r.buf) > 0 {
		oldest := time.Time{}
		for _, e := range r.buf {
			if oldest.IsZero() || e.at.Before(oldest) {
				oldest = e.at
			}
		}
		if now.Sub(oldest) < r.timeout {
			return out
		}
		r.next = r.minSeq()
		out = r.drain(out)
	}
	return out
}
