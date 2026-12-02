package mobile

import (
	"net"
	"syscall"
)

func defaultGateway(iface string) string {
	ifi, err := net.InterfaceByName(iface)
	if err != nil {
		return ""
	}
	rib, err := syscall.RouteRIB(syscall.NET_RT_DUMP, 0)
	if err != nil {
		return ""
	}
	msgs, err := syscall.ParseRoutingMessage(rib)
	if err != nil {
		return ""
	}
	for _, m := range msgs {
		rm, ok := m.(*syscall.RouteMessage)
		if !ok || int(rm.Header.Index) != ifi.Index || rm.Header.Flags&syscall.RTF_GATEWAY == 0 {
			continue
		}
		sas, err := syscall.ParseRoutingSockaddr(rm)
		if err != nil || len(sas) < 2 {
			continue
		}
		gw, ok := sas[1].(*syscall.SockaddrInet4)
		if !ok {
			continue
		}
		if dst, ok := sas[0].(*syscall.SockaddrInet4); ok && dst.Addr != [4]byte{} {
			continue // not a default route
		}
		return net.IP(gw.Addr[:]).String()
	}
	return ""
}
