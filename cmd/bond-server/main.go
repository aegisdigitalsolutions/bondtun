// bond-server: terminates bonded multipath tunnels and NATs them to the internet.
package main

import (
	"flag"
	"fmt"
	"log"
	"net"
	"os"
	"os/exec"
	"sort"
	"strings"
	"sync"
	"time"

	"bondtun/core"
)

type session struct {
	ep    *core.Endpoint
	paths map[byte]string
	ips   map[string]bool
}

func main() {
	listen := flag.String("listen", ":4443", "UDP listen address")
	psk := flag.String("psk", os.Getenv("BOND_PSK"), "pre-shared key")
	tunName := flag.String("tun", "bond0", "TUN device name")
	cidr := flag.String("net", "10.77.0.1/24", "server tunnel address")
	statsFile := flag.String("stats", "/run/bondtun.stats", "stats output file")
	flag.Parse()
	if *psk == "" {
		log.Fatal("missing -psk")
	}
	ci, err := core.NewCipher(*psk)
	if err != nil {
		log.Fatal(err)
	}
	tun, err := core.OpenTUN(*tunName)
	if err != nil {
		log.Fatalf("tun: %v", err)
	}
	for _, args := range [][]string{
		{"addr", "replace", *cidr, "dev", *tunName},
		{"link", "set", *tunName, "mtu", fmt.Sprint(core.InnerMTU), "up"},
	} {
		if out, err := exec.Command("ip", args...).CombinedOutput(); err != nil {
			log.Fatalf("ip %v: %v %s", args, err, out)
		}
	}
	ua, err := net.ResolveUDPAddr("udp", *listen)
	if err != nil {
		log.Fatal(err)
	}
	uc, err := net.ListenUDP("udp", ua)
	if err != nil {
		log.Fatal(err)
	}
	_ = uc.SetReadBuffer(8 << 20)
	_ = uc.SetWriteBuffer(8 << 20)
	log.Printf("bond-server on %s, tun %s %s, inner MTU %d", *listen, *tunName, *cidr, core.InnerMTU)

	var mu sync.Mutex
	sessions := map[uint64]*session{}
	routes := map[string]*session{} // inner client IP -> session

	var tunMu sync.Mutex
	writeTun := func(s *session, p []byte) {
		if len(p) >= 20 && p[0]>>4 == 4 {
			src := net.IP(p[12:16]).String()
			mu.Lock()
			if routes[src] != s {
				routes[src] = s
				s.ips[src] = true
			}
			mu.Unlock()
		}
		tunMu.Lock()
		_, _ = tun.Write(p)
		tunMu.Unlock()
	}

	// internet -> client
	go func() {
		buf := make([]byte, 65535)
		for {
			n, err := tun.Read(buf)
			if err != nil {
				log.Fatalf("tun read: %v", err)
			}
			p := buf[:n]
			if n < 20 || p[0]>>4 != 4 {
				continue
			}
			dst := net.IP(p[16:20]).String()
			mu.Lock()
			s := routes[dst]
			mu.Unlock()
			if s != nil {
				s.ep.Send(append([]byte(nil), p...))
			}
		}
	}()

	// housekeeping + stats
	go func() {
		for range time.Tick(2 * time.Second) {
			mu.Lock()
			var sb strings.Builder
			ids := make([]uint64, 0, len(sessions))
			for id, s := range sessions {
				if s.ep.Idle() > 3*time.Minute {
					s.ep.Close()
					for ip := range s.ips {
						if routes[ip] == s {
							delete(routes, ip)
						}
					}
					delete(sessions, id)
					continue
				}
				ids = append(ids, id)
			}
			sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
			fmt.Fprintf(&sb, "%s  sessions=%d\n", time.Now().Format(time.RFC3339), len(ids))
			for _, id := range ids {
				s := sessions[id]
				ips := []string{}
				for ip := range s.ips {
					ips = append(ips, ip)
				}
				fmt.Fprintf(&sb, "\nsession %016x  client %s\n%s", id, strings.Join(ips, ","), s.ep.Stats())
			}
			mu.Unlock()
			_ = os.WriteFile(*statsFile, []byte(sb.String()), 0644)
		}
	}()

	// client -> internet
	buf := make([]byte, 65535)
	for {
		n, addr, err := uc.ReadFromUDP(buf)
		if err != nil {
			log.Fatalf("udp read: %v", err)
		}
		f, err := ci.Open(buf[:n])
		if err != nil {
			continue
		}
		mu.Lock()
		s := sessions[f.SID]
		if s == nil {
			s = &session{paths: map[byte]string{}, ips: map[string]bool{}}
			ss := s
			s.ep = core.NewEndpoint(ci, f.SID, false, func(p []byte) { writeTun(ss, p) })
			sessions[f.SID] = s
			log.Printf("new session %016x from %s", f.SID, addr)
		}
		key := addr.String()
		if s.paths[f.Path] != key {
			s.paths[f.Path] = key
			a := *addr
			s.ep.SetPath(f.Path, key, func(b []byte) error { _, err := uc.WriteToUDP(b, &a); return err })
		}
		mu.Unlock()
		s.ep.Receive(f, n)
	}
}
