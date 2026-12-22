// Copyright (c) 2026 Red Hat Inc.
// SPDX-License-Identifier: Apache-2.0

// Package assistedservice provides shared helpers for Assisted Installer resources.
package assistedservice

import (
	"errors"
	"net/url"
	"strings"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

const (
	AgentInstallAPIGroup   = "agent-install.openshift.io"
	AgentInstallAPIVersion = "v1beta1"
	InfraEnvNameSuffix     = "-infraenv"
	infraEnvKind           = "InfraEnv"
	discoveryIgnitionFile  = "discovery.ign"
)

// InfraEnvGroupVersionKind returns the Assisted Installer InfraEnv GVK.
func InfraEnvGroupVersionKind() schema.GroupVersionKind {
	return schema.GroupVersionKind{
		Group: AgentInstallAPIGroup, Version: AgentInstallAPIVersion, Kind: infraEnvKind,
	}
}

// NewInfraEnvObject creates an unstructured object configured for InfraEnv API operations.
func NewInfraEnvObject() *unstructured.Unstructured {
	infraEnv := &unstructured.Unstructured{}
	infraEnv.SetGroupVersionKind(InfraEnvGroupVersionKind())
	return infraEnv
}

// InfraEnvName returns the deterministic InfraEnv name for a ClusterOrder.
func InfraEnvName(clusterOrderName string) string {
	return clusterOrderName + InfraEnvNameSuffix
}

// DiscoveryIgnitionURL returns the URL of the InfraEnv discovery ignition.
//
// The Assisted image service publishes status.bootArtifacts.discoveryIgnitionURL.
// When the image service is disabled, assisted-service omits bootArtifacts but
// still serves discovery.ign through the signed infra-env files endpoint. Derive
// that URL from status.debugInfo.eventsURL, preserving its host and signing key.
func DiscoveryIgnitionURL(infraEnv *unstructured.Unstructured) (string, bool, error) {
	if infraEnv == nil {
		return "", false, errors.New("InfraEnv is nil")
	}
	ignitionURL, found, err := unstructured.NestedString(infraEnv.Object,
		"status", "bootArtifacts", "discoveryIgnitionURL")
	if err != nil {
		return "", false, err
	}
	if found && ignitionURL != "" {
		return ignitionURL, true, nil
	}
	eventsURL, found, err := unstructured.NestedString(infraEnv.Object,
		"status", "debugInfo", "eventsURL")
	if err != nil || !found || eventsURL == "" {
		return "", false, err
	}
	derived, err := discoveryIgnitionURLFromEvents(eventsURL)
	if err != nil {
		return "", false, err
	}
	return derived, true, nil
}

func discoveryIgnitionURLFromEvents(eventsURL string) (string, error) {
	parsed, err := url.Parse(eventsURL)
	if err != nil || parsed.Scheme == "" || parsed.Host == "" {
		return "", errors.New("InfraEnv events URL is not an absolute URL")
	}
	basePath := strings.TrimSuffix(parsed.Path, "/events")
	if basePath == parsed.Path || basePath == "" {
		return "", errors.New("InfraEnv events URL has an unexpected path")
	}
	query := parsed.Query()
	infraEnvID := query.Get("infra_env_id")
	apiKey := query.Get("api_key")
	if infraEnvID == "" || apiKey == "" {
		return "", errors.New("InfraEnv events URL lacks signing parameters")
	}
	parsed.Path = basePath + "/infra-envs/" + url.PathEscape(infraEnvID) + "/downloads/files"
	parsed.RawPath = ""
	parsed.RawQuery = url.Values{
		"api_key":   {apiKey},
		"file_name": {discoveryIgnitionFile},
	}.Encode()
	parsed.Fragment = ""
	return parsed.String(), nil
}
