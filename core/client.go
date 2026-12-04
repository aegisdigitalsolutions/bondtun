package core

import (
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"syscall"
	"time"
)

// PacketSink receives inner packets coming back from the server.
// (gomobile-friendly: implemented by the iOS packet tunnel.)
type PacketSink interface {
	WritePacket(p []byte)
}

// Client is one bonded tunnel to a bondtun server.
type Client struct {
	c      *Cipher
	ep     *Endpoint
	server *net.UDPAddr
	sink   PacketSink

	mu      sync.Mutex
	nextID  byte
	closers []io.Closer

	dns dnsCache
}

// SetConfig applies a parsed config: the profile's defaults and the rules
// that pick how each connection is carried.
func (cl *Client) SetConfig(c *Config) {
	d := profiles[c.Profile]
	cl.ep.SetMode(ModeLanes)
	cl.ep.SetClassifier(func(pkt []byte) byte { return c.Policy(pkt, cl.dns.name) }, d.pol, d.copies)
}

// Snapshot returns live per-lane numbers.
func (cl *Client) Snapshot() EndpointStat { return cl.ep.Snapshot() }

// NewClient creates a client. server is "host:port" (IP preferred).
func NewClient(psk, server string, sink PacketSink) (*Client, error) {
	ci, err := NewCipher(psk)
	if err != nil {
		return nil, err
	}
	ua, err := net.ResolveUDPAddr("udp4", server)
	if err != nil {
		return nil, err
	}
	var sb [8]byte
	_, _ = rand.Read(sb[:])
	cl := &Client{c: ci, server: ua, sink: sink}
	cl.ep = NewEndpoint(ci, binary.BigEndian.Uint64(sb[:]), true, func(p []byte) {
		cl.dns.sniff(p)
		sink.WritePacket(p)
	})
	return cl, nil
}

func (cl *Client) newID() byte {
	cl.mu.Lock()
	defer cl.mu.Unlock()
	cl.nextID++
	return cl.nextID
}

func (cl *Client) track(c io.Closer) {
	cl.mu.Lock()
	cl.closers = append(cl.closers, c)
	cl.mu.Unlock()
}

func listenUDP(iface string) (*net.UDPConn, error) {
	lc := net.ListenConfig{}
	if iface != "" {
		lc.Control = func(_, _ string, rc syscall.RawConn) error {
			var serr error
			if err := rc.Control(func(fd uintptr) { serr = bindToInterface(int(fd), iface) }); err != nil {
				return err
			}
			return serr
		}
	}
	// udp4: an IPv4-only socket, so IP_BOUND_IF applies (a dual-stack socket rejects it on iOS)
	pc, err := lc.ListenPacket(nilCtx(), "udp4", "0.0.0.0:0")
	if err != nil {
		return nil, err
	}
	uc := pc.(*net.UDPConn)
	_ = uc.SetReadBuffer(4 << 20)
	_ = uc.SetWriteBuffer(4 << 20)
	return uc, nil
}

// AddPath adds a direct UDP path, optionally pinned to a network interface
// (e.g. "en0" Wi-Fi / "pdp_ip0" cellular on iOS, "wlan0" on Linux). "" = default route.
func (cl *Client) AddPath(name, iface string) error {
	uc, err := listenUDP(iface)
	if err != nil {
		return fmt.Errorf("path %s: %w", name, err)
	}
	id := cl.newID()
	srv := cl.server
	cl.ep.SetPath(id, name, func(b []byte) error { _, err := uc.WriteToUDP(b, srv); return err })
	cl.track(uc)
	go cl.readLoop(id, uc, nil)
	return nil
}

// AddSocksPath adds a path relayed through a SOCKS5 server's UDP ASSOCIATE
// (e.g. the S26's sing-box mixed inbound, so the S26 originates the traffic).
func (cl *Client) AddSocksPath(name, socksAddr, iface string) error {
	d := net.Dialer{Timeout: 5 * time.Second}
	if iface != "" {
		d.Control = func(_, _ string, rc syscall.RawConn) error {
			var serr error
			if err := rc.Control(func(fd uintptr) { serr = bindToInterface(int(fd), iface) }); err != nil {
				return err
			}
			return serr
		}
	}
	tc, err := d.Dial("tcp4", socksAddr)
	if err != nil {
		return fmt.Errorf("socks %s: %w", name, err)
	}
	relay, err := socksAssociate(tc, socksAddr)
	if err != nil {
		tc.Close()
		return fmt.Errorf("socks %s: %w", name, err)
	}
	uc, err := listenUDP(iface)
	if err != nil {
		tc.Close()
		return err
	}
	hdr := socksUDPHeader(cl.server)
	id := cl.newID()
	cl.ep.SetPath(id, name, func(b []byte) error {
		pkt := make([]byte, 0, len(hdr)+len(b))
		pkt = append(append(pkt, hdr...), b...)
		_, err := uc.WriteToUDP(pkt, relay)
		return err
	})
	cl.track(uc)
	cl.track(tc)
	go cl.readLoop(id, uc, stripSocksHeader)
	// the association dies with the TCP connection; drop the path then
	go func() {
		_, _ = io.Copy(io.Discard, tc)
		cl.ep.RemovePath(id)
		uc.Close()
	}()
	return nil
}

// AddRelayPath adds a path through a Bondtun relay phone (the S26 app):
// frames go to relayAddr and leave from that phone's chosen uplink
// (UplinkCell / UplinkWiFi). iface pins our side (e.g. "en0").
func (cl *Client) AddRelayPath(name, relayAddr string, uplink byte, iface string) error {
	ra, err := net.ResolveUDPAddr("udp4", relayAddr)
	if err != nil {
		return fmt.Errorf("relay %s: %w", name, err)
	}
	uc, err := listenUDP(iface)
	if err != nil {
		return fmt.Errorf("relay %s: %w", name, err)
	}
	id := cl.newID()
	cl.ep.SetPath(id, name, func(b []byte) error {
		pkt := make([]byte, 1+len(b))
		pkt[0] = uplink
		copy(pkt[1:], b)
		_, err := uc.WriteToUDP(pkt, ra)
		return err
	})
	cl.track(uc)
	go cl.readLoop(id, uc, func(b []byte) ([]byte, error) {
		if len(b) < 2 || b[0] != uplink {
			return nil, errShort
		}
		return b[1:], nil
	})
	return nil
}

func (cl *Client) readLoop(id byte, uc *net.UDPConn, unwrap func([]byte) ([]byte, error)) {
	buf := make([]byte, 65535)
	for {
		n, _, err := uc.ReadFromUDP(buf)
		if err != nil {
			return
		}
		b := buf[:n]
		if unwrap != nil {
			if b, err = unwrap(b); err != nil {
				continue
			}
		}
		f, err := cl.c.Open(b)
		if err != nil || f.SID != cl.ep.SID() {
			continue
		}
		f.Path = id
		cl.ep.Receive(f, n)
	}
}

// SetMode: ModeSpeed, ModeStreaming (default) or ModeRedundant; ModePacket = v1 spraying.
func (cl *Client) SetMode(m byte) { cl.ep.SetMode(m) }

// SetBackup makes the named path backup-only (or a full bonding member again).
func (cl *Client) SetBackup(name string, b bool) { cl.ep.SetBackup(name, b) }

// SendPacket sends one inner IP packet into the tunnel.
func (cl *Client) SendPacket(p []byte) { cl.ep.Send(p) }

func (cl *Client) Stats() string { return cl.ep.Stats() }

// PathNames lists currently attached paths (a SOCKS path disappears when the relay drops).
func (cl *Client) PathNames() []string { return cl.ep.PathNames() }

func (cl *Client) Close() {
	cl.ep.Close()
	cl.mu.Lock()
	defer cl.mu.Unlock()
	for _, c := range cl.closers {
		c.Close()
	}
}

// ---- SOCKS5 UDP helpers ----

func socksAssociate(tc net.Conn, socksAddr string) (*net.UDPAddr, error) {
	_ = tc.SetDeadline(time.Now().Add(5 * time.Second))
	defer tc.SetDeadline(time.Time{})
	if _, err := tc.Write([]byte{5, 1, 0}); err != nil {
		return nil, err
	}
	r := make([]byte, 2)
	if _, err := io.ReadFull(tc, r); err != nil || r[0] != 5 || r[1] != 0 {
		return nil, errors.New("socks: no-auth refused")
	}
	if _, err := tc.Write([]byte{5, 3, 0, 1, 0, 0, 0, 0, 0, 0}); err != nil {
		return nil, err
	}
	h := make([]byte, 4)
	if _, err := io.ReadFull(tc, h); err != nil || h[1] != 0 {
		return nil, errors.New("socks: UDP associate refused")
	}
	var ip net.IP
	switch h[3] {
	case 1:
		ip = make(net.IP, 4)
	case 4:
		ip = make(net.IP, 16)
	default:
		return nil, errors.New("socks: unsupported bind address")
	}
	if _, err := io.ReadFull(tc, ip); err != nil {
		return nil, err
	}
	pb := make([]byte, 2)
	if _, err := io.ReadFull(tc, pb); err != nil {
		return nil, err
	}
	port := int(binary.BigEndian.Uint16(pb))
	if ip.IsUnspecified() {
		host, _, _ := net.SplitHostPort(socksAddr)
		ip = net.ParseIP(host)
	}
	return &net.UDPAddr{IP: ip, Port: port}, nil
}

func socksUDPHeader(dst *net.UDPAddr) []byte {
	h := []byte{0, 0, 0}
	if v4 := dst.IP.To4(); v4 != nil {
		h = append(append(h, 1), v4...)
	} else {
		h = append(append(h, 4), dst.IP.To16()...)
	}
	return binary.BigEndian.AppendUint16(h, uint16(dst.Port))
}

func stripSocksHeader(b []byte) ([]byte, error) {
	if len(b) < 4 || b[2] != 0 {
		return nil, errShort
	}
	n := 4
	switch b[3] {
	case 1:
		n += 4
	case 4:
		n += 16
	case 3:
		if len(b) < 5 {
			return nil, errShort
		}
		n += 1 + int(b[4])
	default:
		return nil, errShort
	}
	n += 2
	if len(b) < n {
		return nil, errShort
	}
	return b[n:], nil
}
