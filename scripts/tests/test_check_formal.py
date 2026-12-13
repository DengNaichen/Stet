import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/check-formal.py"
spec = importlib.util.spec_from_file_location("check_formal", SCRIPT)
check_formal = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check_formal)


class CheckFormalTests(unittest.TestCase):
    def test_all_declared_specs_exist_and_declare_their_invariants(self):
        paths = check_formal.verify_spec_files(ROOT / "formal")
        self.assertEqual(len(paths), len(check_formal.SPECS))
        for name, invariants in check_formal.SPECS.items():
            text = (ROOT / "formal" / name).read_text(encoding="utf-8")
            for inv in invariants:
                with self.subTest(spec=name, invariant=inv):
                    self.assertIn(f"val {inv}", text)

    def test_missing_spec_raises_file_not_found(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(FileNotFoundError):
                check_formal.verify_spec_files(Path(tmp))

    def test_strict_fails_when_quint_and_npx_unavailable(self):
        with mock.patch.object(check_formal, "resolve_quint_command", return_value=None):
            self.assertEqual(check_formal.main(["--strict"]), 2)
            self.assertEqual(check_formal.main([]), 0)


if __name__ == "__main__":
    unittest.main()
