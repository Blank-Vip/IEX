//go:build !darwin

package main

// Non-Apple hosts only exercise the networking core in tests.
func updateDefaultInterface(name string) {}
