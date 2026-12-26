"""Publish public Markdown with the site template and directory URLs."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from urllib.parse import quote, unquote, urlsplit

core = Path(__file__).resolve().parents[2]
site = Path(sys.argv[1]).resolve()
docs = site.parents[1] / 'docs'
output = site.parents[1] / "builds/Website/docs"
index = docs / 'index.md'


def excluded(path):
    return any(part.lower() in ('old-stuff', 'internal') for part in path.parts)


pages = {}
for path in sorted(docs.rglob('*.md')):
    if excluded(path.relative_to(docs)) or path.resolve() != path:
        continue
    folder = path.parent if path.name == 'index.md' else path.with_suffix('')
    pages[path] = folder.relative_to(docs)


def url(path):
    return quote(os.path.relpath(pages[path], folder)) + '/'


def links(node):
    # Work on Pandoc links only, preserving code examples and anchors.
    if node.get('t') not in ('Link', 'Image'):
        return node
    attrs, label, dest = node['c']
    link = urlsplit(dest[0])
    if excluded(Path(unquote(link.path))):
        return {'t': 'Span', 'c': [attrs, label]}
    if link.scheme or link.netloc or not link.path or link.path.startswith('/'):
        return node
    target = (source.parent / unquote(link.path)).resolve()
    if excluded(target):
        return {'t': 'Span', 'c': [attrs, label]}
    if target in pages:
        linked.add(target)
        href = url(target)
    elif target.is_relative_to(docs) and target.suffix.lower() in images:
        asset = target.relative_to(docs)
        (output / asset).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(target, output / asset)
        href = quote(os.path.relpath(asset, folder))
    elif target.is_relative_to(core) and target.exists():
        href = 'https://github.com/thxmuffe/BEAM-Audio/blob/main/' + quote(str(target.relative_to(core)))
    else:
        # Private source references are still useful as text.
        return {'t': 'Span', 'c': [attrs, label]}
    dest[0] = link._replace(path=href).geturl()
    return node


if not index.exists():
    pages[index] = Path('.')

images = {'.png', '.jpg', '.jpeg', '.gif', '.webp', '.svg'}
titles = {}
for source in sorted(pages, key=lambda p: p == index):
    folder = pages[source]
    linked = set()
    text = source.read_text(encoding='utf-8') if source.exists() else '# BEAM Audio documentation'
    title = next((line[2:] for line in text.splitlines() if line.startswith('# ')), source.stem)
    titles[source] = title
    document = json.loads(subprocess.check_output(['pandoc', '-f', 'gfm+yaml_metadata_block', '-t', 'json'],
                          input=text.encode()), object_hook=links)
    if source == index:
        extra = sorted(pages.keys() - linked - {index})
        if extra:
            listing = ('## More documents\n\n' if linked else '') + ''.join(
                f'- [{titles[p]}]({url(p)})\n' for p in extra)
            document['blocks'].extend(json.loads(subprocess.check_output(
                ['pandoc', '-f', 'gfm+yaml_metadata_block', '-t', 'json'], input=listing.encode()))['blocks'])
    dest = output / folder / 'index.html'
    base = '../' * (1 + len(folder.parts))
    dest.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(['pandoc', '-f', 'json', '-t', 'html5', '--template', site / 'template.html',
                    '--metadata', 'pagetitle=' + title, '--variable', 'base=' + base, *sys.argv[2:], '-o', dest],
                   input=json.dumps(document).encode(), check=True)
    # Keep links to the old GitHub Pages Markdown output working.
    if site.parents[1] == core and source != index:
        old = output.parent / source.relative_to(docs).with_suffix('.html')
        old.parent.mkdir(parents=True, exist_ok=True)
        href = quote(os.path.relpath(dest.parent, old.parent)) + '/'
        old.write_text(f'<meta http-equiv="refresh" content="0;url={href}"><a href="{href}">Open document</a>')
print(f'Built {len(pages)} documentation pages')
