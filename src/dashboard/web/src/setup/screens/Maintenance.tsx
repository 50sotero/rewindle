import { ArrowUpRight, Check, LayoutDashboard, RefreshCw, Trash2, TriangleAlert } from 'lucide-react';
import { Button } from '@/components/atoms/Button';
import { keptWords } from '../contract';
import { Callout, ShieldIcon } from '../ui';
import type { Wizard } from '../useWizard';

// A change the installed Rewindle started and has not finished, and how to finish it.
const UNFINISHED = {
  folders: { doing: 'changing your backup folders', finish: 'Open Rewindle and choose Repair interrupted folder change. In an earlier version, add or remove a folder instead.' },
  move: { doing: 'moving your backups', finish: 'Open Rewindle and choose Repair interrupted move.' },
  keys: { doing: 'changing your backup keys', finish: 'Open Rewindle, run the Recovery readiness check and choose Resume key rotation.' },
  settings: { doing: 'changing your backup settings', finish: 'Open Rewindle and let it finish.' },
};

/** When Rewindle is already installed: open it, set it up again, or remove it. */
export function Maintenance({ wizard, onReinstall, onUninstall, openDashboard }: {
  wizard: Wizard; onReinstall: () => void; onUninstall: () => void; openDashboard: () => void;
}) {
  const installed = wizard.base?.environment.existingInstall.rewindle;
  const setupVersion = wizard.host?.version ?? wizard.base?.environment.version ?? '';
  const legacy = wizard.base?.environment.existingInstall.legacyPersonalEdition;
  // What an uninstall keeps depends on the kind of backups: backups without a password have no recovery key to keep.
  const kept = keptWords(wizard.base?.environment.existingInstall.keptRepositoryAccess);
  const same = installed?.version && setupVersion && installed.version === setupVersion;
  // Both choices below need this account's own approval, so for a standard account they could only fail after the prompt.
  const account = wizard.base?.errors.find(issue => issue.code === 'account_not_administrator');
  // Windows still lists Rewindle (or its shortcut or tasks remain) but the program folder is gone: the installer reports the
  // program folder as `already_installed` only when it exists. Uninstall clears such leftovers, so the choices below still work.
  const leftoversOnly = !!installed && !(wizard.base?.errors ?? []).some(issue => issue.code === 'already_installed');
  const unfinished = wizard.base?.environment.existingInstall.unfinishedChange;
  const previous = wizard.base?.environment.existingInstall.previousChoices;
  const busy = !!wizard.checkingReinstall;
  return (
    <div className="screen-stack">
      {leftoversOnly ? (
        <div className="installed-card">
          <span className="installed-emblem is-warning"><TriangleAlert size={20} aria-hidden="true" /></span>
          <div className="installed-text">
            <strong>Rewindle’s program files are missing</strong>
            <span>Windows still lists Rewindle, but its program files are gone. Uninstall removes what was left behind, so setup can run again.</span>
          </div>
        </div>
      ) : (
        <div className="installed-card">
          <span className="installed-emblem"><Check size={20} strokeWidth={3} aria-hidden="true" /></span>
          <div className="installed-text">
            <strong>Rewindle{installed?.version ? ` ${installed.version}` : ''} is installed</strong>
            {/* No folder path here: it is the program's internal folder, which a home user has no use for and which carries an old name. */}
            <span>{same ? 'This is the same version as this setup.' : installed?.version && setupVersion ? `This setup has version ${setupVersion}.` : 'It is installed on this PC.'}</span>
          </div>
          <Button variant="primary" className="setup-button" onClick={openDashboard}><LayoutDashboard size={15} aria-hidden="true" />Open Rewindle<ArrowUpRight size={14} aria-hidden="true" /></Button>
        </div>
      )}

      {account && (
        <Callout tone="warning" icon={<TriangleAlert size={18} aria-hidden="true" />} title="This account can’t change the installation">
          {account.message}
        </Callout>
      )}

      {unfinished && (
        <Callout tone="warning" title={`Rewindle hasn’t finished ${UNFINISHED[unfinished].doing}`}>
          {UNFINISHED[unfinished].finish} Then run Setup again. If it can’t finish, remove Rewindle from Settings › Apps › Installed apps,
          then run Setup again, which sets the unfinished change aside.
        </Callout>
      )}
      {wizard.notice?.screen === 'maintenance' && (
        <div role="alert">
          <Callout tone="error" title="Setup didn’t go ahead">It checked first and couldn’t set Rewindle up again right now. {wizard.notice.text}</Callout>
        </div>
      )}

      <div className="choice-list">
        <button type="button" className="choice" onClick={onReinstall} disabled={!!account || !!unfinished || busy}>
          <span className="choice-icon"><RefreshCw size={18} aria-hidden="true" /></span>
          <span className="choice-text">
            <strong>Reinstall or repair <ShieldIcon size={13} /></strong>
            <span role="status">{busy ? 'Checking first that Setup can install again…'
              : `Remove the app, then go through the setup steps again. ${kept}; your folders and schedule ${previous ? 'are filled in as they are now' : 'start from the suggestions'}.`}</span>
          </span>
        </button>
        <button type="button" className="choice" onClick={onUninstall} disabled={!!account || !!unfinished || busy}>
          <span className="choice-icon is-danger"><Trash2 size={18} aria-hidden="true" /></span>
          <span className="choice-text">
            <strong>Uninstall <ShieldIcon size={13} /></strong>
            <span>Remove the Rewindle app and its scheduled backups. {kept}.</span>
          </span>
        </button>
      </div>

      {legacy && (
        <Callout tone="info" icon={<TriangleAlert size={18} aria-hidden="true" />} title="The earlier personal edition is installed too">
          Setup doesn’t change it, whatever you choose here.
        </Callout>
      )}
    </div>
  );
}
