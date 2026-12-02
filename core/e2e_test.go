package core

import (
	"encoding/binary"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// echo server: everything a client sends comes back through the bond.
func startEchoServer(t *testing.T, psk string) string {
	ci, _ := NewCipher(psk)
	uc, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	uc.SetReadBuffer(8 << 20)
	uc.SetWriteBuffer(8 << 20)
	var mu sync.Mutex
	eps := map[uint64]*Endpoint{}
	known := map[uint64]map[byte]string{}
	go func() {
		buf := make([]byte, 65535)
		for {
			n, a, err := uc.ReadFromUDP(buf)
			if err != nil {
				return
			}
			f, err := ci.Open(buf[:n])
			if err != nil {
				continue
			}
			mu.Lock()
			ep := eps[f.SID]
			if ep == nil {
				var self *Endpoint
				ep = NewEndpoint(ci, f.SID, false, func(p []byte) { self.Send(p) })
				self = ep
				eps[f.SID], known[f.SID] = ep, map[byte]string{}
			}
			if known[f.SID][f.Path] != a.String() {
				known[f.SID][f.Path] = a.String()
				aa := *a
				ep.SetPath(f.Path, a.String(), func(b []byte) error { _, err := uc.WriteToUDP(b, &aa); return err })
			}
			mu.Unlock()
			ep.Receive(f, n)
		}
	}()
	return uc.LocalAddr().String()
}

// minimal SOCKS5 server supporting UDP ASSOCIATE (like sing-box mixed inbound)
func startSocks(t *testing.T) (string, *atomic.Int64) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	relayed := &atomic.Int64{}
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				b := make([]byte, 3)
				io.ReadFull(c, b)
				c.Write([]byte{5, 0})
				req := make([]byte, 10)
				io.ReadFull(c, req)
				relay, _ := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
				ra := relay.LocalAddr().(*net.UDPAddr)
				rep := []byte{5, 0, 0, 1, 127, 0, 0, 1, 0, 0}
				binary.BigEndian.PutUint16(rep[8:], uint16(ra.Port))
				c.Write(rep)
				out, _ := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
				relay.SetReadBuffer(8 << 20)
				out.SetReadBuffer(8 << 20)
				var client *net.UDPAddr
				go func() { // remote -> client, re-add header
					buf := make([]byte, 65535)
					for {
						n, from, err := out.ReadFromUDP(buf)
						if err != nil {
							return
						}
						pkt := append(socksUDPHeader(from), buf[:n]...)
						if client != nil {
							relay.WriteToUDP(pkt, client)
						}
					}
				}()
				go func() { // client -> remote
					buf := make([]byte, 65535)
					for {
						n, from, err := relay.ReadFromUDP(buf)
						if err != nil {
							return
						}
						client = from
						b := buf[:n]
						dst := &net.UDPAddr{IP: net.IP(append([]byte{}, b[4:8]...)), Port: int(binary.BigEndian.Uint16(b[8:10]))}
						relayed.Add(1)
						out.WriteToUDP(b[10:], dst)
					}
				}()
				io.Copy(io.Discard, c)
				relay.Close()
				out.Close()
			}(c)
		}
	}()
	return ln.Addr().String(), relayed
}

type countSink struct{ n atomic.Int64 }

func (s *countSink) WritePacket(p []byte) { s.n.Add(1) }

func TestBondedEcho(t *testing.T) {
	srv := startEchoServer(t, "k")
	socks, relayed := startSocks(t)
	sink := &countSink{}
	cl, err := NewClient("k", srv, sink)
	if err != nil {
		t.Fatal(err)
	}
	defer cl.Close()
	if err := cl.AddPath("direct", ""); err != nil {
		t.Fatal(err)
	}
	if err := cl.AddSocksPath("s26", socks, ""); err != nil {
		t.Fatal(err)
	}
	time.Sleep(400 * time.Millisecond)
	const N = 4000
	for i := 0; i < N; i++ {
		p := make([]byte, 1200)
		binary.BigEndian.PutUint64(p, uint64(i))
		cl.SendPacket(p)
		if i%50 == 0 {
			time.Sleep(5 * time.Millisecond)
		}
	}
	time.Sleep(700 * time.Millisecond)
	got := sink.n.Load()
	t.Logf("echoed %d/%d, socks relayed %d datagrams\n%s", got, N, relayed.Load(), cl.Stats())
	if got < N*95/100 {
		t.Fatalf("too few echoes: %d", got)
	}
	if relayed.Load() < 100 {
		t.Fatalf("socks path barely used: %d", relayed.Load())
	}
}
