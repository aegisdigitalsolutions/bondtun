// Package core implements bondtun: an encrypted multipath packet tunnel.
// Packets from one logical tunnel are sprayed across several network paths
// (Wi-Fi, cellular, a SOCKS5 relay...) and re-ordered on the far side.
package core

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"errors"
)

const (
	TData     = 1
	TProbe    = 2
	TProbeAck = 3

	nonceLen = 12
	tagLen   = 16
	hdrLen   = 1 + 8 + 8 + 1 + 4 // type, session id, seq, path id, path seq

	// Overhead is the bytes added to every inner packet on the wire.
	Overhead = nonceLen + tagLen + hdrLen
	// InnerMTU leaves room for outer IPv6 + UDP + SOCKS5 header on 1500-byte links.
	InnerMTU = 1500 - 40 - 8 - 22 - Overhead - 30
)

var errShort = errors.New("short packet")

type Cipher struct{ aead cipher.AEAD }

func NewCipher(psk string) (*Cipher, error) {
	k := sha256.Sum256([]byte("bondtun-v1|" + psk))
	b, err := aes.NewCipher(k[:])
	if err != nil {
		return nil, err
	}
	a, err := cipher.NewGCM(b)
	if err != nil {
		return nil, err
	}
	return &Cipher{a}, nil
}

type Frame struct {
	Type    byte
	SID     uint64
	Seq     uint64
	Path    byte
	PSeq    uint32 // per-path sequence, for exact loss accounting
	Payload []byte
}

func (c *Cipher) Seal(f *Frame) []byte {
	out := make([]byte, nonceLen, nonceLen+hdrLen+len(f.Payload)+tagLen)
	if _, err := rand.Read(out); err != nil {
		panic(err)
	}
	pt := make([]byte, hdrLen+len(f.Payload))
	pt[0] = f.Type
	binary.BigEndian.PutUint64(pt[1:], f.SID)
	binary.BigEndian.PutUint64(pt[9:], f.Seq)
	pt[17] = f.Path
	binary.BigEndian.PutUint32(pt[18:], f.PSeq)
	copy(pt[hdrLen:], f.Payload)
	return c.aead.Seal(out, out[:nonceLen], pt, nil)
}

func (c *Cipher) Open(b []byte) (*Frame, error) {
	if len(b) < nonceLen+tagLen+hdrLen {
		return nil, errShort
	}
	pt, err := c.aead.Open(nil, b[:nonceLen], b[nonceLen:], nil)
	if err != nil {
		return nil, err
	}
	return &Frame{
		Type:    pt[0],
		SID:     binary.BigEndian.Uint64(pt[1:]),
		Seq:     binary.BigEndian.Uint64(pt[9:]),
		Path:    pt[17],
		PSeq:    binary.BigEndian.Uint32(pt[18:]),
		Payload: pt[hdrLen:],
	}, nil
}
