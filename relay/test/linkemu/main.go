// linkemu: a UDP proxy that behaves like a mobile link (rate limit, delay,
// bottleneck queue, optional loss), in both directions. For local tests:
//
//	linkemu -listen 127.0.0.1:21001 -to 127.0.0.1:20020 -down 60 -up 8 -delay 35ms
package main

import (
	"flag"
	"log"
	"math/rand"
	"net"
	"sync"
	"time"
)

type shaper struct {
	rate  float64 // bytes/s
	delay time.Duration
	loss  float64
	qmax  int

	mu     sync.Mutex
	qbytes int
	q      chan []byte
	out    func([]byte)
	drops  int
}

func newShaper(mbps float64, delay time.Duration, loss float64, out func([]byte)) *shaper {
	s := &shaper{rate: mbps * 1e6 / 8, delay: delay, loss: loss, out: out, q: make(chan []byte, 1<<16)}
	s.qmax = int(s.rate * 0.06) // 60 ms of buffer, like a cellular bottleneck
	if s.qmax < 64<<10 {
		s.qmax = 64 << 10
	}
	go s.run()
	return s
}

func (s *shaper) send(b []byte) {
	if s.loss > 0 && rand.Float64() < s.loss {
		return
	}
	s.mu.Lock()
	if s.qbytes+len(b) > s.qmax {
		s.drops++
		s.mu.Unlock()
		return
	}
	s.qbytes += len(b)
	s.mu.Unlock()
	s.q <- append([]byte(nil), b...)
}

func (s *shaper) run() {
	next := time.Now()
	type item struct {
		at time.Time
		b  []byte
	}
	dq := make(chan item, 1<<16)
	go func() {
		for it := range dq {
			if d := time.Until(it.at); d > 0 {
				time.Sleep(d)
			}
			s.out(it.b)
		}
	}()
	for b := range s.q {
		now := time.Now()
		if next.Before(now) {
			next = now
		}
		next = next.Add(time.Duration(float64(len(b)) / s.rate * float64(time.Second)))
		if d := time.Until(next); d > 2*time.Millisecond {
			time.Sleep(d)
		}
		s.mu.Lock()
		s.qbytes -= len(b)
		s.mu.Unlock()
		dq <- item{next.Add(s.delay), b}
	}
}

func main() {
	listen := flag.String("listen", "127.0.0.1:21001", "")
	to := flag.String("to", "127.0.0.1:20020", "")
	down := flag.Float64("down", 50, "Mbit/s toward the client")
	up := flag.Float64("up", 10, "Mbit/s toward the server")
	delay := flag.Duration("delay", 30*time.Millisecond, "one-way delay")
	loss := flag.Float64("loss", 0, "random loss 0..1")
	flag.Parse()
	la, _ := net.ResolveUDPAddr("udp", *listen)
	ta, _ := net.ResolveUDPAddr("udp", *to)
	ln, err := net.ListenUDP("udp", la)
	if err != nil {
		log.Fatal(err)
	}
	_ = ln.SetReadBuffer(8 << 20)
	_ = ln.SetWriteBuffer(8 << 20)
	type flow struct {
		up   *shaper
		conn *net.UDPConn
	}
	var mu sync.Mutex
	flows := map[string]*flow{}
	buf := make([]byte, 65535)
	for {
		n, from, err := ln.ReadFromUDP(buf)
		if err != nil {
			return
		}
		mu.Lock()
		f := flows[from.String()]
		if f == nil {
			c, err := net.DialUDP("udp", nil, ta)
			if err != nil {
				mu.Unlock()
				continue
			}
			_ = c.SetReadBuffer(8 << 20)
			cl := *from
			f = &flow{conn: c}
			f.up = newShaper(*up, *delay, *loss, func(b []byte) { _, _ = c.Write(b) })
			dn := newShaper(*down, *delay, *loss, func(b []byte) { _, _ = ln.WriteToUDP(b, &cl) })
			go func() {
				rb := make([]byte, 65535)
				for {
					m, err := c.Read(rb)
					if err != nil {
						return
					}
					dn.send(rb[:m])
				}
			}()
			flows[from.String()] = f
		}
		mu.Unlock()
		f.up.send(buf[:n])
	}
}
