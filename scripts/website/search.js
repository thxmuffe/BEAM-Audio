const query = document.getElementById('query');
const project = document.getElementById('project');
const count = document.getElementById('count');
const entries = document.getElementById('entries');
const more = document.getElementById('more');

async function load(name) {
  const response = await fetch('./' + name + '.txt');
  if (!response.ok) throw Error(name);
  return (await response.text()).trimEnd().split('\n').map(line =>
    ({name, line, text: line.toLowerCase()}));
}

try {
  const names = project ? Array.from(project.options, o => o.value).filter(Boolean) : ['BEAM-Audio'];
  const all = (await Promise.all(names.map(load))).flat();
  let matches, shown;
  function show() {
    for (const {name, line} of matches.slice(shown, shown + 40)) {
      const row = document.createElement('li');
      const path = document.createElement('code');
      const end = line.search(/\.(?:erl|swift|cpp|h|mjs|js|py|c|m|kt)(?::\d+)?(?: |$)/);
      const split = line.indexOf(' ', end);
      path.textContent = name + ' · ' + (split < 0 ? line : line.slice(0, split));
      row.append(path, document.createElement('br'), line.slice(split + 1));
      entries.append(row);
      shown++;
    }
    count.textContent = shown + ' of ' + matches.length + ' matching entries';
    more.hidden = shown === matches.length;
  }
  function search() {
    const words = query.value.toLowerCase().trim().split(/\s+/);
    matches = all.filter(item => (!project?.value || project.value === item.name)
      && words.every(word => item.text.includes(word)));
    entries.replaceChildren();
    shown = 0;
    show();
  }
  query.oninput = search;
  if (project) project.onchange = search;
  more.onclick = show;
  search();
} catch {
  count.textContent = 'Could not load the manual. Try the plain text indexes below.';
}
