// Figures and names as the wizard writes them. Sizes use the same binary units as the dashboard (KiB, MiB, GiB), shown the
// way Windows Explorer shows them (KB, MB, GB): a person comparing the wizard with Explorer sees the same numbers.
import { formatClock } from '../when';
import { WEEKDAYS, type ScheduleChoices, type Weekday } from './contract';

const UNITS = ['bytes', 'KB', 'MB', 'GB', 'TB', 'PB'];

export function formatBytes(value: number, locale?: string): string {
  let size = Math.max(0, value), unit = 0;
  while (size >= 1024 && unit < UNITS.length - 1) { size /= 1024; unit++; }
  if (unit === 0) return `${Math.round(size).toLocaleString(locale)} ${size === 1 ? 'byte' : 'bytes'}`;
  const digits = size >= 100 ? 0 : size >= 10 ? 1 : 1;
  return `${size.toLocaleString(locale, { minimumFractionDigits: 0, maximumFractionDigits: digits })} ${UNITS[unit]}`;
}

export const formatCount = (value: number, locale?: string) => Math.round(value).toLocaleString(locale);

export const plural = (n: number, one: string, many: string) => `${n.toLocaleString()} ${n === 1 ? one : many}`;

/** The last part of a path, for a folder's name. "D:\" stays "D:". */
export function folderName(path: string): string {
  const trimmed = path.replace(/[\\/]+$/, '');
  const index = Math.max(trimmed.lastIndexOf('\\'), trimmed.lastIndexOf('/'));
  return index >= 0 ? trimmed.slice(index + 1) || trimmed : trimmed;
}

/** "D:\" for "D:\Backups\Rewindle", or "" when the path has no drive letter. */
export function driveRoot(path: string): string {
  const match = /^([A-Za-z]):(?:[\\/]|$)/.exec(path);
  return match ? `${match[1].toUpperCase()}:\\` : '';
}

/** "D:" for "D:\". */
export const driveLetter = (root: string) => root.replace(/[\\/]+$/, '').toUpperCase();

export const samePath = (a: string, b: string) => a.replace(/[\\/]+$/, '').toLowerCase() === b.replace(/[\\/]+$/, '').toLowerCase();

/** True when `child` is `parent` or inside it. */
export function isWithin(child: string, parent: string): boolean {
  const c = child.replace(/[\\/]+$/, '').toLowerCase() + '\\';
  const p = parent.replace(/[\\/]+$/, '').toLowerCase() + '\\';
  return c.startsWith(p);
}

export function joinPath(root: string, name: string): string {
  return root.endsWith('\\') ? root + name : `${root}\\${name}`;
}

/** "02:00" as the reader's clock writes it ("02:00" or "2:00 AM"), the same way the dashboard writes a time of day. */
export function formatTime(hhmm: string, locale?: string): string {
  const [h, m] = hhmm.split(':').map(Number);
  return formatClock(new Date(2026, 0, 1, h, m).toISOString(), locale, hhmm);
}

const DAY_NAMES: Record<Weekday, string> = { Sun: 'Sunday', Mon: 'Monday', Tue: 'Tuesday', Wed: 'Wednesday', Thu: 'Thursday', Fri: 'Friday', Sat: 'Saturday' };

/** The days a backup runs: "every day", or "Monday and Friday". */
export function formatDays(days: Weekday[] | null | undefined): string {
  if (!days || days.length === WEEKDAYS.length) return 'every day';
  const names = days.map(day => DAY_NAMES[day]);
  return names.length === 1 ? names[0] : `${names.slice(0, -1).join(', ')} and ${names[names.length - 1]}`;
}

/** What an earlier schedule chose that differs from Rewindle's usual, in words (the days and time are said apart). */
export function keptConditions(kept: ScheduleChoices | null): string[] {
  if (!kept) return [];
  return [
    !kept.startWhenAvailable && 'a missed backup isn’t caught up',
    !kept.wakeToRun && 'a sleeping PC isn’t woken',
    !kept.allowStartOnBatteries && 'backups don’t start on battery',
    kept.stopIfGoingOnBatteries && 'a backup stops if the PC goes on battery',
  ].filter((note): note is string => !!note);
}

/** "today", "tomorrow" or "on Monday": the day a backup at clock time `hhmm`, on `days` (null for every day), next runs. */
export function nextRunDay(hhmm: string, days: Weekday[] | null | undefined = null, now: Date = new Date()): string {
  const [h, m] = hhmm.split(':').map(Number);
  const stillToday = h * 60 + m > now.getHours() * 60 + now.getMinutes();
  for (let ahead = stillToday ? 0 : 1; ahead <= WEEKDAYS.length; ahead++) {
    const day = WEEKDAYS[(now.getDay() + ahead) % WEEKDAYS.length];
    if (!days || days.includes(day)) return ahead === 0 ? 'today' : ahead === 1 ? 'tomorrow' : `on ${DAY_NAMES[day]}`;
  }
  return 'tomorrow';
}

/** Whether a path is acceptable to send to the installer: absolute, on a drive letter, nothing the command line cannot carry. */
export function isUsablePath(path: string): boolean {
  return /^[A-Za-z]:\\/.test(path) && !/["\u0000-\u001f]/.test(path) && path.length <= 1024;
}
