//go:build !android

package platform

// ShouldBlockConnection is an Android file-descriptor pressure guard.
// Other platforms rely on their native process descriptor limits.
func ShouldBlockConnection() bool { return false }
