import { CalendarClock, Cloud, FolderCheck, HardDrive, LockKeyhole, LockKeyholeOpen, Pencil, PlayCircle } from 'lucide-react';
import type { ReactNode } from 'react';
import { Button } from '@/components/atoms/Button';
import { keptSchedule, lowOnSpace } from '../contract';
import { driveLetter, folderName, formatBytes, formatDays, formatTime, isWithin, keptConditions, nextRunDay, plural, samePath } from '../format';
import { Callout, IssueList, Spinner, Switch } from '../ui';
import { onlineOnlyPaths, selectedPaths, selectedTotal, setupCanTake, type Screen, type Wizard } from '../useWizard';
import { chosenVolume, driveName, EarlierBackups, FitCheck, holdsBackups, latestElsewhere } from './Location';

function Row({ icon, title, edit, onEdit, children }: { icon: ReactNode; title: string; edit: string; onEdit: () => void; children: ReactNode }) {
  return (
    <div className="review-row">
      <span className="review-icon">{icon}</span>
      <div className="review-body">
        <h2 className="review-title">{title}</h2>
        <div className="review-value">{children}</div>
      </div>
      <Button size="sm" variant="quiet" onClick={onEdit} aria-label={edit}><Pencil size={13} aria-hidden="true" />Edit</Button>
    </div>
  );
}

/**
 * The Password row's words: what the person picked when they are starting the backups, "the same" when the location already holds
 * backups (they keep the kind they have, and Edit goes to Location, where another place can be chosen), and a wait or a pointer back
 * while the installer has no answer for this location.
 */
function passwordRow(wizard: Wizard): { icon: ReactNode; value: string; edit: Screen } {
  const page = wizard.passwordPage;
  const open = <LockKeyholeOpen size={18} aria-hidden="true" />, closed = <LockKeyhole size={18} aria-hidden="true" />;
  switch (page.kind) {
    case 'kept': return { icon: page.access === 'no_password' ? open : closed, value: 'Same as your existing backups', edit: 'location' };
    case 'unavailable': return { icon: closed, value: 'Fix the backup location first.', edit: 'location' };
    case 'checking': return { icon: closed, value: 'Checking this location…', edit: 'password' };
    default:
      return wizard.choices!.repositoryAccess === 'no_password'
        ? { icon: open, value: 'No password. Anyone who can open the backup folder can restore your files.', edit: 'password' }
        : { icon: closed, value: 'Yes. You’ll get a recovery key to keep.', edit: 'password' };
  }
}

/** Step 6: every choice on one page, each with a way back to change it, and the one decision left: the first backup. */
export function Review({ wizard }: { wizard: Wizard }) {
  const choices = wizard.choices!;
  const environment = wizard.base!.environment;
  const locale = wizard.host?.locale;
  const plan = wizard.validation.plan;
  const total = selectedTotal(choices, wizard.sizes);
  const paths = selectedPaths(choices);
  const names = choices.folders.filter(folder => folder.selected && folder.exists).map(folder => folder.key ?? folderName(folder.path));
  const cloud = choices.storageMode === 'google_drivefs_stream';
  const volume = environment.volumes.find(item => samePath(item.root, choices.driveRoot));
  const go = (screen: Screen) => () => wizard.goTo(screen);
  const password = passwordRow(wizard);
  // Nothing backs up while the drive is short of space, so there is no first backup to ask for (runOperation sends none).
  const full = lowOnSpace(plan, choices.repository);
  // Every finding, the ones about a recovery key left behind only while the password choice makes them matter, and all of them for a
  // plan an install was refused with (reviewIssues, through the wizard: the footer's Install reads the same answer).
  const all = wizard.findings;
  // "The backup folder already holds a backup" is good news on a reinstall, so it is said as such rather than drawn as a warning.
  const earlier = all.warnings.some(warning => warning.code === 'repository_exists');
  // A folder measured after Protected folders was left can turn out to hold online-only files; Install waits for them too.
  const onlineOnly = onlineOnlyPaths(choices, wizard.sizes);
  // The days, pause and run conditions an earlier installation chose, which the installer keeps.
  const kept = keptSchedule(wizard.base);
  const paused = kept?.enabled === false;
  const conditions = keptConditions(kept);
  const days = formatDays(kept?.days);
  const when = `${days} at ${formatTime(choices.schedule, locale)}`;
  // Folders an earlier installation backed up that no chosen folder covers now.
  const dropped = (environment.existingInstall.previousChoices?.folders ?? []).filter(folder => !paths.some(path => isWithin(folder.path, path)));

  return (
    <div className="screen-stack">
      {wizard.notice?.screen === 'review' && <Callout tone="error" title="Nothing was installed">{wizard.notice.text}</Callout>}
      <div className="review-card">
        <Row icon={<FolderCheck size={18} aria-hidden="true" />} title="Protected folders" edit="Edit protected folders" onEdit={go('folders')}>
          <p className="review-main">
            {plural(paths.length, 'folder', 'folders')}
            <span className="review-dim"> · {total.measuring ? <><Spinner size={12} /> measuring</> : formatBytes(total.bytes, locale)}</span>
          </p>
          <ul className="chip-list" aria-label="Folders">
            {names.map((name, index) => <li key={`${name}${index}`} className="chip">{name}</li>)}
          </ul>
        </Row>
        <Row icon={cloud ? <Cloud size={18} aria-hidden="true" /> : <HardDrive size={18} aria-hidden="true" />} title="Backup location" edit="Edit the backup location" onEdit={go('location')}>
          <p className="review-main review-path">{choices.repository}</p>
          <p className="review-dim">
            {cloud ? 'Google Drive, uploaded by Google Drive for desktop'
              : volume ? `${driveName(volume)} · ${formatBytes(volume.freeBytes, locale)} free` : driveLetter(choices.driveRoot)}
          </p>
        </Row>
        <Row icon={password.icon} title="Password" edit="Edit the password choice" onEdit={go(password.edit)}>
          <p className="review-main">{password.value}</p>
        </Row>
        <Row icon={<CalendarClock size={18} aria-hidden="true" />} title="Automatic backups" edit="Edit automatic backups" onEdit={go('schedule')}>
          <p className="review-main">{paused ? `Paused, as before (${when})` : when[0].toUpperCase() + when.slice(1)}</p>
          {conditions.length > 0 && <p className="review-dim">Kept from before: {conditions.join(', ')}.</p>}
          <p className="review-dim">{choices.vss ? 'Includes files that are open' : 'Files that are open may be skipped'}</p>
        </Row>
      </div>

      <div className="review-card">
        <div className="review-row is-toggle">
          <span className="review-icon"><PlayCircle size={18} aria-hidden="true" /></span>
          <div className="review-body">
            <Switch checked={choices.startBackup && !full && !paused} disabled={full || paused} onChange={value => wizard.actions.setStartBackup(value)}
              label="Run my first backup right after setup"
              description={paused ? 'Automatic backups are paused, as before, so no backup runs until you turn them on in Rewindle, under Settings › Edit schedule.'
                : full ? 'Backups can’t run until there is more free space on the backup drive.' : choices.startBackup
                ? `The first one copies everything${total.measuring ? '' : ` (${formatBytes(total.bytes, locale)})`}, so it can take a while. It runs in the background while you use your PC.`
                : `The first backup will run ${nextRunDay(choices.schedule, kept?.days)} at ${formatTime(choices.schedule, locale)}, or you can start it from Rewindle.`} />
          </div>
        </div>
      </div>

      {onlineOnly.length > 0 && (
        <Callout tone="error" title="Some folders have online-only files">
          {onlineOnly.map(path => choices.folders.find(folder => samePath(folder.path, path))?.key ?? folderName(path)).join(', ')}{' '}
          {onlineOnly.length === 1 ? 'has' : 'have'} files that are only in the cloud, so backups of {onlineOnly.length === 1 ? 'it' : 'them'} would fail.{' '}
          <button type="button" className="text-link" onClick={go('folders')}>Go to Protected folders</button> to fix this.
        </Callout>
      )}
      {wizard.keptAbsent === 'empty' && !earlier && (
        <Callout tone="warning" title="Your earlier backups weren’t found">
          Setup can’t find them in <span className="inline-path">{wizard.keptRepository}</span>, so installing starts a new, empty backup.{' '}
          <button type="button" className="text-link" onClick={go('location')}>Go to Backup location</button> if you know where they are.
        </Callout>
      )}
      {latestElsewhere(wizard) && (
        <Callout tone="warning" title="These may not be your latest backups">
          Your latest ones were kept in <span className="inline-path">{wizard.keptRepository}</span>.{' '}
          <button type="button" className="text-link" onClick={go('location')}>Go to Backup location</button> to check.
        </Callout>
      )}
      {dropped.length > 0 && (
        <Callout tone="warning" title={dropped.length === 1 ? 'A folder you backed up before isn’t chosen' : 'Folders you backed up before aren’t chosen'}>
          New backups won’t include {dropped.map(folder => folder.exists ? folder.path : `${folder.path} (not on this PC)`).join(', ')}.{' '}
          {dropped.some(folder => !setupCanTake(folder.path)) && 'Setup can’t take a folder with a semicolon (;) in its name; add it in Rewindle after installing. '}
          {dropped.some(folder => setupCanTake(folder.path)) && (
            <><button type="button" className="text-link" onClick={go('folders')}>Go to Protected folders</button> to change that.</>
          )}
        </Callout>
      )}
      {/* Location says it too, but a person who clicked past it can still install onto a drive the folders won't fit on. */}
      <FitCheck bytes={total.bytes} measuring={total.measuring} volume={chosenVolume(environment, choices)} minimumFree={plan?.resolved.minimumFreeBytes ?? 0}
        cloud={cloud} locale={locale} onFolders={go('folders')} onlyShort existing={holdsBackups(wizard)} />
      <IssueList errors={all.errors} warnings={all.warnings.filter(warning => warning.code !== 'repository_exists')} />
      {earlier && <EarlierBackups wizard={wizard} />}
      {wizard.validation.error && <Callout tone="warning" title="Setup couldn’t check your choices">{wizard.validation.error} They will be checked again when you choose Install.</Callout>}
    </div>
  );
}
