package main

import (
	"os"
	"path/filepath"
	"strings"
)

func configFilePath() string {
	exe, err := os.Executable()
	if err != nil {
		return "hp-monitor.conf"
	}
	return filepath.Join(filepath.Dir(exe), "hp-monitor.conf")
}

func LoadLastHost() string {
	data, err := os.ReadFile(configFilePath())
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(data))
}

func SaveLastHost(addr string) {
	addr = strings.TrimSpace(addr)
	if addr == "" {
		return
	}
	_ = os.WriteFile(configFilePath(), []byte(addr+"\n"), 0644)
}
