// Copyright 2026 Bitwise Media Group Ltd.
// SPDX-License-Identifier: MIT

package skilltest

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

var fetchScript = func() string {
	p, err := filepath.Abs(filepath.Join("..", "skills", "patchy-workspace", "scripts", "fetch.sh"))
	if err != nil {
		panic(err)
	}
	return p
}()

// forgeTarball builds a tarball shaped like a forge archive: one top-level
// directory that fetch.sh strips.
func forgeTarball(t *testing.T, files map[string]string) []byte {
	t.Helper()
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	for name, body := range files {
		hdr := &tar.Header{Name: "owner-repo-0123456/" + name, Mode: 0o644, Size: int64(len(body)), Typeflag: tar.TypeReg}
		if err := tw.WriteHeader(hdr); err != nil {
			t.Fatal(err)
		}
		if _, err := tw.Write([]byte(body)); err != nil {
			t.Fatal(err)
		}
	}
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := gz.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func TestFetch(t *testing.T) {
	requireTools(t)
	for _, tool := range []string{"wget", "sha256sum", "tar"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skipf("%s not on PATH", tool)
		}
	}
	tarball := forgeTarball(t, map[string]string{"main.go": "package main\n", "dir/a.txt": "a\n"})
	sum := sha256.Sum256(tarball)
	digest := hex.EncodeToString(sum[:])
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write(tarball)
	}))
	t.Cleanup(srv.Close)

	fetch := func(t *testing.T, workspace, digest string) (string, error) {
		t.Helper()
		cmd := exec.Command("sh", fetchScript, srv.URL+"/artifacts/x.tar.gz", digest, baseSHA)
		cmd.Env = testEnv(t, workspace)
		out, err := cmd.CombinedOutput()
		return string(out), err
	}

	t.Run("verified fetch makes the synthetic base", func(t *testing.T) {
		ws := t.TempDir()
		if out, err := fetch(t, ws, digest); err != nil {
			t.Fatalf("fetch.sh: %v\n%s", err, out)
		}
		repo := filepath.Join(ws, "repo")
		if got, _ := os.ReadFile(filepath.Join(repo, "dir", "a.txt")); string(got) != "a\n" {
			t.Errorf("dir/a.txt = %q", got)
		}
		msg := run(t, repo, testEnv(t, ws), "git", "log", "-1", "--format=%s")
		if strings.TrimSpace(msg) != "base "+baseSHA {
			t.Errorf("base commit message = %q", msg)
		}
		if status := run(t, repo, testEnv(t, ws), "git", "status", "--porcelain"); status != "" {
			t.Errorf("working tree not clean after fetch:\n%s", status)
		}
		// A second fetch in the same session leaves the checkout alone, so a
		// resumed turn keeps its commits.
		out, err := fetch(t, ws, digest)
		if err != nil || !strings.Contains(out, "already exists") {
			t.Errorf("second fetch: %v %q", err, out)
		}
	})

	t.Run("digest mismatch is refused and leaves nothing", func(t *testing.T) {
		ws := t.TempDir()
		out, err := fetch(t, ws, strings.Repeat("0", 64))
		if err == nil || !strings.Contains(out, "sha256 mismatch") {
			t.Fatalf("got %v %q, want a mismatch refusal", err, out)
		}
		if _, err := os.Stat(filepath.Join(ws, "repo")); !os.IsNotExist(err) {
			t.Errorf("repo exists after a refused fetch")
		}
	})

	t.Run("malformed digest is refused", func(t *testing.T) {
		out, err := fetch(t, t.TempDir(), "SHA256:abc")
		if err == nil || !strings.Contains(out, "64 lowercase hex") {
			t.Errorf("got %v %q", err, out)
		}
	})
}
