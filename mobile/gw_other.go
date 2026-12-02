//go:build !darwin

package mobile

func defaultGateway(iface string) string { return "" }
