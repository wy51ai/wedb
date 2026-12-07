#!/usr/bin/env python3
"""Checks that every L("...") key has a zh-Hans translation and flags UI literals not wrapped in L().
Usage: scripts/check-l10n.py   (exit 1 on problems)"""
import pathlib, re, sys

root = pathlib.Path(__file__).resolve().parent.parent
STR = r'"((?:[^"\\\n]|\\.)*)"'
l_call = re.compile(r'(?<![A-Za-z0-9_])L\(\s*' + STR)
pair = re.compile(r'\(\s*' + STR + r'\s*,\s*' + STR + r'\s*\)')
ui_literal = re.compile(
    r'(?:\bText|\bButton|\bLabel|\.help|\bSection|\bToggle|\bPicker|\bTextField|\bSecureField|\bTableColumn|\bStepper|'
    r'\bLabeledContent|\bCommandMenu|\.navigationTitle|\.alert|\.confirmationDialog|\bMenu|\bGroupBox|\bLink|\bContentUnavailableView)\(\s*' + STR
    + r'|(?:messageText|informativeText|placeholderString|toolTip|\.title|prompt)\s*[=:]\s*' + STR
    + r'|addButton\(withTitle:\s*' + STR)

table, used, problems = {}, {}, []
for f in sorted((root / 'Sources/WeDBCore/L10n').glob('Zh+*.swift')):
    for m in pair.finditer(f.read_text()):
        k = m.group(1)
        if k in table and table[k] != m.group(2):
            problems.append(f'conflicting translation for "{k}" in {f.name}')
        table.setdefault(k, m.group(2))

def placeholders(s):
    return sorted(set(re.findall(r'\{\d\}', s)))

for f in sorted((root / 'Sources').rglob('*.swift')):
    rel = f.relative_to(root)
    if 'L10n/Zh+' in str(rel) or f.name == 'AutoTest.swift' or 'wedb-smoke' in str(rel):
        continue
    for n, line in enumerate(f.read_text().splitlines(), 1):
        if line.strip().startswith('//'):
            continue
        for m in l_call.finditer(line):
            k = m.group(1)
            used.setdefault(k, f'{rel}:{n}')
            if '\\(' in k:
                problems.append(f'{rel}:{n}: interpolation inside L() key: "{k}" (use {{0}} placeholders)')
            elif k not in table:
                problems.append(f'{rel}:{n}: missing translation: "{k}"')
            elif placeholders(k) != placeholders(table[k]):
                problems.append(f'{rel}:{n}: placeholder mismatch: "{k}" -> "{table[k]}"')
        for m in ui_literal.finditer(line):
            s = next(g for g in m.groups() if g is not None)
            if re.search(r'[A-Za-z]{2}', s) and not s.startswith(('http', 'mongodb', 'postgres', 'mysql')):
                problems.append(f'{rel}:{n}: unwrapped UI literal: "{s}"')

unused = sorted(set(table) - set(used))
print(f'{len(used)} keys used, {len(table)} translations, {len(unused)} unused')
for p in problems:
    print(p)
if unused and '-v' in sys.argv:
    print('unused:', *unused, sep='\n  ')
sys.exit(1 if problems else 0)
