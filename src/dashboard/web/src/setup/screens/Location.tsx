import { Cloud, Disc3, FolderOpen, HardDrive, Info, Network, Usb } from 'lucide-react';
import { Button } from '@/components/atoms/Button';
import { ineligibleText, issuesFor, overlapIssues, planFor, recoveryKeyNeed, type PlanEnvironment, type PlanVolume } from '../contract';
import { driveLetter, driveRoot, formatBytes, isWithin, samePath } from '../format';
import { Callout, IssueList, SpaceBar, Spinner } from '../ui';
import { defaultRepositoryFor, keptPlace, recoveryKeyAsked, recoveryKeyOf, selectedPaths, selectedTotal, type Choices, type Wizard } from '../useWizard';
import { CircleCheck, TriangleAlert } from 'lucide-react';
import { RecoveryKeyEntry } from './RecoveryKeyEntry';

export const driveName = (volume: PlanVolume) => `${volume.label || (volume.driveType === 'removable' ? 'USB Drive' : 'Local Disk')} (${driveLetter(volume.root)})`;

function DriveIcon({ volume }: { volume: PlanVolume }) {
  const Icon = volume.driveType === 'removable' ? Usb : volume.driveType === 'cdrom' ? Disc3 : volume.driveType === 'network' ? Network : HardDrive;
  return <Icon size={20} aria-hidden="true" />;
}

function Badges({ volume, locale }: { volume: PlanVolume; locale?: string }) {
  return (
    <span className="badges">
      {/* A drive that can't be used shows no space bar, so its size is what tells two USB sticks apart. */}
      {!volume.eligible && volume.sizeBytes > 0 && <span className="badge">{formatBytes(volume.sizeBytes, locale)}</span>}
      {volume.recommended && volume.eligible && <span className="badge is-accent">Recommended</span>}
      {volume.isSystem ? <span className="badge is-warning">Windows drive</span>
        : volume.sameDiskAsSystem ? <span className="badge is-warning">Same disk as Windows</span> : null}
      {volume.driveType === 'removable' && <span className="badge">Removable</span>}
    </span>
  );
}

/** The drive the chosen backup location is on; for Google Drive, the drive Google Drive for desktop shows in Windows. */
export function chosenVolume(environment: PlanEnvironment, choices: Choices): PlanVolume | undefined {
  const myDrive = environment.drivefs.myDriveRoot;
  return choices.storageMode === 'google_drivefs_stream'
    ? environment.volumes.find(volume => !!myDrive && samePath(volume.root, myDrive.slice(0, 3)))
    : environment.volumes.find(volume => samePath(volume.root, choices.driveRoot));
}

/** Whether the installer says the folder chosen now already holds backups, which Setup then carries on with. */
export function holdsBackups(wizard: Wizard) {
  return !!planFor(wizard.validation.plan, wizard.choices?.repository ?? '')?.warnings.some(warning => warning.code === 'repository_exists');
}

/**
 * Whether the folder chosen now holds backups although the latest ones were kept in another. A move of the backup location
 * leaves the old copy behind, for one, and it has none of the days since.
 */
export function latestElsewhere(wizard: Wizard) {
  const kept = wizard.keptRepository;
  return !!kept && !samePath(wizard.choices!.repository, kept) && holdsBackups(wizard);
}

/**
 * Says that the chosen folder holds backups. Good news (a reinstall carries on with it), so it is not drawn as a warning. It
 * promises nothing while their recovery key is needed and not given, nor every earlier day while the latest are elsewhere.
 */
export function EarlierBackups({ wizard }: { wizard: Wizard }) {
  const choices = wizard.choices!;
  if (!recoveryKeyOf(choices) && (recoveryKeyAsked(choices) || recoveryKeyNeed(wizard.validation.plan, choices.repository) === 'required')) {
    return <Callout tone="info" icon={<Info size={16} aria-hidden="true" />} title="Backups found here" />;
  }
  if (latestElsewhere(wizard)) {
    return (
      <Callout tone="info" icon={<Info size={16} aria-hidden="true" />} title="Backups found here">
        Setup keeps them and carries on with them.
      </Callout>
    );
  }
  return (
    <Callout tone="success" icon={<CircleCheck size={16} aria-hidden="true" />} title="Your earlier backups are here">
      Setup keeps them and carries on, so every earlier day stays available to restore.
    </Callout>
  );
}

/** Step 2: where the backups are kept. Drives are radio cards; Google Drive for desktop is offered when it is running. */
export function Location({ wizard }: { wizard: Wizard }) {
  const choices = wizard.choices!;
  const environment = wizard.base!.environment;
  const locale = wizard.host?.locale;
  const plan = wizard.validation.plan;
  const minimumFree = plan?.resolved.minimumFreeBytes ?? 0;
  const total = selectedTotal(choices, wizard.sizes);
  const { errors, warnings } = issuesFor(plan, 'repository', 'storage_mode');
  const cloud = choices.storageMode === 'google_drivefs_stream';
  // A disc drive or a RAM disk is never a place for backups, so it is not listed; every other drive is, with the reason when it can't be used.
  const volumes = environment.volumes.filter(volume => volume.driveType !== 'cdrom' && volume.driveType !== 'ram');
  const chosen = chosenVolume(environment, choices);
  // A reinstall carries on with the backups an earlier copy kept, when they are still there (see keptPlace and keptAbsent).
  // Anywhere else, Setup starts a new, empty backup, which the person should hear before it happens, with the way back.
  const kept = wizard.keptRepository;
  const keptElsewhere = !!kept && !samePath(choices.repository, kept);
  const keptHere = !!kept && !wizard.keptAbsent && !!keptPlace(wizard.base!, kept);
  const keptMissing = wizard.keptAbsent || (keptElsewhere && !keptHere);
  const earlier = holdsBackups(wizard);
  const maybeOlder = latestElsewhere(wizard);
  // A drive short of space can't start backups, but ones already on it can still be connected. Only the installer's answer for a
  // folder says whether there are any, so such a drive can always be chosen: it then accepts them, or refuses a new backup there.
  const lowSpace = (volume: PlanVolume) => volume.ineligibleReason === 'low_free_space';
  const hasKept = (volume: PlanVolume) => keptHere && lowSpace(volume) && samePath(volume.root, driveRoot(kept!));
  const selectable = (volume: PlanVolume) => volume.eligible || lowSpace(volume);
  const anyEligible = volumes.some(volume => volume.eligible) || earlier || keptHere || environment.drivefs.detected;
  // A folder to protect that overlaps the backup location is a problem with this page too, not only with the folders.
  const overlaps = overlapIssues(plan);
  const suggestedRoot = cloud ? environment.drivefs.myDriveRoot : choices.driveRoot;
  const suggested = suggestedRoot ? defaultRepositoryFor(suggestedRoot, wizard.base) : '';
  const offerSuggested = !!suggested && !samePath(suggested, choices.repository)
    && !selectedPaths(choices).some(path => isWithin(suggested, path) || isWithin(path, suggested));
  const onSystemDisk = warnings.some(warning => warning.code === 'repository_on_system_disk');

  return (
    <div className="screen-stack">
      <div className="section-row drives-row">
        <span id="drives-label" className="section-label">Drives on this PC</span>
        <span className="refresh-inline">
          {wizard.refreshing && <Spinner size={12} />}
          {wizard.refreshNote && !wizard.refreshing && <span className="refresh-note" aria-hidden="true">{wizard.refreshNote}</span>}
          <button type="button" className="text-link" disabled={wizard.refreshing} onClick={() => void wizard.actions.refreshDrives()}
            title="Connected a drive just now? It shows up here after you look again.">Look for drives again</button>
          <span className="sr-only" role="status" aria-live="polite">{wizard.refreshNote ?? ''}</span>
        </span>
      </div>
      <fieldset className="drive-group" aria-labelledby="drives-label">
        {volumes.map(volume => {
          const selected = !cloud && samePath(volume.root, choices.driveRoot);
          const free = `${formatBytes(volume.freeBytes, locale)} free of ${formatBytes(volume.sizeBytes, locale)}`;
          const isDriveFs = environment.drivefs.detected && !!environment.drivefs.myDriveRoot && samePath(volume.root, environment.drivefs.myDriveRoot.slice(0, 3));
          return (
            <label key={volume.root} className="drive-card" data-selected={selected} data-disabled={!selectable(volume)}>
              <input type="radio" name="backup-drive" className="sr-only" checked={selected} disabled={!selectable(volume)}
                onChange={() => hasKept(volume) ? wizard.actions.chooseKeptRepository() : wizard.actions.chooseDrive(volume.root)} aria-describedby={`drive-${volume.root[0]}-detail`} />
              <span className="drive-icon"><DriveIcon volume={volume} /></span>
              <span className="drive-main">
                <span className="drive-title"><strong>{driveName(volume)}</strong><Badges volume={volume} locale={locale} /></span>
                {volume.eligible ? (
                  <>
                    <SpaceBar size={volume.sizeBytes} free={volume.freeBytes} adding={selected && !earlier ? total.bytes : 0} label={free} />
                    <span className="drive-meta" id={`drive-${volume.root[0]}-detail`}>{free}{volume.filesystem && volume.filesystem !== 'NTFS' ? ` · ${volume.filesystem}` : ''}</span>
                  </>
                ) : selectable(volume) ? (
                  <>
                    <SpaceBar size={volume.sizeBytes} free={volume.freeBytes} adding={0} label={free} />
                    <span className="drive-meta" id={`drive-${volume.root[0]}-detail`}>
                      {free} · low on space. {selected && earlier ? 'Your earlier backups are on this drive.' : 'Choose it only if your backups are already on it.'}
                    </span>
                  </>
                ) : (
                  <span className="drive-meta" id={`drive-${volume.root[0]}-detail`}>
                    {ineligibleText(volume)}
                    {/* A new USB drive is usually exFAT or FAT32: say how to fix it, and that it erases the drive. */}
                    {volume.ineligibleReason === 'not_ntfs' && !isDriveFs && (
                      <span className="drive-help">To use it, format it as NTFS: in File Explorer, right-click the drive, choose Format, and set File system to NTFS. Formatting erases everything on the drive, so copy off anything you need first.</span>
                    )}
                  </span>
                )}
              </span>
              <span className="radio-dot" aria-hidden="true" />
            </label>
          );
        })}
        {environment.drivefs.detected && environment.drivefs.myDriveRoot && (
          <>
            <p className="group-divider">Or keep them in the cloud</p>
            <label className="drive-card is-cloud" data-selected={cloud}>
              <input type="radio" name="backup-drive" className="sr-only" checked={cloud} onChange={() => wizard.actions.chooseDriveFs()} aria-describedby="drive-cloud-detail" />
              <span className="drive-icon"><Cloud size={20} aria-hidden="true" /></span>
              <span className="drive-main">
                <span className="drive-title"><strong>Google Drive</strong><span className="badges"><span className="badge">Off-site</span></span></span>
                <span className="drive-meta" id="drive-cloud-detail">
                  Backups go to your My Drive folder ({environment.drivefs.myDriveRoot}), and Google Drive for desktop uploads them, so a copy lives away from this PC. Keep it running and signed in, with at least 10 GB free on this PC for its cache.
                </span>
              </span>
              <span className="radio-dot" aria-hidden="true" />
            </label>
          </>
        )}
      </fieldset>

      {!anyEligible && (
        <Callout tone="error" title="No drive here can hold backups">
          Connect an external hard drive or SSD, then choose “Look for drives again”. A drive that is connected but greyed out above probably needs formatting as NTFS (Windows’ usual format), which erases it.
        </Callout>
      )}

      {choices.repository && (
        <div className="destination">
          <span className="destination-label">Backups will be saved in</span>
          <div className="destination-row">
            <FolderOpen size={18} aria-hidden="true" />
            <span className="destination-path" title={choices.repository}>{choices.repository}</span>
            <Button size="sm" onClick={() => void wizard.actions.browseRepository()}>Choose a different folder…</Button>
          </div>
        </div>
      )}

      {wizard.notice?.screen === 'location' && !wizard.notice.about && (
        <div role="alert"><Callout tone="error" title="That folder can’t be used">{wizard.notice.text}</Callout></div>
      )}

      <FitCheck bytes={total.bytes} measuring={total.measuring} volume={chosen} minimumFree={minimumFree} cloud={cloud} locale={locale} onFolders={() => wizard.goTo('folders')} existing={earlier} />

      {keptMissing && !earlier && (
        <div className="callout is-warning" role="status">
          <TriangleAlert size={16} aria-hidden="true" />
          {wizard.keptAbsent === 'full'
            ? <span>Setup can’t find your earlier backups in <span className="inline-path">{kept}</span>, and that drive is too full to start new ones. Connect the drive that holds them and choose Look for drives again, or {keptElsewhere ? 'Setup starts a new, empty backup in the location above' : 'choose another place for new backups'}.</span>
            : wizard.keptAbsent === 'empty'
            ? <span>Setup can’t find your earlier backups in <span className="inline-path">{kept}</span>. They may have been moved or deleted, or another drive may have that letter now. If you know where they are, connect that drive or choose their folder. Otherwise Setup starts a new, empty backup {keptElsewhere ? 'in the location above' : 'there'}.</span>
            : <span>Your earlier backups are at <span className="inline-path">{kept}</span>, but that drive isn’t available. Connect it and choose Look for drives again, or Setup starts a new, empty backup in the location above.</span>}
          <Button size="sm" className="issue-action" disabled={wizard.refreshing} onClick={() => void wizard.actions.refreshDrives()}>Look for drives again</Button>
        </div>
      )}
      {keptElsewhere && keptHere && !earlier && (
        <div className="callout is-warning" role="status">
          <TriangleAlert size={16} aria-hidden="true" />
          <span>Your earlier backups are in <span className="inline-path">{kept}</span>. If you choose this place instead, Setup starts a new backup from scratch. It copies all your folders again, so it needs room for a full copy, and Rewindle won’t show your earlier backups. They stay where they are.</span>
          <Button size="sm" className="issue-action" onClick={() => wizard.actions.chooseKeptRepository()}>Use my earlier backups</Button>
        </div>
      )}
      {maybeOlder && (
        <div className="callout is-warning" role="status">
          <TriangleAlert size={16} aria-hidden="true" />
          {keptHere
            ? <span>Your latest backups were kept in <span className="inline-path">{kept}</span>, so the ones in the location above may be older.</span>
            : wizard.keptAbsent
            ? <span>Setup can’t find your latest backups in <span className="inline-path">{kept}</span>, and the ones in the location above may be older. If you know where the latest ones are, connect that drive or choose their folder.</span>
            : <span>Your latest backups were kept in <span className="inline-path">{kept}</span>, but that drive isn’t available. Unless this is that drive under a new letter, the backups in the location above may be older. Connect it and choose Look for drives again.</span>}
          {keptHere
            ? <Button size="sm" className="issue-action" onClick={() => wizard.actions.chooseKeptRepository()}>Use my latest backups</Button>
            : <Button size="sm" className="issue-action" disabled={wizard.refreshing} onClick={() => void wizard.actions.refreshDrives()}>Look for drives again</Button>}
        </div>
      )}

      {/* "Already holds a backup" is said by EarlierBackups, below. */}
      <IssueList errors={[...errors, ...overlaps]} warnings={warnings.filter(warning => warning.code !== 'repository_exists')}
        action={issue => issue.code === 'repository_on_system_disk'
          ? <Button size="sm" className="issue-action" disabled={wizard.refreshing} onClick={() => void wizard.actions.refreshDrives()}>Look for drives again</Button>
          : issue.code === 'source_overlaps_repository' && offerSuggested
            ? <Button size="sm" className="issue-action" onClick={() => cloud ? wizard.actions.chooseDriveFs() : wizard.actions.chooseDrive(choices.driveRoot)}>Use the suggested folder</Button>
            : null} />
      {earlier && <EarlierBackups wizard={wizard} />}
      <RecoveryKeyEntry wizard={wizard} explained />

      {wizard.notice?.screen === 'location' && wizard.notice.about === 'recoveryKey' && (
        <div role="alert"><Callout tone="error" title="That recovery key can’t be used">{wizard.notice.text}</Callout></div>
      )}

      {!cloud && (
        <p className="fine-print">
          <Info size={14} aria-hidden="true" />
          <span>{onSystemDisk
            ? 'No spare drive? You can carry on, and move your backups to a separate drive later: in Rewindle, open Settings and choose Change location.'
            : 'A backup on a separate physical drive survives if the drive Windows runs from fails.'}</span>
        </p>
      )}
    </div>
  );
}

/** How the chosen folders compare with the room on the drive: good (under half of it), tight, or short. */
export function fitOf(bytes: number, volume: PlanVolume, minimumFree: number): 'good' | 'tight' | 'short' {
  const room = Math.max(0, volume.freeBytes - minimumFree);
  return bytes <= room / 2 ? 'good' : bytes <= room ? 'tight' : 'short';
}

/** `onlyShort` is for Review, which repeats the check only when the folders won't fit: a line of good news there would be noise.
 *  `existing`: the folder chosen already holds backups, so only new and changed files are added. */
export function FitCheck({ bytes, measuring, volume, minimumFree, cloud, locale, onFolders, onlyShort, existing }: {
  bytes: number; measuring: boolean; volume?: PlanVolume; minimumFree: number; cloud: boolean; locale?: string; onFolders?: () => void; onlyShort?: boolean; existing?: boolean;
}) {
  if (!volume) return null;
  const where = cloud ? 'Google Drive' : driveLetter(volume.root);
  if (existing) {
    // The folders' full size says nothing about what will be added; a nearly full drive is the installer's warning.
    return onlyShort || volume.freeBytes < minimumFree ? null
      : <p className="fit-line is-good"><CircleCheck size={16} aria-hidden="true" /><span>Only new and changed files are added to the backups already there, and {where} has {formatBytes(volume.freeBytes, locale)} free.</span></p>;
  }
  if (measuring) {
    return onlyShort ? null : <p className="fit-line"><Spinner size={14} /> Measuring your folders to check they fit on {where}…</p>;
  }
  const size = formatBytes(bytes, locale), free = formatBytes(volume.freeBytes, locale);
  const fit = fitOf(bytes, volume, minimumFree);
  if (fit === 'good') {
    return onlyShort ? null : <p className="fit-line is-good"><CircleCheck size={16} aria-hidden="true" /><span><strong>Plenty of room.</strong> Your folders take {size}, and {where} has {free} free.</span></p>;
  }
  if (fit === 'tight') {
    return onlyShort ? null : <p className="fit-line is-tight"><TriangleAlert size={16} aria-hidden="true" /><span><strong>It fits, but it’s tight.</strong> Your folders take {size}, and {where} has {free} free. Later backups add only what changed, but leave room to grow.</span></p>;
  }
  // Photos, videos and music hardly shrink, so "compressed" would promise room that isn't there; the way out is named, not just the problem.
  return (
    <p className="fit-line is-short"><TriangleAlert size={16} aria-hidden="true" />
      <span><strong>This probably won’t fit.</strong> Your folders take {size}, but {where} has {free} free{minimumFree > 0 ? ` (Rewindle keeps ${formatBytes(minimumFree, locale)} free)` : ''}. Photos, videos and music hardly shrink, so plan for about that much. Choose a bigger drive{onFolders ? <>, or <button type="button" className="text-link" onClick={onFolders}>protect fewer folders</button></> : ' or fewer folders'}.</span>
    </p>
  );
}
