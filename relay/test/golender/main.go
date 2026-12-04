// golender: runs the Go lender (core.Lender) for interop tests with the C
// relay path in relay/test/harness.c.
package main

import (
	"flag"
	"log"
	"time"

	"bondtun/core"
)

type allow struct{}

func (allow) Bind(fd int, uplink int) bool { return true }
func (allow) Uplinks() int                 { return 3 }

func main() {
	listen := flag.String("listen", "127.0.0.1:4700", "")
	team := flag.String("team", "team", "")
	flag.Parse()
	l, err := core.StartLender(*listen, *team, "golender", allow{})
	if err != nil {
		log.Fatal(err)
	}
	for range time.Tick(5 * time.Second) {
		log.Print(l.Stats())
	}
}
