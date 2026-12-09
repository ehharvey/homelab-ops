package yamlcheck

import (
	"strings"
	"testing"
)

func TestCheck(t *testing.T) {
	tests := []struct {
		name    string
		in      string
		wantErr string // "" means Check must pass
	}{
		{name: "mapping", in: "name: Bug\nbody:\n  - type: markdown\n"},
		{name: "leading document marker", in: "---\nname: CI\non: push\n"},
		{name: "two mapping documents", in: "a: 1\n---\nb: 2\n"},
		{
			name:    "over-indented key",
			in:      "name: Bug\n  description: x\n",
			wantErr: "line 2",
		},
		{
			name:    "unclosed flow sequence",
			in:      "labels: [task, small\n",
			wantErr: "yaml:",
		},
		{
			name:    "tab indentation",
			in:      "body:\n\t- type: markdown\n",
			wantErr: "yaml:",
		},
		{
			name:    "duplicate key",
			in:      "name: A\nname: B\n",
			wantErr: "already defined",
		},
		{name: "empty", in: "", wantErr: "no YAML document"},
		{name: "comment only", in: "# nothing\n", wantErr: "no YAML document"},
		{name: "top-level sequence", in: "- a\n- b\n", wantErr: "a sequence"},
		{name: "top-level scalar", in: "just text\n", wantErr: "a scalar"},
		{name: "empty second document", in: "a: 1\n---\n", wantErr: "document 2"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			err := Check([]byte(tt.in))
			if tt.wantErr == "" {
				if err != nil {
					t.Fatalf("Check() = %v, want nil", err)
				}
				return
			}
			if err == nil {
				t.Fatalf("Check() = nil, want an error containing %q", tt.wantErr)
			}
			if !strings.Contains(err.Error(), tt.wantErr) {
				t.Fatalf("Check() = %q, want it to contain %q", err, tt.wantErr)
			}
		})
	}
}
