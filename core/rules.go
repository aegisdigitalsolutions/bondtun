package core

import (
	"bufio"
	"encoding/binary"
	"fmt"
	"net"
	"strconv"
	"strings"
	"sync"
)

// Config is the Surge-style text config the app edits:
//
//	[General]
//	profile = speed            # speed | sip | money | security
//	exit = miami               # which [Exit] to use
//	kill-switch = false        # optional: override the profile
//	apple-direct = false       # optional: override the profile
//
//	[Exit]
//	miami = 104.64.96.147:4443, KEY
//
//	[Rule]
//	DOMAIN-SUFFIX,chase.com,MONEY
//	DOMAIN-KEYWORD,voip,SIP
//	DOMAIN,speed.cloudflare.com,SPEED
//	IP-CIDR,17.0.0.0/8,DIRECT
//	DST-PORT,5060-5061,SIP
//	FINAL,PROFILE
//
// Rule actions: SPEED (spread over every lane), SIP (copied onto every lane),
// MONEY / STICKY (one lane for the whole connection), PROFILE (the profile's
// own default), DIRECT (skip the tunnel; IP-CIDR rules only, because iOS
// decides that by address before any packet reaches us).
type Config struct {
	Profile     string
	Exit        string
	Exits       []Exit
	KillSwitch  bool
	AppleDirect bool
	Rules       []Rule
	Direct      []string // CIDRs that skip the tunnel

	ruleDirect []string
	ks, ad     *bool
}

type Exit struct {
	Name, Addr, Key string
}

type Rule struct {
	Kind   string // DOMAIN, DOMAIN-SUFFIX, DOMAIN-KEYWORD, IP-CIDR, DST-PORT, FINAL
	Value  string
	Action string
	cidr   *net.IPNet
	lo, hi uint16
}

// Profile defaults: policy for connections no rule claims, call copies,
// kill switch, Apple direct.
type profileDef struct {
	pol         byte
	copies      int
	killSwitch  bool
	appleDirect bool
}

var profiles = map[string]profileDef{
	"speed":    {PolAuto, 2, false, false},
	"sip":      {PolSticky, 8, false, false},
	"money":    {PolSticky, 2, false, true},
	"security": {PolAuto, 2, true, false},
}

// ParseConfig reads the text config. Errors name the line.
func ParseConfig(text string) (*Config, error) {
	c := &Config{Profile: "speed"}
	var ks, ad *bool
	sec := ""
	sc := bufio.NewScanner(strings.NewReader(text))
	n := 0
	for sc.Scan() {
		n++
		line := strings.TrimSpace(sc.Text())
		if i := strings.Index(line, "#"); i >= 0 {
			line = strings.TrimSpace(line[:i])
		}
		if strings.HasPrefix(line, "//") || line == "" {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			sec = strings.ToLower(strings.Trim(line, "[]"))
			continue
		}
		bad := func(msg string) error { return fmt.Errorf("line %d: %s: %q", n, msg, line) }
		switch sec {
		case "general":
			k, v, ok := strings.Cut(line, "=")
			if !ok {
				return nil, bad("expected key = value")
			}
			k, v = strings.ToLower(strings.TrimSpace(k)), strings.TrimSpace(v)
			switch k {
			case "profile":
				v = strings.ToLower(v)
				if _, ok := profiles[v]; !ok {
					return nil, bad("profile must be speed, sip, money or security")
				}
				c.Profile = v
			case "exit":
				c.Exit = v
			case "kill-switch", "apple-direct":
				b, err := strconv.ParseBool(v)
				if err != nil {
					return nil, bad("expected true or false")
				}
				if k == "kill-switch" {
					ks = &b
				} else {
					ad = &b
				}
			default:
				return nil, bad("unknown setting")
			}
		case "exit":
			name, v, ok := strings.Cut(line, "=")
			addr, key, ok2 := strings.Cut(v, ",")
			if !ok || !ok2 {
				return nil, bad("expected name = ip:port, key")
			}
			e := Exit{strings.TrimSpace(name), strings.TrimSpace(addr), strings.TrimSpace(key)}
			if _, _, err := net.SplitHostPort(e.Addr); err != nil || e.Name == "" || e.Key == "" {
				return nil, bad("expected name = ip:port, key")
			}
			c.Exits = append(c.Exits, e)
		case "rule":
			parts := strings.Split(line, ",")
			for i := range parts {
				parts[i] = strings.TrimSpace(parts[i])
			}
			r := Rule{Kind: strings.ToUpper(parts[0])}
			if r.Kind == "FINAL" {
				if len(parts) != 2 {
					return nil, bad("expected FINAL,ACTION")
				}
				r.Action = strings.ToUpper(parts[1])
			} else {
				if len(parts) != 3 {
					return nil, bad("expected TYPE,VALUE,ACTION")
				}
				r.Value, r.Action = strings.ToLower(parts[1]), strings.ToUpper(parts[2])
			}
			switch r.Action {
			case "SPEED", "SIP", "MONEY", "STICKY", "PROFILE", "DIRECT":
			default:
				return nil, bad("action must be SPEED, SIP, MONEY, STICKY, PROFILE or DIRECT")
			}
			switch r.Kind {
			case "DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "FINAL":
				if r.Action == "DIRECT" {
					return nil, bad("DIRECT only works with IP-CIDR rules on iPhone")
				}
			case "IP-CIDR":
				_, nw, err := net.ParseCIDR(r.Value)
				if err != nil || nw.IP.To4() == nil {
					return nil, bad("expected an IPv4 CIDR like 17.0.0.0/8")
				}
				r.cidr = nw
				if r.Action == "DIRECT" {
					c.ruleDirect = append(c.ruleDirect, nw.String())
					continue
				}
			case "DST-PORT":
				lo, hi, _ := strings.Cut(r.Value, "-")
				a, err1 := strconv.Atoi(lo)
				b := a
				var err2 error
				if hi != "" {
					b, err2 = strconv.Atoi(hi)
				}
				if err1 != nil || err2 != nil || a < 1 || b > 65535 || a > b {
					return nil, bad("expected a port or range like 5060-5061")
				}
				r.lo, r.hi = uint16(a), uint16(b)
				if r.Action == "DIRECT" {
					return nil, bad("DIRECT only works with IP-CIDR rules on iPhone")
				}
			default:
				return nil, bad("rule type must be DOMAIN, DOMAIN-SUFFIX, DOMAIN-KEYWORD, IP-CIDR, DST-PORT or FINAL")
			}
			c.Rules = append(c.Rules, r)
		case "":
			return nil, bad("setting outside a [section]")
		default:
			return nil, bad("unknown section")
		}
	}
	c.ks, c.ad = ks, ad
	return c, c.Override("", "")
}

// Override switches profile and/or exit (empty = keep) and re-derives the
// profile's defaults. Explicit kill-switch / apple-direct settings still win.
func (c *Config) Override(profile, exit string) error {
	if profile != "" {
		profile = strings.ToLower(profile)
		if _, ok := profiles[profile]; !ok {
			return fmt.Errorf("unknown profile %q", profile)
		}
		c.Profile = profile
	}
	if exit != "" {
		c.Exit = exit
	}
	d := profiles[c.Profile]
	c.KillSwitch, c.AppleDirect = d.killSwitch, d.appleDirect
	if c.ks != nil {
		c.KillSwitch = *c.ks
	}
	if c.ad != nil {
		c.AppleDirect = *c.ad
	}
	c.Direct = append([]string{}, c.ruleDirect...)
	if c.AppleDirect {
		c.Direct = append(c.Direct, "17.0.0.0/8")
	}
	if _, ok := c.ChosenExit(); !ok && len(c.Exits) > 0 {
		c.Exit = c.Exits[0].Name
	}
	return nil
}

// ChosenExit returns the [Exit] named by exit (or the first).
func (c *Config) ChosenExit() (Exit, bool) {
	for _, e := range c.Exits {
		if strings.EqualFold(e.Name, c.Exit) {
			return e, true
		}
	}
	return Exit{}, false
}

func (c *Config) actionPolicy(a string) byte {
	switch a {
	case "SPEED":
		return PolAuto
	case "SIP":
		return PolCall
	case "MONEY", "STICKY":
		return PolSticky
	}
	return profiles[c.Profile].pol
}

// Policy picks the policy for a new connection (first packet, phone side).
// name looks up the domain the phone resolved for an address.
func (c *Config) Policy(pkt []byte, name func(ip [4]byte) string) byte {
	if len(pkt) < 20 || pkt[0]>>4 != 4 {
		return profiles[c.Profile].pol
	}
	var dst [4]byte
	copy(dst[:], pkt[16:20])
	ihl := int(pkt[0]&0x0f) * 4
	var dport uint16
	if (pkt[9] == 6 || pkt[9] == 17) && len(pkt) >= ihl+4 {
		dport = binary.BigEndian.Uint16(pkt[ihl+2:])
	}
	host := ""
	looked := false
	for _, r := range c.Rules {
		hit := false
		switch r.Kind {
		case "FINAL":
			hit = true
		case "IP-CIDR":
			hit = r.cidr.Contains(net.IP(dst[:]))
		case "DST-PORT":
			hit = dport >= r.lo && dport <= r.hi
		default:
			if !looked {
				host, looked = strings.ToLower(name(dst)), true
			}
			switch {
			case host == "":
			case r.Kind == "DOMAIN":
				hit = host == r.Value
			case r.Kind == "DOMAIN-SUFFIX":
				hit = host == r.Value || strings.HasSuffix(host, "."+r.Value)
			case r.Kind == "DOMAIN-KEYWORD":
				hit = strings.Contains(host, r.Value)
			}
		}
		if hit {
			return c.actionPolicy(r.Action)
		}
	}
	return profiles[c.Profile].pol
}

// ---- DNS: remember which name each address was looked up as ----

type dnsCache struct {
	mu sync.Mutex
	m  map[[4]byte]string
}

func (d *dnsCache) name(ip [4]byte) string {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.m[ip]
}

// sniff reads a DNS answer coming back to the phone (IPv4/UDP from port 53).
func (d *dnsCache) sniff(p []byte) {
	if len(p) < 28 || p[0]>>4 != 4 || p[9] != 17 {
		return
	}
	ihl := int(p[0]&0x0f) * 4
	if len(p) < ihl+8+12 || binary.BigEndian.Uint16(p[ihl:]) != 53 {
		return
	}
	m := p[ihl+8:]
	if m[2]&0x80 == 0 { // not a response
		return
	}
	qd := int(binary.BigEndian.Uint16(m[4:]))
	an := int(binary.BigEndian.Uint16(m[6:]))
	if qd != 1 || an == 0 {
		return
	}
	qname, off, ok := dnsName(m, 12)
	if !ok || off+4 > len(m) {
		return
	}
	off += 4
	var ips [][4]byte
	for i := 0; i < an; i++ {
		_, o, ok := dnsName(m, off)
		if !ok || o+10 > len(m) {
			break
		}
		typ := binary.BigEndian.Uint16(m[o:])
		rdlen := int(binary.BigEndian.Uint16(m[o+8:]))
		o += 10
		if o+rdlen > len(m) {
			break
		}
		if typ == 1 && rdlen == 4 {
			var ip [4]byte
			copy(ip[:], m[o:o+4])
			ips = append(ips, ip)
		}
		off = o + rdlen
	}
	if len(ips) == 0 {
		return
	}
	d.mu.Lock()
	if d.m == nil || len(d.m) > 8192 {
		d.m = map[[4]byte]string{}
	}
	for _, ip := range ips {
		d.m[ip] = qname
	}
	d.mu.Unlock()
}

// dnsName reads a (possibly compressed) name at off; returns it and the
// offset just past it in the original message.
func dnsName(m []byte, off int) (string, int, bool) {
	var labels []string
	end := -1
	for jumps := 0; jumps < 16; {
		if off >= len(m) {
			return "", 0, false
		}
		l := int(m[off])
		switch {
		case l == 0:
			if end < 0 {
				end = off + 1
			}
			return strings.Join(labels, "."), end, true
		case l&0xc0 == 0xc0:
			if off+1 >= len(m) {
				return "", 0, false
			}
			if end < 0 {
				end = off + 2
			}
			off = int(binary.BigEndian.Uint16(m[off:]) & 0x3fff)
			jumps++
		default:
			if off+1+l > len(m) {
				return "", 0, false
			}
			labels = append(labels, string(m[off+1:off+1+l]))
			off += 1 + l
		}
	}
	return "", 0, false
}
