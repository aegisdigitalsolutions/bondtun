package core

import (
	"encoding/binary"
	"time"
)

// Bonding modes (what the client asks for; the server follows the client).
const (
	ModePacket    = 0 // v1: spray every packet across paths, re-order on arrival
	ModeSpeed     = 1 // each connection rides one path; connections spread by capacity
	ModeStreaming = 2 // Speed, plus calls/DNS/handshakes duplicated on every path
	ModeRedundant = 3 // every packet on every path; first copy wins
)

// TFlow frames are delivered as soon as they arrive (a connection stays on one
// path, so it is already in order) and de-duplicated by the global sequence.
const TFlow = 4

const (
	v2Magic      = 0xB2
	flowIdle     = 60 * time.Second
	pendingBytes = 200_000 // a just-assigned connection counts as ~1.6 Mbit/s of load
)

type flowEnt struct {
	path byte
	last time.Time
}

// flowKey hashes an IPv4 packet's 5-tuple. 0 = not a TCP/UDP packet we can key.
func flowKey(p []byte) uint64 {
	if len(p) < 20 || p[0]>>4 != 4 {
		return 0
	}
	ihl := int(p[0]&0x0f) * 4
	proto := p[9]
	if (proto != 6 && proto != 17) || len(p) < ihl+4 {
		return 0
	}
	// FNV-1a over both ends, smaller end first, so a connection hashes the
	// same in both directions (the server can match what the phone decided).
	h := uint64(14695981039346656037)
	mix := func(b []byte) {
		for _, c := range b {
			h ^= uint64(c)
			h *= 1099511628211
		}
	}
	a := append(append([]byte{}, p[12:16]...), p[ihl:ihl+2]...)
	z := append(append([]byte{}, p[16:20]...), p[ihl+2:ihl+4]...)
	if string(z) < string(a) {
		a, z = z, a
	}
	mix(a)
	mix(z)
	mix([]byte{proto})
	if h == 0 {
		h = 1
	}
	return h
}

// realtime marks packets worth sending on every path in Streaming mode:
// calls and games (small UDP, known call ports), DNS, ICMP and TCP handshakes.
// Duplicates are dropped on the far side, so apps never see them.
func realtime(p []byte) bool {
	if len(p) < 20 || p[0]>>4 != 4 {
		return false
	}
	ihl := int(p[0]&0x0f) * 4
	total := int(binary.BigEndian.Uint16(p[2:4]))
	switch p[9] {
	case 1: // ICMP
		return true
	case 6: // TCP: SYN / FIN / RST carry no data worth batching
		if len(p) < ihl+14 {
			return false
		}
		sp := binary.BigEndian.Uint16(p[ihl:])
		dp := binary.BigEndian.Uint16(p[ihl+2:])
		if sp == 53 || dp == 53 {
			return true
		}
		return p[ihl+13]&0x07 != 0
	case 17: // UDP
		if len(p) < ihl+4 {
			return false
		}
		sp := binary.BigEndian.Uint16(p[ihl:])
		dp := binary.BigEndian.Uint16(p[ihl+2:])
		if callPort(sp) || callPort(dp) {
			return true
		}
		if sp == 443 || dp == 443 { // QUIC web traffic: bulk, not a call
			return false
		}
		return total <= 400
	}
	return false
}

func callPort(p uint16) bool {
	switch {
	case p == 53, p == 123: // DNS, NTP
		return true
	case p == 500 || p == 4500: // Wi-Fi calling (IPsec)
		return true
	case p >= 3478 && p <= 3497: // STUN/TURN, FaceTime, WhatsApp, Teams
		return true
	case p >= 5060 && p <= 5061: // SIP
		return true
	case p >= 16384 && p <= 16402: // FaceTime / RTP
		return true
	case p >= 19302 && p <= 19309: // Google Meet
		return true
	case p >= 8801 && p <= 8810: // Zoom
		return true
	}
	return false
}

// dedup remembers the last 64k sequence numbers seen.
type dedup struct {
	started bool
	high    uint64
	bits    [1 << 10]uint64 // 65536 bits
}

const dedupWin = 1 << 16

func (d *dedup) bit(s uint64) (int, uint64) { s %= dedupWin; return int(s / 64), 1 << (s % 64) }

// seen reports whether seq was already delivered (and records it).
func (d *dedup) seen(seq uint64) bool {
	if !d.started {
		d.started, d.high = true, seq
		i, m := d.bit(seq)
		d.bits[i] |= m
		return false
	}
	if seq > d.high {
		if seq-d.high >= dedupWin {
			d.bits = [1 << 10]uint64{}
		} else {
			for s := d.high + 1; s <= seq; s++ {
				i, m := d.bit(s)
				d.bits[i] &^= m
			}
		}
		d.high = seq
		i, m := d.bit(seq)
		d.bits[i] |= m
		return false
	}
	if d.high-seq >= dedupWin {
		return false // too old to know; assume new
	}
	i, m := d.bit(seq)
	if d.bits[i]&m != 0 {
		return true
	}
	d.bits[i] |= m
	return false
}
