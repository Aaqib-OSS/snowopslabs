package cli

import (
	"bytes"
	"errors"
	"strings"
	"testing"
)

func TestConfirmDelete(t *testing.T) {
	tests := []struct {
		name     string
		input    string
		yes      bool
		terminal bool
		wantOK   bool
		wantErr  bool
		wantOut  string
	}{
		{name: "yes flag skips the question", yes: true, wantOK: true},
		{name: "no terminal fails with the confirming command", wantErr: true},
		{name: "typed yes goes ahead", input: "yes\n", terminal: true, wantOK: true, wantOut: "Type 'yes'"},
		{name: "Enter alone does not delete", input: "\n", terminal: true, wantOut: "Nothing was deleted"},
		{name: "end of input does not delete", terminal: true, wantOut: "Nothing was deleted"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			var out bytes.Buffer
			ok, err := confirmDelete(strings.NewReader(tt.input), &out, "labctl teardown --yes", tt.yes, tt.terminal)
			if ok != tt.wantOK {
				t.Errorf("ok = %v, want %v", ok, tt.wantOK)
			}
			if (err != nil) != tt.wantErr {
				t.Fatalf("err = %v, wantErr %v", err, tt.wantErr)
			}
			if err != nil && (!errors.Is(err, errNotConfirmed) || !strings.Contains(err.Error(), "labctl teardown --yes")) {
				t.Errorf("err = %v, want errNotConfirmed naming the command", err)
			}
			if !strings.Contains(out.String(), tt.wantOut) {
				t.Errorf("output %q does not contain %q", out.String(), tt.wantOut)
			}
		})
	}
}
