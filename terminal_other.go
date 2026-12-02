//go:build !darwin && !linux

package main

func isTerminal(fd int) bool {
	return false
}

func terminalWidth(fd int) int {
	return 80
}
