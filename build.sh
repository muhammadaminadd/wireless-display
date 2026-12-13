#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$ROOT_DIR/dist"

echo "[1/3] MacBook NV12 VideoToolbox capture (dist/mac-capture) yig'ilmoqda..."
swiftc -O \
  -import-objc-header "$ROOT_DIR/mac-sender/VirtualDisplayBridge.h" \
  "$ROOT_DIR/mac-sender/capture.swift" \
  -o "$ROOT_DIR/dist/mac-capture" \
  -framework Foundation \
  -framework CoreGraphics \
  -framework CoreMedia \
  -framework CoreVideo \
  -framework VideoToolbox \
  -framework ScreenCaptureKit

echo "[2/3] MacBook HTTPS/WSS 60FPS hub (dist/mac-sender) yig'ilmoqda..."
(
  cd "$ROOT_DIR/mac-sender/hub"
  go build -trimpath -ldflags "-s -w" -o "$ROOT_DIR/dist/mac-sender" .
)

echo "[3/3] Windows standalone monitor (dist/hp-monitor.exe) yig'ilmoqda..."
(
  cd "$ROOT_DIR/win-monitor"
  CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build \
    -trimpath \
    -ldflags "-s -w -H=windowsgui" \
    -o "$ROOT_DIR/dist/hp-monitor.exe" .
)

echo "Tayyor:"
ls -lh "$ROOT_DIR/dist/mac-capture" "$ROOT_DIR/dist/mac-sender" "$ROOT_DIR/dist/hp-monitor.exe"
