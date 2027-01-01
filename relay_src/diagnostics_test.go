package main

import (
	"archive/zip"
	"os"
	"path/filepath"
	"testing"
)

func TestExportDiagnostics(t *testing.T) {
	moduleDir := t.TempDir()
	stateDir := t.TempDir()
	outputDir := t.TempDir()
	logDir := filepath.Join(moduleDir, "logs")
	if err := os.Mkdir(logDir, 0700); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"health.json", "selection.txt", "connectivity.json"} {
		if err := os.WriteFile(filepath.Join(stateDir, name), []byte("test"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	for _, name := range []string{"update.log", "relay.log.old", "unrelated.txt"} {
		if err := os.WriteFile(filepath.Join(logDir, name), []byte(name), 0600); err != nil {
			t.Fatal(err)
		}
	}
	path, err := exportDiagnostics(moduleDir, stateDir, outputDir)
	if err != nil {
		t.Fatal(err)
	}
	archive, err := zip.OpenReader(path)
	if err != nil {
		t.Fatal(err)
	}
	defer archive.Close()
	expected := map[string]bool{"logs/update.log": true, "logs/relay.log.old": true, "health.json": true, "selection.txt": true, "connectivity.json": true}
	for _, entry := range archive.File {
		if !expected[entry.Name] {
			t.Fatalf("unexpected archive entry: %s", entry.Name)
		}
		delete(expected, entry.Name)
	}
	if len(expected) != 0 {
		t.Fatalf("missing entries: %v", expected)
	}
	second, err := exportDiagnostics(moduleDir, stateDir, outputDir)
	if err != nil || second == path {
		t.Fatalf("second export should produce a unique file: %q, %v", second, err)
	}
	if _, err := exportDiagnostics(moduleDir, stateDir, path); err == nil {
		t.Fatal("expected failure for a file used as output directory")
	}
}
