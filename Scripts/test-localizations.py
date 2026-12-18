#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Validate all 50 MountBridge .lproj/Localizable.strings files for syntax, key parity,
format-specifier safety, and non-empty native localization coverage."""
from __future__ import annotations

import json
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
RESOURCES = ROOT / 'Resources'
SOURCES = ROOT / 'Sources'

EXPECTED_LOCALES = [
    'en', 'zh-Hans', 'zh-Hant', 'es', 'hi', 'ar', 'pt-BR', 'pt-PT', 'bn', 'ru',
    'ja', 'de', 'fr', 'ko', 'it', 'tr', 'vi', 'pl', 'nl', 'id',
    'th', 'fa', 'ur', 'he', 'sv', 'da', 'nb', 'fi', 'cs', 'ro',
    'hu', 'el', 'sk', 'bg', 'hr', 'sr', 'ca', 'ms', 'fil', 'ta',
    'te', 'mr', 'gu', 'kn', 'ml', 'pa', 'sw', 'kk', 'lt', 'lv',
]

SPEC_RE = re.compile(r'%(?:(\d+)\$)?(?:ll|l)?([@dDfFuUxXsS])')
CODE_KEY_RE = re.compile(r'\b(?:L|L10n\.tr)\(\s*"([^"]+)"\s*,')


def load_strings(path: pathlib.Path) -> dict[str, str]:
    subprocess.run(['/usr/bin/plutil', '-lint', str(path)], check=True, stdout=subprocess.DEVNULL)
    raw = subprocess.check_output(['/usr/bin/plutil', '-convert', 'json', '-o', '-', str(path)])
    data = json.loads(raw)
    if not isinstance(data, dict):
        raise SystemExit(f'Invalid plist dictionary in {path}')
    return data


def spec_signature(text: str) -> list[str]:
    # Strip escaped literal %% before extracting format specifiers.
    # Map positional %N$@ to exact 1-based argument slot types so %d/%@ swaps are caught!
    cleaned = text.replace('%%', '')
    positional: dict[int, str] = {}
    sequential: list[str] = []
    for match in SPEC_RE.finditer(cleaned):
        pos_str, conv = match.group(1), match.group(2)
        full = '%' + match.group(0).split('$')[-1].lstrip('%')
        if pos_str is not None:
            idx = int(pos_str)
            if idx in positional and positional[idx] != full:
                raise SystemExit(f'Conflicting positional specifier types for index {idx}: {text!r}')
            positional[idx] = full
        else:
            sequential.append(full)
    if positional and sequential:
        raise SystemExit(f'Mixed positional and sequential specifiers in string: {text!r}')
    if positional:
        return [positional[i] for i in sorted(positional.keys())]
    return sequential


def main() -> int:
    actual_dirs = sorted(
        p.name[:-6] for p in RESOURCES.iterdir()
        if p.is_dir() and p.name.endswith('.lproj')
    )
    missing_locales = sorted(set(EXPECTED_LOCALES) - set(actual_dirs))
    extra_locales = sorted(set(actual_dirs) - set(EXPECTED_LOCALES))
    if missing_locales or extra_locales:
        raise SystemExit(
            f'Locale set mismatch! Expected {len(EXPECTED_LOCALES)}, got {len(actual_dirs)}. '
            f'Missing={missing_locales}, Extra={extra_locales}'
        )

    en_path = RESOURCES / 'en.lproj/Localizable.strings'
    en = load_strings(en_path)
    en_keys = set(en.keys())
    en_specs = {k: spec_signature(v) for k, v in en.items()}

    # Verify every L("key", ...) in Sources/*.swift exists in en.lproj
    code_keys: set[str] = set()
    for swift_file in sorted(SOURCES.glob('*.swift')):
        code_keys.update(CODE_KEY_RE.findall(swift_file.read_text(encoding='utf-8')))
    missing_code_keys = sorted(code_keys - en_keys)
    if missing_code_keys:
        raise SystemExit(f'Keys used in Swift code missing from en.lproj: {missing_code_keys}')

    total_entries = 0
    for code in EXPECTED_LOCALES:
        path = RESOURCES / f'{code}.lproj/Localizable.strings'
        if not path.is_file():
            raise SystemExit(f'Missing file: {path}')
        data = load_strings(path)
        keys = set(data.keys())
        if keys != en_keys:
            missing = sorted(en_keys - keys)
            extra = sorted(keys - en_keys)
            raise SystemExit(f'Key parity failure in {code}.lproj: missing={missing[:10]} extra={extra[:10]}')

        identical_long = 0
        long_total = 0
        for k, val in data.items():
            if not isinstance(val, str) or not val.strip():
                raise SystemExit(f'Empty value in {code}.lproj for key {k}')
            if spec_signature(val) != en_specs[k]:
                raise SystemExit(
                    f'Format specifier mismatch in {code}.lproj for key {k}: '
                    f'expected {en_specs[k]}, got {spec_signature(val)} (value={val!r})'
                )
            if code != 'en' and len(en[k]) >= 25:
                long_total += 1
                if val.strip() == en[k].strip():
                    identical_long += 1

        # Ensure non-English locales are genuinely translated (not accidentally left in English)
        if code != 'en' and long_total > 0 and (identical_long / long_total) > 0.08:
            raise SystemExit(
                f'Locale {code}.lproj appears insufficiently translated: '
                f'{identical_long}/{long_total} long strings identical to English'
            )
        total_entries += len(data)

    print(
        f'PASS: All {len(EXPECTED_LOCALES)} locales validated '
        f'({len(en_keys)} keys each, {total_entries} total entries, 0 syntax/key/specifier errors)'
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
