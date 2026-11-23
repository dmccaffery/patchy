// Copyright 2026 Bitwise Media Group Ltd.
// SPDX-License-Identifier: MIT

package manifesttest

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	utilyaml "k8s.io/apimachinery/pkg/util/yaml"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/envtest"
)

// namespaces the manifests target. In a cluster the kagent, Substrate and
// patchy installs create them; here they are created empty so a namespaced
// dry-run create can be admitted.
var namespaces = []string{"kagent", "ate-system", "patchy", "patchy-gateway"}

func TestOverlaysValidateAgainstCRDs(t *testing.T) {
	crds, rendered := os.Getenv("PATCHY_POC_CRDS"), os.Getenv("PATCHY_POC_RENDERED")
	if os.Getenv("KUBEBUILDER_ASSETS") == "" || crds == "" || rendered == "" {
		t.Skip("run via hack/kagent-poc/scripts/validate.sh (needs KUBEBUILDER_ASSETS, PATCHY_POC_CRDS, PATCHY_POC_RENDERED)")
	}
	env := &envtest.Environment{
		CRDDirectoryPaths:     []string{crds},
		ErrorIfCRDPathMissing: true,
	}
	cfg, err := env.Start()
	if err != nil {
		t.Fatalf("start envtest: %v", err)
	}
	t.Cleanup(func() {
		if err := env.Stop(); err != nil {
			t.Errorf("stop envtest: %v", err)
		}
	})
	c, err := client.New(cfg, client.Options{})
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	for _, ns := range namespaces {
		obj := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: ns}}
		if err := c.Create(ctx, obj); err != nil {
			t.Fatalf("create namespace %s: %v", ns, err)
		}
	}

	// The harness must reject what a cluster rejects; otherwise a pass
	// below would mean nothing. Each case violates one CEL rule the PoC
	// design depends on.
	for _, tt := range []struct {
		name, manifest, wantErr string
	}{
		{
			name:    "kagent refuses actorJwt on the Bedrock provider",
			wantErr: "does not support actorJwt",
			manifest: `{"apiVersion":"api.kagent.dev/v1alpha3","kind":"ModelConfig",
				"metadata":{"name":"neg","namespace":"kagent"},
				"spec":{"provider":"Bedrock","model":"m","bedrock":{"region":"us-east-1"},
				        "actorJwt":{"audiences":["patchy-llm"]}}}`,
		},
		{
			name:    "kagent refuses an EgressPolicy credential on a wildcard origin",
			wantErr: "exact HTTP(S) origin",
			manifest: `{"apiVersion":"api.kagent.dev/v1alpha3","kind":"EgressPolicy",
				"metadata":{"name":"neg","namespace":"kagent"},
				"spec":{"destinations":[{"origin":"https://*.example.com",
				        "authentication":{"header":"Authorization","actorJwt":{"audiences":["a"]}}}]}}`,
		},
		{
			name:    "agentgateway refuses a frontend policy on a route",
			wantErr: "can only target a Gateway",
			manifest: `{"apiVersion":"agentgateway.dev/v1alpha1","kind":"AgentgatewayPolicy",
				"metadata":{"name":"neg","namespace":"patchy-gateway"},
				"spec":{"targetRefs":[{"group":"gateway.networking.k8s.io","kind":"HTTPRoute","name":"x"}],
				        "frontend":{"accessLog":{"filter":"true"}}}}`,
		},
	} {
		obj := &unstructured.Unstructured{}
		if err := obj.UnmarshalJSON([]byte(tt.manifest)); err != nil {
			t.Fatalf("%s: %v", tt.name, err)
		}
		err := c.Create(ctx, obj, client.DryRunAll)
		if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
			t.Errorf("%s: got %v, want an error containing %q", tt.name, err, tt.wantErr)
		}
	}

	files, err := filepath.Glob(filepath.Join(rendered, "*.yaml"))
	if err != nil || len(files) == 0 {
		t.Fatalf("no rendered overlays in %s (%v)", rendered, err)
	}
	for _, file := range files {
		t.Run(strings.TrimSuffix(filepath.Base(file), ".yaml"), func(t *testing.T) {
			objs := decode(t, file)
			for _, obj := range objs {
				name := obj.GetKind() + " " + obj.GetNamespace() + "/" + obj.GetName()
				if obj.GetKind() == "Namespace" {
					continue // created above; would conflict
				}
				if err := c.Create(ctx, obj, client.DryRunAll); err != nil {
					t.Errorf("%s: %v", name, err)
				}
			}
			t.Logf("%d objects admitted", len(objs))
		})
	}
}

func decode(t *testing.T, file string) []*unstructured.Unstructured {
	t.Helper()
	raw, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	dec := utilyaml.NewYAMLOrJSONDecoder(bytes.NewReader(raw), 4096)
	var objs []*unstructured.Unstructured
	for {
		obj := &unstructured.Unstructured{}
		if err := dec.Decode(&obj.Object); err != nil {
			if errors.Is(err, io.EOF) {
				return objs
			}
			t.Fatalf("decode %s: %v", file, err)
		}
		if len(obj.Object) > 0 {
			objs = append(objs, obj)
		}
	}
}
