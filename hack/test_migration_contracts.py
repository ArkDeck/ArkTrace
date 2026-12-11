#!/usr/bin/env python3
"""Regression tests for ArkTrace api/ contract verifiers."""
import contextlib
import io
import unittest

import verify_arkdeck_contract
import verify_migration_contracts
from test_architecture_lint import ArchitectureLintTests  # noqa: F401


class ContractVerifierTests(unittest.TestCase):
    def test_api_contracts_pass(self):
        with contextlib.redirect_stdout(io.StringIO()):
            verify_migration_contracts.main()

    def test_arkdeck_contract_matches_swift_constants(self):
        with contextlib.redirect_stdout(io.StringIO()):
            verify_arkdeck_contract.main(["--check"])
        before = verify_arkdeck_contract.CONTRACT.read_bytes()
        with contextlib.redirect_stdout(io.StringIO()):
            verify_arkdeck_contract.main(["--write"])
        self.assertEqual(verify_arkdeck_contract.CONTRACT.read_bytes(), before)


if __name__ == "__main__":
    unittest.main(verbosity=2)
