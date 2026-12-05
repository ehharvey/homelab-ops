// Command lint-yaml is repo tooling, run as `make lint-yaml` and so by
// `make lint` (#376); it is not an operator-facing command like cmd/bootstrap
// or cmd/web. It checks each YAML file named on its command line with
// internal/yamlcheck and prints every failure as "<file>: <why>", so a broken
// issue template or workflow fails before push with the file named.
//
// Exit status: 0 when every file passes, 1 when any fails, 2 on a usage error
// (no files given).
package main

import (
	"fmt"
	"os"

	"github.com/ehharvey/homelab-ops/internal/yamlcheck"
)

func main() {
	os.Exit(run(os.Args[1:]))
}

func run(files []string) int {
	if len(files) == 0 {
		fmt.Fprintln(os.Stderr, "usage: lint-yaml <file.yml>...")
		return 2
	}
	failed := 0
	for _, f := range files {
		data, err := os.ReadFile(f) //nolint:gosec // G304: the files to lint are the operator's own arguments
		if err == nil {
			err = yamlcheck.Check(data)
		}
		if err != nil {
			fmt.Fprintf(os.Stderr, "%s: %v\n", f, err)
			failed++
		}
	}
	if failed > 0 {
		fmt.Fprintf(os.Stderr, "lint-yaml: %d of %d files failed\n", failed, len(files))
		return 1
	}
	fmt.Printf("lint-yaml: %d files ok\n", len(files))
	return 0
}
