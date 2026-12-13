//go:build !windows

package main

import (
	"fmt"
	"os"
)

func runApp(cliHost string) {
	fmt.Fprintln(os.Stderr, "Bu ilova Windows (hp-monitor.exe) uchun mo'ljallangan.")
	fmt.Fprintln(os.Stderr, "Build qilish: GOOS=windows GOARCH=amd64 go build -ldflags \"-H=windowsgui\" -o ../dist/hp-monitor.exe .")
	os.Exit(1)
}
