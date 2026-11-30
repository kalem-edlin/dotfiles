"""Local binary-layout and cache regressions. No Claude API calls."""
import importlib.util
import os
from pathlib import Path
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch

PATCHER = Path(__file__).resolve().parents[1] / ".config/claudef/patch-startup.py"
spec = importlib.util.spec_from_file_location("patch_startup", PATCHER)
startup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(startup)


class TitleTests(unittest.TestCase):
    def flush(self, source):
        data = bytearray(b"X" * 63 + b";" + source)
        size = len(data)
        with patch.object(startup, "module_containing", return_value=(0, 64, size)):
            startup.flush_title(data)
        self.assertEqual(len(data), size)
        self.assertEqual(struct.unpack_from("<II", data, 24), (0, 0))
        return bytes(data[64:])

    def test_direct(self):
        source = (b'Ie=e(Mascot,{fullscreen:V,entrance:d,ultra:K});'
                  b'e(Box,{flexDirection:"row",gap:2,alignItems:"center",children:[Ie,De]})')
        result = self.flush(source)
        self.assertIn(b'flexDirection:"row",children:[De]', result)
        self.assertNotIn(b'gap:2', result)

    def test_direct_alias_331(self):
        source = (b'Ie=e(Mascot,{fullscreen:V,entrance:d,ultra:K});let Ee=Ie;'
                  b'e(Box,{flexDirection:"row",gap:2,alignItems:"center",children:[Ee,De]})')
        self.assertIn(b'flexDirection:"row",children:[De]', self.flush(source))

    def test_extracted_helper_332(self):
        source = (b'function Title(t){let ao;ao=e(Jo,{fullscreen:V,oneShotsAllowed:d,ultra:K});'
                  b'e(Box,{flexDirection:"row",gap:2,alignItems:"center",children:[ao,uo]})}'
                  b'function Jo(t){let d=k(4),{fullscreen:o,oneShotsAllowed:a,ultra:i}=t,'
                  b'c=mYr(a&&o),p;if(d[0]!==c)p=e(De,{fullscreen:o,entrance:c,ultra:i}),'
                  b'd[3]=p;else p=d[3];return p}function Other(t){return t}')
        self.assertIn(b'flexDirection:"row",children:[uo]', self.flush(source))

    def test_unrelated_fullscreen_component_is_not_mascot(self):
        source = (b'function Jo(t){let p=e(M,{fullscreen:o,entrance:c,ultra:i});return p}'
                  b'function Title(t){let ao=e(Other,{fullscreen:V,oneShotsAllowed:d,ultra:K});'
                  b'e(Box,{flexDirection:"row",gap:2,alignItems:"center",children:[ao,uo]})}')
        with self.assertRaisesRegex(ValueError, "expected one title row, found 0"):
            self.flush(source)

    def test_duplicate_rows_rejected(self):
        source = (b'Ie=e(M,{fullscreen:V,entrance:d,ultra:K});'
                  + b'e(Box,{flexDirection:"row",gap:2,alignItems:"center",children:[Ie,De]});' * 2)
        with self.assertRaisesRegex(ValueError, "expected one title row, found 2"):
            self.flush(source)

    def test_duplicate_helper_rows_rejected(self):
        source = (b'function Jo(t){let p=e(M,{fullscreen:o,entrance:c,ultra:i});return p}'
                  b'function Title(t){let ao=e(Jo,{fullscreen:V,oneShotsAllowed:d,ultra:K});'
                  + b'e(Box,{flexDirection:"row",gap:2,alignItems:"center",children:[ao,uo]});' * 2
                  + b'}')
        with self.assertRaisesRegex(ValueError, "expected one title row, found 2"):
            self.flush(source)

    def test_duplicate_mascots_rejected(self):
        source = b'p=e(M,{fullscreen:o,entrance:c,ultra:i});' * 2
        with self.assertRaisesRegex(ValueError, "expected one startup mascot, found 2"):
            self.flush(source)


class CacheTests(unittest.TestCase):
    def test_build_keeps_one_prior_valid_build_and_unknown_files(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            cache = root / "cache"
            cache.mkdir()
            script = b'#!/bin/sh\nbasename "$0"\n'
            stock = root / "2.1.333"
            stock.write_bytes(script)
            stock.chmod(0o755)
            for version in ("2.1.330", "2.1.331", "2.1.332"):
                binary = cache / version
                binary.write_bytes(script)
                binary.chmod(0o755)
                os.utime(binary, (int(version[-1]), int(version[-1])))
            (cache / "notes").write_text("keep")
            (cache / "2.1.330.failed").write_text("old failure")
            (cache / "2.1.333.failed").write_text("fixed failure")
            (cache / "2.1.334").symlink_to(stock)
            with patch.object(sys, "argv", [str(PATCHER), str(stock), str(cache / stock.name)]), \
                    patch.object(startup, "hide_mascot"), patch.object(startup, "draw_art"), \
                    patch.object(startup, "hide_waiver_notice"), patch.object(startup, "sign_like"):
                startup.main()
            self.assertEqual({p.name for p in cache.iterdir()},
                             {"2.1.332", "2.1.333", "notes", "2.1.334"})

    def test_failed_validation_keeps_prior_build(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            stock = root / "stock"
            stock.write_bytes(b'#!/bin/sh\nprintf "wrong\\n"\n')
            stock.chmod(0o755)
            output = root / "cache/2.1.332"
            output.parent.mkdir()
            output.write_bytes(b"prior valid build")
            with patch.object(sys, "argv", [str(PATCHER), str(stock), str(output)]), \
                    patch.object(startup, "hide_mascot"), patch.object(startup, "draw_art"), \
                    patch.object(startup, "hide_waiver_notice"), patch.object(startup, "sign_like"), \
                    patch.object(startup.subprocess, "run", side_effect=[
                        startup.subprocess.CompletedProcess([], 0, b"expected"),
                        startup.subprocess.CompletedProcess([], 0, b"different")]):
                with self.assertRaisesRegex(ValueError, "patched build reports"):
                    startup.main()
            self.assertEqual(output.read_bytes(), b"prior valid build")
            self.assertEqual(list(output.parent.iterdir()), [output])


if __name__ == "__main__":
    unittest.main()
