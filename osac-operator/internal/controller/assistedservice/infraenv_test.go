// Copyright (c) 2026 Red Hat Inc.
// SPDX-License-Identifier: Apache-2.0

package assistedservice

import (
	"testing"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
)

func TestInfraEnvHelpers(t *testing.T) {
	t.Parallel()

	infraEnv := NewInfraEnvObject()
	if got, want := infraEnv.GroupVersionKind(), InfraEnvGroupVersionKind(); got != want {
		t.Errorf("InfraEnvGroupVersionKind() = %v, want %v", got, want)
	}
	if got, want := InfraEnvName("cluster-a"), "cluster-a-infraenv"; got != want {
		t.Errorf("InfraEnvName() = %q, want %q", got, want)
	}

	url := "https://assisted.example.test:6443/ignition"
	if err := unstructured.SetNestedField(infraEnv.Object, url,
		"status", "bootArtifacts", "discoveryIgnitionURL"); err != nil {
		t.Fatalf("set discovery ignition URL: %v", err)
	}
	got, found, err := DiscoveryIgnitionURL(infraEnv)
	if err != nil {
		t.Fatalf("DiscoveryIgnitionURL() error = %v", err)
	}
	if !found {
		t.Fatal("DiscoveryIgnitionURL() did not find the URL")
	}
	if got != url {
		t.Errorf("DiscoveryIgnitionURL() = %q, want %q", got, url)
	}

	got, found, err = DiscoveryIgnitionURL(NewInfraEnvObject())
	if err != nil {
		t.Fatalf("DiscoveryIgnitionURL() error = %v", err)
	}
	if found || got != "" {
		t.Errorf("DiscoveryIgnitionURL() = (%q, %t), want (empty, false)", got, found)
	}

	_, _, err = DiscoveryIgnitionURL(nil)
	if err == nil {
		t.Fatal("DiscoveryIgnitionURL(nil) error = nil, want an error")
	}
}

func TestDiscoveryIgnitionURLFromEventsFallback(t *testing.T) {
	t.Parallel()

	infraEnv := NewInfraEnvObject()
	eventsURL := "https://assisted.example.test:6443/api/assisted-install/v2/events" +
		"?api_key=signed-token&infra_env_id=11111111-2222-3333-4444-555555555555&host_id=host"
	if err := unstructured.SetNestedField(infraEnv.Object, eventsURL,
		"status", "debugInfo", "eventsURL"); err != nil {
		t.Fatalf("set InfraEnv events URL: %v", err)
	}
	want := "https://assisted.example.test:6443/api/assisted-install/v2/infra-envs/" +
		"11111111-2222-3333-4444-555555555555/downloads/files" +
		"?api_key=signed-token&file_name=discovery.ign"
	got, found, err := DiscoveryIgnitionURL(infraEnv)
	if err != nil {
		t.Fatalf("DiscoveryIgnitionURL() error = %v", err)
	}
	if !found {
		t.Fatal("DiscoveryIgnitionURL() did not derive the fallback URL")
	}
	if got != want {
		t.Errorf("DiscoveryIgnitionURL() = %q, want %q", got, want)
	}

	if err := unstructured.SetNestedField(infraEnv.Object, "https://boot.example.test/ignition",
		"status", "bootArtifacts", "discoveryIgnitionURL"); err != nil {
		t.Fatalf("set discovery ignition URL: %v", err)
	}
	got, found, err = DiscoveryIgnitionURL(infraEnv)
	if err != nil {
		t.Fatalf("DiscoveryIgnitionURL() error = %v", err)
	}
	if !found || got != "https://boot.example.test/ignition" {
		t.Errorf("DiscoveryIgnitionURL() = (%q, %t), want boot artifact URL", got, found)
	}
}

func TestDiscoveryIgnitionURLRejectsMalformedEventsURL(t *testing.T) {
	t.Parallel()

	tests := map[string]string{
		"not absolute": "relative/events?api_key=token&infra_env_id=id",
		"wrong path":   "https://assisted.example.test/api/assisted-install/v2/status?api_key=token&infra_env_id=id",
		"missing key":  "https://assisted.example.test/api/assisted-install/v2/events?infra_env_id=id",
		"missing env":  "https://assisted.example.test/api/assisted-install/v2/events?api_key=token",
		"bad escape":   "https://assisted.example.test/%zz/events?api_key=token&infra_env_id=id",
	}
	for name, eventsURL := range tests {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			infraEnv := NewInfraEnvObject()
			if err := unstructured.SetNestedField(infraEnv.Object, eventsURL,
				"status", "debugInfo", "eventsURL"); err != nil {
				t.Fatalf("set InfraEnv events URL: %v", err)
			}
			got, found, err := DiscoveryIgnitionURL(infraEnv)
			if err == nil {
				t.Fatalf("DiscoveryIgnitionURL() = (%q, %t), want error", got, found)
			}
			if found || got != "" {
				t.Errorf("DiscoveryIgnitionURL() = (%q, %t), want empty and not found on error", got, found)
			}
		})
	}
}
