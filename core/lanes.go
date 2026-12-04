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

	bulkBytesPerSec = 150_000                // ~1.2 Mbit/s: above this a connection is striped
	laneSlack       = 120 * time.Millisecond // max extra delay a lane may add vs the best lane
	laneFlowIdle    = 60 * time.Second
)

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
	if realtime(pkt) {
		var jobs []job
		for _, p := range e.bestLanes(now, 2) {
			jobs = append(jobs, e.seal(p, TFlow, e.seq, pkt))
		}
		if len(jobs) > 0 {
			return jobs
		}
	}

	key := flowKey(pkt)
	fid := uint32(key) ^ uint32(key>>32)
	tx := e.laneTx[fid]
	if tx == nil {
		tx = &laneTx{}
		e.laneTx[fid] = tx
	}
	tx.seq++
	tx.bytes += uint64(len(pkt))
	tx.last = now

	var p *path
	if tx.rate >= bulkBytesPerSec || key == 0 {
		p = e.stripePick(now)
	}
	if p == nil {
		p = e.flowPath(pkt, now) // light connection: keep it on one lane
	}
	if p == nil {
		return nil
	}
	pl := make([]byte, laneHdr+len(pkt))
	binary.BigEndian.PutUint32(pl[0:], fid)
	binary.BigEndian.PutUint32(pl[4:], tx.seq)
	copy(pl[laneHdr:], pkt)
	return []job{e.seal(p, TLane, e.seq, pl)}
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
		for k, rx := range e.laneRx {
			if now.Sub(rx.last) > laneFlowIdle {
				delete(e.laneRx, k)
			}
		}
	}
}
