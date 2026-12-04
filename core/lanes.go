package core

import (
	"encoding/binary"
	"sort"
	"time"
)

// Lanes mode: every line is its own lane.
//
//   - Calls, DNS and handshakes are copied onto the two best lanes (lowest
//     delay, least loss); the far side keeps whichever copy lands first.
//   - A connection starts on one lane. Once it is moving real volume (a
//     download, an upload, a stream) its packets are spread over every lane
//     that can keep up, in proportion to what each lane carries.
//   - Each connection has its own sequence numbers and its own re-order queue
//     on the far side, so a packet waiting on a slow lane only holds up its
//     own connection, never everybody else's.
//   - A lane far slower (in delay) than the best one gets no striped packets:
//     waiting on it would cost more than it adds.
const (
	ModeLanes = 4

	// TLane frames carry [4-byte flow id][4-byte flow seq] before the packet.
	TLane   = 5
	laneHdr = 8

	trailerLanes = 2 // trailer flag: "I understand TLane frames"

	// TPolicy frames tell the far side how to carry one connection:
	// payload [4-byte flow id][1-byte policy]. Sent by the phone.
	TPolicy = 6

	bulkBytesPerSec = 150_000                // ~1.2 Mbit/s: above this a connection is striped
	laneSlack       = 120 * time.Millisecond // max extra delay a lane may add vs the best lane
	laneFlowIdle    = 60 * time.Second
)

// Per-connection policies (chosen on the phone by profile + rules).
const (
	PolAuto   = 0 // stripe once busy (Speed)
	PolCall   = 2 // every packet copied onto the best lanes (calls)
	PolSticky = 3 // one lane for the whole connection (Money, SIP profile bulk)
)

type polEnt struct {
	pol  byte
	sent time.Time // phone: last time we told the server
	last time.Time
}

type laneTx struct {
	seq   uint32
	bytes uint64  // bytes sent since the last housekeeping tick
	rate  float64 // smoothed bytes/s
	last  time.Time
}

type laneRx struct {
	ro   reorder
	last time.Time
}

// laneScore: lower is better. Delay first; loss counts heavily.
func laneScore(p *path) float64 {
	rtt := p.srtt
	if rtt == 0 {
		rtt = 200 * time.Millisecond
	}
	return float64(rtt) * (1 + 10*p.loss)
}

// bestLanes returns up to n live lanes, best first. Backup lanes only when no
// primary lane is alive.
func (e *Endpoint) bestLanes(now time.Time, n int) []*path {
	var live []*path
	prim := e.primaryAlive(now)
	for _, p := range e.paths {
		if p.send == nil || !p.alive(now) || (p.backup && prim) {
			continue
		}
		live = append(live, p)
	}
	sort.Slice(live, func(i, j int) bool { return laneScore(live[i]) < laneScore(live[j]) })
	if len(live) > n {
		live = live[:n]
	}
	return live
}

// stripePick spreads one packet of a bulk connection by smooth weighted
// round-robin over the lanes that are close enough in delay to the best one.
func (e *Endpoint) stripePick(now time.Time) *path {
	prim := e.primaryAlive(now)
	var bestRTT time.Duration
	for _, p := range e.paths {
		if p.send == nil || !p.alive(now) || (p.backup && prim) || p.srtt == 0 {
			continue
		}
		if bestRTT == 0 || p.srtt < bestRTT {
			bestRTT = p.srtt
		}
	}
	var best *path
	total := 0.0
	for _, p := range e.paths {
		if p.send == nil || !p.alive(now) || (p.backup && prim) {
			continue
		}
		if bestRTT > 0 && p.srtt > bestRTT+laneSlack {
			continue
		}
		p.cur += p.weight
		total += p.weight
		if best == nil || p.cur > best.cur {
			best = p
		}
	}
	if best == nil {
		return nil
	}
	best.cur -= total
	return best
}

// sendLanes is Send for Lanes mode. Called with e.mu held; returns the
// datagrams to transmit once the lock is released.
func (e *Endpoint) sendLanes(pkt []byte, now time.Time) []job {
	e.seq++
	key := flowKey(pkt)
	fid := uint32(key) ^ uint32(key>>32)
	pol, polJobs := e.flowPolicy(pkt, key, fid, now)

	if pol == PolCall || realtime(pkt) {
		n := e.callCopies
		if n <= 0 {
			n = 2
		}
		jobs := polJobs
		for _, p := range e.bestLanes(now, n) {
			jobs = append(jobs, e.seal(p, TFlow, e.seq, pkt))
		}
		if len(jobs) > len(polJobs) {
			return jobs
		}
	}

	tx := e.laneTx[fid]
	if tx == nil {
		tx = &laneTx{}
		e.laneTx[fid] = tx
	}
	tx.seq++
	tx.bytes += uint64(len(pkt))
	tx.last = now

	var p *path
	if pol != PolSticky && (tx.rate >= bulkBytesPerSec || key == 0) {
		p = e.stripePick(now)
	}
	if p == nil {
		p = e.flowPath(pkt, now) // light connection: keep it on one lane
	}
	if p == nil {
		return polJobs
	}
	pl := make([]byte, laneHdr+len(pkt))
	binary.BigEndian.PutUint32(pl[0:], fid)
	binary.BigEndian.PutUint32(pl[4:], tx.seq)
	copy(pl[laneHdr:], pkt)
	return append(polJobs, e.seal(p, TLane, e.seq, pl))
}

// flowPolicy decides (phone) or looks up (server) a connection's policy.
// On the phone, a non-default policy is announced to the server on every
// live lane when first decided and every 5 s after.
func (e *Endpoint) flowPolicy(pkt []byte, key uint64, fid uint32, now time.Time) (byte, []job) {
	if key == 0 {
		return PolAuto, nil
	}
	pe := e.pols[fid]
	if pe == nil && e.optimist && e.classify != nil {
		pe = &polEnt{pol: e.classify(pkt)}
		e.pols[fid] = pe
	}
	if pe == nil {
		return e.defPol, nil
	}
	pe.last = now
	var jobs []job
	if e.optimist && pe.pol != PolAuto && now.Sub(pe.sent) > 5*time.Second {
		pe.sent = now
		pl := []byte{byte(fid >> 24), byte(fid >> 16), byte(fid >> 8), byte(fid), pe.pol}
		for _, p := range e.bestLanes(now, 8) {
			jobs = append(jobs, e.seal(p, TPolicy, 0, pl))
		}
	}
	return pe.pol, jobs
}

// receivePolicy (server): remember what the phone chose for a connection.
func (e *Endpoint) receivePolicy(b []byte, now time.Time) {
	if e.optimist || len(b) < 5 {
		return
	}
	fid := binary.BigEndian.Uint32(b)
	pe := e.pols[fid]
	if pe == nil {
		pe = &polEnt{}
		e.pols[fid] = pe
	}
	pe.pol, pe.last = b[4], now
}

// SetClassifier installs the phone-side rule engine: it picks a policy per
// connection. def is used where no classifier runs (and as the server's
// default). copies = how many lanes carry each call packet (0 = 2).
func (e *Endpoint) SetClassifier(f func(pkt []byte) byte, def byte, copies int) {
	e.mu.Lock()
	e.classify, e.defPol, e.callCopies = f, def, copies
	e.pols = map[uint32]*polEnt{}
	e.mu.Unlock()
}

// receiveLane puts a TLane frame through its connection's own re-order queue.
func (e *Endpoint) receiveLane(payload []byte, now time.Time) [][]byte {
	if len(payload) < laneHdr {
		return nil
	}
	fid := binary.BigEndian.Uint32(payload[0:])
	fseq := uint64(binary.BigEndian.Uint32(payload[4:]))
	rx := e.laneRx[fid]
	if rx == nil {
		rx = &laneRx{ro: reorder{buf: map[uint64]roEntry{}}}
		if fseq <= 64 {
			// a brand-new connection: its first packets may still be on a slower lane
			rx.ro.started, rx.ro.next = true, 1
		}
		e.laneRx[fid] = rx
	}
	if fseq <= 64 && rx.ro.next > 100_000 {
		// the sender forgot this connection and started over
		rx.ro = reorder{buf: map[uint64]roEntry{}, started: true, next: 1}
	}
	rx.last = now
	rx.ro.timeout = e.ro.timeout
	return rx.ro.push(fseq, payload[laneHdr:], now)
}

// expireLanes releases packets whose gap has waited too long, per connection.
func (e *Endpoint) expireLanes(now time.Time) [][]byte {
	var out [][]byte
	for _, rx := range e.laneRx {
		if len(rx.ro.buf) == 0 {
			continue
		}
		rx.ro.timeout = e.ro.timeout
		out = append(out, rx.ro.expire(now)...)
	}
	return out
}

// housekeepLanes runs every 100 ms: connection rates, and forgetting idle ones.
func (e *Endpoint) housekeepLanes(now time.Time) {
	for k, tx := range e.laneTx {
		tx.rate = 0.6*tx.rate + 0.4*float64(tx.bytes)*10
		tx.bytes = 0
		if now.Sub(tx.last) > laneFlowIdle {
			delete(e.laneTx, k)
		}
	}
	if e.ticks%10 == 0 {
		for k, pe := range e.pols {
			if now.Sub(pe.last) > laneFlowIdle {
				delete(e.pols, k)
			}
		}
		for k, rx := range e.laneRx {
			if now.Sub(rx.last) > laneFlowIdle {
				delete(e.laneRx, k)
			}
		}
	}
}

// LaneStat is one line's live numbers, for the app's dashboard.
type LaneStat struct {
	Name     string  `json:"name"`
	Role     string  `json:"role"`
	Up       bool    `json:"up"`
	RTTms    int     `json:"rttMs"`
	Loss     float64 `json:"loss"`  // percent
	Share    float64 `json:"share"` // percent of traffic weight
	DownMbps float64 `json:"downMbps"`
	UpMbps   float64 `json:"upMbps"`
	DownMB   uint64  `json:"downMB"`
	UpMB     uint64  `json:"upMB"`
}

type EndpointStat struct {
	Mode        string     `json:"mode"`
	Connections int        `json:"connections"`
	Lanes       []LaneStat `json:"lanes"`
}

// Snapshot returns the same numbers as Stats, structured.
func (e *Endpoint) Snapshot() EndpointStat {
	e.mu.Lock()
	defer e.mu.Unlock()
	now := time.Now()
	names := []string{"packet", "speed", "streaming", "redundant", "lanes"}
	st := EndpointStat{Mode: "?", Connections: len(e.laneTx) + len(e.flows)}
	if m := e.sendMode(); int(m) < len(names) {
		st.Mode = names[m]
	}
	tw := 0.0
	for _, p := range e.paths {
		if p.alive(now) {
			tw += p.weight
		}
	}
	if tw == 0 {
		tw = 1
	}
	ps := append([]*path{}, e.paths...)
	sort.Slice(ps, func(i, j int) bool { return ps[i].id < ps[j].id })
	for _, p := range ps {
		ls := LaneStat{Name: p.name, Role: "bond", Up: p.alive(now), RTTms: int(p.srtt / time.Millisecond),
			Loss: p.loss * 100, DownMbps: p.rxMbps, UpMbps: p.txMbps, DownMB: p.rxBytes >> 20, UpMB: p.txBytes >> 20}
		if p.backup {
			ls.Role = "backup"
		}
		if ls.Up {
			ls.Share = 100 * p.weight / tw
		}
		if !e.optimist {
			ls.DownMbps, ls.UpMbps, ls.DownMB, ls.UpMB = ls.UpMbps, ls.DownMbps, ls.UpMB, ls.DownMB
		}
		st.Lanes = append(st.Lanes, ls)
	}
	return st
}
