import { useState, type FormEvent } from 'react';
import { Check, KeyRound } from 'lucide-react';
import { Button } from '@/components/atoms/Button';
import { recoveryKeyNeed } from '../contract';
import { recoveryKeyAsked, recoveryKeyOf, type Wizard } from '../useWizard';

/**
 * The recovery key of backups already in the chosen folder, for a PC that doesn't have their password: the file the person saved,
 * or its password typed or pasted. The host keeps it and the page gets back only the file's name. Draws nothing when the folder's
 * backups need no key, as far as the installer can tell and no install has asked for one. `explained`: the page lists the
 * installer's findings, so it need not say again what one of them says.
 */
export function RecoveryKeyEntry({ wizard, explained = false }: { wizard: Wizard; explained?: boolean }) {
  const choices = wizard.choices!;
  const planned = recoveryKeyNeed(wizard.validation.plan, choices.repository);
  const need = recoveryKeyAsked(choices) ? 'required' : planned;
  const given = recoveryKeyOf(choices);
  const [typing, setTyping] = useState(false);
  const [password, setPassword] = useState('');
  const [busy, setBusy] = useState(false);

  if (given) {
    return (
      <p className="fit-line is-good">
        <Check size={16} aria-hidden="true" />
        <span>
          <strong>Recovery key ready{given.name ? `: ${given.name}` : ''}.</strong> Setup checks that it opens these backups when it installs.{' '}
          <button type="button" className="text-link" onClick={() => void wizard.actions.setRecoveryKey('none')}>Remove it</button>
        </span>
      </p>
    );
  }
  if (need === null) return null;

  const choose = async () => {
    setBusy(true);
    try { await wizard.actions.setRecoveryKey('file'); } finally { setBusy(false); }
  };
  const use = async (event: FormEvent) => {
    event.preventDefault();
    if (!password.trim()) return;
    setBusy(true);
    try {
      if (await wizard.actions.setRecoveryKey('password', password)) { setPassword(''); setTyping(false); }
    } finally { setBusy(false); }
  };

  return (
    <div className="key-entry">
      {!(explained && planned === 'required') && (
        <p>
          <KeyRound size={16} aria-hidden="true" />
          <span>{need === 'required'
            ? 'To carry on with these backups, give Setup their recovery key: the file you saved when you set them up, or the password in it.'
            : 'If these backups have a password and were made on another PC, give Setup their recovery key: the file you saved then, or the password in it.'}</span>
        </p>
      )}
      <div className="callout-actions">
        <Button size="sm" disabled={busy} onClick={() => void choose()}>Choose the recovery key file…</Button>
        {!typing && <button type="button" className="text-link" onClick={() => setTyping(true)}>Type the password instead</button>}
      </div>
      {typing && (
        <form className="key-entry-form" onSubmit={event => void use(event)}>
          <label htmlFor="recovery-password">The password from your recovery key (after “Password:”)</label>
          <div>
            <input id="recovery-password" type="password" className="key-input" value={password} autoFocus autoComplete="off" spellCheck={false}
              onChange={event => setPassword(event.target.value)} />
            <Button size="sm" type="submit" disabled={busy || !password.trim()}>Use this password</Button>
          </div>
        </form>
      )}
    </div>
  );
}
