#!/usr/bin/env python3
"""Catalog gate (ADR 0009): compares the keys the Swift compiler actually
extracted (.stringsdata, written during the test build) against
Localizable.xcstrings. Fails on:

  1. German-looking keys in the build    -> an unmigrated literal
  2. build keys missing from the catalog -> shown untranslated at runtime
     (the silent-failure class: four such bugs existed before the migration)
  3. catalog keys neither extracted nor marked extractionState=manual
  4. manual (runtime) keys whose literal does not appear in any Swift
     source -> a stale registry entry masking a real orphan
  5. catalog entries without a de stringUnit in state "translated"
     (except the deliberate empty key)

FAIL-CLOSED: if the expected .stringsdata artifacts
are missing, the gate errors instead of skipping -- it runs after the test
build in `just prepush` and in CI, where they must exist. The architecture
directory is discovered, not hardcoded.
"""
import glob
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STRINGSDATA_GLOB = os.path.join(
    ROOT, '.DerivedData/Build/Intermediates.noindex/SudoCommander.build',
    'Debug/SudoCommander.build/Objects-normal', '*', '*.stringsdata')
MIN_FILES = 30   # the app target has ~70 sources; far fewer means a broken build

# The German words below are detection data, not text to translate.
# NOTE: deliberately NO typographic-quote characters in the class — some
# inherited ENGLISH translations use „…“ too (pre-existing wording debt).
GERMAN = re.compile(
    '[äöüÄÖÜß]|'
    r'\b(nicht|wird|kann|bitte|keine|kein|Datei|Ordner|Fehler|Objekt|Objekte|'
    r'Papierkorb|und|nach|von|Verzeichnis|Suche|Reiter|Ansicht|Löschen|'
    r'Speichern|Abbrechen|Sichern|anzeigen|öffnen)\b')


def main():
    files = glob.glob(STRINGSDATA_GLOB)
    if len(files) < MIN_FILES:
        print(f'catalog_check: ERROR — only {len(files)} .stringsdata found '
              f'(expected ≥ {MIN_FILES}). The gate needs a fresh Debug test '
              'build; it fails closed instead of skipping.')
        return 1
    extracted = set()
    for f in files:
        d = json.load(open(f))
        for _table, entries in d.get('tables', {}).items():
            for e in entries:
                extracted.add(e['key'] if isinstance(e, dict) else e)

    cat = json.load(open(os.path.join(ROOT, 'SudoCommander/Localizable.xcstrings')))
    if cat.get('sourceLanguage') != 'en':
        print('catalog_check: ERROR — sourceLanguage must be "en" (ADR 0009).')
        return 1
    strings = cat['strings']
    cat_keys = set(strings.keys())
    manual = {k for k, v in strings.items()
              if v.get('extractionState') == 'manual'}

    fails = 0
    german = sorted(k for k in extracted if GERMAN.search(k))
    if german:
        fails += 1
        print(f'catalog_check: {len(german)} German-looking keys in the build '
              '(unmigrated literal?):')
        for k in german[:10]:
            print(f'   ! {k[:90]!r}')
    missing = extracted - cat_keys
    if missing:
        fails += 1
        print(f'catalog_check: {len(missing)} build keys WITHOUT a catalog entry '
              '(shown untranslated):')
        for k in sorted(missing)[:10]:
            print(f'   ! {k[:90]!r}')
    orphans = (cat_keys - extracted) - manual
    if orphans:
        fails += 1
        print(f'catalog_check: {len(orphans)} catalog keys neither extracted nor '
              'marked as manual/runtime:')
        for k in sorted(orphans)[:10]:
            print(f'   ? {k[:90]!r}')

    # 4) every manual key must have a literal somewhere in the sources
    #    (either raw or with escaped newlines, as it appears in Swift code)
    sources = ''
    for p in glob.glob(os.path.join(ROOT, 'SudoCommander/*.swift')):
        sources += open(p, encoding='utf-8').read()
    placeholder = re.compile(r'%(?:lld|[.]\d+f|[@dsf])')
    unproven = []
    for k in sorted(manual - extracted):
        # placeholder keys appear in code as interpolations -- prove the
        # longest literal FRAGMENT instead of the whole key
        if placeholder.search(k):
            frags = [f for f in placeholder.split(k) if len(f) >= 6]
            probe = max(frags, key=len) if frags else k
            if probe in sources:
                continue
            unproven.append(k)
            continue
        raw = '"%s"' % k
        escaped = '"%s"' % k.replace('\\', '\\\\').replace('\n', '\\n').replace('"', '\\"')
        if raw not in sources and escaped not in sources:
            unproven.append(k)
    if unproven:
        fails += 1
        print(f'catalog_check: {len(unproven)} manual keys without a literal in '
              'the code (stale registry entry?):')
        for k in unproven[:10]:
            print(f'   ? {k[:90]!r}')

    # 5) de translation present and translated for every key (except '')
    untranslated = []
    for k, v in strings.items():
        if k == '':
            continue
        de = v.get('localizations', {}).get('de', {})
        units = [de.get('stringUnit', {})]
        plural = de.get('variations', {}).get('plural')
        if plural:
            # Plural variations: "one" and "other" must both be translated.
            units = [plural.get(form, {}).get('stringUnit', {}) for form in ('one', 'other')]
        if any(unit.get('state') != 'translated' or 'value' not in unit for unit in units):
            untranslated.append(k)
    if untranslated:
        fails += 1
        print(f'catalog_check: {len(untranslated)} keys without a translated '
              'de stringUnit:')
        for k in sorted(untranslated)[:10]:
            print(f'   ! {k[:90]!r}')

    if fails:
        return 1
    print(f'catalog_check: OK — {len(extracted)} build keys, '
          f'{len(cat_keys)} catalog keys, {len(manual)} runtime keys '
          '(all with a code literal), German translation complete.')
    return 0


if __name__ == '__main__':
    sys.exit(main())
