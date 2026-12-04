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

	backup    bool    // only used when no primary path is alive (calls still duplicated onto it)
	load      float64 // bytes/s of connection traffic recently assigned here
	loadBytes uint64
	pending   float64 // connections just assigned, before their load shows up
	lastTxB   uint64
	lastRxB   uint64
	txMbps    float64
	rxMbps    float64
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

	mode     byte // client: bonding mode it wants
	peerMode byte // server: bonding mode the client asked for
	v2       bool // peer understands TFlow frames
	flows    map[uint64]*flowEnt
	dd       dedup
	backupBy map[string]bool // client: path name -> backup role
	ticks    int

	lanesOK bool // peer understands TLane frames
	laneTx  map[uint32]*laneTx
	laneRx  map[uint32]*laneRx

	pols       map[uint32]*polEnt
	classify   func(pkt []byte) byte
	defPol     byte
	callCopies int
}

type job struct {
	send SendFunc
	b    []byte
}

// seal builds one datagram for path p (caller holds e.mu).
func (e *Endpoint) seal(p *path, typ byte, seq uint64, payload []byte) job {
	p.tx++
	b := e.c.Seal(&Frame{Type: typ, SID: e.sid, Seq: seq, Path: p.id, PSeq: uint32(p.tx), Payload: payload})
	p.txBytes += uint64(len(b))
	p.loadBytes += uint64(len(b))
	return job{p.send, b}
}

func NewEndpoint(c *Cipher, sid uint64, optimistic bool, deliver func([]byte)) *Endpoint {
	e := &Endpoint{c: c, sid: sid, deliver: deliver, byID: map[byte]*path{},
		optimist: optimistic, done: make(chan struct{}),
		mode: ModeStreaming, flows: map[uint64]*flowEnt{}, backupBy: map[string]bool{},
		laneTx: map[uint32]*laneTx{}, laneRx: map[uint32]*laneRx{}, pols: map[uint32]*polEnt{}}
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
	p := &path{id: id, name: name, send: send, weight: 1000, backup: e.backupBy[name]}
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

// SetMode picks the bonding mode (client side; the server follows it).
func (e *Endpoint) SetMode(m byte) {
	e.mu.Lock()
	e.mode = m
	e.mu.Unlock()
}

// SetBackup marks a path (by name) as backup-only: it carries connections only
// when no primary path is alive, though calls are still duplicated onto it.
func (e *Endpoint) SetBackup(name string, b bool) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.backupBy[name] = b
	for _, p := range e.paths {
		if p.name == name {
			p.backup = b
		}
	}
}

func (e *Endpoint) sendMode() byte {
	m := e.peerMode
	if e.optimist {
		m = e.mode
	}
	if m == ModeLanes && !e.lanesOK {
		return ModeStreaming // peer is an older build
	}
	return m
}

// trailer rides on every probe / probe-ack: v2 marker, wanted mode, this path's role.
func (e *Endpoint) trailer(p *path) []byte {
	fl := byte(trailerLanes)
	if p.backup {
		fl |= 1
	}
	return []byte{v2Magic, e.mode, fl}
}

func (e *Endpoint) handleTrailer(b []byte, p *path) {
	if len(b) < 1 || b[0] != v2Magic {
		return
	}
	e.v2 = true
	if len(b) >= 3 && b[2]&trailerLanes != 0 {
		e.lanesOK = true
	}
	if !e.optimist && len(b) >= 3 { // server: obey the client
		e.peerMode = b[1]
		if p != nil {
			p.backup = b[2]&1 != 0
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
	mode := e.sendMode()
	if !e.v2 || mode == ModePacket {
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
		return
	}

	if mode == ModeLanes {
		jobs := e.sendLanes(pkt, now)
		e.mu.Unlock()
		for _, j := range jobs {
			_ = j.send(j.b)
		}
		return
	}

	e.seq++
	var targets []*path
	if mode == ModeRedundant || (mode == ModeStreaming && realtime(pkt)) {
		for _, p := range e.paths {
			if p.send != nil && p.alive(now) {
				targets = append(targets, p)
			}
		}
	}
	if len(targets) == 0 {
		if p := e.flowPath(pkt, now); p != nil {
			targets = append(targets, p)
		}
	}
	jobs := make([]job, 0, len(targets))
	for _, p := range targets {
		jobs = append(jobs, e.seal(p, TFlow, e.seq, pkt))
	}
	e.mu.Unlock()
	for _, j := range jobs {
		_ = j.send(j.b)
	}
}

func (e *Endpoint) primaryAlive(now time.Time) bool {
	for _, p := range e.paths {
		if !p.backup && p.send != nil && p.alive(now) {
			return true
		}
	}
	return false
}

// flowPath keeps a connection on its path, and places new connections on the
// path with the most spare room (load relative to its share).
func (e *Endpoint) flowPath(pkt []byte, now time.Time) *path {
	key := flowKey(pkt)
	if key != 0 {
		if fe := e.flows[key]; fe != nil {
			p := e.byID[fe.path]
			if p != nil && p.send != nil && p.alive(now) && !(p.backup && e.primaryAlive(now)) {
				fe.last = now
				return p
			}
		}
	}
	var best *path
	bestScore := 0.0
	for pass := 0; pass < 2 && best == nil; pass++ {
		for _, p := range e.paths {
			if p.send == nil || !p.alive(now) || (pass == 0 && p.backup) {
				continue
			}
			score := (p.load + p.pending*pendingBytes) / math.Max(p.weight, 1)
			if best == nil || score < bestScore {
				best, bestScore = p, score
			}
		}
	}
	if best == nil {
		for _, p := range e.paths {
			if p.send != nil {
				best = p
				break
			}
		}
	}
	if best == nil {
		return nil
	}
	if key != 0 {
		e.flows[key] = &flowEnt{path: best.id, last: now}
		best.pending++
	}
	return best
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
	case TFlow:
		if !e.dd.seen(f.Seq) {
			out = [][]byte{f.Payload}
		}
	case TLane:
		out = e.receiveLane(f.Payload, now)
	case TPolicy:
		e.receivePolicy(f.Payload, now)
	case TProbe:
		if p != nil && p.send != nil && len(f.Payload) >= 8 {
			p.tx++
			if len(f.Payload) > 8 {
				e.handleTrailer(e.applyReport(f.Payload[8:], now, p), p)
			}
			pl := append(append([]byte{}, f.Payload[:8]...), e.report()...)
			ack := &Frame{Type: TProbeAck, SID: e.sid, Path: p.id, PSeq: uint32(p.tx),
				Payload: append(pl, e.trailer(p)...)}
			b := e.c.Seal(ack)
			p.txBytes += uint64(len(b))
			send := p.send
			e.mu.Unlock()
			_ = send(b)
			e.mu.Lock()
		}
	case TProbeAck:
		if p != nil && len(f.Payload) >= 8 {
			sent := time.Unix(0, int64(binary.BigEndian.Uint64(f.Payload)))
			rtt := now.Sub(sent)
			if rtt > 0 && rtt < 10*time.Second {
				p.updateRTT(rtt, now)
			}
			e.handleTrailer(e.applyReport(f.Payload[8:], now, p), p)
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
func (e *Endpoint) applyReport(b []byte, now time.Time, via *path) []byte {
	if len(b) < 1 {
		return nil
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
	return b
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
			out = append(out, e.expireLanes(now)...)
			e.mu.Unlock()
			for _, pkt := range out {
				e.deliver(pkt)
			}
		case now := <-probe.C:
			e.mu.Lock()
			var jobs []job
			rep := e.report()
			e.housekeep(now)
			for _, p := range e.paths {
				if p.send == nil {
					continue
				}
				var ts [8]byte
				binary.BigEndian.PutUint64(ts[:], uint64(now.UnixNano()))
				p.tx++
				pl := append(append(ts[:], rep...), e.trailer(p)...)
				f := &Frame{Type: TProbe, SID: e.sid, Path: p.id, PSeq: uint32(p.tx), Payload: pl}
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

// housekeep runs every probe tick (100 ms): connection-load estimates,
// per-path speeds, and forgetting idle connections.
func (e *Endpoint) housekeep(now time.Time) {
	e.ticks++
	e.housekeepLanes(now)
	for _, p := range e.paths {
		p.load = 0.7*p.load + 0.3*float64(p.loadBytes)*10
		p.loadBytes = 0
		p.pending *= 0.6
		if e.ticks%10 == 0 {
			p.txMbps = float64(p.txBytes-p.lastTxB) * 8 / 1e6
			p.rxMbps = float64(p.rxBytes-p.lastRxB) * 8 / 1e6
			p.lastTxB, p.lastRxB = p.txBytes, p.rxBytes
		}
	}
	if e.ticks%10 == 0 {
		for k, fe := range e.flows {
			if now.Sub(fe.last) > flowIdle || e.byID[fe.path] == nil {
				delete(e.flows, k)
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
	names := []string{"packet", "speed", "streaming", "redundant", "lanes"}
	m := e.sendMode()
	mn := "?"
	if int(m) < len(names) {
		mn = names[m]
	}
	if !e.v2 {
		mn += " (peer v1: packet)"
	}
	fmt.Fprintf(&sb, "mode=%s connections=%d\n", mn, len(e.flows))
	for _, p := range ps {
		role := "bond"
		if p.backup {
			role = "backup"
		}
		down, up, downMB, upMB := p.rxMbps, p.txMbps, p.rxBytes>>20, p.txBytes>>20
		if !e.optimist { // server: "down" is what it sends to the phone
			down, up, downMB, upMB = up, down, upMB, downMB
		}
		fmt.Fprintf(&sb, "%-8s %-6s up=%v rtt=%v loss=%.1f%% share=%.0f%% down=%.1fMb/s up=%.1fMb/s total=%d/%dMB\n",
			p.name, role, p.alive(now), p.srtt.Round(time.Millisecond), p.loss*100, 100*p.weight/tw,
			down, up, downMB, upMB)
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
