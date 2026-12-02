// bond-client: Linux test client. Creates a TUN and bonds it over several paths.
//
//	bond-client -server 1.2.3.4:4443 -psk KEY -addr 10.77.0.2/24 \
//	   -path wifi=wlan0 -path cell=usb0 -path s26=socks:192.168.1.1:2080
package main

import (
	"flag"
	"fmt"
	"log"
	"os/exec"
	"strings"
	"time"

	"bondtun/core"
)

type multi []string

func (m *multi) String() string     { return strings.Join(*m, ",") }
func (m *multi) Set(v string) error { *m = append(*m, v); return nil }

type tunSink struct{ w func([]byte) }

func (t tunSink) WritePacket(p []byte) { t.w(p) }

func main() {
	server := flag.String("server", "", "server ip:port")
	psk := flag.String("psk", "", "pre-shared key")
	addr := flag.String("addr", "10.77.0.2/24", "tunnel address")
	tunName := flag.String("tun", "bondc0", "TUN name")
	var paths multi
	flag.Var(&paths, "path", "name=iface | name=socks:host:port (repeatable; iface may be empty)")
	flag.Parse()

	tun, err := core.OpenTUN(*tunName)
	if err != nil {
		log.Fatal(err)
	}
	for _, a := range [][]string{{"addr", "replace", *addr, "dev", *tunName},
		{"link", "set", *tunName, "mtu", fmt.Sprint(core.InnerMTU), "up"}} {
		if out, err := exec.Command("ip", a...).CombinedOutput(); err != nil {
			log.Fatalf("ip %v: %v %s", a, err, out)
		}
	}
	cl, err := core.NewClient(*psk, *server, tunSink{func(p []byte) { _, _ = tun.Write(p) }})
	if err != nil {
		log.Fatal(err)
	}
	for _, p := range paths {
		name, spec, _ := strings.Cut(p, "=")
		if strings.HasPrefix(spec, "socks:") {
			err = cl.AddSocksPath(name, strings.TrimPrefix(spec, "socks:"), "")
		} else {
			err = cl.AddPath(name, spec)
		}
		if err != nil {
			log.Fatal(err)
		}
	}
	go func() {
		for range time.Tick(5 * time.Second) {
			log.Printf("\n%s", cl.Stats())
		}
	}()
	buf := make([]byte, 65535)
	for {
		n, err := tun.Read(buf)
		if err != nil {
			log.Fatal(err)
		}
		cl.SendPacket(append([]byte(nil), buf[:n]...))
	}
}
