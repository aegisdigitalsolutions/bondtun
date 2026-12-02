package core

import (
	"net"
	"syscall"
)

// IP_BOUND_IF / IPV6_BOUND_IF pin a socket to one interface (en0 = Wi-Fi, pdp_ip0 = cellular).
func bindToInterface(fd int, iface string) error {
	ifi, err := net.InterfaceByName(iface)
	if err != nil {
		return err
	}
	if err := syscall.SetsockoptInt(fd, syscall.IPPROTO_IP, syscall.IP_BOUND_IF, ifi.Index); err != nil {
		return err
	}
	_ = syscall.SetsockoptInt(fd, syscall.IPPROTO_IPV6, 125 /* IPV6_BOUND_IF */, ifi.Index)
	return nil
}
