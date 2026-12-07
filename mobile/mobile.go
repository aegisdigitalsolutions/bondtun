// Package mobile is the gomobile API used by the Android app (Bondtun Share):
// it lends this phone's lines (cellular, Wi-Fi uplink) to other devices
// running Bondtun on the same local network. Java sees Mobile.startLender,
// Lender, LenderHost.
package mobile

import "bondtun/core"

// LenderHost is implemented in Java: pin a socket to an uplink with
// Network.bindSocket (0 = cellular, 1 = Wi-Fi uplink, e.g. the AT&T box) and
// report which uplinks are connected (bit 0 cellular, bit 1 Wi-Fi).
type LenderHost interface {
	Bind(fd int, uplink int) bool
	Uplinks() int
}

type Lender struct{ l *core.Lender }

// StartLender listens on listen (e.g. "0.0.0.0:4600"). teamKey must match the
// team key in Bondtun on the other devices.
func StartLender(listen, teamKey, name string, host LenderHost) (*Lender, error) {
	l, err := core.StartLender(listen, teamKey, name, host)
	if err != nil {
		return nil, err
	}
	return &Lender{l}, nil
}

func (l *Lender) Stats() string { return l.l.Stats() }

func (l *Lender) Close() { l.l.Close() }

// StatsJson is the same as Stats, as JSON: addr, name, uplinks (bit 0
// cellular, bit 1 Wi-Fi), devices, flows, cellUp, cellDown, wifiUp, wifiDown
// (bytes) and refused (hellos with the wrong team key).
func (l *Lender) StatsJson() string { return l.l.StatsJson() }

// UplinkChanged tells the lender that the network behind uplink (0 cellular,
// 1 Wi-Fi uplink) changed: Android handed the phone a new connection, or
// none is left. Lines on it move to the new one, or their devices are told
// they are down. Returns how many lines moved.
func (l *Lender) UplinkChanged(uplink int) int { return l.l.UplinkChanged(uplink) }
