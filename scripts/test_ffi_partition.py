"""Verify the FFI fuzz campaign partition in fuzz_campaign.zig and CI wiring.

Checks that the four ffi_*_targets arrays contain the expected 17 target names
in the correct sub-suite grouping and original order, that the .ffi_c / .ffi_evmc /
.ffi_storage / .ffi / .all switch arms reference the correct arrays, that each FFI
shard appears once in fuzz.yml and once in ci.yml smoke invocations, and that there
are no duplicates.

Run:
    python3 -m unittest scripts/test_ffi_partition.py
"""

import re
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
CAMPAIGN = REPO / "test" / "fuzz" / "fuzz_campaign.zig"
FUZZ_YML = REPO / ".github" / "workflows" / "fuzz.yml"
CI_YML = REPO / ".github" / "workflows" / "ci.yml"

# The 17 expected FFI target names in original aggregate order.
EXPECTED_FFI_NAMES = [
    "c_api_ffi",
    "c_api_pretty_print",
    "c_api_bytecode_null",
    "c_api_trace_budget",
    "c_api_handle_lifetime",
    "evmc_execute_revisions",
    "evmc_code_digest_trusted",
    "evmc_host_db_snapshots",
    "c_api_block_parallel",
    "c_api_callback_host_db",
    "c_api_ext_tiers_dump",
    "storage_state_root_canon",
    "storage_lru_cache_model",
    "storage_selfdestruct_created",
    "storage_memdb_proxy_model",
    "storage_db_ephemeral_tcache",
    "trie_proofs_codec_compact",
]

EXPECTED_C = EXPECTED_FFI_NAMES[0:5]
EXPECTED_EVMC = EXPECTED_FFI_NAMES[5:8]
EXPECTED_C_EXT = EXPECTED_FFI_NAMES[8:11]
EXPECTED_STORAGE = EXPECTED_FFI_NAMES[11:17]


def _read(path):
    return path.read_text(encoding="utf-8")


def _extract_array_names(src, array_name):
    """Extract ordered .name values from a const <array_name> = blk: { ... }; block."""
    pattern = rf'const {re.escape(array_name)}\s*=\s*blk:\s*\{{.*?break\s*:blk\s*\[_\]TargetSpec\{{(.*?)\}};'
    m = re.search(pattern, src, re.DOTALL)
    if not m:
        return None
    return re.findall(r'\.name\s*=\s*"([^"]+)"', m.group(1))


def _extract_switch_arm(src, arm_label):
    """Extract the expression for a switch arm like `.ffi_c => ...,`."""
    pattern = rf'\.{re.escape(arm_label)}\s*=>\s*(.*?),'
    m = re.search(pattern, src)
    return m.group(1).strip() if m else None


def _resolve_arm_arrays(arm_expr):
    """Given an arm expression like `&(ffi_c_targets ++ ffi_c_ext_targets)`,
    return the ordered list of array constant names referenced."""
    inner = arm_expr.lstrip("&").strip().strip("()")
    return [t.strip() for t in inner.split("++")]


class TestFFIPartitionArrays(unittest.TestCase):
    """Parse the four ffi_*_targets arrays and check names, counts, order."""

    @classmethod
    def setUpClass(cls):
        cls.src = _read(CAMPAIGN)
        cls.c = _extract_array_names(cls.src, "ffi_c_targets")
        cls.evmc = _extract_array_names(cls.src, "ffi_evmc_targets")
        cls.c_ext = _extract_array_names(cls.src, "ffi_c_ext_targets")
        cls.storage = _extract_array_names(cls.src, "ffi_storage_targets")

    def test_ffi_c_targets(self):
        self.assertIsNotNone(self.c, "ffi_c_targets array not found")
        self.assertEqual(self.c, EXPECTED_C)

    def test_ffi_evmc_targets(self):
        self.assertIsNotNone(self.evmc, "ffi_evmc_targets array not found")
        self.assertEqual(self.evmc, EXPECTED_EVMC)

    def test_ffi_c_ext_targets(self):
        self.assertIsNotNone(self.c_ext, "ffi_c_ext_targets array not found")
        self.assertEqual(self.c_ext, EXPECTED_C_EXT)

    def test_ffi_storage_targets(self):
        self.assertIsNotNone(self.storage, "ffi_storage_targets array not found")
        self.assertEqual(self.storage, EXPECTED_STORAGE)

    def test_total_17_no_duplicates(self):
        all_names = self.c + self.evmc + self.c_ext + self.storage
        self.assertEqual(len(all_names), 17)
        self.assertEqual(len(set(all_names)), 17, "duplicate target names")

    def test_partition_counts(self):
        self.assertEqual(len(self.c), 5)
        self.assertEqual(len(self.evmc), 3)
        self.assertEqual(len(self.c_ext), 3)
        self.assertEqual(len(self.storage), 6)


class TestFFIPartitionSwitchArms(unittest.TestCase):
    """Check the TARGETS switch arms reference the correct arrays."""

    @classmethod
    def setUpClass(cls):
        cls.src = _read(CAMPAIGN)

    def test_ffi_c_arm(self):
        arm = _extract_switch_arm(self.src, "ffi_c")
        self.assertIsNotNone(arm, ".ffi_c arm not found")
        arrays = _resolve_arm_arrays(arm)
        self.assertEqual(arrays, ["ffi_c_targets", "ffi_c_ext_targets"])

    def test_ffi_evmc_arm(self):
        arm = _extract_switch_arm(self.src, "ffi_evmc")
        self.assertIsNotNone(arm, ".ffi_evmc arm not found")
        arrays = _resolve_arm_arrays(arm)
        self.assertEqual(arrays, ["ffi_evmc_targets"])

    def test_ffi_storage_arm(self):
        arm = _extract_switch_arm(self.src, "ffi_storage")
        self.assertIsNotNone(arm, ".ffi_storage arm not found")
        arrays = _resolve_arm_arrays(arm)
        self.assertEqual(arrays, ["ffi_storage_targets"])

    def test_ffi_aggregate_arm_order(self):
        arm = _extract_switch_arm(self.src, "ffi")
        self.assertIsNotNone(arm, ".ffi arm not found")
        arrays = _resolve_arm_arrays(arm)
        self.assertEqual(
            arrays,
            ["ffi_c_targets", "ffi_evmc_targets", "ffi_c_ext_targets", "ffi_storage_targets"],
        )

    def test_all_arm_ffi_subset_order(self):
        arm = _extract_switch_arm(self.src, "all")
        self.assertIsNotNone(arm, ".all arm not found")
        arrays = _resolve_arm_arrays(arm)
        ffi_in_all = [a for a in arrays if a.startswith("ffi_")]
        self.assertEqual(
            ffi_in_all,
            ["ffi_c_targets", "ffi_evmc_targets", "ffi_c_ext_targets", "ffi_storage_targets"],
        )


class TestCIWiring(unittest.TestCase):
    """Check each FFI shard appears once in fuzz.yml matrix and ci.yml smoke."""

    FFI_SHARDS = ["ffi_c", "ffi_evmc", "ffi_storage"]

    def test_fuzz_yml_matrix(self):
        src = _read(FUZZ_YML)
        matrix_match = re.search(r"shard:\s*\[([^\]]+)\]", src)
        self.assertIsNotNone(matrix_match, "shard matrix not found in fuzz.yml")
        shards = [s.strip() for s in matrix_match.group(1).split(",")]
        for shard in self.FFI_SHARDS:
            self.assertEqual(shards.count(shard), 1, f"{shard} not exactly once in fuzz.yml matrix")

    def test_ci_yml_smoke_invocations(self):
        src = _read(CI_YML)
        for shard in self.FFI_SHARDS:
            pattern = rf"-Dfuzz-suite={re.escape(shard)}\b"
            matches = re.findall(pattern, src)
            self.assertEqual(
                len(matches), 1, f"-Dfuzz-suite={shard} expected once in ci.yml, found {len(matches)}"
            )


if __name__ == "__main__":
    unittest.main()
