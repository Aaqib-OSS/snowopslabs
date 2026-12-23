// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bytes"
	"errors"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"
)

type rbacRule struct {
	APIGroups     []string `yaml:"apiGroups"`
	Resources     []string `yaml:"resources"`
	ResourceNames []string `yaml:"resourceNames"`
	Verbs         []string `yaml:"verbs"`
}

type rbacObject struct {
	Kind     string `yaml:"kind"`
	Metadata struct {
		Name string `yaml:"name"`
	} `yaml:"metadata"`
	Rules   []rbacRule `yaml:"rules"`
	RoleRef struct {
		Name string `yaml:"name"`
	} `yaml:"roleRef"`
	Subjects []struct {
		Kind string `yaml:"kind"`
		Name string `yaml:"name"`
	} `yaml:"subjects"`
}

// participantRoles reads the repo's participant manifest, by kind and name.
func participantRoles(t *testing.T) map[string]rbacObject {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("..", "..", "..", participantManifest))
	if err != nil {
		t.Fatal(err)
	}
	objects := map[string]rbacObject{}
	dec := yaml.NewDecoder(bytes.NewReader(data))
	for {
		var o rbacObject
		err := dec.Decode(&o)
		if errors.Is(err, io.EOF) {
			return objects
		}
		if err != nil {
			t.Fatal(err)
		}
		objects[o.Kind+"/"+o.Metadata.Name] = o
	}
}

// allows answers as the API server does for a request on one object: some rule
// has the verb, the group and the resource, and names the object or none.
func (o rbacObject) allows(verb, group, resource, name string) bool {
	has := func(list []string, want string) bool {
		return slices.Contains(list, want) || slices.Contains(list, "*")
	}
	return slices.ContainsFunc(o.Rules, func(r rbacRule) bool {
		return has(r.Verbs, verb) && has(r.APIGroups, group) && has(r.Resources, resource) &&
			(len(r.ResourceNames) == 0 || slices.Contains(r.ResourceNames, name))
	})
}

func TestParticipantRoles_WhatAParticipantCanDo(t *testing.T) {
	roles := participantRoles(t)
	// What the RoleBindings add in each namespace to the cluster-wide role.
	extra := map[string]string{
		"go-api":         participantAppRole,         // an app's namespace
		"pod-policy":     participantAppRole,         // a namespace a fault creates
		"postgres":       "lab-participant-database", // while the fault that needs it is in
		"monitoring":     participantDashboardRole,
		"kube-system":    "",
		"traefik":        "",
		participantGroup: "",
	}
	tests := []struct {
		name                                   string
		namespace, verb, group, resource, item string
		want                                   bool
	}{
		{"read the fault's record", "kube-system", "get", "", "configmaps", "labfault-oom-kill", false},
		{"list the fault records", "kube-system", "list", "", "configmaps", "", false},
		{"read the fault's alert rule", "monitoring", "get", "monitoring.coreos.com", "prometheusrules", "labfault-oom-kill", false},
		{"list the alert rules", "monitoring", "list", "monitoring.coreos.com", "prometheusrules", "", false},
		{"read an alert rule in the app's namespace", "go-api", "list", "monitoring.coreos.com", "prometheusrules", "", false},
		{"read a Secret of the monitoring stack", "monitoring", "get", "", "secrets", "grafana", false},
		{"read the database's superuser Secret", "postgres", "get", "", "secrets", "lab-postgres-superuser", false},
		{"list the database's Secrets", "postgres", "list", "", "secrets", "", false},
		{"change the monitoring stack", "monitoring", "patch", "apps", "deployments", "grafana", false},
		{"run a command in the monitoring stack", "monitoring", "create", "", "pods/exec", "grafana-0", false},
		{"change the ingress controller", "traefik", "patch", "apps", "deployments", "traefik", false},
		{"delete a platform pod", "traefik", "delete", "", "pods", "traefik-0", false},
		{"delete the app's namespace", "go-api", "delete", "", "namespaces", "go-api", false},
		{"cordon a node", "kube-system", "patch", "", "nodes", "agent-0", false},
		{"change another webhook", "kube-system", "patch", "admissionregistration.k8s.io", "validatingwebhookconfigurations", "cert-manager-webhook", false},
		{"delete the fault's webhook", "kube-system", "delete", "admissionregistration.k8s.io", "validatingwebhookconfigurations", "pod-policy", false},
		{"delete a preview's mock", "kube-system", "delete", "previews.example.com", "mockservices", "inventory", false},
		{"change the database", "postgres", "patch", "postgresql.cnpg.io", "clusters", "lab-postgres", false},

		{"see every pod", "traefik", "list", "", "pods", "", true},
		{"read a platform pod's log", "traefik", "get", "", "pods/log", "traefik-0", true},
		{"see the nodes' usage", "kube-system", "list", "metrics.k8s.io", "nodes", "", true},
		{"see a policy on the database", "postgres", "get", "networking.k8s.io", "networkpolicies", "db-maintenance-window", true},
		{"port-forward to Grafana", "monitoring", "create", "", "pods/portforward", "grafana-0", true},
		{"patch the app", "go-api", "patch", "apps", "deployments", "go-api", true},
		{"scale the app", "go-api", "patch", "apps", "deployments/scale", "go-api", true},
		{"patch the app's Service", "go-api", "patch", "", "services", "go-api", true},
		{"probe the app through the API server", "go-api", "get", "", "services/proxy", "go-api", true},
		{"patch the app's Secret", "go-api", "patch", "", "secrets", "go-api-secret", true},
		{"delete a NetworkPolicy", "go-api", "delete", "networking.k8s.io", "networkpolicies", "default-deny-ingress", true},
		{"patch a RoleBinding", "go-api", "patch", "rbac.authorization.k8s.io", "rolebindings", "pod-reporter", true},
		{"patch a Certificate", "go-api", "patch", "cert-manager.io", "certificates", "go-api-tls", true},
		{"debug a pod", "go-api", "patch", "", "pods/ephemeralcontainers", "go-api-0", true},
		{"renew the webhook's certificate", "pod-policy", "patch", "", "secrets", "pod-policy-webhook-tls", true},
		{"patch the fault's webhook", "kube-system", "patch", "admissionregistration.k8s.io", "validatingwebhookconfigurations", "pod-policy", true},
		{"finish a preview's mock", "kube-system", "patch", "previews.example.com", "mockservices", "inventory", true},
		{"query the database", "postgres", "create", "", "pods/exec", "lab-postgres-1", true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			role, ok := extra[tt.namespace]
			if !ok {
				t.Fatalf("no namespace %q in this test's lab", tt.namespace)
			}
			got := roles["ClusterRole/lab-participant-read"].allows(tt.verb, tt.group, tt.resource, tt.item) ||
				roles["ClusterRole/"+role].allows(tt.verb, tt.group, tt.resource, tt.item)
			if got != tt.want {
				t.Errorf("%s %s/%s %q in %s: allowed %v, want %v", tt.verb, tt.group, tt.resource, tt.item, tt.namespace, got, tt.want)
			}
		})
	}
}

// A wildcard would reach the records and rules without naming them.
func TestParticipantRoles_HaveNoWildcard(t *testing.T) {
	for name, o := range participantRoles(t) {
		for _, r := range o.Rules {
			if slices.Contains(slices.Concat(r.APIGroups, r.Resources, r.Verbs), "*") {
				t.Errorf("%s has a rule with \"*\": %+v", name, r)
			}
		}
	}
}

// The command and the fault scripts bind roles by name, so a name that is not
// in the manifest would grant nothing.
func TestParticipantRoles_NamesMatchTheirUsers(t *testing.T) {
	roles := participantRoles(t)
	for _, want := range []string{"Namespace/" + participantNamespace, "ClusterRole/" + participantAppRole, "ClusterRole/" + participantDashboardRole} {
		if _, ok := roles[want]; !ok {
			t.Errorf("%s is not in %s", want, participantManifest)
		}
	}
	bound := roles["ClusterRoleBinding/lab-participant-read"]
	if bound.RoleRef.Name != "lab-participant-read" || len(bound.Subjects) != 1 || bound.Subjects[0].Kind != "Group" || bound.Subjects[0].Name != participantGroup {
		t.Errorf("the cluster-wide role is bound to %+v, want only the group %s", bound, participantGroup)
	}
	lib, err := os.ReadFile(filepath.Join("..", "..", "..", "incidents", "_lib", "participants.sh"))
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"get namespace " + participantNamespace, "rolebinding " + participantBinding, participantAppRole, "--group=" + participantGroup} {
		if !strings.Contains(string(lib), want) {
			t.Errorf("incidents/_lib/participants.sh does not contain %q", want)
		}
	}
}
