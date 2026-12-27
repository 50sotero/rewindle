// The wizard's state: what the person chose, what the installer said about it, the folder sizes the host measured, and the
// install or uninstall that is running. The screens only read it and call its actions.
import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  ContractError, INSTALL_PHASES, NO_PASSWORD_PHASE_TITLES, UNINSTALL_PHASES, accessToSend, asksForRecoveryKey, installAccess, isUnsupported,
  keptEntriesOf, keptGone, locationMayHaveChanged, lowOnSpace, parsePlan, parseProgressLine, passwordPageFor, planFor, plannedAccess, recoveryNeededFor,
  reinstallProblem, reviewIssues, keptSchedule,
  type InstallPlan, type InstallResult, type KnownFolderKey, type PasswordPage, type PlanInputs, type PlanVolume, type ProgressPhase,
  type RepositoryAccess, type StorageMode,
} from './contract';
import {
  bridge, BridgeError, messageOf, type HostEvent, type HostInfo, type MeasureUpdate, type Operation, type OperationFinished,
  type OperationStage, type ProjectLink, type ThemeInfo,
} from './bridge';
import { driveRoot, folderName, isUsablePath, isWithin, joinPath, samePath } from './format';

export type Screen =
  | 'loading' | 'hostError' | 'unsupported' | 'maintenance'
  | 'welcome' | 'folders' | 'location' | 'password' | 'schedule' | 'review'
  | 'installing' | 'recovery' | 'done' | 'uninstalling' | 'uninstalled';

/** Every step the person can move through, in order. The first six can be revisited until Install; stepsFor drops the ones an install does not have. */
export const STEPS: readonly { screen: Screen; label: string }[] = [
  { screen: 'welcome', label: 'Welcome' },
  { screen: 'folders', label: 'Protected folders' },
  { screen: 'location', label: 'Backup location' },
  { screen: 'password', label: 'Password' },
  { screen: 'schedule', label: 'Automatic backups' },
  { screen: 'review', label: 'Review' },
  { screen: 'installing', label: 'Install' },
  { screen: 'recovery', label: 'Recovery key' },
  { screen: 'done', label: 'Done' },
];
export const CHOICE_STEPS: readonly Screen[] = ['welcome', 'folders', 'location', 'password', 'schedule', 'review'];

/** The steps of this install: Recovery key only when there is a key to save (recoveryNeededFor). The rail, the compact bar and "Step N of M" all come from this list. */
export function stepsFor(recoveryNeeded: boolean): readonly { screen: Screen; label: string }[] {
  return recoveryNeeded ? STEPS : STEPS.filter(step => step.screen !== 'recovery');
}

/** A screen's number among those steps (counting from 1), or undefined for a screen that is not one of them. */
export function stepNumber(steps: readonly { screen: Screen }[], screen: Screen): number | undefined {
  const index = steps.findIndex(step => step.screen === screen);
  return index < 0 ? undefined : index + 1;
}

export interface FolderChoice { path: string; key: KnownFolderKey | null; selected: boolean; exists: boolean; custom: boolean }

export interface Choices {
  folders: FolderChoice[];
  storageMode: StorageMode;
  /** The drive the backups go to, "E:\" (empty for Google Drive). */
  driveRoot: string;
  repository: string;
  /** True once "Choose a different folder…" picked the folder; choosing a drive card again goes back to its default folder. */
  customRepository: boolean;
  schedule: string;
  vss: boolean;
  startBackup: boolean;
  /**
   * The person's pick on the Password page, for backups they are starting (default: a password, the recommended way). It is kept
   * when they change the location, is never part of a plan request (inputsOf leaves it out) and goes to the installer only through
   * accessToSend, at Install.
   */
  repositoryAccess: RepositoryAccess;
  /**
   * The recovery key given for the backups in `repository`, which the host keeps: `name` is the chosen file's, or null for a
   * password that was typed. It counts only while that folder is the chosen one (recoveryKeyOf).
   */
  recoveryKey?: { repository: string; name: string | null } | null;
  /**
   * The folder where an install last stopped asking for the recovery key (asksForRecoveryKey). The key is asked for there even when
   * the plan finds nothing to ask: this PC may have a saved password, of other backups.
   */
  recoveryKeyAskedFor?: string | null;
}

/** Whether an install asked for the recovery key of the backups in the folder chosen now. */
export const recoveryKeyAsked = (choices: Choices) => !!choices.recoveryKeyAskedFor && samePath(choices.recoveryKeyAskedFor, choices.repository);

/** The recovery key given for the folder chosen now, or null. */
export const recoveryKeyOf = (choices: Choices) =>
  choices.recoveryKey && samePath(choices.recoveryKey.repository, choices.repository) ? choices.recoveryKey : null;

export interface FolderSize {
  bytes: number; files: number; placeholderFiles: number; placeholderBytes: number; skippedFolders: number; done: boolean; error: string | null;
  /** A re-check of a folder that had online-only files is still running: its streamed counts start again from zero. */
  placeholderPending: boolean;
}

/**
 * Whether a folder holds online-only (cloud placeholder) files. The installed engine refuses such a folder on every backup
 * (cloud_placeholder_policy "strict"), so setup does not go on while one is chosen.
 */
// The folders reach the installer as one ';'-joined argument, which Setup keeps under this many characters so the command line
// stays within Windows' limit (InstallerContract.MaximumSourceListLength).
const MAX_SOURCE_LIST_LENGTH = 16384;
const SOURCE_LIST_TOO_LONG = 'Together, the protected folders’ paths would be too long for Windows to hand to the installer. Untick a folder, or choose one with a shorter path.';
const tooLongTogether = (paths: string[]) => paths.join(';').length > MAX_SOURCE_LIST_LENGTH;
// A folder with a semicolon in its name can't be in that list at all. The dashboard takes one, so an earlier installation may
// have backed it up.
export const setupCanTake = (path: string) => !path.includes(';');
const SEMICOLON_FOLDER = 'Setup can’t take a folder with a semicolon (;) in its name. Add it in Rewindle after installing.';

// The host measures at most this many folders per request (SetupBridge.MaximumMeasuredPaths); the wizard allows 64.
const MEASURE_BATCH = 32;

export const hasOnlineOnlyFiles = (size: FolderSize | undefined) => !!size && (size.placeholderFiles > 0 || size.placeholderPending);

/** The chosen folders that hold online-only files. */
export const onlineOnlyPaths = (choices: Choices, sizes: Record<string, FolderSize>) =>
  selectedPaths(choices).filter(path => hasOnlineOnlyFiles(sizes[path.toLowerCase()]));

export interface OperationState {
  operation: Operation;
  stage: OperationStage | 'finished';
  /** Every phase the installer reported, latest state of each, in the order they first appeared. */
  phases: ProgressPhase[];
  lines: string[];
  result: InstallResult | null;
  finished: OperationFinished | null;
  cancelling: boolean;
  /** Whether the person asked for the first backup (decides whether that phase is listed before it is reported). */
  startBackup: boolean;
  /** An uninstall that is the first half of a reinstall: when it succeeds, Setup goes on to the setup steps instead of ending. */
  reinstall: boolean;
  /** The mode the backups were chosen or recorded to have when the install started (null: not known until the installer looks). */
  access: RepositoryAccess | null;
}

export interface Validation {
  plan: InstallPlan | null; checking: boolean; error: string | null;
  /**
   * True while `plan` is the one an install was refused with (the host checks the choices once more before it starts, and stops on
   * errors). That plan was made with the pick the install carried, so Review lists every error of it (reviewIssues). A newer plan, or
   * another pick, ends it: it describes the choices as they were.
   */
  blocked: boolean;
}

/** A message shown on one page only. `about` sets apart what went wrong with the recovery key from the rest. */
export interface Notice { screen: Screen; text: string; about?: 'recoveryKey' }

// A parent folder of its own: the installer creates RecoveryTools beside the backup folder, so both stay inside <drive>\Rewindle.
const DEFAULT_FOLDER_NAME = 'Rewindle\\Backups';
const VALIDATE_AFTER_MS = 450;
const MAX_SOURCES = 64;

export const selectedPaths = (choices: Choices) => choices.folders.filter(folder => folder.selected && folder.exists).map(folder => folder.path);

export function inputsOf(choices: Choices, plan: InstallPlan | null): PlanInputs {
  const myDrive = plan?.environment.drivefs.myDriveRoot ?? undefined;
  return {
    repository: choices.repository,
    storageMode: choices.storageMode,
    ...(choices.storageMode === 'google_drivefs_stream' && myDrive ? { driveFsMyDriveRoot: myDrive } : {}),
    sources: selectedPaths(choices),
    schedule: choices.schedule,
    vss: choices.vss,
    ...(recoveryKeyOf(choices) ? { useRecoveryKey: true } : {}),
  };
}

/**
 * The folder a drive card stands for: "<drive>\Rewindle\Backups". (The installer's own suggestion, ResticBackups\Personal, is only
 * used to pick the drive; a reinstall goes back to the folder an earlier copy kept its backups in, see keptPlace.)
 */
export function defaultRepositoryFor(root: string, _plan: InstallPlan | null): string {
  return joinPath(root, DEFAULT_FOLDER_NAME);
}

export type LocationChoice = Pick<Choices, 'storageMode' | 'driveRoot' | 'repository' | 'customRepository'>;

/**
 * Where the backups an earlier copy kept can be carried on with on this PC now, or null when the drive that holds them isn't
 * here. Backups in Google Drive for desktop sit on a drive that is never an eligible local volume (DriveFS reports FAT32), so
 * they are recognized by the My Drive folder instead, as browseRepository does.
 */
export function keptPlace(plan: InstallPlan, kept: string): LocationChoice | null {
  const myDrive = plan.environment.drivefs.detected ? plan.environment.drivefs.myDriveRoot : null;
  if (myDrive && isWithin(kept, myDrive) && !samePath(kept, myDrive)) {
    return { storageMode: 'google_drivefs_stream', driveRoot: '', repository: kept, customRepository: true };
  }
  // A drive short of space still holds its backups: the installer connects them and warns (new ones it refuses there).
  const drive = plan.environment.volumes.find(volume => (volume.eligible || volume.ineligibleReason === 'low_free_space') && samePath(volume.root, driveRoot(kept)));
  return drive ? { storageMode: 'local_ntfs', driveRoot: drive.root, repository: kept, customRepository: true } : null;
}

function initialDrive(plan: InstallPlan): PlanVolume | undefined {
  const eligible = plan.environment.volumes.filter(volume => volume.eligible);
  const suggested = plan.defaults.repository ? driveRoot(plan.defaults.repository) : '';
  return eligible.find(volume => volume.recommended)
    ?? eligible.find(volume => samePath(volume.root, suggested))
    ?? eligible.find(volume => !volume.isSystem && !volume.sameDiskAsSystem)
    ?? eligible.find(volume => !volume.isSystem)
    ?? eligible[0];
}

function initialChoices(plan: InstallPlan, preferredRepository?: string): Choices {
  const defaults = plan.defaults.sources;
  // Setting Rewindle up again starts from what it backed up before, not from the suggestions.
  const previous = plan.environment.existingInstall.previousChoices;
  const backedUp = (path: string) => !!previous && previous.folders.some(folder => samePath(folder.path, path));
  const folders: FolderChoice[] = plan.environment.knownFolders.map(folder => ({
    path: folder.path, key: folder.key, exists: folder.exists, custom: false,
    selected: folder.exists && setupCanTake(folder.path) && (previous ? backedUp(folder.path) : folder.defaultSelected || defaults.some(path => samePath(path, folder.path))),
  }));
  for (const { path, exists } of previous?.folders ?? defaults.map(path => ({ path, exists: true }))) {
    if (!folders.some(folder => samePath(folder.path, path))) folders.push({ path, key: null, exists, custom: true, selected: exists && setupCanTake(path) });
  }
  // A reinstall carries on with the backups an earlier copy kept, when the drive that holds them is there.
  const keptLocation = preferredRepository ? keptPlace(plan, preferredRepository) : null;
  const drive = initialDrive(plan);
  const location: LocationChoice = keptLocation ?? {
    storageMode: 'local_ntfs', driveRoot: drive?.root ?? '', repository: drive ? defaultRepositoryFor(drive.root, plan) : '', customRepository: false,
  };
  return {
    folders: folders.slice(0, MAX_SOURCES), ...location,
    schedule: previous?.schedule ?? plan.defaults.schedule, vss: previous?.vss ?? true, startBackup: true, repositoryAccess: 'password',
  };
}

/** What a reinstall is checked with before anything is removed: what setup would propose, at the kept backup location. */
function reinstallInputs(plan: InstallPlan): PlanInputs {
  const kept = plan.environment.existingInstall.keptRepository ?? undefined;
  const inputs = inputsOf(initialChoices(plan, kept), plan);
  if (!kept || keptPlace(plan, kept)) return inputs;
  // The kept location is checked also when its drive isn't here, where setup would propose another.
  const myDrive = /^[A-Za-z]:\\My Drive(?=\\)/i.exec(kept)?.[0];
  return { ...inputs, repository: kept, ...(myDrive ? { storageMode: 'google_drivefs_stream' as const, driveFsMyDriveRoot: myDrive } : {}) };
}

function firstScreen(plan: InstallPlan): Screen {
  if (isUnsupported(plan)) return 'unsupported';
  if (plan.environment.existingInstall.rewindle) return 'maintenance';
  return 'welcome';
}

/** The measured total of the chosen folders, and whether every one of them has finished. */
export function selectedTotal(choices: Choices, sizes: Record<string, FolderSize>) {
  let bytes = 0, files = 0, placeholderFiles = 0, measuring = false;
  for (const path of selectedPaths(choices)) {
    const size = sizes[path.toLowerCase()];
    if (!size) { measuring = true; continue; }
    bytes += size.bytes; files += size.files; placeholderFiles += size.placeholderFiles;
    if (!size.done) measuring = true;
  }
  return { bytes, files, placeholderFiles, measuring };
}

/** Overall progress of an install, 0 to 1, from the phases' weights. */
export function operationProgress(operation: OperationState): number {
  if (operation.finished?.outcome === 'succeeded') return 1;
  const phases = listedPhases(operation);
  const total = phases.reduce((sum, phase) => sum + phase.weight, 0) || 1;
  const reached = phases.reduce((sum, phase) => sum + (phase.state === 'pending' ? 0 : phase.state === 'started' ? phase.weight / 2 : phase.weight), 0);
  return Math.min(0.99, reached / total);
}

/** The mode of the install `operation` is running or ran (see installAccess); null for an uninstall or while it is not known. */
export function accessOfOperation(operation: OperationState): RepositoryAccess | null {
  if (operation.operation !== 'install') return null;
  const credential = operation.phases.find(phase => phase.phase === 'credential')?.state ?? null;
  return installAccess(operation.result, credential, operation.access);
}

/** A phase's title in the wizard's words (the words for backups without a password when `access` says so), or the installer's own for a phase the wizard does not know. */
export function phaseTitle(kind: Operation, id: string, reported: string, access: RepositoryAccess | null = null): string {
  if (kind === 'install' && access === 'no_password' && Object.hasOwn(NO_PASSWORD_PHASE_TITLES, id)) return NO_PASSWORD_PHASE_TITLES[id];
  return (kind === 'uninstall' ? UNINSTALL_PHASES : INSTALL_PHASES).find(phase => phase.id === id)?.title ?? (reported || id);
}

export interface ListedPhase { id: string; title: string; state: ProgressPhase['state'] | 'pending'; detail: string | null; weight: number }

/** The phases to list: the installer's known ones (pending until reported), then any others it reported, in order. */
export function listedPhases(operation: OperationState): ListedPhase[] {
  const reported = new Map(operation.phases.map(phase => [phase.phase, phase]));
  const table = operation.operation === 'uninstall' ? UNINSTALL_PHASES : INSTALL_PHASES;
  const noPassword = accessOfOperation(operation) === 'no_password';
  const known = table
    .filter(phase => phase.id !== 'first_backup' || operation.startBackup || reported.has(phase.id))
    // The installer skips its password step for backups without a password: there is nothing to list for it (a failure would still be).
    .filter(phase => !(noPassword && phase.id === 'credential' && reported.get(phase.id)?.state !== 'failed'))
    .map(phase => {
      const report = reported.get(phase.id);
      // The wizard's own words for the phases it knows (the installer's titles say "repository" and "dashboard"); the installer's
      // title is used only for a phase this version does not know.
      return {
        id: phase.id, title: phaseTitle(operation.operation, phase.id, '', noPassword ? 'no_password' : null), state: report?.state ?? 'pending' as const,
        detail: report?.detail ?? null, weight: phase.weight,
      };
    });
  const extra = operation.phases.filter(phase => !table.some(known => known.id === phase.phase))
    .map(phase => ({ id: phase.phase, title: phase.title || phase.phase, state: phase.state, detail: phase.detail, weight: 4 }));
  return [...known, ...extra];
}

export function useWizard() {
  const [host, setHost] = useState<HostInfo | null>(null);
  const [theme, setTheme] = useState<ThemeInfo | null>(null);
  const [screen, setScreenState] = useState<Screen>('loading');
  const [furthest, setFurthest] = useState(0);
  const [base, setBase] = useState<InstallPlan | null>(null);
  const [hostError, setHostError] = useState<string | null>(null);
  const [choices, setChoices] = useState<Choices | null>(null);
  const [validation, setValidation] = useState<Validation>({ plan: null, checking: false, error: null, blocked: false });
  const [sizes, setSizes] = useState<Record<string, FolderSize>>({});
  const [operation, setOperation] = useState<OperationState | null>(null);
  // A message for one page: what went wrong with something the person just did there (or why the install did not start).
  const [notice, setNotice] = useState<Notice | null>(null);
  const [maintenance, setMaintenance] = useState(false);
  // Where an earlier copy kept its backups (null on a first install): the folder the removal half of a reinstall reported, or else
  // the one the installer found in the state an uninstall keeps. Location says when that drive is not there, or when another
  // place is chosen.
  const [keptRepository, setKeptRepository] = useState<string | null>(null);
  // Set once the installer, asked about that folder, found no backups in it (see keptGone): the folder is gone or emptied, or
  // another drive has that letter now. Setup then treats those backups as missing. The ref is true while that folder is chosen
  // only because Setup preselected it, until the installer has answered for it.
  const [keptAbsent, setKeptAbsent] = useState<ReturnType<typeof keptGone>>(null);
  const keptPreselected = useRef(false);
  const [refreshing, setRefreshing] = useState(false);
  const [refreshNote, setRefreshNote] = useState<string | null>(null);
  // Whether the time field on the Schedule page currently holds a valid time; choices.schedule keeps the last valid one.
  const [scheduleDraftValid, setScheduleDraftValid] = useState(true);
  // Bumped to ask the installer about the same choices again: after the drives were looked at again (a chosen drive may be gone), and
  // after an install that did not finish (it may have left backups at the location).
  const [revalidation, setRevalidation] = useState(0);
  const measureSequence = useRef(0);
  const planSequence = useRef(0);
  const measured = useRef(new Set<string>());
  // The measurement requests of this run of the wizard; updates from any other (an earlier run's, cancelled) are ignored.
  const activeMeasures = useRef(new Set<string>());
  // The newest measurement request for each folder: a re-check retires an earlier scan of the same folder that is still
  // running, so its late result can't overwrite the newer one.
  const latestMeasure = useRef(new Map<string, string>());
  // Set when the uninstall under way is the first half of a reinstall (read in the host's events, so a ref).
  const reinstalling = useRef(false);
  // True from a reinstall's removal until an install succeeds: backups are off meanwhile.
  const [removed, setRemoved] = useState(false);
  const [checkingReinstall, setCheckingReinstall] = useState(false);

  const setScreen = useCallback((next: Screen) => {
    setScreenState(next);
    const index = CHOICE_STEPS.indexOf(next);
    if (index >= 0) setFurthest(current => Math.max(current, index));
  }, []);

  // Events from the host: theme changes, folder sizes and installer progress.
  useEffect(() => bridge.subscribe((message: HostEvent) => {
    if (message.event === 'theme') setTheme(message.data);
    else if (message.event === 'measure') {
      const update: MeasureUpdate = message.data;
      if (!activeMeasures.current.has(update.request) || latestMeasure.current.get(update.path.toLowerCase()) !== update.request) return;
      setSizes(current => {
        const key = update.path.toLowerCase();
        const before = current[key];
        // A folder that had online-only files keeps counting as having them until a complete re-check shows otherwise: while
        // the re-check runs (its streamed count starts again from zero), and when it ends with an error or with folders it
        // could not open, since those may still hold online-only files.
        const hadOnlineOnly = !!before && (before.placeholderFiles > 0 || before.placeholderPending);
        const pending = !update.done && hadOnlineOnly;
        const incomplete = update.done && (!!update.error || update.skippedFolders > 0);
        const keep = hadOnlineOnly && (pending || incomplete);
        return { ...current, [key]: {
          bytes: update.bytes, files: update.files,
          placeholderFiles: keep ? Math.max(update.placeholderFiles, before!.placeholderFiles, 1) : update.placeholderFiles,
          placeholderBytes: keep ? Math.max(update.placeholderBytes, before!.placeholderBytes) : update.placeholderBytes,
          skippedFolders: update.skippedFolders, done: update.done, error: update.error, placeholderPending: pending,
        } };
      });
    } else if (message.event === 'operationStage') {
      setOperation(current => current && current.operation === message.data.operation ? { ...current, stage: message.data.stage, cancelling: false } : current);
    } else if (message.event === 'operationLine') {
      const parsed = parseProgressLine(message.data.line);
      setOperation(current => {
        if (!current || current.operation !== message.data.operation) return current;
        const lines = [...current.lines, message.data.raw].slice(-2000);
        if (!parsed) return { ...current, lines };
        if (parsed.kind === 'result') return { ...current, lines, result: parsed.result };
        const phases = current.phases.some(phase => phase.phase === parsed.phase.phase)
          ? current.phases.map(phase => phase.phase === parsed.phase.phase ? parsed.phase : phase)
          : [...current.phases, parsed.phase];
        return { ...current, lines, phases };
      });
    } else if (message.event === 'operationFinished') {
      const finished = message.data;
      setOperation(current => {
        if (!current || current.operation !== finished.operation) return current;
        let result = current.result;
        if (!result && finished.result) {
          const parsed = parseProgressLine(finished.result);
          if (parsed?.kind === 'result') result = parsed.result;
        }
        return { ...current, stage: 'finished', finished, result, cancelling: false };
      });
      if (finished.outcome === 'blocked' && finished.plan) {
        try {
          // The plan the host refused with: Review lists all of its errors until the plan is renewed or the pick changes.
          setValidation({ plan: parsePlan(finished.plan), checking: false, error: null, blocked: true });
        } catch { /* the review screen still shows the host's message */ }
        setNotice({ screen: 'review', text: finished.message || 'Setup found a problem with your choices. Nothing was changed.' });
        setScreen('review');
        setOperation(null);
      } else if (finished.outcome === 'succeeded' && finished.operation === 'uninstall') {
        const parsed = finished.result ? parseProgressLine(finished.result) : null;
        const removal = parsed?.kind === 'result' ? parsed.result : null;
        if (reinstalling.current) setRemoved(true);
        if (reinstalling.current && keptEntriesOf(removal).length > 0) {
          // The uninstaller kept a Start menu shortcut or Installed apps entry that wasn't provably Rewindle's, and a new setup
          // won't run over it: stop on the removal's page, which names what was kept and what to do about it.
          reinstalling.current = false;
          setScreen('uninstalled');
        } else if (reinstalling.current) {
          // The old copy is gone; ask the installer about this PC again (it reports no installation now) and start the steps.
          reinstalling.current = false;
          setOperation(null);
          void startRef.current(removal?.kept?.repository ?? undefined);
        } else {
          setScreen('uninstalled');
        }
      } else if (finished.operation === 'uninstall') {
        reinstalling.current = false;
      } else if (finished.outcome === 'succeeded') {
        setRemoved(false);
      }
    }
  }), [setScreen]);

  const measure = useCallback((paths: string[]) => {
    const fresh = paths.filter(path => !measured.current.has(path.toLowerCase()));
    if (fresh.length === 0) return;
    fresh.forEach(path => measured.current.add(path.toLowerCase()));
    for (let start = 0; start < fresh.length; start += MEASURE_BATCH) {
      const batch = fresh.slice(start, start + MEASURE_BATCH);
      const request = `m${++measureSequence.current}`;
      activeMeasures.current.add(request);
      for (const path of batch) latestMeasure.current.set(path.toLowerCase(), request);
      bridge.request('measureFolders', { request, paths: batch }).catch(() => {
        // Sizes are a convenience: a folder that cannot be measured just shows no size. Online-only files it was already found
        // to hold stay counted, though, because they keep setup from going on.
        setSizes(current => {
          const next = { ...current };
          for (const path of batch) {
            const key = path.toLowerCase();
            // A newer measurement of this folder has replaced this one.
            if (latestMeasure.current.get(key) !== request) continue;
            const before = current[key];
            const onlineOnly = !!before && (before.placeholderFiles > 0 || before.placeholderPending);
            next[key] = {
              bytes: before?.bytes ?? 0, files: before?.files ?? 0,
              placeholderFiles: onlineOnly ? Math.max(before!.placeholderFiles, 1) : 0, placeholderBytes: onlineOnly ? before!.placeholderBytes : 0,
              skippedFolders: before?.skippedFolders ?? 0, done: true, error: 'Size unavailable', placeholderPending: false,
            };
          }
          return next;
        });
      });
    }
  }, []);

  // The host skips what the installer's latest plans say stays left out of a continued backup plan. A folder measured before
  // a plan named one of those inside it (a plan covers the chosen folders only) is measured again.
  const leftOut = useRef<string[]>([]);

  const startRef = useRef<(preferredRepository?: string) => Promise<void>>(async () => undefined);
  const start = useCallback(async (preferredRepository?: string) => {
    setHostError(null);
    setScreenState('loading');
    try {
      const info = await bridge.request<HostInfo>('hello');
      setHost(info);
      setTheme(current => current ?? { dark: info.dark, highContrast: info.highContrast, reducedMotion: info.reducedMotion });
      const plan = parsePlan(await bridge.request('getPlan', { inputs: {} }));
      setBase(plan);
      // The removal this session ran read the folder from the installed configuration, so it comes first; a Setup started after a
      // separate uninstall (or closed between the two halves of a reinstall) has only what the installer found in the kept state.
      const kept = preferredRepository ?? plan.environment.existingInstall.keptRepository ?? undefined;
      const initial = initialChoices(plan, kept);
      // A new run (after the removal half of a reinstall, say) measures every folder again: what was measured before may be
      // out of date, for example files OneDrive has since made online-only.
      for (const request of activeMeasures.current) void bridge.request('cancelMeasure', { request }).catch(() => undefined);
      activeMeasures.current.clear();
      latestMeasure.current.clear();
      measured.current.clear();
      leftOut.current = plan.resolved.leftOut;
      setSizes({});
      setChoices(initial);
      // The plan above was asked about no choices, so it describes the installer's own suggestion, not the folder chosen here. The
      // choices may be the same as before (Try again, or a reinstall that keeps its folder), and then nothing else would ask about them.
      setRevalidation(count => count + 1);
      setKeptRepository(kept ?? null);
      setKeptAbsent(null);
      keptPreselected.current = !!kept && samePath(initial.repository, kept);
      setValidation({ plan, checking: false, error: null, blocked: false });
      setScreen(firstScreen(plan));
      setMaintenance(!!plan.environment.existingInstall.rewindle);
      measure(initial.folders.filter(folder => folder.exists).map(folder => folder.path));
    } catch (error) {
      setHostError(error instanceof ContractError ? error.message : messageOf(error));
      setScreenState('hostError');
    }
  }, [measure, setScreen]);

  startRef.current = start;
  useEffect(() => { void start(); }, [start]);

  // Every change to the choices is checked again by the installer, a moment after the last change.
  const inputsKey = useMemo(() => choices ? JSON.stringify(inputsOf(choices, base)) : '', [choices, base]);
  useEffect(() => {
    if (!choices || !base || !inputsKey) return;
    const id = ++planSequence.current;
    setValidation(current => ({ ...current, checking: true }));
    const timer = window.setTimeout(() => {
      bridge.request('getPlan', { inputs: JSON.parse(inputsKey) }).then(raw => {
        if (id !== planSequence.current) return;
        setValidation({ plan: parsePlan(raw), checking: false, error: null, blocked: false });
      }).catch(error => {
        if (id !== planSequence.current) return;
        setValidation(current => ({ ...current, checking: false, error: messageOf(error) }));
      });
    }, VALIDATE_AFTER_MS);
    return () => window.clearTimeout(timer);
    // `choices` and `base` are read through inputsKey; the check runs when what is sent changes, not on every keystroke elsewhere.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [inputsKey, revalidation]);

  // An install that ended failed or cancelled may have left the backups it made at the location (Setup keeps them), and neither the
  // choices nor the drives changed, so nothing else would ask again. Without this the Password page would still offer a choice for
  // backups that now exist, and the pick would be sent for them (accessToSend reads the latest plan).
  // An install that stopped for want of the recovery key, or for a wrong one, has the key asked for under that folder from then on.
  // A wrong key is forgotten, so that the next try can't go on with it.
  const installError = operation?.result?.error?.code;
  useEffect(() => {
    if (!asksForRecoveryKey(installError)) return;
    const forget = installError === 'recovery_key_rejected' ? { recoveryKey: null } : {};
    setChoices(current => current ? { ...current, ...forget, recoveryKeyAskedFor: current.repository } : current);
  }, [installError]);

  const locationChanged = locationMayHaveChanged(operation);
  useEffect(() => {
    if (locationChanged) setRevalidation(count => count + 1);
  }, [locationChanged]);

  // Forgets what was measured for these folders, so the next measurement is a fresh one: a folder removed and added again, or
  // ticked again, may have changed meanwhile (OneDrive can make its files online-only).
  const forgetMeasurement = useCallback((paths: string[]) => {
    for (const path of paths) {
      measured.current.delete(path.toLowerCase());
      latestMeasure.current.delete(path.toLowerCase());
    }
    setSizes(current => {
      const next = { ...current };
      for (const path of paths) delete next[path.toLowerCase()];
      return next;
    });
  }, []);

  useEffect(() => {
    const added = (validation.plan?.resolved.leftOut ?? []).filter(path => !leftOut.current.some(known => samePath(known, path)));
    if (added.length === 0) return;
    leftOut.current = [...leftOut.current, ...added];
    const again = Array.from(measured.current).filter(folder => added.some(path => isWithin(path, folder)));
    forgetMeasurement(again);
    measure(again);
  }, [forgetMeasurement, measure, validation.plan]);

  const update = useCallback((change: (current: Choices) => Choices) => setChoices(current => current ? change(current) : current), []);

  // A location the person moves to is theirs: Setup moves nobody off it, even back on the kept folder.
  useEffect(() => {
    if (choices && keptRepository && !samePath(choices.repository, keptRepository)) keptPreselected.current = false;
  }, [choices, keptRepository]);

  // Only the installer's answer for the kept folder says whether the backups are still there: the record it comes from doesn't.
  useEffect(() => {
    const answer = keptRepository ? planFor(validation.plan, keptRepository) : null;
    if (!keptRepository || !answer) return;
    const absent = keptGone(answer);
    setKeptAbsent(absent);
    // As when its drive isn't there at all, a drive with room is preselected instead when this one can't start new backups (the
    // Location page says why). Where it can, the folder stays chosen.
    const drive = absent === 'full' && keptPreselected.current && base ? initialDrive(base) : undefined;
    keptPreselected.current = false;
    if (drive) update(current => ({ ...current, storageMode: 'local_ntfs', driveRoot: drive.root, repository: defaultRepositoryFor(drive.root, base), customRepository: false }));
  }, [base, keptRepository, update, validation.plan]);

  const actions = useMemo(() => ({
    retry: () => void start(),
    goTo: (next: Screen) => { setNotice(null); setScreen(next); },
    toggleFolder: (path: string) => {
      // The limit is on the folders that are protected (ticked), the same count the installer checks.
      const folder = choices?.folders.find(item => samePath(item.path, path) && item.exists);
      if (folder && !folder.selected && !setupCanTake(folder.path)) {
        setNotice({ screen: 'folders', text: SEMICOLON_FOLDER });
        return;
      }
      if (choices && folder && !folder.selected && selectedPaths(choices).length >= MAX_SOURCES) {
        setNotice({ screen: 'folders', text: `Rewindle can protect up to ${MAX_SOURCES} folders. Untick or remove one before adding another.` });
        return;
      }
      if (choices && folder && !folder.selected && tooLongTogether([...selectedPaths(choices), folder.path])) {
        setNotice({ screen: 'folders', text: SOURCE_LIST_TOO_LONG });
        return;
      }
      setNotice(null);
      update(current => ({
        ...current, folders: current.folders.map(item => samePath(item.path, path) && item.exists ? { ...item, selected: !item.selected } : item),
      }));
      if (folder && !folder.selected) {
        forgetMeasurement([folder.path]);
        measure([folder.path]);
      }
    },
    removeFolder: (path: string) => {
      forgetMeasurement([path]);
      update(current => ({ ...current, folders: current.folders.filter(folder => !samePath(folder.path, path)) }));
    },
    addFolder: async () => {
      setNotice(null);
      try {
        const answer = await bridge.request<{ path: string | null }>('browseFolder');
        const path = answer?.path;
        if (!path) return;
        if (!isUsablePath(path)) { setNotice({ screen: 'folders', text: 'That folder can’t be backed up. Choose a folder on a drive with a letter, like C: or D:.' }); return; }
        if (path.includes(';')) { setNotice({ screen: 'folders', text: 'Folders with a semicolon (;) in their name can’t be backed up yet.' }); return; }
        // Counted on the protected (ticked) folders, not on every card: an unticked Windows folder doesn't use up the limit.
        const alreadyProtected = !!choices && choices.folders.some(folder => samePath(folder.path, path) && folder.selected && folder.exists);
        if (choices && !alreadyProtected && selectedPaths(choices).length >= MAX_SOURCES) {
          setNotice({ screen: 'folders', text: `Rewindle can protect up to ${MAX_SOURCES} folders. Untick or remove one before adding another.` });
          return;
        }
        if (choices && !alreadyProtected && tooLongTogether([...selectedPaths(choices), path])) {
          setNotice({ screen: 'folders', text: SOURCE_LIST_TOO_LONG });
          return;
        }
        update(current => {
          const existing = current.folders.find(folder => samePath(folder.path, path));
          if (existing) return { ...current, folders: current.folders.map(folder => folder === existing ? { ...folder, selected: true, exists: true } : folder) };
          return { ...current, folders: [...current.folders, { path, key: null, exists: true, custom: true, selected: true }] };
        });
        // A folder added (again) is measured afresh.
        forgetMeasurement([path]);
        measure([path]);
      } catch (error) { setNotice({ screen: 'folders', text: messageOf(error) }); }
    },
    chooseDrive: (root: string) => update(current => ({
      // A nearly full drive is only chosen on purpose, for the backups on it: looking for drives again must not move off it.
      ...current, storageMode: 'local_ntfs', driveRoot: root, repository: defaultRepositoryFor(root, base),
      customRepository: !!base?.environment.volumes.some(volume => volume.ineligibleReason === 'low_free_space' && samePath(volume.root, root)),
    })),
    /** Asks the installer to describe this PC again, for a drive that was connected after Setup started. */
    refreshDrives: async () => {
      setRefreshing(true); setRefreshNote(null);
      try {
        const plan = parsePlan(await bridge.request('getPlan', { inputs: {}, refresh: true }));
        const before = base?.environment.volumes.filter(volume => volume.eligible).length ?? 0;
        const after = plan.environment.volumes.filter(volume => volume.eligible).length;
        setBase(plan);
        setRevalidation(count => count + 1);
        // The drive with the earlier backups may be connected now; they are asked about again when their folder is next chosen.
        if (keptRepository && choices && !samePath(choices.repository, keptRepository)) setKeptAbsent(null);
        // Unless the person chose a folder themselves, a drive that is now better than the one chosen (a separate one, not Windows') is taken.
        update(current => {
          if (current.storageMode !== 'local_ntfs' || current.customRepository) return current;
          const drive = initialDrive(plan);
          const chosen = plan.environment.volumes.find(volume => samePath(volume.root, current.driveRoot) && volume.eligible);
          const better = drive && !drive.isSystem && !drive.sameDiskAsSystem && (!chosen || chosen.isSystem || chosen.sameDiskAsSystem);
          if (!drive || !better || samePath(drive.root, current.driveRoot)) return current;
          return { ...current, driveRoot: drive.root, repository: defaultRepositoryFor(drive.root, plan) };
        });
        setRefreshNote(after > before ? 'Found a new drive.' : 'No new drives found.');
      } catch (error) {
        setRefreshNote(messageOf(error));
      } finally { setRefreshing(false); }
    },
    /** Goes back to the folder that holds the earlier backups, when its drive is here. */
    chooseKeptRepository: () => update(current => {
      const place = base && keptRepository ? keptPlace(base, keptRepository) : null;
      return place ? { ...current, ...place } : current;
    }),
    chooseDriveFs: () => update(current => {
      const myDrive = base?.environment.drivefs.myDriveRoot;
      if (!myDrive) return current;
      return { ...current, storageMode: 'google_drivefs_stream', driveRoot: '', customRepository: false, repository: joinPath(myDrive, DEFAULT_FOLDER_NAME) };
    }),
    browseRepository: async () => {
      setNotice(null);
      try {
        const answer = await bridge.request<{ path: string | null }>('browseRepositoryFolder');
        const path = answer?.path;
        if (!path) return;
        if (!isUsablePath(path)) { setNotice({ screen: 'location', text: 'Choose a folder on a drive with a letter, like D: or E:.' }); return; }
        const myDrive = base?.environment.drivefs.myDriveRoot;
        if (myDrive && isWithin(path, myDrive) && !samePath(path, myDrive)) {
          update(current => ({ ...current, storageMode: 'google_drivefs_stream', driveRoot: '', repository: path, customRepository: true }));
        } else {
          update(current => ({ ...current, storageMode: 'local_ntfs', driveRoot: driveRoot(path), repository: path, customRepository: true }));
        }
      } catch (error) { setNotice({ screen: 'location', text: messageOf(error) }); }
    },
    setSchedule: (schedule: string) => update(current => ({ ...current, schedule })),
    setScheduleDraftValid,
    /** Measures folders again, for example after their online-only files were made available on this PC. */
    recheckFolders: (paths: string[]) => {
      // Show the re-check at once (the first streamed count can take a moment), keeping any online-only files counted until it ends.
      setSizes(current => {
        const next = { ...current };
        for (const path of paths) {
          const key = path.toLowerCase();
          const before = next[key];
          if (before) next[key] = { ...before, done: false, placeholderPending: before.placeholderFiles > 0 || before.placeholderPending };
        }
        return next;
      });
      paths.forEach(path => measured.current.delete(path.toLowerCase()));
      measure(paths);
    },
    setVss: (vss: boolean) => update(current => ({ ...current, vss })),
    setStartBackup: (startBackup: boolean) => update(current => ({ ...current, startBackup })),
    /**
     * The person's pick on the Password page. It changes no plan request: inputsOf does not carry it. Only a plan an install was refused
     * with is asked for again: it was made with the other pick, so it says nothing about this one, and nothing else would renew it (the
     * errors it lists would keep Install off for a pick they were never about).
     */
    setRepositoryAccess: (repositoryAccess: RepositoryAccess) => {
      update(current => ({ ...current, repositoryAccess }));
      if (validation.blocked && choices?.repositoryAccess !== repositoryAccess) {
        setValidation(current => ({ ...current, blocked: false }));
        setRevalidation(count => count + 1);
      }
    },
    /**
     * Gives the host the recovery key of the backups in the chosen folder: a file the person picks in the host's dialog, a password
     * they typed or pasted, or none (which forgets it). The installer is asked about the folder again with it. Returns whether
     * the host took it.
     */
    setRecoveryKey: async (from: 'file' | 'password' | 'none', password?: string): Promise<boolean> => {
      const repository = choices?.repository ?? '';
      setNotice(null);
      try {
        const answer = await bridge.request<{ given: boolean; name: string | null }>('setRecoveryKey', { from, ...(password === undefined ? {} : { password }) });
        if (answer.given) update(current => ({ ...current, recoveryKey: { repository, name: answer.name } }));
        else if (from === 'none') update(current => ({ ...current, recoveryKey: null }));
        return answer.given;
      } catch (error) {
        setNotice({ screen: 'location', about: 'recoveryKey', text: messageOf(error) });
        return false;
      }
    },
    dismissNotice: () => setNotice(null),
  }), [base, choices, forgetMeasurement, keptRepository, measure, setScreen, start, update, validation.blocked]);

  const runOperation = useCallback(async (kind: Operation, options: { reinstall?: boolean } = {}) => {
    if (!choices) return;
    setNotice(null);
    reinstalling.current = kind === 'uninstall' && !!options.reinstall;
    // A backup drive short of space would refuse the first backup at once, so none is asked for (Done says when backups start).
    // Nor can one start while automatic backups stay paused, as an earlier installation left them.
    const startBackup = choices.startBackup && !lowOnSpace(validation.plan, choices.repository) && keptSchedule(base)?.enabled !== false;
    setOperation({
      operation: kind, stage: 'preparing', phases: [], lines: [], result: null, finished: null, cancelling: false, startBackup,
      reinstall: reinstalling.current, access: plannedAccess(validation.plan, choices.repository, choices.repositoryAccess),
    });
    setScreenState(kind === 'install' ? 'installing' : 'uninstalling');
    try {
      if (kind === 'install') {
        // The pick goes only with the install, and only for a location the latest plan found empty (accessToSend); backups that are
        // already there keep the mode the installer recorded for them or finds out itself.
        const repositoryAccess = accessToSend(validation.plan, choices.repository, choices.repositoryAccess);
        await bridge.request('install', {
          choices: { ...inputsOf(choices, base), ...(repositoryAccess ? { repositoryAccess } : {}), startBackup },
        });
      } else if (reinstalling.current) {
        // The host asks before it is closed while Rewindle is removed and not yet set up again.
        await bridge.request('uninstall', { reinstall: true });
      } else {
        await bridge.request('uninstall');
      }
    } catch (error) {
      setOperation(current => current ? {
        ...current, stage: 'finished',
        finished: { operation: kind, outcome: 'failed', result: null, message: messageOf(error), exitCode: null },
      } : current);
    }
  }, [base, choices, validation.plan]);

  // A reinstall removes the installed copy first, so it is planned before anything is removed.
  const reinstall = useCallback(async () => {
    if (base?.errors.some(issue => issue.code === 'already_installed')) {
      setNotice(null);
      setOperation(null);
      setScreen('maintenance');
      setCheckingReinstall(true);
      // The host drops a plan when a newer one is asked for, so the background check is set aside, and this one is asked
      // again if a check that was about to start replaced it.
      planSequence.current += 1;
      let problem: string | null = null;
      for (let attempt = 1; ; attempt += 1) {
        try {
          const planned = parsePlan(await bridge.request('getPlan', { inputs: reinstallInputs(base) }));
          problem = reinstallProblem(planned, !!base.environment.existingInstall.keptRepository);
        } catch (error) {
          if (attempt < 3 && error instanceof BridgeError && error.code === 'superseded') continue;
          problem = messageOf(error);
        }
        break;
      }
      setCheckingReinstall(false);
      if (problem) {
        setRevalidation(count => count + 1);
        setNotice({ screen: 'maintenance', text: problem });
        return;
      }
    }
    await runOperation('uninstall', { reinstall: true });
  }, [base, runOperation, setScreen]);

  // The Password page, the steps and the Recovery key step all follow the same facts: what the installer found at the chosen folder,
  // the person's pick, and, once an install runs, what that install reports.
  const passwordPage = useMemo<PasswordPage>(
    () => passwordPageFor(validation.plan, choices?.repository ?? '', validation.checking, validation.error !== null),
    [choices?.repository, validation.checking, validation.error, validation.plan]);
  const access = useMemo<RepositoryAccess | null>(
    () => operation && operation.operation === 'install' ? accessOfOperation(operation) : plannedAccess(validation.plan, choices?.repository ?? '', choices?.repositoryAccess),
    [choices?.repository, choices?.repositoryAccess, operation, validation.plan]);
  const recoveryNeeded = recoveryNeededFor(access);
  const steps = useMemo(() => stepsFor(recoveryNeeded), [recoveryNeeded]);
  // What Review lists and what keeps Install from starting: one answer for both (see reviewIssues).
  const findings = useMemo(
    () => reviewIssues(validation.plan, choices?.repository ?? '', choices?.repositoryAccess, validation.blocked),
    [choices?.repository, choices?.repositoryAccess, validation.blocked, validation.plan]);

  // Install starts only after one more scan of the chosen folders: the scan the person waited for may be minutes old, OneDrive
  // or Storage Sense can make files online-only meanwhile, and the installer's own last check doesn't look for them although
  // the installed engine refuses such a folder on every backup. Holds the screen the check started on; leaving it stops the wait.
  const [finalCheck, setFinalCheck] = useState<Screen | null>(null);
  const installAfterCheck = useCallback(() => {
    if (!choices) return;
    setNotice(null);
    setFinalCheck(screen);
    actions.recheckFolders(selectedPaths(choices));
  }, [actions, choices, screen]);
  useEffect(() => {
    if (!finalCheck || !choices) return;
    if (screen !== finalCheck) { setFinalCheck(null); return; }
    if (selectedTotal(choices, sizes).measuring) return;
    setFinalCheck(null);
    // A scan that failed (its request was refused, or the folder couldn't be read) found nothing either way: it doesn't count
    // as a clean one.
    const unchecked = selectedPaths(choices).filter(path => sizes[path.toLowerCase()]?.error);
    if (unchecked.length > 0) {
      const names = unchecked.map(path => choices.folders.find(folder => samePath(folder.path, path))?.key ?? folderName(path));
      setOperation(null);
      setScreen('review');
      setNotice({
        screen: 'review',
        text: `Setup couldn’t check ${names.join(', ')} once more for files that are only in the cloud. Choose Install to try again, or untick ${unchecked.length === 1 ? 'that folder' : 'those folders'} under Protected folders.`,
      });
      return;
    }
    if (onlineOnlyPaths(choices, sizes).length > 0) {
      setOperation(null);
      setScreen('review');
      setNotice({ screen: 'review', text: 'Setup looked at your folders once more and found files that are now only in the cloud.' });
      return;
    }
    void runOperation('install');
  }, [choices, finalCheck, runOperation, screen, setScreen, sizes]);

  const cancelOperation = useCallback(async () => {
    setOperation(current => current ? { ...current, cancelling: true } : current);
    try {
      const answer = await bridge.request<{ cancelled: boolean }>('cancelInstall');
      if (!answer?.cancelled) setOperation(current => current ? { ...current, cancelling: false } : current);
    } catch {
      setOperation(current => current ? { ...current, cancelling: false } : current);
    }
  }, []);

  return {
    host, theme, screen, furthest, base, hostError, choices, validation, sizes, operation, notice, maintenance, refreshing, refreshNote,
    scheduleDraftValid, keptRepository, keptAbsent,
    /** The Password page's state: the choice, what existing backups have, or a wait. */
    passwordPage,
    /** The mode the backups have or will have, as far as is known (null when the installer finds that out itself). */
    access,
    /** False only when the backups are known to have no password: then there is no recovery key to save, and no step for it. */
    recoveryNeeded,
    /** The steps of this install, from stepsFor(recoveryNeeded). */
    steps,
    /** The findings Review lists; Install waits while it has errors. */
    findings,
    actions,
    goTo: setScreen,
    /** Scans the chosen folders once more, then installs unless online-only files turned up (then back to Review, saying so). */
    install: installAfterCheck,
    /** True while that last scan runs. */
    checkingBeforeInstall: finalCheck !== null,
    uninstall: () => runOperation('uninstall'),
    /** Removes the installed copy (keeping backups and the recovery key), then goes through the setup steps again. */
    reinstall,
    /** True while that check runs, before anything is removed. */
    checkingReinstall,
    /** True between a reinstall's removal and a successful install. */
    removed,
    cancelOperation,
    clearOperation: () => setOperation(null),
    request: bridge.request.bind(bridge),
    openLink: (link: ProjectLink) => { void bridge.request('openUrl', { target: link }).catch(() => undefined); },
  };
}

export type Wizard = ReturnType<typeof useWizard>;
