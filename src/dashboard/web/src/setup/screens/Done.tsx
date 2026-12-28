import { useState } from 'react';
import { motion } from 'motion/react';
import { BookOpen, Check, CalendarClock, CloudOff, KeyRound, Laptop, LayoutDashboard, PlayCircle } from 'lucide-react';
import { messageOf } from '../bridge';
import { keptSchedule, lowOnSpace } from '../contract';
import { driveRoot, formatBytes, formatTime, nextRunDay, plural } from '../format';
import { selectedPaths, selectedTotal, type Wizard } from '../useWizard';
import { copyPlace, type RecoveryState } from './Recovery';

/** The end: what is set up, when the first backup runs, what is still to do (an unsaved recovery key), and where to find Rewindle. */
export function Done({ wizard, recovery }: { wizard: Wizard; recovery: RecoveryState }) {
  const choices = wizard.choices!;
  const count = selectedPaths(choices).length;
  const locale = wizard.host?.locale;
  const result = wizard.operation?.result;
  const firstBackup = wizard.operation?.phases.find(phase => phase.phase === 'first_backup');
  const started = choices.startBackup && firstBackup?.state === 'completed' && !result?.warnings.some(warning => warning.code === 'first_backup_not_started');
  // The install asked for no first backup onto a drive short of space (runOperation): none would run until there is room.
  const full = lowOnSpace(wizard.validation.plan, choices.repository);
  const noAutostart = !!result?.warnings.some(warning => warning.code === 'dashboard_autostart_failed');
  // An update removes the nightly Google Drive check, and Setup schedules it again; when it couldn't, its own words say so.
  const driveCheck = result?.warnings.find(warning => warning.code === 'google_drive_check_not_scheduled');
  // The installer's own words name the PC whose backups this one took over. Review couldn't name it where the backup folder was
  // closed to this account.
  const otherPc = result?.warnings.find(warning => warning.code === 'backups_from_another_pc');
  // "Skip for now", or a copy that went to this PC's own drive or the backup drive, leaves the key where a lost PC or drive takes
  // it; this page is the last place to say so. Only backups that have a key can have one left unsaved: without a password there
  // is no key, the Recovery page was never shown, and an alarm about a key that doesn't exist would have no next step.
  const keyPath = result?.recoveryKeyPath ?? null;
  const cloud = choices.storageMode === 'google_drivefs_stream';
  const place = copyPlace(recovery.savedTo, wizard.base?.environment.volumes ?? [], driveRoot(choices.repository) || choices.driveRoot);
  const keyUnsaved = wizard.recoveryNeeded && !!keyPath && !recovery.acknowledged && (!recovery.savedTo || place === 'this-pc' || place === 'with-backups');
  const noPassword = wizard.access === 'no_password';
  const total = selectedTotal(choices, wizard.sizes);
  // An earlier installation's days, pause and catch-up choice are kept by the installer.
  const kept = keptSchedule(wizard.base);
  const paused = kept?.enabled === false;
  const when = `${nextRunDay(choices.schedule, kept?.days)} at ${formatTime(choices.schedule, locale)}`;
  const reduced = wizard.theme?.reducedMotion;
  const [keyError, setKeyError] = useState<string | null>(null);

  return (
    <div className="screen-stack done">
      <div className="done-hero">
        <motion.span className="done-emblem" initial={reduced ? false : { scale: 0.6, opacity: 0 }} animate={{ scale: 1, opacity: 1 }}
          transition={{ type: 'spring', stiffness: 380, damping: 22, delay: 0.05 }}>
          <Check size={30} strokeWidth={3} aria-hidden="true" />
        </motion.span>
        {/* "Set up to protect", not "protecting": until the first backup has finished, nothing has been copied yet. */}
        <p className="done-headline">Rewindle is set up to protect {plural(count, 'folder', 'folders')}.</p>
      </div>

      <ul className="done-facts">
        {keyUnsaved && (
          <li>
            <span className="point-icon is-warning"><KeyRound size={18} aria-hidden="true" /></span>
            <span>
              {place === 'with-backups'
                ? <><strong>Your copy of the recovery key is with your backups.</strong> {cloud ? 'Anyone who gets into that Google Drive account could open them.' : 'Losing that drive loses both.'}</>
                : <><strong>Your recovery key is still only on this PC.</strong>{place === 'this-pc' && ' The copy you saved is on this PC’s own drive.'}</>}
              {' '}Copy <span className="inline-path">{keyPath}</span> to {place === 'with-backups' ? 'another' : 'a'} USB drive or a password manager soon.
              {place !== 'with-backups' && ' Without it, your backups can’t be opened if this PC is lost.'}
              {' '}<button type="button" className="text-link" onClick={() => { setKeyError(null); wizard.request('showRecoveryKey').catch(error => setKeyError(messageOf(error))); }}>Show in folder</button>
              {keyError && <span role="alert"> {keyError}</span>}
            </span>
          </li>
        )}
        {noPassword && (
          <li className="is-quiet"><span>Your backups have no password, so there is no recovery key to keep.</span></li>
        )}
        {otherPc && (
          <li>
            <span className="point-icon is-warning"><Laptop size={18} aria-hidden="true" /></span>
            <span>{otherPc.message}</span>
          </li>
        )}
        {driveCheck && (
          <li>
            <span className="point-icon is-warning"><CloudOff size={18} aria-hidden="true" /></span>
            <span>{driveCheck.message}</span>
          </li>
        )}
        <li>
          <span className="point-icon">{started ? <PlayCircle size={18} aria-hidden="true" /> : <CalendarClock size={18} aria-hidden="true" />}</span>
          <span>
            {paused ? <><strong>Automatic backups are paused, as before.</strong> No backup runs until you turn them on in Rewindle, under Settings › Edit schedule.</>
              : started ? <><strong>Your first backup has started.</strong> It copies everything once{total.measuring ? '' : ` (${formatBytes(total.bytes, locale)})`}, so a large library can take hours. You can keep using your PC, and closing this window doesn’t stop it. Open Rewindle to watch its progress.</>
              : full ? <><strong>Backups start once there is more free space on the backup drive.</strong> Make room there by removing other files (never anything inside the backup folder), then open Rewindle and choose Back up now, or wait for the run {when}.</>
              : choices.startBackup ? <><strong>Your first backup didn’t start on its own.</strong> It will run {when}, or open Rewindle and choose Back up now.</>
                : <><strong>Your first backup runs {when}.</strong> If your PC is off or asleep then, it {kept?.startWhenAvailable === false ? 'waits for the next scheduled time' : 'runs when you next sign in'}. To start sooner, open Rewindle and choose Back up now.</>}
          </span>
        </li>
        <li>
          <span className="point-icon"><LayoutDashboard size={18} aria-hidden="true" /></span>
          {noAutostart
            ? <span><strong>Rewindle won’t start with Windows by itself.</strong> Open it from the Start menu to see each backup and restore files.</span>
            : <span><strong>Rewindle starts with Windows</strong> and waits in the notification area. Open it from there or from the Start menu to see each backup and restore files.</span>}
        </li>
        <li>
          <span className="point-icon"><BookOpen size={18} aria-hidden="true" /></span>
          <span>New to Rewindle? <button type="button" className="text-link" onClick={() => wizard.openLink('readme')}>See how Rewindle works</button>: backups, checks and restores.</span>
        </li>
      </ul>
    </div>
  );
}
