package main

import (
	"archive/zip"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"
)

func exportDiagnostics(moduleDir, stateDir, outputDir string) (string, error) {
	if stateDir == "" || outputDir == "" {
		return "", fmt.Errorf("missing diagnostics state or output directory")
	}
	if err := os.MkdirAll(outputDir, 0755); err != nil {
		return "", err
	}
	prefix := "KsuGithubHosts-diagnostics-" + time.Now().Format("20060102-150405") + "-"
	file, err := os.CreateTemp(outputDir, "."+prefix+"*.partial")
	if err != nil {
		return "", err
	}
	defer os.Remove(file.Name())
	defer file.Close()
	archive := zip.NewWriter(file)
	for _, name := range []string{"update.log", "relay.log", "optimize.log", "webui.log"} {
		for _, suffix := range []string{"", ".old"} {
			logName := name + suffix
			if err := addDiagnosticFile(archive, filepath.Join(moduleDir, "logs", logName), "logs/"+logName, true); err != nil {
				return "", err
			}
		}
	}
	for _, name := range []string{"health.json", "selection.txt", "connectivity.json"} {
		if err := addDiagnosticFile(archive, filepath.Join(stateDir, name), name, false); err != nil {
			return "", err
		}
	}
	if err := archive.Close(); err != nil {
		return "", err
	}
	if err := file.Close(); err != nil {
		return "", err
	}
	name := strings.TrimSuffix(strings.TrimPrefix(filepath.Base(file.Name()), "."), ".partial") + ".zip"
	path := filepath.Join(outputDir, name)
	if err := os.Rename(file.Name(), path); err != nil {
		return "", err
	}
	return path, nil
}

func addDiagnosticFile(archive *zip.Writer, path, name string, optional bool) error {
	info, err := os.Lstat(path)
	if optional && os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() {
		return fmt.Errorf("invalid diagnostic file: %s", name)
	}
	file, err := os.Open(path)
	if optional && os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return err
	}
	defer file.Close()
	entry, err := archive.Create(name)
	if err != nil {
		return err
	}
	_, err = io.Copy(entry, file)
	return err
}
