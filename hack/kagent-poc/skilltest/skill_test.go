// Copyright 2026 Bitwise Media Group Ltd.
// SPDX-License-Identifier: MIT

package skilltest

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/bitwise-media-group/patchy/internal/artifact"
	"github.com/bitwise-media-group/patchy/internal/envelope"
)

const (
	baseSHA     = "0123456789abcdef0123456789abcdef01234567"
	uploadToken = "internal-upload-token"
)

// script is the absolute path of changeset.sh; commands run in the fixture
// repo, so a package-relative path would not resolve.
var script = func() string {
	p, err := filepath.Abs(filepath.Join("..", "skills", "patchy-workspace", "scripts", "changeset.sh"))
	if err != nil {
		panic(err)
	}
	return p
}()

// testEnv is a hermetic environment for git and the script: no user or
// system git config (which may require commit signing), no proxy settings
// unless a test adds them.
func testEnv(t *testing.T, workspace string) []string {
	t.Helper()
	return []string{
		"PATH=" + os.Getenv("PATH"),
		"HOME=" + t.TempDir(),
		"TMPDIR=" + t.TempDir(),
		"GIT_CONFIG_GLOBAL=" + os.DevNull,
		"GIT_CONFIG_NOSYSTEM=1",
		"GIT_AUTHOR_NAME=patchy", "GIT_AUTHOR_EMAIL=patchy@invalid",
		"GIT_COMMITTER_NAME=patchy", "GIT_COMMITTER_EMAIL=patchy@invalid",
		"PATCHY_WORKSPACE=" + workspace,
	}
}

func run(t *testing.T, dir string, env []string, name string, args ...string) string {
	t.Helper()
	cmd := exec.Command(name, args...)
	cmd.Dir, cmd.Env = dir, env
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("%s %s: %v\n%s", name, strings.Join(args, " "), err, out)
	}
	return string(out)
}

func requireTools(t *testing.T) {
	t.Helper()
	for _, tool := range []string{"bash", "git", "awk", "base64"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skipf("%s not on PATH", tool)
		}
	}
}

// fixture is a workspace whose repo has a synthetic base commit and a "fix"
// branch exercising every diff shape changeset.sh handles.
type fixture struct {
	workspace, repo string
	env             []string
	// want maps upserted path -> mode and raw content.
	want    map[string]envelope.FileChange
	deletes []string
	message string
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	requireTools(t)
	f := &fixture{workspace: t.TempDir()}
	f.repo = filepath.Join(f.workspace, "repo")
	f.env = testEnv(t, f.workspace)
	write := func(name, content string, mode os.FileMode) {
		t.Helper()
		p := filepath.Join(f.repo, name)
		if err := os.MkdirAll(filepath.Dir(p), 0o750); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(content), mode); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.MkdirAll(f.repo, 0o750); err != nil {
		t.Fatal(err)
	}
	git := func(args ...string) { t.Helper(); run(t, f.repo, f.env, "git", args...) }
	git("init", "-q")
	write("a.txt", "hello\n", 0o644)
	write("gone.txt", "bye\n", 0o644)
	write("old name.txt", "renamed\n", 0o644)
	git("add", "-A")
	git("commit", "-qm", "base "+baseSHA)
	git("checkout", "-qb", "fix")

	write("a.txt", "hello \"world\" \\ tab\there\n", 0o644)
	git("rm", "-q", "gone.txt")
	git("mv", "old name.txt", "new \"name\".txt")
	write("bin.dat", "\x00\x01binary\xff", 0o644)
	write("run.sh", "#!/bin/sh\n", 0o755)
	write("dir/ü/crlf.txt", "line\r\n", 0o644)
	if err := os.Symlink("a.txt", filepath.Join(f.repo, "link")); err != nil {
		t.Fatal(err)
	}
	f.message = "fix: \"quoted\" subject\n\nbody\twith tab\x01and a control byte\n"
	git("add", "-A")
	git("commit", "-qm", f.message)

	f.want = map[string]envelope.FileChange{
		"a.txt":            {Mode: "100644", ContentB64: "hello \"world\" \\ tab\there\n"},
		"new \"name\".txt": {Mode: "100644", ContentB64: "renamed\n"},
		"bin.dat":          {Mode: "100644", ContentB64: "\x00\x01binary\xff"},
		"run.sh":           {Mode: "100755", ContentB64: "#!/bin/sh\n"},
		"dir/ü/crlf.txt":   {Mode: "100644", ContentB64: "line\r\n"},
		"link":             {Mode: "120000", ContentB64: "a.txt"},
	}
	f.deletes = []string{"gone.txt", "old name.txt"}
	return f
}

// check decodes a stored changeset and compares it to the fixture.
func (f *fixture) check(t *testing.T, raw []byte) {
	t.Helper()
	var cs envelope.Changeset
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&cs); err != nil {
		t.Fatalf("decode changeset: %v\n%s", err, raw)
	}
	if cs.BaseSHA != baseSHA {
		t.Errorf("base_sha = %q, want %q", cs.BaseSHA, baseSHA)
	}
	// git log --format=%B appends a blank line after each message.
	if want := f.message + "\n"; cs.CommitMessage != want {
		t.Errorf("commit_message = %q, want %q", cs.CommitMessage, want)
	}
	if strings.Join(cs.Deletes, "|") != strings.Join(f.deletes, "|") {
		t.Errorf("deletes = %q, want %q", cs.Deletes, f.deletes)
	}
	if len(cs.Upserts) != len(f.want) {
		t.Errorf("got %d upserts, want %d", len(cs.Upserts), len(f.want))
	}
	for _, up := range cs.Upserts {
		want, ok := f.want[up.Path]
		if !ok {
			t.Errorf("unexpected upsert %q", up.Path)
			continue
		}
		got, err := base64.StdEncoding.DecodeString(up.ContentB64)
		if err != nil {
			t.Errorf("%s: content_b64: %v", up.Path, err)
			continue
		}
		if up.Mode != want.Mode || string(got) != want.ContentB64 {
			t.Errorf("%s = (%s, %q), want (%s, %q)", up.Path, up.Mode, got, want.Mode, want.ContentB64)
		}
	}
	patch := run(t, f.repo, f.env, "git", "format-patch", "--binary", "--stdout", "--no-renames", "HEAD~1..fix")
	if cs.Patch != patch {
		t.Errorf("patch differs from git format-patch:\n got %q\nwant %q", cs.Patch, patch)
	}
}

// intake serves patchy's real blob handler under the /intake prefix the
// gateway route exposes, rewriting it as agentgateway's URLRewrite does and
// adding the internal upload token as the gateway's backend auth does. It
// asserts the actor-side placeholder never reaches source-controller.
func intake(t *testing.T) (*httptest.Server, *artifact.Store, string) {
	t.Helper()
	dir := t.TempDir()
	store, err := artifact.NewStore(dir, "http://unused")
	if err != nil {
		t.Fatal(err)
	}
	blobs := store.InternalHandler(uploadToken, 64<<20)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if got := r.Header.Get("Authorization"); got != "placeholder" {
			t.Errorf("actor sent Authorization %q, want the placeholder kagent replaces", got)
		}
		digest, ok := strings.CutPrefix(r.URL.Path, "/intake/")
		if !ok {
			http.NotFound(w, r)
			return
		}
		r.URL.Path = "/internal/blobs/" + digest
		r.Header.Set("Authorization", "Bearer "+uploadToken)
		blobs.ServeHTTP(w, r)
	}))
	t.Cleanup(srv.Close)
	return srv, store, dir
}

func TestChangesetUploadsToBlobStore(t *testing.T) {
	tests := []struct {
		name  string
		proxy bool
	}{
		{name: "direct"},
		// kagent's egress gateway may be reached as an HTTP proxy; the
		// script then sends an absolute-form request to it.
		{name: "through http_proxy", proxy: true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			f := newFixture(t)
			srv, store, dir := intake(t)
			env := f.env
			if tt.proxy {
				var proxied bool
				proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					if !r.URL.IsAbs() {
						t.Errorf("proxy got origin-form %q, want absolute-form", r.RequestURI)
					}
					proxied = true
					(&httputil.ReverseProxy{Rewrite: func(pr *httputil.ProxyRequest) {
						pr.SetURL(pr.In.URL)
						pr.Out.URL.Path = pr.In.URL.Path
					}}).ServeHTTP(w, r)
				}))
				t.Cleanup(proxy.Close)
				t.Cleanup(func() {
					if !proxied {
						t.Error("upload bypassed http_proxy")
					}
				})
				env = append(env, "http_proxy="+proxy.URL, "no_proxy=")
			}

			out := run(t, f.repo, env, "bash", script, "fix", baseSHA, srv.URL+"/intake")
			digest, ok := parseDigest(out)
			if !ok {
				t.Fatalf("no digest in output: %q", out)
			}
			if _, ok := store.StatBlob(digest); !ok {
				t.Fatalf("blob %s not in the store", digest)
			}
			// The store names every blob <digest>.tar.gz: it was built for
			// evaluation workspace bundles. A JSON changeset is stored
			// byte-for-byte all the same (Phase 2 finding: give it a kind).
			raw, err := os.ReadFile(filepath.Join(dir, digest+".tar.gz"))
			if err != nil {
				t.Fatalf("read stored blob: %v", err)
			}
			if sum := sha256.Sum256(raw); hex.EncodeToString(sum[:]) != digest {
				t.Fatalf("stored blob does not hash to its name")
			}
			f.check(t, raw)

			// A second upload of the same content is idempotent (200).
			if out := run(t, f.repo, env, "bash", script, "fix", baseSHA, srv.URL+"/intake"); !strings.Contains(out, digest) {
				t.Errorf("re-upload: %q", out)
			}
		})
	}
}

func TestChangesetRefusals(t *testing.T) {
	tests := []struct {
		name     string
		branch   string
		extraEnv []string
		wantCode int
		wantErr  string
	}{
		{name: "over the cap", branch: "fix", extraEnv: []string{"PATCHY_CHANGESET_MAX_BYTES=10"},
			wantCode: 3, wantErr: "changeset too large"},
		{name: "empty branch", branch: "empty", wantCode: 1, wantErr: "is empty"},
		{name: "missing branch", branch: "nope", wantCode: 1, wantErr: "no branch nope"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			f := newFixture(t)
			run(t, f.repo, f.env, "git", "branch", "empty", "HEAD~1")
			cmd := exec.Command("bash", script, tt.branch, baseSHA, "http://127.0.0.1:1/intake")
			cmd.Dir, cmd.Env = f.repo, append(f.env, tt.extraEnv...)
			out, err := cmd.CombinedOutput()
			code := cmd.ProcessState.ExitCode()
			if err == nil || code != tt.wantCode || !strings.Contains(string(out), tt.wantErr) {
				t.Errorf("exit %d (%v), output %q; want exit %d containing %q", code, err, out, tt.wantCode, tt.wantErr)
			}
		})
	}
}

func parseDigest(out string) (string, bool) {
	for _, field := range strings.Fields(out) {
		if d, ok := strings.CutPrefix(field, "sha256="); ok && len(d) == 64 {
			return d, true
		}
	}
	return "", false
}
