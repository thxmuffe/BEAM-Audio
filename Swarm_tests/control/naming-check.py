"""Audit project-owned names; historical documents and generated dependencies are excluded."""
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[2]
HISTORY = {'old-ideas', 'discarded-ideas', 'possibly-useful', 'decisions'}
HISTORICAL_FILES = {'PROGRESS.md', 'AVOIN_LEGACY_README.md'}
# Split historical spellings so this audit obeys the same naming rule.
OBSOLETE = re.compile('(?<![a-z])(' + '|'.join(('par' 'vi', 'cap' 'tain', 'wait' 'or')) + ')', re.I)


def check(repository):
    errors = []
    checked = 0
    paths = subprocess.check_output(['git', 'ls-files', '--cached', '--others', '--exclude-standard', '-z'], cwd=repository).decode().split('\0')
    for relative in sorted(set(paths) - {''}):
        path = repository / relative
        if not path.is_file():
            continue
        if HISTORY.intersection(path.relative_to(repository).parts) or path.name in HISTORICAL_FILES:
            continue
        if OBSOLETE.search(relative):
            errors.append(f'{repository.name}/{relative}: obsolete path')
        try:
            content = path.read_text()
        except UnicodeError:
            continue
        checked += 1
        if OBSOLETE.search(content):
            errors.append(f'{repository.name}/{relative}: obsolete vocabulary')
        if repository == ROOT and path.suffix == '.erl':
            module = re.search(r'^-module\((\w+)\)\.', content, re.M)
            # swarm_ names what does not depend on audio; beamaudio is the Device entry point (docs/DESIGN.md section 7.8).
            if not module or module[1] != path.stem or not re.match(r'(ba|swarm)_|(beamaudio|swarm)$', path.stem):
                errors.append(f'{repository.name}/{relative}: module must match its ba_ or swarm_ filename')
    if errors:
        raise SystemExit('\n'.join(errors))
    print(f'PASS: {checked} {repository.name} text files use current names')


if __name__ == '__main__':
    check(ROOT)
