//go:build !linux && !darwin

package core

import "errors"

func bindToInterface(fd int, iface string) error { return errors.New("interface binding unsupported") }
