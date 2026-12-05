// Package yamlcheck parses the YAML files GitHub reads from .github/ (issue
// templates, workflows), so a syntax error fails `make lint` locally rather
// than only on GitHub, where a broken template silently drops out of the "New
// issue" chooser and a broken workflow fails to load on push (#376).
//
// It checks well-formedness, not GitHub's schemas: the YAML parses, no
// mapping repeats a key, and each document's top level is a mapping, which
// every issue template and workflow is.
package yamlcheck

import (
	"bytes"
	"errors"
	"fmt"
	"io"

	"gopkg.in/yaml.v3"
)

// Check reports why data isn't well-formed YAML whose every document is a
// mapping, or returns nil when it is. An empty stream is an error too: an
// empty template or workflow is as broken on GitHub as a malformed one.
func Check(data []byte) error {
	dec := yaml.NewDecoder(bytes.NewReader(data))
	docs := 0
	for {
		// Decoding into a plain value, not a yaml.Node, is what makes
		// yaml.v3 reject a mapping key defined twice.
		var doc any
		err := dec.Decode(&doc)
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return err
		}
		docs++
		switch doc.(type) {
		case map[string]any, map[any]any:
		default:
			return fmt.Errorf("document %d: top level is %s, want a mapping", docs, describe(doc))
		}
	}
	if docs == 0 {
		return errors.New("no YAML document")
	}
	return nil
}

func describe(v any) string {
	switch v.(type) {
	case nil:
		return "empty"
	case []any:
		return "a sequence"
	default:
		return fmt.Sprintf("a scalar (%T)", v)
	}
}
