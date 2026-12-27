import { useId, useState } from 'react';
import { motion } from 'motion/react';
import { Check, CircleAlert, CircleCheck, Folder, FolderPlus, Info, LockKeyhole, Search, TriangleAlert, X } from 'lucide-react';
import { Button } from '@/components/atoms/Button';
import { ValuePill } from '@/components/atoms/ValuePill';
import LoadingState from '@/components/primitives/LoadingState';
import type { CommandName, DashboardState, SourceState } from '@/src/native-types';
import { reinstallAdvice } from '@/src/protectionTone';
import { usePendingCommand } from '@/src/pendingCommands';

export type FolderView = { query: string; unavailable: boolean };
type Send = (command: CommandName, payload?: Record<string, string | boolean>) => void;

const noticeIcons = { info: Info, success: CircleCheck, warning: TriangleAlert, error: CircleAlert };

// A handful of folders is read at a glance. Past this many the list gets a search box and the Unavailable filter.
const TOOLBAR_FROM_FOLDERS = 8;

// What is left out of one folder, and the way to leave something else out. The list shows whenever it has anything in it, so
// nothing is left out of the backups without its folder saying so.
function LeftOut({ source, send }: { source: SourceState; send: Send }) {
  const [choosing, setChoosing] = useState(false);
  const pending = usePendingCommand();
  const leftOut = source.leftOut ?? [];
  const enabled = !!source.canLeaveOut && !pending('leaveOut') && !pending('includeAgain');
  const choose = (kind: 'folder' | 'file') => { setChoosing(false); send('leaveOut', { path: source.path, kind }); };
  return <div className="left-out">
    {leftOut.length > 0 && <>
      <small className="left-out-title">Left out of future backups</small>
      <ul aria-label={`Left out of ${source.name}`}>{leftOut.map(item => <li key={item.path}>
        <span title={item.path}>{item.relative}</span>
        <Button size="xs" variant="quiet" disabled={!enabled} aria-label={`Include ${item.relative} again`} title="Back this up again, starting with your next backup."
          onClick={() => send('includeAgain', { path: item.path })}>Include again</Button>
      </li>)}</ul>
    </>}
    {/* A folder that cannot be found has nothing to choose from; its list above can still be changed. */}
    {source.exists && <div className="left-out-add">
      <Button size="xs" variant="quiet" disabled={!enabled} aria-expanded={choosing && enabled} aria-label={`Leave something out of ${source.name}`}
        title="Choose a folder or file in here that you don’t want backed up." onClick={() => setChoosing(!choosing)}>Leave something out…</Button>
      {choosing && enabled && <>
        <Button size="xs" onClick={() => choose('folder')}>Choose a folder…</Button>
        <Button size="xs" onClick={() => choose('file')}>Choose a file…</Button>
      </>}
    </div>}
  </div>;
}

// `lockReason` is the page-level sentence that already explains why changes are paused (a running
// backup, a repair, the sample data). When it is set, the folder controls keep their own reason for
// assistive technology and as a tooltip instead of repeating it on screen.
export default function ProtectedFolders({ state, send, view, setView, lockReason = '' }: {
  state: DashboardState; send: Send; view: FolderView; setView: (value: FolderView) => void; lockReason?: string;
}) {
  const noteId = useId();
  // A press that is still waiting for the host's answer keeps its button off, so a double-click never asks twice (see oneShot.ts).
  const pending = usePendingCommand();
  // The list is empty because the configuration could not be read, not because nothing is protected.
  const unreadable = !state.sources.length && !!state.setup?.problem;
  const missing = state.sources.filter(source => !source.exists);
  const unavailable = missing.length;
  // Folders on a drive other than the one they were protected on (replaced or reformatted), which backups refuse.
  const moved = state.sources.filter(source => source.driveChanged);
  const legacy = state.setup?.engineProfile === 'legacy';
  const leftOutNames = state.namesLeftOut;
  // The last folder of the person's own can't be removed: a different one has to be added first.
  const userFolders = state.sources.filter(source => !source.isCanary);
  const onlyFolder = userFolders.length === 1;
  const allGone = userFolders.length > 0 && userFolders.every(source => !source.exists);
  const filtered = !!view.query.trim() || view.unavailable;
  // The toolbar is for a long list. A filter that is already on keeps it, so the filter can be turned off again, and a short list's
  // missing folders are called out by the note below, which also turns the Unavailable filter on.
  const showToolbar = state.sources.length > TOOLBAR_FROM_FOLDERS || filtered;
  // The folder that holds the restore test file is required, so it is the one folder that cannot be taken out of the backup as the way to stop the warning.
  const removable = missing.every(source => !source.isCanary);
  const one = unavailable === 1;
  const sources = state.sources.filter(source => (!view.unavailable || !source.exists) && `${source.name} ${source.path}`.toLowerCase().includes(view.query.trim().toLowerCase()));
  const operation = state.sourceOperation;
  const notice = state.sourceNotice ?? null;
  const NoticeIcon = notice ? noticeIcons[notice.tone] ?? Info : Info;
  // The inline operation card belongs to adding a folder. A removal has no stage of its own: it only
  // marks the operation active while Windows approval and the change are pending.
  const stagedOperation = !['Idle', 'Succeeded'].includes(operation.stage);
  const waitingOnRemoval = operation.active && !stagedOperation;
  const addEnabled = !!state.actions.addSource?.enabled;
  // The host's own reason first, then the page-level sentence, then a plain fallback.
  const lockText = addEnabled ? '' : state.actions.addSource?.help || lockReason
    || (operation.active ? 'Another folder change is in progress.' : 'Folder changes are unavailable right now.');
  return <section className="protected-folders" aria-labelledby="protected-folders-title">
    <div className="section-toolbar"><div><h2 className="section-title" id="protected-folders-title">Protected folders <span className="count-badge">{state.sources.length} {state.sources.length === 1 ? 'folder' : 'folders'}</span></h2>
      <p className="muted-copy" style={{ margin: '5px 0 0' }}>Each location includes its files and subfolders, except what you leave out. Add more at any time.</p></div>
      <span title={lockText || undefined}><Button size="md" disabled={!addEnabled || pending('addSource')} aria-describedby={lockText ? noteId : undefined} title={state.actions.addSource?.help} onClick={() => send('addSource')}><FolderPlus size={15} />Add folder</Button></span>
    </div>
    {lockText && <p id={noteId} className={lockReason ? 'sr-only' : 'muted-copy folder-lock-note'}>{lockText}</p>}
    {showToolbar && <div className="folder-toolbar"><label className="search-field"><Search size={14} /><input aria-label="Search protected folders" placeholder="Find a folder or path…" value={view.query} onChange={event => setView({ ...view, query: event.target.value })} />
      {view.query && <button aria-label="Clear folder search" onClick={() => setView({ ...view, query: '' })}><X size={13} /></button>}</label>
      <div className="folder-filter-tabs" role="group" aria-label="Folder availability">
        <button aria-pressed={!view.unavailable} onClick={() => setView({ ...view, unavailable: false })}>All folders <span>{state.sources.length}</span></button>
        <button aria-pressed={view.unavailable} onClick={() => setView({ ...view, unavailable: true })}><CircleAlert size={12} />Unavailable <span>{unavailable}</span></button>
      </div>
      {filtered && <Button size="xs" variant="quiet" onClick={() => setView({ query: '', unavailable: false })}><X size={12} />Clear filters</Button>}
      <span className="muted-copy" role="status">{filtered ? `${sources.length} matching ${sources.length === 1 ? 'folder' : 'folders'}` : `${sources.length} ${sources.length === 1 ? 'folder' : 'folders'} in your backup`}</span>
    </div>}
    {/* The container is always present, so a folder that goes missing while the page is open is announced. A folder that cannot be found
        cannot be backed up, which the hero would otherwise not say and a small pill in the list only whispers. */}
    <div role="status">{unavailable > 0 && <div className="attention-note missing-folders">
      <strong><TriangleAlert size={14} className="inline mr-2" aria-hidden="true" />{one ? `${missing[0].name || missing[0].path} cannot be found` : `${unavailable} protected folders cannot be found`}</strong>
      <p>{removable ? (allGone ? `Reconnect the drive. To back up something else instead, add that folder first, then stop backing up ${one ? 'this one' : 'these'}.`
          : `Reconnect the drive, or stop backing up ${one ? 'this folder' : 'these folders'}.`)
        : `The restore test file is in ${one ? 'it' : 'one of them'}. ${reinstallAdvice(state)}${one ? '' : ' Reconnect the drive for the others, or stop backing them up.'}`}</p>
      {!view.unavailable && state.sources.length > 1 && <Button size="xs" onClick={() => setView({ ...view, unavailable: true })}>{one ? 'Show only this folder' : 'Show only these folders'}</Button>}
    </div>}</div>
    <div role="status">{moved.length > 0 && <div className="attention-note missing-folders">
      <strong><TriangleAlert size={14} className="inline mr-2" aria-hidden="true" />{moved.length === 1 ? `${moved[0].name || moved[0].path} is on a different drive than before` : `${moved.length} protected folders are on a different drive than before`}</strong>
      <p>The drive was replaced or reformatted, or another drive now has its letter, so backups can’t run. {legacy
        ? 'Plug the original drive back in, or remove the folder and add it again.'
        : 'If what is on it now is what you want backed up, choose This is the new drive. Otherwise plug the original drive back in.'}</p>
    </div>}</div>
    <div role="status">{(state.movedFolders ?? []).map(folder => <div className="attention-note missing-folders" key={folder.name}>
      <strong><TriangleAlert size={14} className="inline mr-2" aria-hidden="true" />Your {folder.name} folder has moved</strong>
      <p>Windows now keeps it in {folder.path}, but your backups still cover the old place, {folder.oldPath}, so new files saved in {folder.name} aren’t backed up. {folder.place === 'oneDrive'
        ? 'Rewindle can’t back up OneDrive folders yet. To back these files up, move the folder out of OneDrive.'
        : folder.place === 'network' ? 'Rewindle can’t back up folders on the network.'
        : folder.place === 'leftOut' ? 'The new place is in something you left out. To back it up, choose Include again for that under its protected folder.'
        : 'Choose Add folder to back up the new place too.'}</p>
      {folder.place === 'local' && <Button size="xs" disabled={!addEnabled || pending('addSource')} aria-describedby={lockText ? noteId : undefined} onClick={() => send('addSource')}><FolderPlus size={13} />Add folder</Button>}
    </div>)}</div>
    {/* The latest verified backup lacks these. Each is quoted, so that a space at the end of a name shows. */}
    <div role="status">{!!leftOutNames?.count && <div className="attention-note missing-folders">
      <strong><TriangleAlert size={14} className="inline mr-2" aria-hidden="true" />{leftOutNames.count === 1 ? 'A file or folder isn’t in your latest backup' : `${leftOutNames.count} files or folders aren’t in your latest backup`}</strong>
      <p>A name that ends in a dot or a space can’t be backed up: {leftOutNames.paths.map(path => `“${path}”`).join(', ')}{leftOutNames.count > leftOutNames.paths.length ? ` and ${leftOutNames.count - leftOutNames.paths.length} more` : ''}. Rename {leftOutNames.count === 1 ? 'it' : 'them'}, or leave out the folder {leftOutNames.count === 1 ? 'it is' : 'they are'} in with Leave something out…, then choose Back up now. If File Explorer won’t rename {leftOutNames.count === 1 ? 'it' : 'one'}, see Names that end in a dot or a space in README.md on Rewindle’s GitHub page.</p>
    </div>}</div>
    {state.sourceStatus && state.sourceStatus !== notice?.text && /missing|unavailable|cannot|failed/i.test(state.sourceStatus) && <p className="source-warning" role="alert">{state.sourceStatus}</p>}
    {!state.sourcePicker?.open && (stagedOperation || waitingOnRemoval) && <div className={operation.active ? 'operation-note' : 'attention-note'} role={operation.stage === 'Failed' ? 'alert' : 'status'}>
      <div>{operation.active ? <LoadingState label={(stagedOperation ? operation.message : notice?.text) || 'Updating protected folders'} variant="Orbit" /> : <><strong>{operation.stage === 'Cancelled' ? 'Folder change cancelled' : 'Adding the folder didn’t finish'}</strong><p>{operation.message}</p></>}
        {stagedOperation && operation.path && <p className="folder-full-path">{operation.path}</p>}</div>
      {stagedOperation && <div className="actions">{(['retrySourceChange', 'dismissSourceChange'] as const).map(command => state.actions[command]?.visible && <Button key={command} size="sm" disabled={!state.actions[command]?.enabled || pending(command)} onClick={() => send(command)}>{state.actions[command]?.label}</Button>)}</div>}
    </div>}
    {notice && !waitingOnRemoval && !state.sourcePicker?.open && <p className={`source-notice ${notice.tone}`} role={notice.tone === 'error' ? 'alert' : 'status'}><NoticeIcon size={14} aria-hidden="true" />{notice.text}</p>}
    {sources.length ? <div className="surface protected-folder-list" role="list" aria-label="Protected folder locations">{sources.map((source, i) => <motion.div role="listitem" className="protected-folder-row" key={source.path}
      initial={{ opacity: 0, y: state.reducedMotion ? 0 : 5 }} animate={{ opacity: 1, y: 0 }} transition={{ duration: state.reducedMotion ? 0 : .2, delay: state.reducedMotion ? 0 : Math.min(i * .02, .16) }}>
      <span className={`protected-folder-icon ${!source.exists ? 'is-unavailable' : ''}`}>{source.isCanary ? <LockKeyhole size={18} /> : <Folder size={19} />}</span>
      <div className="protected-folder-copy"><strong>{source.name}</strong><span title={source.path}>{source.path}</span>{source.isCanary && <small>Rewindle restores a small test file from this folder after every backup to prove recovery works. It can’t be removed.</small>}
        {!source.isCanary && onlyFolder && <small>This is your only folder, so it can’t be removed. To back up something else instead, add that folder first.</small>}
        {!source.isCanary && !source.leaveOutUnsupported && <LeftOut source={source} send={send} />}</div>
      {/* Only exceptions get a pill. Every folder in this list is included, so saying so on each row was noise. */}
      {!source.exists ? <ValuePill tone="orange">Unavailable</ValuePill> : source.driveChanged ? <ValuePill tone="orange">Different drive</ValuePill> : source.isCanary ? <ValuePill tone="accent">Required</ValuePill> : null}
      {source.driveChanged && !legacy && <span title={source.canAcceptDrive ? undefined : lockText || undefined}><Button size="sm" disabled={!source.canAcceptDrive || pending('acceptDrive')}
        aria-label={`This is the new drive for ${source.name}`} title={source.canAcceptDrive ? 'Back up the drive that is there now. You confirm first, and Windows asks for your permission.' : undefined}
        onClick={() => send('acceptDrive', { path: source.path })}>This is the new drive</Button></span>}
      {source.isCanary ? <span className="folder-row-lock" title="This folder holds the restore test file, so it can’t be removed"><LockKeyhole size={14} /></span>
        : <span title={source.canRemove ? undefined : lockText || undefined}><Button size="sm" variant="quiet" disabled={!source.canRemove || pending('removeSource')} aria-describedby={!source.canRemove && lockText ? noteId : undefined}
          aria-label={`Stop backing up ${source.name}`} title={source.canRemove ? 'Stop backing up this folder. Backups you already made are kept.' : undefined} onClick={() => send('removeSource', { path: source.path })}><X size={14} /><span className="folder-remove-label">Stop backing up</span></Button></span>}
    </motion.div>)}</div> : <div className="surface empty-state">
      {/* An empty list is only "no folders" when the configuration was read. When it could not be (setup.problem is set), the list is not
          presented as a plan with nothing in it; the host's reason is the note above, which is where a disabled control's reason goes. */}
      {state.sources.length > 0 && view.unavailable && !view.query.trim() ? <Check size={26} /> : unreadable ? <CircleAlert size={26} /> : <Folder size={26} />}<strong>{!state.sources.length ? (unreadable ? 'Protected folders unavailable' : 'Nothing is being backed up yet') : view.unavailable && !view.query.trim() ? 'All protected folders are available' : 'No matching folders'}</strong>
      <p>{!state.sources.length ? (unreadable ? 'Your folders appear here as soon as Rewindle can read the backup configuration.' : state.sourceStatus || 'Add the folders you want Rewindle to protect.') : view.unavailable && !view.query.trim() ? 'The Unavailable filter is on. Switch to All folders to see your backup scope.' : 'Try another folder name or clear your filters.'}</p>
      {!state.sources.length ? <span title={lockText || undefined}><Button size="sm" disabled={!addEnabled || pending('addSource')} aria-describedby={lockText ? noteId : undefined} onClick={() => send('addSource')}><FolderPlus size={13} />Add folder</Button></span> : <Button size="sm" onClick={() => setView({ query: '', unavailable: false })}>Show all folders</Button>}
    </div>}
    <p className="folder-list-footnote"><LockKeyhole size={12} />Changing what is backed up asks Windows for approval and doesn’t start a backup. Removing or leaving out a folder never deletes your files.</p>
  </section>;
}
