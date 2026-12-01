package main

import (
	"strings"
	"testing"

	"gopkg.in/yaml.v3"
)

func TestRenderDisable(t *testing.T) {
	t.Parallel()
	tests := []struct {
		name    string
		overlay string
		enabled []string // linters the template enables that must be gone
		kept    []string // the disable list the result keeps; none when empty
	}{
		{"a template linter leaves enable, and disable goes", "linters:\n  disable: [bodyclose]\n", []string{"bodyclose"}, nil},
		{"a standard linter stays disabled", "linters:\n  disable: [errcheck]\n", nil, []string{"errcheck"}},
		{"both at once", "linters:\n  disable: [bodyclose, errcheck]\n", []string{"bodyclose"}, []string{"errcheck"}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Parallel()
			out, err := render("example.com/app", []byte(tt.overlay))
			if err != nil {
				t.Fatalf("render() error = %v", err)
			}
			var doc yaml.Node
			if err := yaml.Unmarshal(out, &doc); err != nil {
				t.Fatalf("the result isn't YAML: %v", err)
			}
			linters := lookup(doc.Content[0], "linters")
			enable := lookup(linters, "enable")
			for _, name := range tt.enabled {
				if holds(enable, &yaml.Node{Kind: yaml.ScalarNode, Value: name}) {
					t.Errorf("%s is still enabled", name)
				}
			}
			disable := lookup(linters, "disable")
			var kept []string
			if disable != nil {
				for _, item := range disable.Content {
					kept = append(kept, item.Value)
				}
			}
			if strings.Join(kept, ",") != strings.Join(tt.kept, ",") {
				t.Errorf("disable = %v, want %v", kept, tt.kept)
			}
		})
	}
}
