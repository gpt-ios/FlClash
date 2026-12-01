//go:build !linux

package platform

import "net"

// QuerySocketUidFromProcFs is unavailable outside Linux procfs.
func QuerySocketUidFromProcFs(source, target net.Addr) int { return -1 }
