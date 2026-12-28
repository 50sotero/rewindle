import { Check, Clapperboard, CloudOff, Download, FileText, Folder, FolderPlus, Image, Info, Monitor, Music, Star, X } from 'lucide-react';
import { useId, type ComponentType } from 'react';
import { Button } from '@/components/atoms/Button';
import { issuesFor, refusedAsLink, type KnownFolderKey } from '../contract';
import { folderName, formatBytes, formatCount, plural, samePath } from '../format';
import { Callout, IssueList, Spinner } from '../ui';
import { hasOnlineOnlyFiles, selectedTotal, type FolderChoice, type FolderSize, type Wizard } from '../useWizard';

const ICONS: Record<KnownFolderKey, ComponentType<{ size?: number; 'aria-hidden'?: boolean }>> = {
  Desktop: Monitor, Documents: FileText, Pictures: Image, Music, Videos: Clapperboard, Downloads: Download, Favorites: Star,
};

/** A folder's size as it is measured: a spinner, then the total. `compact` leaves out the number of files (it goes in the tooltip). */
function SizeLine({ size, exists, locale, compact }: { size?: FolderSize; exists: boolean; locale?: string; compact?: boolean }) {
  if (!exists) return <span className="size-line is-muted">Not on this PC</span>;
  if (!size) return <span className="size-line is-muted"><Spinner size={12} /> Measuring…</span>;
  if (size.error) return <span className="size-line is-muted">{size.error}</span>;
  return (
    <span className="size-line" title={`${plural(size.files, 'file', 'files')}${size.done ? '' : ' so far'}`}>
      {!size.done && <Spinner size={12} />}
      <span>{formatBytes(size.bytes, locale)}</span>
      {!compact && <><span className="size-dot" aria-hidden="true">·</span><span>{plural(size.files, 'file', 'files')}{!size.done && '…'}</span></>}
    </span>
  );
}

/** `note`, when given, says why the folder is not protected, in the place of its size. */
function FolderCard({ folder, size, note, onToggle, locale }: { folder: FolderChoice; size?: FolderSize; note?: string; onToggle: () => void; locale?: string }) {
  const Icon = folder.key ? ICONS[folder.key] : Folder;
  const name = folder.key ?? folderName(folder.path);
  const sizeId = useId();
  return (
    <button type="button" role="checkbox" aria-checked={folder.selected} disabled={!folder.exists}
      className="folder-card" data-selected={folder.selected} onClick={onToggle} title={folder.path}
      aria-label={name} aria-describedby={sizeId}>
      <span className="folder-card-icon"><Icon size={18} aria-hidden={true} /></span>
      <span className="folder-card-text">
        <strong>{name}</strong>
        <span id={sizeId}>{note ? <span className="size-line is-muted">{note}</span> : <SizeLine size={size} exists={folder.exists} locale={locale} compact />}</span>
      </span>
      <span className="check-box" aria-hidden="true">{folder.selected && <Check size={13} strokeWidth={3} />}</span>
    </button>
  );
}

/** Step 1: the folders to protect. Windows' own folders are cards; anything else is a row that can be removed. */
export function Folders({ wizard }: { wizard: Wizard }) {
  const choices = wizard.choices!;
  const locale = wizard.host?.locale;
  const known = choices.folders.filter(folder => !folder.custom);
  const custom = choices.folders.filter(folder => folder.custom);
  const total = selectedTotal(choices, wizard.sizes);
  const { errors, warnings } = issuesFor(wizard.validation.plan, 'sources');
  const sizeOf = (folder: FolderChoice) => wizard.sizes[folder.path.toLowerCase()];
  // A folder setup refuses as a link (a OneDrive folder is one) stays refused however its files are kept, so its finding below
  // is the advice, not the download steps.
  const refused = refusedAsLink(errors);
  const placeholders = choices.folders.filter(folder => folder.selected && hasOnlineOnlyFiles(sizeOf(folder)) && !refused.some(path => samePath(path, folder.path)));
  const checking = placeholders.some(folder => sizeOf(folder)?.placeholderPending);
  // A re-check that could not open every folder inside keeps the files it found before (see useWizard).
  const partlyChecked = !checking && placeholders.some(folder => { const size = sizeOf(folder); return !!size && size.done && (!!size.error || size.skippedFolders > 0); });
  const denied = choices.folders.filter(folder => folder.selected && (sizeOf(folder)?.skippedFolders ?? 0) > 0);
  const one = placeholders.length === 1;
  const placeholderNames = placeholders.map(folder => folder.key ?? folderName(folder.path)).join(', ');
  const onlineFiles = placeholders.reduce((sum, folder) => sum + (sizeOf(folder)?.placeholderFiles ?? 0), 0);
  const onlineBytes = placeholders.reduce((sum, folder) => sum + (sizeOf(folder)?.placeholderBytes ?? 0), 0);
  const selectedCount = choices.folders.filter(folder => folder.selected && folder.exists).length;
  // Folders OneDrive keeps are not among what Setup chooses, since Rewindle can't back them up: said first, and on their cards.
  const oneDrive = warnings.find(issue => issue.code === 'onedrive_folders_left_out');
  const keptByOneDrive = (folder: FolderChoice) => !!oneDrive && folder.exists && !folder.selected
    && !!wizard.base?.environment.knownFolders.some(item => item.key === folder.key && !item.defaultSelected);

  return (
    <div className="screen-stack">
      {oneDrive && (
        <Callout tone="warning" icon={<CloudOff size={16} aria-hidden="true" />} title="Not all your folders will be backed up">{oneDrive.message}</Callout>
      )}
      <section aria-labelledby="known-heading">
        <h2 id="known-heading" className="section-label">Your folders</h2>
        <div className="folder-grid">
          {known.map(folder => (
            <FolderCard key={folder.path} folder={folder} size={sizeOf(folder)} note={keptByOneDrive(folder) ? 'In OneDrive, not backed up' : undefined}
              locale={locale} onToggle={() => wizard.actions.toggleFolder(folder.path)} />
          ))}
        </div>
      </section>

      <section aria-labelledby="other-heading">
        <div className="section-row">
          <h2 id="other-heading" className="section-label">Other folders</h2>
          <Button size="sm" onClick={() => void wizard.actions.addFolder()}><FolderPlus size={14} aria-hidden="true" />Add a folder…</Button>
        </div>
        {custom.length === 0
          ? <p className="empty-line">Add any other folder you want to keep safe, like a projects folder or a photo archive on another drive.</p>
          : (
            <ul className="custom-list">
              {custom.map(folder => (
                <li key={folder.path} className="custom-row" data-selected={folder.selected}>
                  <button type="button" role="checkbox" aria-checked={folder.selected} disabled={!folder.exists} className="custom-toggle"
                    onClick={() => wizard.actions.toggleFolder(folder.path)} aria-label={`Protect ${folderName(folder.path)}`}>
                    <span className="check-box" aria-hidden="true">{folder.selected && <Check size={13} strokeWidth={3} />}</span>
                  </button>
                  <Folder size={18} className="custom-icon" aria-hidden="true" />
                  <span className="custom-text">
                    <strong>{folderName(folder.path)}</strong>
                    <span className="custom-path" title={folder.path}>{folder.path}</span>
                    {!folder.exists && <span className="custom-hint">If its drive isn’t connected, connect it, then choose Add a folder… to protect it again.</span>}
                  </span>
                  <SizeLine size={sizeOf(folder)} exists={folder.exists} locale={locale} />
                  <Button size="icon-sm" variant="quiet" aria-label={`Remove ${folderName(folder.path)}`} title="Remove" onClick={() => wizard.actions.removeFolder(folder.path)}>
                    <X size={14} aria-hidden="true" />
                  </Button>
                </li>
              ))}
            </ul>
          )}
        {wizard.notice?.screen === 'folders' && (
          <div role="alert"><Callout tone="error" title="That folder wasn’t added">{wizard.notice.text}</Callout></div>
        )}
      </section>

      {placeholders.length > 0 && (
        // Not just a warning: the installed backup service refuses a folder with online-only files on every backup, so setup waits
        // until they are on this PC (then Check again) or the folder is no longer protected. Windows 11 keeps OneDrive files
        // online-only by default, so this is the page a first-time user is most likely to be stopped on: it gives the steps, the size
        // to download, and the other way out.
        <div className="callout is-error" role="alert">
          <CloudOff size={16} aria-hidden="true" />
          <div className="callout-body">
            <strong className="callout-title">{checking ? 'Checking again…' : 'Some files are only in OneDrive, not on this PC'}</strong>
            <p>
              {placeholderNames} {one ? 'has' : 'have'} {plural(onlineFiles, 'file', 'files')} that {onlineFiles === 1 ? 'is' : 'are'} only in OneDrive{onlineBytes > 0 ? ` (about ${formatBytes(onlineBytes, locale)})` : ''}.
              {' '}Rewindle can only back up files that are stored on this PC.
              {partlyChecked && ' Setup couldn’t open every folder inside, so this count may be low.'}
            </p>
            <ol className="steps-list">
              <li>In File Explorer, right-click {one ? placeholderNames : 'each folder'} and choose <strong>Always keep on this device</strong>.</li>
              <li>Wait for the download to finish{onlineBytes > 0 ? `. It needs about ${formatBytes(onlineBytes, locale)} of free space on this PC` : ''}.</li>
              <li>Come back and choose <strong>Check again</strong>.</li>
            </ol>
            <p>Or leave {one ? 'it' : 'them'} out of your backups. Files that are only in OneDrive are already stored in your OneDrive account.</p>
          </div>
          <div className="issue-action issue-action-group">
            <Button size="sm" className="issue-action" disabled={checking} onClick={() => wizard.actions.recheckFolders(placeholders.map(folder => folder.path))}>Check again</Button>
            {placeholders.map(folder => {
              const name = folder.key ?? folderName(folder.path);
              return folder.custom
                ? <Button key={folder.path} size="sm" className="issue-action" onClick={() => wizard.actions.removeFolder(folder.path)}>Remove {name}</Button>
                : <Button key={folder.path} size="sm" className="issue-action" onClick={() => wizard.actions.toggleFolder(folder.path)}>Don’t protect {name}</Button>;
            })}
          </div>
        </div>
      )}
      {denied.length > 0 && (
        // Neutral, not a warning: setup measures without administrator rights, while the backup task runs with the highest
        // privileges of this account, so it can usually open these. If it can't either, its preflight stops each backup and says so.
        <p className="callout is-info">
          <Info size={16} aria-hidden="true" />
          <span>
            A few folders inside {denied.map(folder => folder.key ?? folderName(folder.path)).join(', ')} couldn’t be read just now, so the size shown may be a little low.
            {' '}That’s usually fine: if a file can’t be backed up, Rewindle tells you.
          </span>
        </p>
      )}

      <IssueList errors={errors} warnings={warnings.filter(warning => warning !== oneDrive && !(placeholders.length > 0 && warning.code.includes('placeholder')))}
        action={issue => {
          // A finding about one folder comes with the way out: take that folder off the list (or, for a Windows folder, untick it).
          const folder = issue.path ? choices.folders.find(item => samePath(item.path, issue.path as string)) : undefined;
          // An overlap with the backup location can also be settled by moving the location.
          const move = issue.code === 'source_overlaps_repository'
            ? <Button size="sm" className="issue-action" onClick={() => wizard.goTo('location')}>Choose another backup location</Button>
            : null;
          if (!folder || !folder.selected && folder.exists) return move;
          const name = folder.key ?? folderName(folder.path);
          const drop = folder.custom
            ? <Button size="sm" className="issue-action" onClick={() => wizard.actions.removeFolder(folder.path)}>Remove {name}</Button>
            : <Button size="sm" className="issue-action" onClick={() => wizard.actions.toggleFolder(folder.path)}>Don’t protect {name}</Button>;
          // A folder on a removable or non-NTFS drive can be kept by backing up without open-file snapshots, which the installer
          // supports. This page blocks Next while the finding stands, so the switch (also under Schedule > Advanced) is offered here.
          if (issue.code === 'source_vss_unsupported' && choices.vss) {
            return <div className="issue-action issue-action-group">{drop}<Button size="sm" className="issue-action" onClick={() => wizard.actions.setVss(false)}>Turn off open-file backup</Button></div>;
          }
          return move ? <div className="issue-action issue-action-group">{drop}{move}</div> : drop;
        }} />

      <p className="sr-only" role="status" aria-live="polite">
        {total.measuring ? '' : `${plural(selectedCount, 'folder', 'folders')} selected, ${formatBytes(total.bytes, locale)}, ${formatCount(total.files, locale)} files.`}
      </p>
    </div>
  );
}
