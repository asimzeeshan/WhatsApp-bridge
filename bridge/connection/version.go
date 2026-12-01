package connection

import (
	"context"
	"os"
	"path/filepath"
	"runtime/debug"
	"strings"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/store"
)

// outdatedMarker is written when WhatsApp rejects the client as outdated.
// External tooling (auto-updater, supervisor) watches for it, and the bridge
// itself uses it to avoid a restart loop when a version refresh doesn't help.
const outdatedMarker = "client_outdated"

// outdatedRetryWindow: if the client is rejected as outdated again within this
// window of a previous rejection, stay down instead of restarting again.
const outdatedRetryWindow = 30 * time.Minute

// RefreshWAVersion fetches the current WhatsApp Web version and applies it if
// it is newer than the version compiled into whatsmeow. Best-effort: on any
// failure the compiled-in version is kept.
func (m *Manager) RefreshWAVersion(ctx context.Context) {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()

	current := store.GetWAVersion()
	latest, err := whatsmeow.GetLatestVersion(ctx, nil)
	if err != nil {
		m.logger.Warn("could not fetch latest WA web version, using built-in", "version", current.String(), "error", err)
		return
	}
	if versionLess(current, *latest) {
		store.SetWAVersion(*latest)
		m.logger.Info("updated WA web version", "from", current.String(), "to", latest.String())
		return
	}
	m.logger.Info("WA web version is current", "version", current.String())
}

func versionLess(a, b store.WAVersionContainer) bool {
	for i := range a {
		if a[i] != b[i] {
			return a[i] < b[i]
		}
	}
	return false
}

// HandleClientOutdated records the rejection and decides whether the process
// should restart (to pick up a refreshed version) or stay down. It returns
// true if the caller should exit so the service manager restarts the bridge.
func (m *Manager) HandleClientOutdated() bool {
	marker := filepath.Join(m.dataDir, outdatedMarker)
	recent := false
	if info, err := os.Stat(marker); err == nil && time.Since(info.ModTime()) < outdatedRetryWindow {
		recent = true
	}
	_ = os.WriteFile(marker, []byte(time.Now().Format(time.RFC3339)+"\n"), 0644)

	if recent {
		m.HandlePermanentDisconnect("client_outdated", false)
		m.logger.Error("client still outdated after restart; staying down until the library is updated")
		return false
	}
	m.State.Set(PermanentlyDisconnected)
	m.logger.Error("client outdated; restarting to refresh WA web version")
	return true
}

// ClearOutdatedMarker removes the marker after a successful connection.
func (m *Manager) ClearOutdatedMarker() {
	_ = os.Remove(filepath.Join(m.dataDir, outdatedMarker))
}

// OutdatedSince reports whether WhatsApp has rejected this client as outdated
// (marker present) and when.
func OutdatedSince(dataDir string) (string, bool) {
	data, err := os.ReadFile(filepath.Join(dataDir, outdatedMarker))
	if err != nil {
		return "", false
	}
	return strings.TrimSpace(string(data)), true
}

// WAVersion returns the WhatsApp Web version the client presents.
func WAVersion() string {
	return store.GetWAVersion().String()
}

// LibraryVersion returns the whatsmeow module version compiled into the binary.
func LibraryVersion() string {
	info, ok := debug.ReadBuildInfo()
	if !ok {
		return "unknown"
	}
	for _, dep := range info.Deps {
		if dep.Path == "go.mau.fi/whatsmeow" {
			if dep.Replace != nil {
				return dep.Replace.Version
			}
			return dep.Version
		}
	}
	return "unknown"
}
