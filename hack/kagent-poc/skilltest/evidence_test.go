// Copyright 2026 Bitwise Media Group Ltd.
// SPDX-License-Identifier: MIT

package skilltest

import (
	"bytes"
	"encoding/json"
	"os"
	"testing"

	"github.com/bitwise-media-group/patchy/internal/envelope"
	"github.com/bitwise-media-group/patchy/internal/report"
)

// TestPoCEvidence checks what a real PoC session produced with the parsers
// the controllers use today, so "the report comes back as the final artifact
// text" is tested against internal/report, not eyeballed. Each input is
// optional; with none set the test skips. scripts/run-session.sh prints the
// command line.
//
//	PATCHY_POC_INVESTIGATION  investigate-report.md
//	PATCHY_POC_REMEDIATION    remediate-report.md
//	PATCHY_POC_CHANGESET      changeset.json fetched back from source-controller
func TestPoCEvidence(t *testing.T) {
	inv := os.Getenv("PATCHY_POC_INVESTIGATION")
	rem := os.Getenv("PATCHY_POC_REMEDIATION")
	cs := os.Getenv("PATCHY_POC_CHANGESET")
	if inv == "" && rem == "" && cs == "" {
		t.Skip("set PATCHY_POC_INVESTIGATION, PATCHY_POC_REMEDIATION and/or PATCHY_POC_CHANGESET")
	}
	read := func(t *testing.T, path string) []byte {
		t.Helper()
		raw, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		return raw
	}
	if inv != "" {
		t.Run("investigation report", func(t *testing.T) {
			r, err := report.ParseInvestigation(read(t, inv))
			if err != nil {
				t.Fatalf("ParseInvestigation: %v", err)
			}
			if r.Confidence != nil {
				t.Logf("recommendation=%s confidence=%v", r.Recommendation, *r.Confidence)
			}
		})
	}
	if rem != "" {
		t.Run("remediation report", func(t *testing.T) {
			r, err := report.ParseRemediation(read(t, rem))
			if err != nil {
				t.Fatalf("ParseRemediation: %v", err)
			}
			t.Logf("success=%v confidence=%v", *r.Success, *r.Confidence)
		})
	}
	if cs != "" {
		t.Run("changeset", func(t *testing.T) {
			var c envelope.Changeset
			dec := json.NewDecoder(bytes.NewReader(read(t, cs)))
			dec.DisallowUnknownFields()
			if err := dec.Decode(&c); err != nil {
				t.Fatalf("decode envelope.Changeset: %v", err)
			}
			if len(c.Upserts)+len(c.Deletes) == 0 {
				t.Fatal("changeset is empty")
			}
			t.Logf("base=%s upserts=%d deletes=%d patch=%dB", c.BaseSHA, len(c.Upserts), len(c.Deletes), len(c.Patch))
		})
	}
}
