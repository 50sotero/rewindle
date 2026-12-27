// The wizard's half of the installer contract (docs/setup-contract.md, owned by the installer): the shapes of the plan file
// that `Install-ResticBackuper.ps1 -PlanOnly` writes, and of the progress lines `-ProgressPath` receives. Every read of those
// shapes is in this one module, so a change to the contract is a change here. The parsers are deliberately forgiving about
// what they do not need (an unknown field, a missing optional one) and strict about what they do (the schema names, the
// enumerations, the types): a plan the wizard cannot trust is reported as one, never half-shown.
//
// The desktop host checks the schema name and the size of what it forwards, and builds the installer's command line itself;
// see installer/setup/InstallerContract.cs, the host's half.

export const PLAN_SCHEMA = 'Rewindle.InstallPlan.v1';
export const PROGRESS_SCHEMA = 'Rewindle.InstallProgress.v1';

export type IssueField = 'repository' | 'sources' | 'schedule' | 'storage_mode' | 'environment';
export type StorageMode = 'local_ntfs' | 'google_drivefs_stream';
/** How Restic opens a backup: with the password Setup keeps for it (the default, and every backup made before the choice existed), or without one. */
export type RepositoryAccess = 'password' | 'no_password';
/** What the installer found at the chosen location: a recorded mode, `unknown` for backups whose mode it checks only when it installs (null: no backups there). */
export type ExistingRepositoryAccess = RepositoryAccess | 'unknown';
export type DriveType = 'fixed' | 'removable' | 'network' | 'cdrom' | 'ram' | 'unknown';
export type KnownFolderKey = 'Desktop' | 'Documents' | 'Pictures' | 'Music' | 'Videos' | 'Downloads' | 'Favorites';

/** One finding of the plan. `path` is the folder, file or task it is about (for a source folder, the folder itself); `detail` is for a log. */
export interface PlanIssue { code: string; field: IssueField; message: string; path: string | null; detail: string | null }

export interface PlanVolume {
  root: string;
  label: string;
  filesystem: string;
  driveType: DriveType;
  sizeBytes: number;
  freeBytes: number;
  isSystem: boolean;
  sameDiskAsSystem: boolean;
  eligible: boolean;
  /** A code (`not_ntfs`, `low_free_space`, `network_drive`, ...) when the drive cannot hold backups. */
  ineligibleReason: string | null;
  /** The installer's own plain sentence for it, when it sent one. */
  ineligibleMessage: string | null;
  recommended: boolean;
}

export interface KnownFolder { key: KnownFolderKey; path: string; exists: boolean; defaultSelected: boolean }

/** What an existing Rewindle installation reported about itself. Every field is optional: the contract only promises null or an object. */
export interface ExistingRewindle { version: string | null; installRoot: string | null }

export const WEEKDAYS = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'] as const;
export type Weekday = typeof WEEKDAYS[number];

/** What the earlier backup task chose beyond its time (`schedule_choices`), which the installer keeps. `days` is null for every day. */
export interface ScheduleChoices {
  days: Weekday[] | null; enabled: boolean; startWhenAvailable: boolean; wakeToRun: boolean; allowStartOnBatteries: boolean; stopIfGoingOnBatteries: boolean;
}

/** What an earlier installation backed up and when (`previous_choices`), which setting Rewindle up again starts from. */
export interface PreviousChoices { folders: { path: string; exists: boolean }[]; schedule: string | null; vss: boolean | null; scheduleChoices: ScheduleChoices | null }

/** The schedule choices this install keeps from the earlier one, or null when it starts with Rewindle's usual ones. */
export const keptSchedule = (plan: InstallPlan | null | undefined): ScheduleChoices | null => plan?.environment.existingInstall.previousChoices?.scheduleChoices ?? null;

/** A change the installed Rewindle started and has not finished (`unfinished_change`): backups wait for it. */
export type UnfinishedChange = 'folders' | 'move' | 'keys' | 'settings';

export interface PlanEnvironment {
  version: string;
  os: { caption: string; build: string; x64: boolean; supported: boolean };
  powershell: string;
  dotnetFramework48: boolean;
  elevated: boolean;
  webview2: string | null;
  /**
   * `keptRepository`: where an earlier installation's backups are, from the records the state folder keeps after an uninstall
   * (null when there are none, or this account can't read them). It is a suggestion: the installer still checks the folder.
   * `keptRepositoryAccess` is the mode those same records name for it (null whenever `keptRepository` is null, or the record names none).
   */
  existingInstall: {
    rewindle: ExistingRewindle | null; legacyPersonalEdition: boolean; keptRepository: string | null; keptRepositoryAccess: RepositoryAccess | null;
    previousChoices: PreviousChoices | null; unfinishedChange: UnfinishedChange | null;
  };
  volumes: PlanVolume[];
  drivefs: { detected: boolean; myDriveRoot: string | null };
  knownFolders: KnownFolder[];
}

export interface InstallPlan {
  ok: boolean;
  errors: PlanIssue[];
  warnings: PlanIssue[];
  resolved: {
    repository: string | null;
    storageMode: StorageMode;
    /** The mode the installer would use: null only when it will find out at install time (backups whose mode is not recorded). */
    repositoryAccess: RepositoryAccess | null;
    /** What is already at the chosen location: a mode, `unknown`, or null when there are no backups there (the only case the person decides). */
    existingRepositoryAccess: ExistingRepositoryAccess | null;
    driveFsMyDriveRoot: string | null;
    sources: string[];
    canarySource: string | null;
    schedule: string;
    vss: boolean;
    minimumFreeBytes: number;
    estimatedSourceBytes: number | null;
    /** The folders and files a continued backup plan goes on leaving out; the host skips them when it measures. */
    leftOut: string[];
  };
  defaults: { repository: string | null; storageMode: StorageMode; sources: string[]; schedule: string };
  environment: PlanEnvironment;
}

/**
 * What the wizard asks the installer to plan or install with. The host turns it into installer parameters. The person's password
 * choice is deliberately not in here: a plan describes the location only, and the choice goes with the install (accessToSend).
 */
export interface PlanInputs {
  repository?: string;
  storageMode?: StorageMode;
  driveFsMyDriveRoot?: string;
  sources?: string[];
  schedule?: string;
  vss?: boolean;
  /** The person gave the recovery key of the backups in `repository`: the host, which keeps it, hands it to the installer. */
  useRecoveryKey?: boolean;
}

export interface InstallChoices extends Required<Pick<PlanInputs, 'repository' | 'storageMode' | 'sources' | 'schedule' | 'vss'>> {
  driveFsMyDriveRoot?: string;
  useRecoveryKey?: boolean;
  /** Only for backups the person is starting (no backups at the location yet); see accessToSend. */
  repositoryAccess?: RepositoryAccess;
  startBackup: boolean;
}

export type PhaseState = 'started' | 'completed' | 'skipped' | 'failed';

export interface ProgressPhase {
  seq: number;
  time: string;
  phase: string;
  state: PhaseState;
  title: string;
  detail: string | null;
}

export interface InstallResult {
  ok: boolean;
  error: { code: string; message: string } | null;
  installRoot: string | null;
  recoveryKeyPath: string | null;
  /** True or false as the installer worked it out; null when there is no key or it could not tell. Only an explicit false stops a copy. */
  recoveryKeyReadableByUser: boolean | null;
  dashboardExecutable: string | null;
  version: string | null;
  /** The mode the backups were made in; null when the installer did not say (older installers, an unreadable value). */
  repositoryAccess: RepositoryAccess | null;
  /** Non-fatal findings: `dashboard_autostart_failed`, `first_backup_not_started`, `recovery_key_not_readable_by_user`,
   *  `unfinished_change_set_aside`, `backups_from_another_pc`, `google_drive_check_not_scheduled`. */
  warnings: { code: string; message: string }[];
  /** After an uninstall: what it deliberately kept, so the person can be told where. */
  kept: KeptPaths | null;
  /** After an uninstall: what it actually removed. A shortcut or Installed apps entry that wasn't Rewindle's is kept (with a warning). */
  removed: RemovedParts | null;
}

export interface RemovedParts { installRoot: boolean; scheduledTasks: string[]; startMenuShortcut: boolean; installedAppsEntry: boolean }

// Findings about entries an uninstall kept because they weren't provably Rewindle's: a new setup refuses to run over them.
const KEPT_ENTRY_WARNINGS = ['shortcut_kept_unexpected_target', 'registration_kept_unexpected_owner'];

/** The entries an uninstall kept that stop Rewindle from being installed again until the person removes them. */
export const keptEntriesOf = (result: InstallResult | null | undefined) =>
  (result?.warnings ?? []).filter(warning => KEPT_ENTRY_WARNINGS.includes(warning.code));

export interface KeptPaths { stateRoot: string | null; repository: string | null; recoveryKey: string | null; recoveryTools: string | null; repositoryAccess: RepositoryAccess | null }

export type ProgressLine = { kind: 'phase'; phase: ProgressPhase } | { kind: 'result'; result: InstallResult };

/**
 * The installer's phases, in the order it emits them (docs/setup-contract.md, section 3.3: the restore test file comes before the
 * password, and locking the folders comes last of the ones that write), with the words the wizard shows until the installer's own
 * title arrives. The weights only shape the overall bar; the installer reports no percentages.
 */
export const INSTALL_PHASES: readonly { id: string; title: string; weight: number }[] = [
  { id: 'preflight', title: 'Checking your PC and your choices', weight: 6 },
  { id: 'webview2', title: 'Making sure the display component is there', weight: 6 },
  { id: 'payload', title: 'Copying Rewindle onto this PC', weight: 12 },
  { id: 'canary', title: 'Preparing the restore test file', weight: 4 },
  { id: 'credential', title: 'Setting up encryption (no password to remember)', weight: 4 },
  { id: 'repository', title: 'Creating the backup location', weight: 14 },
  { id: 'recovery_key', title: 'Writing your recovery key', weight: 5 },
  { id: 'permissions', title: 'Protecting Rewindle’s files', weight: 6 },
  { id: 'tasks', title: 'Scheduling the daily backup', weight: 8 },
  { id: 'dashboard', title: 'Setting up the Rewindle app', weight: 6 },
  { id: 'verification', title: 'Checking that everything works', weight: 15 },
  { id: 'first_backup', title: 'Starting your first backup', weight: 8 },
];

/**
 * The words for the install phases that read differently when the backups have no password. The installer skips its credential
 * phase then, and the wizard hides that row (listedPhases); the other two say what actually happens. A literal table of its own so
 * that INSTALL_PHASES stays the installer's list in the installer's order.
 */
export const NO_PASSWORD_PHASE_TITLES: Readonly<Record<string, string>> = {
  credential: 'Choosing no password',
  repository: 'Creating the backup location',
  recovery_key: 'Saving the recovery tools',
};

/** The uninstaller's phases (section 4 of the contract). The last two may be skipped when there is nothing to remove. */
export const UNINSTALL_PHASES: readonly { id: string; title: string; weight: number }[] = [
  { id: 'preflight', title: 'Checking what is installed', weight: 8 },
  { id: 'stop', title: 'Stopping Rewindle', weight: 14 },
  { id: 'tasks', title: 'Removing the scheduled backups', weight: 14 },
  { id: 'program_files', title: 'Removing the Rewindle program files', weight: 30 },
  { id: 'shortcut', title: 'Removing the Start menu shortcut', weight: 6 },
  { id: 'registration', title: 'Removing Rewindle from Installed apps', weight: 8 },
  { id: 'verification', title: 'Checking that Rewindle was removed', weight: 20 },
];

/** Plain sentences for the codes a drive's `ineligible_reason` can be, for when the installer sent no sentence of its own. */
const INELIGIBLE_TEXT: Record<string, string> = {
  network_drive: 'Network drives can’t hold backups.',
  optical_drive: 'Discs can’t hold backups that change every day.',
  ram_disk: 'A RAM disk is emptied when the PC restarts.',
  unknown_drive_type: 'Windows doesn’t say what kind of drive this is.',
  not_ready: 'This drive isn’t ready. Check that it is connected and unlocked.',
  not_ntfs: 'Backups need a drive formatted as NTFS.',
  low_free_space: 'This drive doesn’t have enough free space.',
};

/** Why a drive can't be used, in words for the person. */
export function ineligibleText(volume: PlanVolume): string {
  return volume.ineligibleMessage ?? (volume.ineligibleReason ? INELIGIBLE_TEXT[volume.ineligibleReason] : undefined) ?? 'Backups can’t be kept on this drive.';
}

/** Every field an issue can name (an unknown one is read as `environment`), so a list of "all findings" is one of these. */
export const ISSUE_FIELDS: readonly IssueField[] = ['repository', 'sources', 'schedule', 'storage_mode', 'environment'];
const DRIVE_TYPES: readonly DriveType[] = ['fixed', 'removable', 'network', 'cdrom', 'ram', 'unknown'];
const KNOWN_KEYS: readonly KnownFolderKey[] = ['Desktop', 'Documents', 'Pictures', 'Music', 'Videos', 'Downloads', 'Favorites'];
const PHASE_STATES: readonly PhaseState[] = ['started', 'completed', 'skipped', 'failed'];
const MAX_TEXT = 4096;

export class ContractError extends Error {
  constructor(message: string) { super(message); this.name = 'ContractError'; }
}

type Json = Record<string, unknown>;
const isObject = (value: unknown): value is Json => typeof value === 'object' && value !== null && !Array.isArray(value);
const object = (value: unknown, what: string): Json => {
  if (!isObject(value)) throw new ContractError(`${what} is missing from the installer's plan.`);
  return value;
};
const text = (value: unknown, fallback = ''): string => typeof value === 'string' ? value.slice(0, MAX_TEXT) : fallback;
const textOrNull = (value: unknown): string | null => typeof value === 'string' && value.length > 0 ? value.slice(0, MAX_TEXT) : null;
const bool = (value: unknown, fallback = false): boolean => typeof value === 'boolean' ? value : fallback;
const count = (value: unknown): number => typeof value === 'number' && Number.isFinite(value) && value >= 0 ? value : 0;
const countOrNull = (value: unknown): number | null => typeof value === 'number' && Number.isFinite(value) && value >= 0 ? value : null;
const list = (value: unknown): unknown[] => Array.isArray(value) ? value.slice(0, 256) : [];
const texts = (value: unknown): string[] => list(value).filter((item): item is string => typeof item === 'string').map(item => item.slice(0, MAX_TEXT));
const storageMode = (value: unknown): StorageMode => value === 'google_drivefs_stream' ? 'google_drivefs_stream' : 'local_ntfs';
// Anything but the two known words is "no answer": the page then claims neither a password nor the lack of one.
const access = (value: unknown): RepositoryAccess | null => value === 'password' || value === 'no_password' ? value : null;
// What the installer found at the chosen location. A value it never sends is treated as "backups whose mode is not known", the
// careful reading, never as "no backups there" (which would offer a choice the installer would refuse).
const existingAccess = (value: unknown): ExistingRepositoryAccess | null =>
  value === 'password' || value === 'no_password' || value === 'unknown' ? value : value === null || value === undefined ? null : 'unknown';
const schedule = (value: unknown, fallback: string): string => typeof value === 'string' && SCHEDULE_PATTERN.test(value) ? value : fallback;

export const SCHEDULE_PATTERN = /^([01]\d|2[0-3]):[0-5]\d$/;
export const DEFAULT_SCHEDULE = '02:00';

function issues(value: unknown): PlanIssue[] {
  return list(value).filter(isObject).map(item => ({
    code: text(item.code, 'unknown'),
    // An issue about a field the wizard does not know is shown with the environment's: on the first screen, never lost.
    field: ISSUE_FIELDS.includes(item.field as IssueField) ? item.field as IssueField : 'environment',
    message: text(item.message, 'The installer reported a problem without describing it.'),
    path: textOrNull(item.path),
    detail: textOrNull(item.detail),
  }));
}

function volumes(value: unknown): PlanVolume[] {
  return list(value).filter(isObject).filter(item => typeof item.root === 'string').map(item => ({
    root: text(item.root),
    label: text(item.label),
    filesystem: text(item.filesystem),
    driveType: DRIVE_TYPES.includes(item.drive_type as DriveType) ? item.drive_type as DriveType : 'unknown',
    sizeBytes: count(item.size_bytes),
    freeBytes: count(item.free_bytes),
    isSystem: bool(item.is_system),
    sameDiskAsSystem: bool(item.same_physical_disk_as_system),
    eligible: bool(item.eligible),
    ineligibleReason: textOrNull(item.ineligible_reason),
    ineligibleMessage: textOrNull(item.ineligible_message),
    recommended: bool(item.recommended),
  }));
}

function knownFolders(value: unknown): KnownFolder[] {
  const seen = new Set<string>();
  return list(value).filter(isObject).filter(item => KNOWN_KEYS.includes(item.key as KnownFolderKey) && typeof item.path === 'string')
    .filter(item => { const key = String(item.key); if (seen.has(key)) return false; seen.add(key); return true; })
    .map(item => ({ key: item.key as KnownFolderKey, path: text(item.path), exists: bool(item.exists), defaultSelected: bool(item.default_selected) }));
}

/** A folder the wizard may propose: a full path below the root of a lettered drive, nothing the command line can't carry. */
function drivePathOrNull(value: unknown): string | null {
  return typeof value === 'string' && /^[A-Za-z]:\\[^\\]/.test(value) && !/["\u0000-\u001f]/.test(value) && value.length <= 1024 ? value : null;
}

function scheduleChoices(value: unknown): ScheduleChoices | null {
  if (!isObject(value)) return null;
  const { enabled, start_when_available: startWhenAvailable, wake_to_run: wakeToRun,
    allow_start_on_batteries: allowStartOnBatteries, stop_if_going_on_batteries: stopIfGoingOnBatteries } = value;
  if (typeof enabled !== 'boolean' || typeof startWhenAvailable !== 'boolean' || typeof wakeToRun !== 'boolean'
    || typeof allowStartOnBatteries !== 'boolean' || typeof stopIfGoingOnBatteries !== 'boolean') return null;
  const days = value.days === null ? null : WEEKDAYS.filter(day => list(value.days).includes(day));
  if (days?.length === 0) return null;
  return { days, enabled, startWhenAvailable, wakeToRun, allowStartOnBatteries, stopIfGoingOnBatteries };
}

function previousChoices(value: unknown): PreviousChoices | null {
  if (!isObject(value)) return null;
  const folders = list(value.folders).filter(isObject).flatMap(item =>
    typeof item.path === 'string' && /^[A-Za-z]:\\/.test(item.path) && !/["\u0000-\u001f]/.test(item.path) && item.path.length <= 1024
      ? [{ path: item.path, exists: bool(item.exists) }] : []);
  if (folders.length === 0) return null;
  return {
    folders,
    schedule: typeof value.schedule === 'string' && SCHEDULE_PATTERN.test(value.schedule) ? value.schedule : null,
    vss: typeof value.vss === 'boolean' ? value.vss : null,
    scheduleChoices: scheduleChoices(value.schedule_choices),
  };
}

const UNFINISHED_CHANGES: readonly UnfinishedChange[] = ['folders', 'move', 'keys', 'settings'];

function existingRewindle(value: unknown): ExistingRewindle | null {
  if (value === null || value === undefined || value === false) return null;
  // `true`, or an object without details, still means "installed".
  if (!isObject(value)) return { version: null, installRoot: null };
  return { version: textOrNull(value.version), installRoot: textOrNull(value.install_root) };
}

/** Reads a plan file's JSON. Throws ContractError when it is not a plan this wizard understands. */
export function parsePlan(raw: unknown): InstallPlan {
  const plan = object(raw, 'The plan');
  if (plan.schema !== PLAN_SCHEMA) throw new ContractError(`The installer answered with an unknown plan format (${text(plan.schema, 'none')}).`);
  const resolved = isObject(plan.resolved) ? plan.resolved : {};
  const defaults = isObject(plan.defaults) ? plan.defaults : {};
  const environment = object(plan.environment, 'The description of this PC');
  const os = isObject(environment.os) ? environment.os : {};
  const existing = isObject(environment.existing_install) ? environment.existing_install : {};
  const drivefs = isObject(environment.drivefs) ? environment.drivefs : {};
  const errors = issues(plan.errors);
  const keptRepository = drivePathOrNull(existing.kept_repository);
  return {
    // A plan with errors is never ok, whatever its flag says.
    ok: bool(plan.ok) && errors.length === 0,
    errors,
    warnings: issues(plan.warnings),
    resolved: {
      repository: textOrNull(resolved.repository),
      storageMode: storageMode(resolved.storage_mode),
      repositoryAccess: access(resolved.repository_access),
      existingRepositoryAccess: existingAccess(resolved.existing_repository_access),
      driveFsMyDriveRoot: textOrNull(resolved.drivefs_my_drive_root),
      sources: texts(resolved.sources),
      canarySource: textOrNull(resolved.canary_source),
      schedule: schedule(resolved.schedule, DEFAULT_SCHEDULE),
      vss: bool(resolved.vss, true),
      minimumFreeBytes: count(resolved.minimum_free_bytes),
      estimatedSourceBytes: countOrNull(resolved.estimated_source_bytes),
      leftOut: texts(resolved.left_out),
    },
    defaults: {
      repository: textOrNull(defaults.repository),
      storageMode: storageMode(defaults.storage_mode),
      sources: texts(defaults.sources),
      schedule: schedule(defaults.schedule, DEFAULT_SCHEDULE),
    },
    environment: {
      version: text(environment.version),
      os: { caption: text(os.caption, 'Windows'), build: text(os.build), x64: bool(os.x64, true), supported: bool(os.supported, true) },
      powershell: text(environment.powershell),
      dotnetFramework48: bool(environment.dotnet_framework_48, true),
      elevated: bool(environment.elevated),
      webview2: textOrNull(environment.webview2),
      existingInstall: {
        rewindle: existingRewindle(existing.rewindle),
        legacyPersonalEdition: bool(existing.legacy_personal_edition),
        keptRepository,
        keptRepositoryAccess: keptRepository === null ? null : access(existing.kept_repository_access),
        previousChoices: previousChoices(existing.previous_choices),
        unfinishedChange: UNFINISHED_CHANGES.find(change => change === existing.unfinished_change) ?? null,
      },
      volumes: volumes(environment.volumes),
      drivefs: { detected: bool(drivefs.detected), myDriveRoot: textOrNull(drivefs.my_drive_root) },
      knownFolders: knownFolders(environment.known_folders),
    },
  };
}

/** Reads one progress line the host forwarded (already JSON-decoded). Returns null for a line this wizard does not understand. */
export function parseProgressLine(raw: unknown): ProgressLine | null {
  if (!isObject(raw)) return null;
  if (raw.type === 'result' && raw.schema === PROGRESS_SCHEMA) {
    const error = isObject(raw.error) ? { code: text(raw.error.code, 'unknown'), message: text(raw.error.message, 'Setup could not finish.') } : null;
    return {
      kind: 'result',
      result: {
        ok: bool(raw.ok) && error === null,
        error,
        installRoot: textOrNull(raw.install_root),
        recoveryKeyPath: textOrNull(raw.recovery_key_path),
        recoveryKeyReadableByUser: typeof raw.recovery_key_readable_by_user === 'boolean' ? raw.recovery_key_readable_by_user : null,
        dashboardExecutable: textOrNull(raw.dashboard_executable),
        version: textOrNull(raw.version),
        repositoryAccess: access(raw.repository_access),
        warnings: list(raw.warnings).filter(isObject).map(item => ({ code: text(item.code, 'unknown'), message: text(item.message) })),
        kept: isObject(raw.kept)
          ? { stateRoot: textOrNull(raw.kept.state_root), repository: textOrNull(raw.kept.repository), recoveryKey: textOrNull(raw.kept.recovery_key), recoveryTools: textOrNull(raw.kept.recovery_tools), repositoryAccess: access(raw.kept.repository_access) }
          : null,
        removed: isObject(raw.removed)
          ? {
            installRoot: bool(raw.removed.install_root),
            scheduledTasks: list(raw.removed.scheduled_tasks).filter((name): name is string => typeof name === 'string'),
            startMenuShortcut: bool(raw.removed.start_menu_shortcut),
            installedAppsEntry: bool(raw.removed.installed_apps_entry),
          }
          : null,
      },
    };
  }
  if (raw.type !== 'phase' || raw.schema !== PROGRESS_SCHEMA) return null;
  if (typeof raw.phase !== 'string' || !PHASE_STATES.includes(raw.state as PhaseState)) return null;
  return {
    kind: 'phase',
    phase: {
      seq: typeof raw.seq === 'number' ? raw.seq : 0,
      time: text(raw.time),
      phase: text(raw.phase).slice(0, 64),
      state: raw.state as PhaseState,
      title: text(raw.title),
      detail: textOrNull(raw.detail),
    },
  };
}

/** The installer's errors and warnings that belong to one screen. */
export const issuesFor = (plan: InstallPlan | null, ...fields: IssueField[]) => ({
  errors: plan?.errors.filter(issue => fields.includes(issue.field)) ?? [],
  warnings: plan?.warnings.filter(issue => fields.includes(issue.field)) ?? [],
});

/** True when the plan says this PC cannot run Rewindle at all, whatever is chosen. */
export function isUnsupported(plan: InstallPlan): boolean {
  const os = plan.environment.os;
  return !os.supported || !os.x64 || !plan.environment.dotnetFramework48;
}

// ---- the password choice ---------------------------------------------------------------------------------------------------------
// Pure functions on the shapes above, kept in this module (which imports nothing) so a test can run them exactly as the wizard does.

// The same folder however it is written: case, slash direction, doubled and trailing backslashes make no difference to Windows.
const folderKey = (path: string) => path.replace(/\//g, '\\').replace(/\\{2,}/g, '\\').replace(/\\+$/, '').toLowerCase();

/** `plan` when it was made for this backup folder (the installer echoes the folder it resolved), else null. */
export function planFor(plan: InstallPlan | null, repository: string): InstallPlan | null {
  const planned = plan === null ? null : plan.resolved.repository;
  return plan !== null && planned !== null && repository.length > 0 && folderKey(planned) === folderKey(repository) ? plan : null;
}

/** True when `repository` holds backups on a drive too full to back up to: Setup connects them, but nothing backs up until there is room. */
export function lowOnSpace(plan: InstallPlan | null, repository: string): boolean {
  return !!planFor(plan, repository)?.warnings.some(warning => warning.code === 'repository_low_free_space');
}

/**
 * What goes to the installer as `-RepositoryAccess` when Install is chosen: the person's own pick, and only for a location the latest
 * plan found with no backups in it. For backups that are already there the installer uses what it recorded for them, or finds out
 * itself, so the wizard sends nothing and can never contradict them; a plan for another folder than the one chosen now says nothing
 * about it either. Never part of a plan request.
 */
export function accessToSend(plan: InstallPlan | null, repository: string, pick: RepositoryAccess | null | undefined): RepositoryAccess | undefined {
  if (pick !== 'password' && pick !== 'no_password') return undefined;
  const current = planFor(plan, repository);
  return current !== null && current.resolved.existingRepositoryAccess === null ? pick : undefined;
}

/** What the Password page shows: the choice, the mode the backups there already have, or a wait. */
export type PasswordPage =
  | { kind: 'checking' }
  | { kind: 'unavailable' }
  | { kind: 'choice' }
  | { kind: 'kept'; access: ExistingRepositoryAccess };

/**
 * The state of the Password page for the folder chosen now. The choice is offered only when the installer's latest answer is for
 * that folder and found no backups in it; with backups there, the page says what they have and offers nothing. While that answer is
 * being renewed (`checking`) the page keeps what the answer on hand says for this folder, so a control the person just used is not
 * taken from under them for the length of a plan; it is a wait only when no answer for this folder is on hand. Whatever must not go
 * on with an answer that is being renewed (Next, Install, the pick that is sent) reads `checking` and the latest plan itself.
 * `unavailable` is a plan that will not come for this folder (the installer refused the location, or could not be asked).
 */
export function passwordPageFor(plan: InstallPlan | null, repository: string, checking: boolean, failed: boolean): PasswordPage {
  const current = planFor(plan, repository);
  if (current === null) {
    if (checking) return { kind: 'checking' };
    const refused = plan !== null && plan.errors.some(issue => issue.field === 'repository' || issue.field === 'storage_mode');
    return failed || refused ? { kind: 'unavailable' } : { kind: 'checking' };
  }
  const existing = current.resolved.existingRepositoryAccess;
  return existing === null ? { kind: 'choice' } : { kind: 'kept', access: existing };
}

/**
 * The mode the backups will have, as far as the page can tell before the installer says: what is recorded for backups already at the
 * location, else the person's pick; null for backups whose mode the installer only finds out when it installs.
 */
export function plannedAccess(plan: InstallPlan | null, repository: string, pick: RepositoryAccess | null | undefined): RepositoryAccess | null {
  const current = planFor(plan, repository);
  if (current !== null) {
    const existing = current.resolved.existingRepositoryAccess;
    if (existing === 'unknown') return null;
    if (existing !== null) return existing;
  }
  return pick === 'password' || pick === 'no_password' ? pick : null;
}

/**
 * The mode an install has, or is going to have: the installer's result when it names one, else what its credential step did (it is
 * skipped only for backups without a password, and done for backups with one), else what was chosen or recorded (null when unknown).
 */
export function installAccess(result: Pick<InstallResult, 'repositoryAccess'> | null | undefined, credential: PhaseState | null | undefined, planned: RepositoryAccess | null): RepositoryAccess | null {
  if (result && result.repositoryAccess !== null) return result.repositoryAccess;
  if (credential === 'skipped') return 'no_password';
  if (credential === 'started' || credential === 'completed') return 'password';
  return planned;
}

/** The Recovery page is skipped only when the backups are known to have no password: for anything else (password, absent, unknown) it is shown. */
export const recoveryNeededFor = (access: RepositoryAccess | null) => access !== 'no_password';

/**
 * What stays on this PC when Rewindle is removed, in words that fit the kind of backups; `tense` is "are" before the removal and "were"
 * after. When nothing says which kind they are (null or undefined), no recovery key is claimed: any that exists is kept too.
 */
export const keptWords = (access: RepositoryAccess | null | undefined, tense: 'are' | 'were' = 'are') =>
  access === 'no_password' ? `Your backups ${tense} kept`
    : access === 'password' ? `Your backups and recovery key ${tense} kept`
      : `Your backups ${tense} kept, and so ${tense === 'were' ? 'was' : 'is'} any recovery key`;

// ---- backups made on another PC ---------------------------------------------------------------------------------------------------
// A PC that doesn't have the password of backups already in a folder opens them with their recovery key. The installer then runs
// with it (-RecoveryKeyFile) and raises none of its findings about their password.

/**
 * Whether the backups in the chosen folder may need their recovery key: 'required' when the installer says this PC lacks their
 * password; 'optional' when it can't tell whether they have one (a folder another PC's account closed, say), or when they have one
 * and are not the backups this PC kept, so that the password saved here may be that of other ones; else null.
 */
export function recoveryKeyNeed(plan: InstallPlan | null, repository: string): 'required' | 'optional' | null {
  const current = planFor(plan, repository);
  if (current === null) return null;
  if (current.errors.some(issue => issue.code === 'repository_password_unavailable')) return 'required';
  const access = current.resolved.existingRepositoryAccess;
  if (access === 'unknown') return 'optional';
  const kept = current.environment.existingInstall.keptRepository;
  return access === 'password' && (kept === null || folderKey(kept) !== folderKey(repository)) ? 'optional' : null;
}

/** True for an install error that the recovery key of the backups there answers: this PC lacked their password, or the key was not theirs. */
export const asksForRecoveryKey = (code: string | null | undefined) =>
  code === 'repository_password_unavailable' || code === 'recovery_key_rejected';

// ---- findings that depend on the password choice ---------------------------------------------------------------------------------

/**
 * The findings about a recovery key left in the profile folder. The installer raises them only for backups with a password, but a plan
 * never carries the pick, so the plan of a location with no backups assumes a password. Whether they count is decided here, from the
 * choice the person has made by now.
 */
const PASSWORD_ONLY_CODES: readonly string[] = ['recovery_key_stale', 'recovery_key_path_unsafe'];

export const dependsOnPassword = (issue: PlanIssue) => issue.field === 'environment' && PASSWORD_ONLY_CODES.includes(issue.code);

/**
 * Whether those findings count for the choices made now. They don't when the backups will have no password, whether the person picked
 * that for a new location (what accessToSend would send) or the backups already there are known to have none. Anything else counts,
 * the kind not being known yet included: the installer checks them then, and Install must not start only to be refused.
 */
export function passwordFindingsApply(plan: InstallPlan | null, repository: string, pick: RepositoryAccess | null | undefined): boolean {
  if (accessToSend(plan, repository, pick) === 'no_password') return false;
  return planFor(plan, repository)?.resolved.existingRepositoryAccess !== 'no_password';
}

// A protected folder that holds the backup location, or is inside it: shown where the location is chosen too, since either
// choice can be what has to change.
export function overlapIssues(plan: InstallPlan | null) {
  return issuesFor(plan, 'sources').errors.filter(issue => issue.code === 'source_overlaps_repository');
}

/** The folders among these findings that the installer refuses as links (OneDrive's are), whatever is kept on this PC. */
export function refusedAsLink(errors: PlanIssue[]): string[] {
  return errors.flatMap(issue => (issue.code === 'source_has_reparse_point' || issue.code === 'source_in_onedrive') && issue.path ? [issue.path] : []);
}

/**
 * The environment findings that keep the first page from going on: all but the ones that depend on the password, which is chosen
 * later (they count where Install is, see installIssues). A problem with the PC itself stops the person at once.
 */
// What a plan made before a reinstall says only because Rewindle is still installed.
const EXPECTED_WHILE_INSTALLED = ['already_installed', 'stale_registration', 'start_menu_shortcut_exists', 'task_name_in_use'];

/**
 * What a plan made for the folder an earlier copy kept its backups in says became of them: 'full' when it holds none and its
 * drive has no room to start new ones, 'empty' when it holds none although the drive has (moved, deleted, or another drive has
 * the letter now), and null when they are there or the installer couldn't look (it refused the folder or its drive, and says why).
 */
export function keptGone(plan: InstallPlan): 'full' | 'empty' | null {
  if (plan.errors.some(issue => issue.code === 'repository_low_space')) return 'full';
  const unread = plan.errors.some(issue => issue.field === 'repository' || issue.field === 'storage_mode' || issue.code.startsWith('protected_path'));
  return !unread && plan.resolved.repository !== null && plan.resolved.existingRepositoryAccess === null
    && !plan.warnings.some(issue => issue.code === 'repository_exists') ? 'empty' : null;
}

/**
 * Why setting Rewindle up again would stop, from a plan of it made while the installed copy is still there, or null. Problems
 * with a folder or the time don't count: those are chosen after the removal. So is the location when none is kept
 * (`keptChecked` false): the plan was then only about setup's own suggestion. When it is the kept location that stops it (its
 * drive may be gone for good), the way to new backups is named too.
 */
export function reinstallProblem(plan: InstallPlan, keptChecked: boolean): string | null {
  const chosenLater: IssueField[] = keptChecked ? ['sources', 'schedule'] : ['sources', 'schedule', 'repository', 'storage_mode'];
  const stops = plan.errors.filter(issue => !EXPECTED_WHILE_INSTALLED.includes(issue.code) && !chosenLater.includes(issue.field));
  if (stops.length > 0) {
    const startOver = stops.some(issue => issue.field === 'repository' || issue.field === 'storage_mode')
      ? ['If that can’t be put right, you can start new backups somewhere else: choose Uninstall, then run Setup again and pick another drive under Backup location.']
      : [];
    return [...stops.map(issue => issue.message), ...startOver].join(' ');
  }
  return keptChecked && keptGone(plan) === 'empty'
    ? `Your backups aren’t in ${plan.resolved.repository} any more. If they are on a drive that isn’t connected, connect it and try again. To start new backups without them, choose Uninstall, then run Setup again.`
    : null;
}

export function welcomeIssues(plan: InstallPlan | null) {
  const { errors, warnings } = issuesFor(plan, 'environment');
  return { errors: errors.filter(issue => !dependsOnPassword(issue)), warnings: warnings.filter(issue => !dependsOnPassword(issue)) };
}

/**
 * The findings that stop Install, and that Review lists, for the choices made now: all of them, but the ones that depend on the
 * password only while passwordFindingsApply says they do.
 */
export function installIssues(plan: InstallPlan | null, repository: string, pick: RepositoryAccess | null | undefined, ...fields: IssueField[]) {
  const { errors, warnings } = issuesFor(plan, ...fields);
  const counts = (issue: PlanIssue) => !dependsOnPassword(issue) || passwordFindingsApply(plan, repository, pick);
  return { errors: errors.filter(counts), warnings: warnings.filter(counts) };
}

/**
 * What Review lists, and what keeps Install from starting: installIssues over every field, except for a plan the installer's own check
 * before an install refused (`blocked`). The host refuses on errors alone, and makes that plan with the pick the install carried, so
 * every one of its errors is real and none is left out for the pick: leaving one out would show "nothing was installed" over an empty
 * list with Install still offered, and every Install would end the same way. useWizard ends `blocked` as soon as the plan is renewed or
 * the pick changes.
 */
export function reviewIssues(plan: InstallPlan | null, repository: string, pick: RepositoryAccess | null | undefined, blocked: boolean | null | undefined) {
  const counted = installIssues(plan, repository, pick, ...ISSUE_FIELDS);
  return blocked ? { errors: plan?.errors ?? [], warnings: counted.warnings } : counted;
}

// ---- after an install that did not finish -----------------------------------------------------------------------------------------

/**
 * True when an install has ended failed or cancelled. It may have left backups it made at the chosen location (Setup keeps them), so
 * what the installer said about that location is out of date: it is asked again, and the Password page and the pick sent with the next
 * install follow what is there now.
 */
export const locationMayHaveChanged = (operation: { operation: string; finished: { outcome: string } | null } | null | undefined) =>
  !!operation && operation.operation === 'install' && !!operation.finished && (operation.finished.outcome === 'failed' || operation.finished.outcome === 'cancelled');

// The installer's refusals that would end the same way if the same location were tried again: the next step is another location.
const ANOTHER_LOCATION_CODES: readonly string[] = ['repository_access_mismatch', 'repository_password_unavailable'];

/** True for an install error whose next step is another backup location (the backups there are not what Setup can carry on with). */
export const leadsToAnotherLocation = (code: string | null | undefined) => !!code && ANOTHER_LOCATION_CODES.includes(code);
