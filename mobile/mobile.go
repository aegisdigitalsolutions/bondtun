// Package mobile is the gomobile-facing API used by the iOS Packet Tunnel.
// Swift sees: MobileNewTunnel, MobileTunnel, MobilePacketWriterProtocol, MobileDefaultGateway.
package mobile

import (
	"encoding/json"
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

// SetMode: 0 packet (v1), 1 speed, 2 streaming, 3 redundant, 4 lanes.
// Lanes falls back to streaming when the server is an older build.
func (t *Tunnel) SetMode(m int) { t.cl.SetMode(byte(m)) }

// SetPathBackup makes a path ("cell", "s26", "wifi") backup-only.
func (t *Tunnel) SetPathBackup(name string, backup bool) { t.cl.SetBackup(name, backup) }

// AddRelayPath adds a path through the Bondtun relay app on the S26:
// uplink 0 = the S26's cellular line, 1 = the S26's Wi-Fi (e.g. the AT&T box).
func (t *Tunnel) AddRelayPath(name, relayAddr string, uplink int, iface string) error {
	return t.cl.AddRelayPath(name, relayAddr, byte(uplink), iface)
}

// Send passes one IPv4 packet from the tunnel interface into the bond.
func (t *Tunnel) Send(p []byte) {
	// gomobile only lends us the bytes for the duration of the call
	t.cl.SendPacket(append([]byte(nil), p...))
}

// SetConfig applies the text config's profile and rules (see core.Config).
// profile overrides the config's profile when not empty.
func (t *Tunnel) SetConfig(text, profile string) error {
	c, err := core.ParseConfig(text)
	if err != nil {
		return err
	}
	if err := c.Override(profile, ""); err != nil {
		return err
	}
	t.cl.SetConfig(c)
	return nil
}

// StatsJSON returns live per-lane numbers as JSON (core.EndpointStat).
func (t *Tunnel) StatsJSON() string {
	b, _ := json.Marshal(t.cl.Snapshot())
	return string(b)
}

// Config is a parsed text config, for the tunnel's start-up settings.
type Config struct{ c *core.Config }

// ParseConfig parses the text config; profile and exit override it when not empty.
func ParseConfig(text, profile, exit string) (*Config, error) {
	c, err := core.ParseConfig(text)
	if err != nil {
		return nil, err
	}
	if err := c.Override(profile, exit); err != nil {
		return nil, err
	}
	return &Config{c}, nil
}

func (c *Config) Profile() string  { return c.c.Profile }
func (c *Config) KillSwitch() bool { return c.c.KillSwitch }

// DirectCIDRs: comma-separated IPv4 CIDRs that skip the tunnel.
func (c *Config) DirectCIDRs() string { return strings.Join(c.c.Direct, ",") }

// ExitNames: comma-separated names from [Exit].
func (c *Config) ExitNames() string {
	n := make([]string, len(c.c.Exits))
	for i, e := range c.c.Exits {
		n[i] = e.Name
	}
	return strings.Join(n, ",")
}

func (c *Config) ExitName() string { e, _ := c.c.ChosenExit(); return e.Name }
func (c *Config) ExitAddr() string { e, _ := c.c.ChosenExit(); return e.Addr }
func (c *Config) ExitKey() string  { e, _ := c.c.ChosenExit(); return e.Key }

// PathNames returns attached path names separated by commas.
func (t *Tunnel) PathNames() string { return strings.Join(t.cl.PathNames(), ",") }

func (t *Tunnel) Stats() string { return t.cl.Stats() }

func (t *Tunnel) Close() { t.cl.Close() }

// DefaultGateway returns the IPv4 default gateway on an interface ("" if unknown).
// On the S26 hotspot this is the S26's address, so the app can find it automatically.
func DefaultGateway(iface string) string { return defaultGateway(iface) }

// ---- Android relay (the S26 app) ----

// Binder is implemented by the Android app: pin a socket to an uplink
// (0 = cellular, 1 = Wi-Fi) with Network.bindSocket. Return false if that
// uplink isn't connected right now.
type Binder interface {
	Bind(fd int, uplink int) bool
}

// Relay forwards a nearby iPhone's bond paths out of this phone's own lines.
type Relay struct{ r *core.Relay }

// StartRelay listens on listen (e.g. "0.0.0.0:4600") and relays to the bond
// server ("ip:port").
func StartRelay(listen, server string, b Binder) (*Relay, error) {
	r, err := core.StartRelay(listen, server, b)
	if err != nil {
		return nil, err
	}
	return &Relay{r}, nil
}

func (r *Relay) Stats() string { return r.r.Stats() }

func (r *Relay) Close() { r.r.Close() }
