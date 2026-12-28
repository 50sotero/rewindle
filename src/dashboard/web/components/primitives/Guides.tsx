import { memo, useEffect, useLayoutEffect, useRef, useState, type MouseEvent } from 'react';
import { ArrowLeft, BookOpen, ChevronRight, Search, X } from 'lucide-react';
import groups, { type Guide } from 'virtual:guides';
import { Button } from '@/components/atoms/Button';

/** What is open, kept by the app so that leaving the page and coming back finds it again: the guides gone through, the last one shown. */
export type GuidesView = { query: string; trail: { id: string; top: number }[]; listTop: number };
export const emptyGuidesView = (): GuidesView => ({ query: '', trail: [], listTop: 0 });

const byId = new Map(groups.flatMap(group => group.guides).map(guide => [guide.id, guide]));
// A guide that was read before is there at once, so going back to it can also go back to the same place in it.
const loaded = new Map<string, string>();

// Its own component, so the state the host sends every second never touches the text (a selection or an opened section stays as it is).
const GuideText = memo(function GuideText({ html }: { html: string }) {
  // The HTML is made from the repository's own files when the app is built (guides.plugin.ts); nothing a person or a backup supplies reaches it.
  return <div className="guide-text" dangerouslySetInnerHTML={{ __html: html }} />;
});

function GuideReader({ guide, back, backLabel, open, copyLink, startAt }: {
  guide: Guide; back: () => void; backLabel: string; open: (id: string, anchor: string) => void; copyLink: (url: string) => void; startAt: { top: number; anchor: string };
}) {
  const [html, setHtml] = useState(() => loaded.get(guide.id) ?? null);
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const root = useRef<HTMLElement>(null), title = useRef<HTMLHeadingElement>(null);
  const placed = useRef(false);
  useEffect(() => {
    if (html !== null) return;
    let current = true;
    setFailed(false);
    guide.load().then(text => { loaded.set(guide.id, text); if (current) setHtml(text); }, () => { if (current) setFailed(true); });
    return () => { current = false; };
  }, [attempt, guide, html]);
  const goTo = (anchor: string) => {
    const heading = document.getElementById(`guide-${anchor}`);
    if (!heading || !root.current?.contains(heading)) return false;
    heading.scrollIntoView({ block: 'start' });
    heading.focus({ preventScroll: true });
    return true;
  };
  useLayoutEffect(() => {
    if (html === null || placed.current) return;
    placed.current = true;
    if (startAt.anchor && goTo(startAt.anchor)) return;
    title.current?.focus({ preventScroll: true });
    root.current?.closest('.page-scroll')?.scrollTo({ top: startAt.top });
  }, [html, startAt]);
  const follow = (event: MouseEvent) => {
    const link = event.target instanceof Element ? event.target.closest('a') : null;
    if (!link) return;
    event.preventDefault();
    const { guide: id, anchor = '', copy } = link.dataset;
    if (copy) copyLink(copy);
    else if (id && id !== guide.id) open(id, anchor);
    else if (anchor) goTo(anchor);
    else root.current?.closest('.page-scroll')?.scrollTo({ top: 0 });
  };
  const sections = guide.headings.filter(heading => heading.depth === 2);
  return <article ref={root} className="guide-reader" onClick={follow}>
    <div><Button size="sm" onClick={back}><ArrowLeft size={13} aria-hidden="true" />{backLabel}</Button></div>
    <div><h1 className="page-title" ref={title} tabIndex={-1}>{guide.title}</h1><p className="page-description">{guide.about}</p></div>
    {sections.length > 2 && <details className="surface guide-sections"><summary>On this page</summary>
      <ul>{sections.map(heading => <li key={heading.id}><a href={`#${heading.id}`} data-guide={guide.id} data-anchor={heading.id}>{heading.text}</a></li>)}</ul></details>}
    {html !== null ? <GuideText html={html} />
      : failed ? <div className="surface surface-pad guide-failed" role="alert"><p>This guide couldn’t be opened.</p><Button size="sm" onClick={() => setAttempt(attempt + 1)}>Try again</Button></div>
      : <p className="muted-copy" role="status">Opening the guide…</p>}
  </article>;
}

/** The guides and readmes that come with Rewindle: a list to choose from, and the one that is open. */
export default function Guides({ view, setView, copyLink }: { view: GuidesView; setView: (view: GuidesView) => void; copyLink: (url: string) => void }) {
  const root = useRef<HTMLDivElement>(null);
  const search = useRef<HTMLInputElement>(null);
  // Where the open guide starts: a heading that a link named, or the place it was left at.
  const [startAt, setStartAt] = useState({ top: 0, anchor: '' });
  const scroller = () => root.current?.closest('.page-scroll');
  const last = view.trail[view.trail.length - 1];
  const guide = last && byId.get(last.id);
  const open = (id: string, anchor = '') => {
    if (!byId.has(id)) return;
    const top = scroller()?.scrollTop ?? 0;
    setStartAt({ top: 0, anchor });
    setView(last ? { ...view, trail: [...view.trail.slice(0, -1), { ...last, top }, { id, top: 0 }] } : { ...view, listTop: top, trail: [{ id, top: 0 }] });
  };
  const back = () => {
    const trail = view.trail.slice(0, -1);
    setStartAt({ top: trail[trail.length - 1]?.top ?? 0, anchor: '' });
    setView({ ...view, trail });
  };
  // Back in the list, at the place it was left and with the focus on the guide that was open.
  const cameFrom = useRef<string | null>(null);
  useLayoutEffect(() => {
    if (last) { cameFrom.current = view.trail[0].id; return; }
    if (!cameFrom.current) return;
    scroller()?.scrollTo({ top: view.listTop });
    root.current?.querySelector<HTMLElement>(`[data-open="${cameFrom.current}"]`)?.focus({ preventScroll: true });
    cameFrom.current = null;
  }, [last, view]);
  if (guide) {
    const previous = view.trail.length > 1 ? byId.get(view.trail[view.trail.length - 2].id) : undefined;
    return <div ref={root}><GuideReader key={`${view.trail.length}:${guide.id}`} guide={guide} back={back} backLabel={previous ? `Back to ${previous.title}` : 'All guides'} open={open} copyLink={copyLink} startAt={startAt} /></div>;
  }
  const words = view.query.trim().toLowerCase().split(/\s+/).filter(Boolean);
  const matches = (text: string) => words.every(word => text.toLowerCase().includes(word));
  const shown = groups.map(group => ({ ...group, guides: group.guides.map(item => ({ item,
    sections: words.length ? item.headings.filter(heading => matches(heading.text)) : [] }))
    .filter(({ item, sections }) => !words.length || sections.length || matches(`${item.title} ${item.about}`)) })).filter(group => group.guides.length);
  const count = shown.reduce((total, group) => total + group.guides.length, 0);
  return <div ref={root} className="guide-list">
    <div className="section-head"><div><h1 className="page-title">Guides</h1><p className="page-description">Rewindle’s guides and readmes, here to read without an internet connection.</p></div>
      <div className="search-field"><Search size={14} aria-hidden="true" /><input ref={search} aria-label="Search guide titles and headings" placeholder="Search titles and headings" value={view.query}
        onChange={event => setView({ ...view, query: event.target.value })}
        onKeyDown={event => { if (event.key === 'Escape' && view.query) { event.preventDefault(); setView({ ...view, query: '' }); } }} />
        {view.query && <button type="button" aria-label="Clear search" onClick={() => { setView({ ...view, query: '' }); search.current?.focus(); }}><X size={13} /></button>}</div></div>
    <span className="sr-only" role="status">{words.length ? `${count} ${count === 1 ? 'guide' : 'guides'} found` : ''}</span>
    {shown.map(group => <section key={group.title}><h2 className="section-title">{group.title}</h2><ul className="surface guide-rows">
      {group.guides.map(({ item, sections }) => <li key={item.id}>
        <button type="button" className="guide-row" data-open={item.id} onClick={() => open(item.id)}><BookOpen size={16} aria-hidden="true" /><span><strong>{item.title}</strong><span>{item.about}</span></span><ChevronRight size={15} aria-hidden="true" /></button>
        {sections.length > 0 && <ul className="guide-matches">{sections.slice(0, 5).map(heading => <li key={heading.id}><button type="button" onClick={() => open(item.id, heading.id)}>{heading.text}</button></li>)}
          {sections.length > 5 && <li className="guide-more">and {sections.length - 5} more headings</li>}</ul>}
      </li>)}</ul></section>)}
    {!shown.length && <p className="muted-copy">No title or heading matches “{view.query.trim()}”.</p>}
  </div>;
}
