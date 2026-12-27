// The Guides page: Rewindle's own readmes and guides (the .md files of this repository), turned into HTML while the app is built, so
// they are read inside the app, without a connection and in the version that is installed. Nothing here runs in the app: it gets
//   virtual:guides       what there is to read (title, description, headings) and how to load each one
//   virtual:guide/<id>   one guide's HTML, a chunk of its own that is loaded when the guide is opened
// The .md files stay the only copy. A new one is added to GUIDES below; release notes are found by their name.
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { dirname, posix, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Marked, type Token, type Tokens } from 'marked';
import type { Plugin } from 'vite';
import { PROJECT_URL } from './src/project';

const REPOSITORY = resolve(dirname(fileURLToPath(import.meta.url)), '../../..');
type GuideFile = { id: string; file: string; title: string; about: string };

const GUIDES: { title: string; guides: GuideFile[] }[] = [
  { title: 'Using Rewindle', guides: [
    { id: 'rewindle', file: 'README.md', title: 'Rewindle guide', about: 'What Rewindle does, and how to install it, make your first backup, restore files, move to a new PC and uninstall.' },
    { id: 'recovery', file: 'src/RECOVERY.md', title: 'Recovery guide', about: 'Get your files back without the app, with the recovery tools that are kept next to your backups.' },
    { id: 'security', file: 'SECURITY.md', title: 'Security', about: 'How your backups are protected, what to do about a leaked recovery key, and how to report a security problem.' },
    { id: 'google-drive-check', file: 'docs/google-drive-direct-verification.md', title: 'Google Drive check', about: 'Set up the optional check that reads your backups directly from Google Drive.' },
  ] },
  { title: 'What changed', guides: [
    { id: 'changelog', file: 'CHANGELOG.md', title: 'Changelog', about: 'Everything that changed in each version.' },
    ...readdirSync(resolve(REPOSITORY, 'docs')).map(name => /^release-notes-v(.+)\.md$/.exec(name)).filter(match => match !== null)
      .sort((a, b) => b[1].localeCompare(a[1], 'en', { numeric: true }))
      .map(([name, version]) => ({ id: `release-${version.replace(/[^a-z0-9]+/gi, '-')}`, file: `docs/${name}`, title: `Release notes ${version}`, about: `What was new in version ${version}.` })),
  ] },
  { title: 'How it works inside', guides: [
    { id: 'architecture', file: 'docs/architecture.md', title: 'Architecture', about: 'The parts of Rewindle, what runs when, and where everything is kept.' },
    { id: 'engine-contract', file: 'docs/engine-contract.md', title: 'Dashboard and backup service', about: 'What the app and the backup service expect of each other.' },
    { id: 'setup-contract', file: 'docs/setup-contract.md', title: 'Setup and installer', about: 'How the Setup wizard and the installer talk to each other.' },
    { id: 'dashboard', file: 'src/dashboard/README.md', title: 'Dashboard', about: 'How this app is built, run and tested.' },
    { id: 'setup-wizard', file: 'installer/setup/README.md', title: 'Setup wizard', about: 'How Rewindle Setup is built and tested.' },
  ] },
  { title: 'The project', guides: [
    { id: 'contributing', file: 'CONTRIBUTING.md', title: 'Contributing', about: 'Build Rewindle, test it and send a change.' },
    { id: 'code-of-conduct', file: 'CODE_OF_CONDUCT.md', title: 'Code of conduct', about: 'How people treat each other in this project.' },
    { id: 'notices', file: 'THIRD_PARTY_NOTICES.md', title: 'Third-party notices', about: 'The software Rewindle is built with, and its licenses.' },
    { id: 'interface-source', file: 'src/dashboard/web/vendor/UPSTREAM.md', title: 'Interface components', about: 'Where the interface’s components came from and what was changed.' },
    { id: 'brand', file: 'brand/README.md', title: 'Brand', about: 'The logo, colors and artwork, and how to rebuild them.' },
    { id: 'app-icons', file: 'src/dashboard/assets/README.md', title: 'App icons', about: 'Where the app’s icon files come from.' },
    { id: 'asset-notice', file: 'docs/ASSET-NOTICE.md', title: 'Asset notice', about: 'Terms for the images in the documentation.' },
  ] },
];
const ALL = GUIDES.flatMap(group => group.guides);
const BY_FILE = new Map(ALL.map(guide => [guide.file, guide]));

const escape = (text: string) => text.replace(/&/g, '&amp;').replace(/"/g, '&quot;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const unescape = (text: string) => text.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&');
const plain = (tokens: Token[]): string => tokens.map(token => 'tokens' in token && token.tokens ? plain(token.tokens) : 'text' in token ? unescape(String(token.text)) : '').join('');

/** The anchors GitHub gives headings, which is what the links in the files are written for. */
function createSlugger() {
  const used = new Map<string, number>();
  return (text: string) => {
    const base = text.trim().toLowerCase().replace(/[^\p{L}\p{N}\s_-]/gu, '').replace(/\s/g, '-');
    const seen = used.get(base) ?? 0;
    used.set(base, seen + 1);
    return seen ? `${base}-${seen}` : base;
  };
}

type Heading = { id: string; text: string; depth: number };

function parse(guide: GuideFile) {
  const marked = new Marked({ gfm: true });
  const tokens = marked.lexer(readFileSync(resolve(REPOSITORY, guide.file), 'utf8'));
  const slug = createSlugger();
  const ids = new Map<Token, string>(), headings: Heading[] = [];
  marked.walkTokens(tokens, token => {
    if (token.type !== 'heading') return;
    const text = plain(token.tokens ?? []), id = slug(text);
    ids.set(token, id);
    if (token.depth > 1) headings.push({ id, text, depth: token.depth });
  });
  // The page shows the guide's title itself, so the file's own first-level heading is not drawn a second time.
  return { tokens: tokens.filter(token => !(token.type === 'heading' && token.depth === 1)), ids, headings };
}

/** What a link in `file` becomes: another place in the guides, or an address the page offers to copy (the app opens no websites). */
function link(file: string, href: string, warn: (message: string) => void): string {
  if (/^[a-z][a-z0-9+.-]*:/i.test(href)) return `href="${escape(href)}" data-copy="${escape(href)}"`;
  const [path, anchor = ''] = href.split('#');
  const target = path ? posix.normalize(posix.join(posix.dirname(file), decodeURI(path))) : file;
  const guide = BY_FILE.get(target);
  if (!guide) {
    if (!existsSync(resolve(REPOSITORY, target))) warn(`${file} links to ${href}, which does not exist.`);
    const url = `${PROJECT_URL}/blob/main/${target}${anchor && `#${anchor}`}`;
    return `href="${escape(url)}" data-copy="${escape(url)}"`;
  }
  if (anchor && !parse(guide).headings.some(heading => heading.id === anchor)) warn(`${file} links to ${href}, and there is no such heading.`);
  return `href="#${escape(anchor)}" data-guide="${guide.id}" data-anchor="${escape(anchor)}"`;
}

/** One guide as a module whose default export is its HTML. Its images are imported, so the bundler ships them with the app. */
function render(guide: GuideFile, warn: (message: string) => void): string {
  const { tokens, ids } = parse(guide);
  const images: string[] = [];
  // Raw HTML in the files (the readme's header, pictures and folding sections) keeps its tags; only its links and images are pointed
  // at what the app has. The placeholder is swapped for the bundled file's address in the module below.
  const own = new RegExp(`^${PROJECT_URL.replace('https://github.com/', 'https://raw\\.githubusercontent\\.com/')}/[^/]+/(.+)$`);
  const image = (address: string) => {
    // Release notes name the project's own pictures by their web address; the same file is here.
    const source = own.test(address) ? posix.relative(posix.dirname(guide.file), own.exec(address)![1]) : address;
    if (/^[a-z][a-z0-9+.-]*:/i.test(source)) { warn(`${guide.file} shows ${source}, which the app cannot load.`); return escape(source); }
    const path = resolve(REPOSITORY, posix.join(posix.dirname(guide.file), source));
    if (!images.includes(path)) images.push(path);
    return `\u0000${images.indexOf(path)}\u0000`;
  };
  const html = (source: string) => source.replace(/<!--[\s\S]*?-->/g, '')
    .replace(/(<a\s[^>]*?)href="([^"]*)"/g, (_, start: string, href: string) => start + link(guide.file, unescape(href), warn))
    .replace(/(<(?:img|source)\s[^>]*?)(src|srcset)="([^"]*)"/g, (_, start: string, name: string, source: string) => `${start}${name}="${image(source)}"`);
  const marked = new Marked({ gfm: true, renderer: {
    heading(token: Tokens.Heading) { return `<h${token.depth} id="guide-${escape(ids.get(token) ?? '')}" tabindex="-1">${this.parser.parseInline(token.tokens)}</h${token.depth}>\n`; },
    link(token: Tokens.Link) { return `<a ${link(guide.file, token.href, warn)}>${this.parser.parseInline(token.tokens)}</a>`; },
    image(token: Tokens.Image) { return `<img src="${image(token.href)}" alt="${escape(token.text)}">`; },
    html(token: Tokens.HTML | Tokens.Tag) { return html(token.text); },
    // A scrolling block can be reached with the keyboard, so that it can be scrolled with it.
    // GitHub draws the Mermaid diagrams; here they are their own text, which says the same in words, and are labeled as that.
    code(token: Tokens.Code) { return `${token.lang === 'mermaid' ? '<p class="guide-diagram">Diagram, written as text:</p>' : ''}<pre tabindex="0"><code>${escape(token.text)}</code></pre>\n`; },
  } });
  // GitHub draws a quote that starts with [!WARNING] and the like as a labeled box.
  const text = marked.parser(tokens).replace(/<blockquote>\s*<p>\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*/g, (_, kind: string) =>
    `<blockquote class="guide-alert" data-kind="${kind.toLowerCase()}"><p class="guide-alert-title">${kind[0]}${kind.slice(1).toLowerCase()}</p><p>`);
  const parts = text.split('\u0000');
  return [
    ...images.map((path, index) => `import image${index} from ${JSON.stringify(`${path.replace(/\\/g, '/')}?url&no-inline`)};`),
    `export default [${parts.map((part, index) => index % 2 ? `image${part}` : JSON.stringify(part)).join(', ')}].join('');`,
  ].join('\n');
}

export function guides(): Plugin {
  return {
    name: 'rewindle-guides',
    // The dev server may read only the web folder unless it is told otherwise; the guides' pictures are in these two.
    config: () => ({ server: { fs: { allow: [dirname(fileURLToPath(import.meta.url)), resolve(REPOSITORY, 'docs/images'), resolve(REPOSITORY, 'brand')] } } }),
    resolveId: id => id === 'virtual:guides' || id.startsWith('virtual:guide/') ? `\0${id}` : undefined,
    load(id) {
      if (id === '\0virtual:guides') {
        for (const guide of ALL) this.addWatchFile(resolve(REPOSITORY, guide.file));
        return `export default [${GUIDES.map(group => `{ title: ${JSON.stringify(group.title)}, guides: [${group.guides.map(guide =>
          `{ ...${JSON.stringify({ id: guide.id, title: guide.title, about: guide.about, headings: parse(guide).headings })}, load: () => import('virtual:guide/${guide.id}').then(module => module.default) }`).join(',\n')}] }`).join(',\n')}];`;
      }
      if (!id.startsWith('\0virtual:guide/')) return undefined;
      const guide = ALL.find(item => item.id === id.slice('\0virtual:guide/'.length));
      if (!guide) throw new Error(`There is no guide called ${id}.`);
      this.addWatchFile(resolve(REPOSITORY, guide.file));
      return render(guide, message => this.warn(message));
    },
  };
}
