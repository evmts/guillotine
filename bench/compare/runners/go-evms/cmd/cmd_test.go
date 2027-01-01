package cmd_test

import (
	"bytes"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/ethereum/go-ethereum/crypto"

	"guillotine-compare-go/common"
)

var engines = []string{"geth", "gevm"}

// blockHashCode returns BLOCKHASH(NUMBER-1) as a 32-byte word.
const blockHashCode = "0x600143034060005260206000f3"

func buildRunners(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	out, err := exec.Command("go", "build", "-o", dir, "./geth", "./gevm").CombinedOutput()
	if err != nil {
		t.Fatalf("build runners: %v\n%s", err, out)
	}
	return dir
}

func writeWorkload(t *testing.T, name, hardfork string) string {
	t.Helper()
	caller := "0x1000000000000000000000000000000000000001"
	target := "0x2000000000000000000000000000000000000002"
	data, err := json.Marshal(common.JsonWorkload{
		Name:     name,
		Hardfork: hardfork,
		Block: common.JsonBlock{
			Number: "0x2a", Timestamp: "0x1", GasLimit: "0x1c9c380", ChainID: "0x1",
		},
		Accounts: []common.JsonAccount{
			{Address: caller, Balance: "0xde0b6b3a7640000"},
			{Address: target, Balance: "0x0", Code: blockHashCode},
		},
		Tx: common.JsonTx{Caller: caller, To: target, GasLimit: "0x186a0"},
	})
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "workload.json")
	if err := os.WriteFile(path, data, 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func run(t *testing.T, bin, workload string, extra ...string) (string, string, error) {
	t.Helper()
	args := append([]string{"-workload", workload, "-warmup", "1", "-min-samples", "1", "-max-samples", "1", "-target-ms", "0"}, extra...)
	cmd := exec.Command(bin, args...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	err := cmd.Run()
	return stdout.String(), stderr.String(), err
}

func decode(t *testing.T, stdout string) map[string]any {
	t.Helper()
	var record map[string]any
	if err := json.Unmarshal([]byte(stdout), &record); err != nil {
		t.Fatalf("invalid JSON record: %v\n%s", err, stdout)
	}
	return record
}

func TestRunners(t *testing.T) {
	bins := buildRunners(t)
	valid := writeWorkload(t, "blockhash", "SHANGHAI")
	name := "loop \"small\"\\\n"
	unsupported := writeWorkload(t, name, "NO\"FORK")
	wantHash := crypto.Keccak256Hash([]byte("41")).Hex()

	for _, engine := range engines {
		bin := filepath.Join(bins, engine)

		t.Run(engine+"/blockhash", func(t *testing.T) {
			stdout, stderr, err := run(t, bin, valid)
			if err != nil {
				t.Fatalf("%v\n%s", err, stderr)
			}
			record := decode(t, stdout)
			if record["status"] != "ok" || record["output_hex"] != wantHash || record["gas_used"] != float64(21043) {
				t.Fatalf("want ok, %s, gas 21043; got %s", wantHash, stdout)
			}
		})

		for _, mode := range []string{"warm", "cold", "init"} {
			t.Run(engine+"/mode="+mode, func(t *testing.T) {
				stdout, stderr, err := run(t, bin, valid, "-mode="+mode)
				if err != nil {
					t.Fatalf("%v\n%s", err, stderr)
				}
				record := decode(t, stdout)
				if record["status"] != "ok" || record["mode"] != mode {
					t.Fatalf("unexpected record: %s", stdout)
				}
			})
		}

		for _, tc := range []struct{ arg, want string }{
			{"-mode=clod", "invalid -mode"},
			{"-mode=COLD", "invalid -mode"},
			{"-mode=", "invalid -mode"},
			{"-max-samples=0", "invalid -max-samples"},
			{"-max-samples=-1", "invalid -max-samples"},
		} {
			t.Run(engine+"/"+tc.arg, func(t *testing.T) {
				stdout, stderr, err := run(t, bin, valid, tc.arg)
				if err == nil || stdout != "" || !strings.Contains(stderr, tc.want) {
					t.Fatalf("err=%v stdout=%q stderr=%q", err, stdout, stderr)
				}
			})
		}

		t.Run(engine+"/unsupported hardfork", func(t *testing.T) {
			stdout, stderr, err := run(t, bin, unsupported)
			if err != nil {
				t.Fatalf("%v\n%s", err, stderr)
			}
			record := decode(t, stdout)
			if record["status"] != "unsupported_hardfork" || record["workload"] != name || record["hardfork"] != "NO\"FORK" {
				t.Fatalf("fields did not round-trip: %s", stdout)
			}
		})
	}
}
