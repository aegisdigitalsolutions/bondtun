// Package mobile is the gomobile-facing API used by the iOS Packet Tunnel.
// Swift sees: MobileNewTunnel, MobileTunnel, MobilePacketWriterProtocol, MobileDefaultGateway.
package mobile

import (
	"runtime/debug"
	"strings"

	"bondtun/core"
)

// PacketWriter is implemented in Swift; it writes packets into the tunnel interface.
type PacketWriter interface {
	WritePacket(p []byte)
}

type sink struct{ w PacketWriter }

func (s sink) WritePacket(p []byte) { s.w.WritePacket(p) }

type Tunnel struct{ cl *core.Client }

// NewTunnel creates the bonded tunnel. server is "ip:port".
func NewTunnel(psk, server string, w PacketWriter) (*Tunnel, error) {
	// Network Extensions are killed above ~50 MB: keep Go's heap small.
	debug.SetMemoryLimit(24 << 20)
	debug.SetGCPercent(50)
	cl, err := core.NewClient(psk, server, sink{w})
	if err != nil {
		return nil, err
	}
	return &Tunnel{cl}, nil
}

// AddPath adds a direct UDP path pinned to an interface ("pdp_ip0" cellular, "en0" Wi-Fi).
func (t *Tunnel) AddPath(name, iface string) error { return t.cl.AddPath(name, iface) }

// AddSocksPath adds a path relayed through the S26's SOCKS5 proxy ("host:2080").
func (t *Tunnel) AddSocksPath(name, socksAddr, iface string) error {
	return t.cl.AddSocksPath(name, socksAddr, iface)
}

// SetMode: 0 packet (v1), 1 speed, 2 streaming (default), 3 redundant.
func (t *Tunnel) SetMode(m int) { t.cl.SetMode(byte(m)) }

// SetPathBackup makes a path ("cell", "s26", "wifi") backup-only.
func (t *Tunnel) SetPathBackup(name string, backup bool) { t.cl.SetBackup(name, backup) }

// Send passes one IPv4 packet from the tunnel interface into the bond.
func (t *Tunnel) Send(p []byte) {
	// gomobile only lends us the bytes for the duration of the call
	t.cl.SendPacket(append([]byte(nil), p...))
}

// PathNames returns attached path names separated by commas.
func (t *Tunnel) PathNames() string { return strings.Join(t.cl.PathNames(), ",") }

func (t *Tunnel) Stats() string { return t.cl.Stats() }

func (t *Tunnel) Close() { t.cl.Close() }

// DefaultGateway returns the IPv4 default gateway on an interface ("" if unknown).
// On the S26 hotspot this is the S26's address, so the app can find it automatically.
func DefaultGateway(iface string) string { return defaultGateway(iface) }
